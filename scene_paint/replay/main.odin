#+feature dynamic-literals
#+build darwin
package main

// Replays Quint ITF traces of scene_paint/painter.qnt through the REAL scene_paint
// operations. Build with -define:SCENE_PAINT_TEST_HOOKS=true (the package then exposes failure
// injection, effect counters and observation of its private state):
//
//   odin build scene_paint/replay -vet -define:SCENE_PAINT_TEST_HOOKS=true -out:<exe>
//   <exe> TRACE.itf.json...             replay every file; exit 0 only if every step matches
//   <exe> --negative TRACE.itf.json...  every file MUST be rejected (exit 0 only then)
//
// Exit codes: 0 ok, 1 replay failure (or a negative fixture that was accepted), 2 usage or
// setup, 3 memory error (leak or bad free), 4 drain failure (resources deliberately kept).
// Output (stdout, one line each, machine checkable):
//   REPLAY trace=<file> steps=<n> ok                one per replayed trace
//   REPLAY_SUMMARY traces=<n> steps=<m> actions={op=n,...} errors={Err=n,...}
//       pairs={op:Err=n,...} faults={draw_fault/<site>=n,capture_fault/<site>=n,...}
//   NEGATIVE trace=<file> rejected diag="<first replay diagnostic or empty>"   (negative mode)
// Diagnostics (stderr) name the failing field as `field <name>: expected <x>, actual <y>`, or
// `unknown action`, `bad argument`, `malformed`, `missing states` (library).
//
// Required action/outcome coverage over the directed set (see painter.qnt): every op below with
// the listed outcomes and every fault site 1..3 (draw_fault) and 1..9 (capture_fault).
// Negative fixtures check.py derives from one valid directed trace (one mutation each):
//   unknown-op (op "bogus")          -> "unknown action" / "action bogus"
//   empty (states [])                -> "missing states"
//   no-init (drop the first state)   -> "step 0"
//   bad-initial (outs[0].held = 1)   -> "field outs"
//   bad-result (flip one res)        -> "field res"
//   bad-hits (hits + 1)              -> "field hits"
//   bad-generation (gen symbol + 1)  -> "field gen"
//   missing-field (delete ukeys)     -> "malformed"
//   bad-arg (draw z = 9)             -> "bad argument"
//   malformed JSON                   -> library parse error
//
// Each trace starts with `init`: a fresh Metal renderer for the fixture frames, a zero Painter,
// zeroed owner state and zeroed hook counters. Every other step dispatches the production
// operation named by `op` using `args` alone (failure injection is armed from the action name
// and the site argument), plays the fixture frame owner (submit, abandon, drain) and observes
// the result INDEPENDENTLY: production state through scene_paint.observe/observe_key, effects
// through the hook counters, owned outputs through the Pixels and an initial byte copy that is
// rechecked on every step until release, submitted frames through real command buffer
// completion and a readback of each fixture target after drain. Nothing is restored from
// expected columns and no second transition engine exists. Cleanup after every trace, including
// an early failure: abandon any pending command, drain, release held outputs, destroy the
// painter, destroy the renderer, balance check.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import paint ".."
import q "../../vendor/raven/quint-odin"
import metal "../../metal"
import ui "../../ui"
import window "../../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// ---- fixtures ---------------------------------------------------------------------------------

// Generation symbols 0..4: concrete u64 values; symbol 4 is max(u64).
GEN_VALUES :: [5]u64{0, 1, 2, 3, max(u64)}
// Logical extents of the size ids (index 0 unused). Id 4 exists only for capture.
LOGICAL_W :: [5]int{0, 8, 12, 20, 4097}
LOGICAL_H :: [5]int{0, 6, 9, 10, 16380}

OPS :: [?]string{
	"init", "paint_init", "paint_init_fault", "draw", "draw_fault", "capture", "capture_fault",
	"submit", "abandon", "drain", "destroy", "release",
}
ERRS :: [?]string{
	"None", "Bad_Input", "Not_Ready", "Already_Initialized", "Stale", "Capacity", "Allocation",
	"Text", "Metal", "GPU",
}

g_ops: [len(OPS)]int
g_pairs: [len(OPS)][len(ERRS)]int
g_faults: [2][10]int
g_diag: [256]u8
g_diag_len: int

error_name :: proc(e: paint.Error) -> string {
	switch e {
	case .None:
		return "None"
	case .Bad_Input:
		return "Bad_Input"
	case .Not_Ready:
		return "Not_Ready"
	case .Already_Initialized:
		return "Already_Initialized"
	case .Stale:
		return "Stale"
	case .Capacity:
		return "Capacity"
	case .Allocation:
		return "Allocation"
	case .Text:
		return "Text"
	case .Metal:
		return "Metal"
	case .GPU:
		return "GPU"
	}
	return "?"
}

fail :: proc(format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	fmt.eprintln(msg)
	if g_diag_len == 0 {
		n := min(len(msg), len(g_diag))
		copy(g_diag[:n], msg[:n])
		g_diag_len = n
	}
}

// A committed or pending fixture command with its render target.
Held :: struct {
	cmd:    ^MTL.CommandBuffer, // +1 retained; autoreleased originally
	tex:    ^MTL.Texture, // +1 owned
	expect: [4]u8, // BGRA of target pixel (0, 0)
}

Out_Slot :: struct {
	px:   paint.Pixels,
	held: bool,
	copy: []byte, // independent byte copy taken at capture time
}

Sut :: struct {
	up:          bool,
	renderer:    metal.Renderer,
	painter:     paint.Painter,
	pending:     Held,
	has_pending: bool,
	inflight:    [dynamic]Held,
	outs:        [2]Out_Slot,
	submitted:   int,
	abandoned:   int,
	retired:     int,
	// Report columns of the current step.
	op:          string,
	args:        [8]int,
	nargs:       int,
	res:         paint.Error,
	hits:        int,
	misses:      int,
	pre:         [paint.Event]int,
	steps:       int,
	traces:      int,
}

// ---- parsing helpers -----------------------------------------------------------------------------

begin_step :: proc(s: ^Sut, op: string, row: q.Row, want_args: int, lo, hi: []int) -> bool {
	if !s.up {
		fail("operation before init")
		return false
	}
	arr, ok := row["args"].(json.Array)
	if !ok || len(arr) != want_args || want_args > len(s.args) {
		fail("malformed args for %s (want %d integers)", op, want_args)
		return false
	}
	for v, i in arr {
		n, decoded := q.integer(v)
		if !decoded || n < i64(lo[i]) || n > i64(hi[i]) {
			fail("bad argument args[%d] for %s (want %d..%d)", i, op, lo[i], hi[i])
			return false
		}
		s.args[i] = int(n)
	}
	s.op, s.nargs, s.res = op, want_args, .None
	s.pre = paint.hooks_counts()
	paint.hooks_arm(.None)
	return true
}

finish :: proc(s: ^Sut) -> bool {
	after := paint.hooks_counts()
	s.hits = after[.Hit] - s.pre[.Hit]
	s.misses = after[.Miss] - s.pre[.Miss]
	ok := true
	if paint.hooks_armed() != .None {
		fail("injected failure was not consumed by %s", s.op)
		paint.hooks_arm(.None)
		ok = false
	}
	// A cold or rolled back painter holds nothing: every acquisition pair balances.
	o := paint.observe(&s.painter)
	if o.mode == .Unbound && !balanced(after) {
		fail("unbalanced acquisitions while unbound after %s", s.op)
		ok = false
	}
	return ok
}

balanced :: proc(c: [paint.Event]int) -> bool {
	return c[.Pipeline_New] == c[.Pipeline_Free] && c[.Renderer_New] == c[.Renderer_Free] &&
		c[.Retain] == c[.Release] && c[.Sprite_New] == c[.Sprite_Free] &&
		c[.Target_New] == c[.Target_Free] && c[.Buffer_New] == c[.Buffer_Free]
}

// ---- scene and frame fixtures -----------------------------------------------------------------------

// A committed ui scene of `fills` opaque red full-viewport decorations.
build_scene :: proc(w: ^ui.Window, lw, lh: int, fills: int) -> bool {
	ui.window_init(w)
	vp := ui.Rect{0, 0, f32(lw), f32(lh)}
	if ui.begin_frame(w, vp) != .None {
		return false
	}
	for _ in 0 ..< fills {
		if ui.add_decoration(w, vp, .Ordinary, ui.Color{1, 0, 0, 1}) != .None {
			return false
		}
	}
	_, err := ui.commit_frame(w)
	return err == .None
}

// Label fixtures. Identity (text, size) maps to the model's key ids 1..3. The clip starts at
// (2, 2) so target pixel (0, 0) is never touched by ink.
fixture_label :: proc(id, index: int) -> paint.Label {
	l := paint.Label {
		size_pt  = 12,
		tint     = {1, 1, 1, 1},
		baseline = {f64(2 + index), 5},
		clip     = {2, 2, 4, 3},
	}
	switch id {
	case 1:
		l.text = "Ab"
	case 2:
		l.text = "東京"
		l.tint = {1, 0.5, 0, 1}
	case 3:
		l.text = "Ab"
		l.size_pt = 14
	}
	return l
}

LABEL_SETS :: [5][3]int{{0, 0, 0}, {1, 0, 0}, {1, 2, 0}, {2, 1, 2}, {3, 0, 0}}
LABEL_COUNTS :: [5]int{0, 1, 2, 3, 1}

fill_labels :: proc(buf: ^[3]paint.Label, set: int) -> []paint.Label {
	sets := LABEL_SETS
	counts := LABEL_COUNTS
	n := counts[set]
	for i in 0 ..< n {
		buf[i] = fixture_label(sets[set][i], i)
	}
	return buf[:n]
}

// Observed key identity: label id * 10 + effective scale.
key_id :: proc(k: paint.Key_Observed) -> int {
	label := 0
	if k.text == "Ab" && k.size == 12 {
		label = 1
	} else if k.text == "東京" && k.size == 12 {
		label = 2
	} else if k.text == "Ab" && k.size == 14 {
		label = 3
	}
	if label == 0 || k.scale.x != k.scale.y || (k.scale.x != 1 && k.scale.x != 2) {
		return -1
	}
	return label * 10 + int(k.scale.x)
}

expected_pixel :: proc(fills: int) -> [4]u8 {
	if fills > 0 {
		return {0, 0, 255, 255} // red over blue, BGRA
	}
	return {255, 0, 0, 255} // the blue clear
}

// ---- owner: submit, abandon, drain ---------------------------------------------------------------------

drop_held :: proc(h: ^Held) {
	if h.tex != nil {
		h.tex->release()
	}
	if h.cmd != nil {
		h.cmd->release()
	}
	h^ = {}
}

// Waits for every submitted command, verifies completion and the fixture target, then releases
// the owner records. This is the only wait in the replay for draw frames.
drain :: proc(s: ^Sut) -> bool {
	ok := true
	for &h in s.inflight {
		h.cmd->waitUntilCompleted()
		if h.cmd->status() != .Completed || h.cmd->error() != nil {
			fail("fixture command did not complete: status %v", h.cmd->status())
			ok = false
		}
		px: [4]u8
		h.tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(
			&px[0],
			4,
			MTL.Region{origin = {0, 0, 0}, size = {1, 1, 1}},
			0,
		)
		if ok && px != h.expect {
			fail("fixture target pixel (0,0): expected %v, actual %v", h.expect, px)
			ok = false
		}
		drop_held(&h)
		s.retired += 1
	}
	clear(&s.inflight)
	return ok
}

act_submit :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "submit", row, 0, nil, nil) {
		return false
	}
	if !s.has_pending {
		fail("submit without a pending command")
		return false
	}
	s.pending.cmd->commit()
	append(&s.inflight, s.pending)
	s.pending = {}
	s.has_pending = false
	s.submitted += 1
	return finish(s)
}

act_abandon :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "abandon", row, 0, nil, nil) {
		return false
	}
	if !s.has_pending {
		fail("abandon without a pending command")
		return false
	}
	drop_held(&s.pending)
	s.has_pending = false
	s.abandoned += 1
	return finish(s)
}

act_drain :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "drain", row, 0, nil, nil) {
		return false
	}
	if s.has_pending {
		fail("drain with a pending command")
		return false
	}
	ok := drain(s)
	return finish(s) && ok
}

// ---- painter lifecycle ------------------------------------------------------------------------------------

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	return nil, .Out_Of_Memory
}

capacity_of :: proc(code: int) -> int {
	if code == 99 {
		return max(int)
	}
	return code
}

act_paint_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "paint_init", row, 2, []int{-1, -1}, []int{99, 99}) {
		return false
	}
	cfg := paint.Config{max_quads = capacity_of(s.args[0]), max_labels = capacity_of(s.args[1])}
	s.res = paint.init(&s.painter, cfg)
	return finish(s)
}

act_paint_init_fault :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "paint_init_fault", row, 2, []int{0, 0}, []int{3, 3}) {
		return false
	}
	cfg := paint.Config{max_quads = s.args[0], max_labels = s.args[1]}
	s.res = paint.init(&s.painter, cfg, mem.Allocator{procedure = fail_alloc_proc})
	return finish(s)
}

act_destroy :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "destroy", row, 0, nil, nil) {
		return false
	}
	if s.has_pending || len(s.inflight) > 0 {
		fail("destroy with pending or in-flight work violates the owner contract")
		return false
	}
	paint.destroy(&s.painter)
	ok := true
	if s.painter.state != nil {
		fail("destroy must zero the painter")
		ok = false
	}
	paint.destroy(&s.painter) // idempotent on zero storage
	return finish(s) && ok
}

release_out :: proc(s: ^Sut, i: int) {
	o := &s.outs[i]
	paint.release(&o.px)
	if o.copy != nil {
		delete(o.copy)
	}
	o^ = {}
}

act_release :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "release", row, 1, []int{0}, []int{1}) {
		return false
	}
	i := s.args[0]
	release_out(s, i)
	ok := true
	if s.outs[i].px.data != nil || s.outs[i].px.width != 0 {
		fail("release must zero the pixel owner")
		ok = false
	}
	return finish(s) && ok
}

// ---- draw ---------------------------------------------------------------------------------------------------

draw_site :: proc(site: int) -> paint.Site {
	switch site {
	case 1:
		return .Pipeline
	case 2:
		return .Upload
	case 3:
		return .Encode
	}
	return .None
}

do_draw :: proc(s: ^Sut, row: q.Row, fault: bool) -> bool {
	name := "draw_fault" if fault else "draw"
	lo := []int{0, 1, 1, 0, 0, 1 if fault else 0}
	hi := []int{4, 3, 2, 4, 3, 3 if fault else 0}
	if !begin_step(s, name, row, 6, lo, hi) {
		return false
	}
	if s.has_pending {
		fail("draw while the owner still holds a pending command")
		return false
	}
	gens := GEN_VALUES
	lws, lhs := LOGICAL_W, LOGICAL_H
	g, z, sc, l, f, site := gens[s.args[0]], s.args[1], s.args[2], s.args[3], s.args[4], s.args[5]
	lw, lh := lws[z], lhs[z]
	pw, ph := lw * sc, lh * sc

	win: ui.Window
	if !build_scene(&win, lw, lh, f) {
		fail("scene fixture failed")
		ui.window_close(&win)
		return false
	}
	defer ui.window_close(&win)

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
		metal.PIXEL_FORMAT,
		NS.UInteger(pw),
		NS.UInteger(ph),
		false,
	)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Shared)
	tex := s.renderer.device->newTextureWithDescriptor(td)
	cmd := s.renderer.queue->commandBuffer()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	if tex == nil || cmd == nil || rpd == nil {
		fail("fixture frame allocation failed")
		if tex != nil {
			tex->release()
		}
		return false
	}
	rpd->colorAttachments()->object(0)->setTexture(tex)
	frame := window.Frame {
		renderer       = &s.renderer,
		command_buffer = cmd,
		pass           = rpd,
		metrics        = {width = f64(lw), height = f64(lh), scale = f64(sc), pixel_w = pw, pixel_h = ph},
		sequence       = u32(s.submitted + 1),
	}
	var_labels: [3]paint.Label
	scene := paint.Scene {
		scene      = &win,
		generation = g,
		width      = f64(lw),
		height     = f64(lh),
		scale      = f64(sc),
		clear      = {0, 0, 1, 1},
		labels     = fill_labels(&var_labels, l),
	}
	if fault {
		paint.hooks_arm(draw_site(site))
		g_faults[0][site] += 1
	}
	s.res = paint.draw(&s.painter, frame, scene)
	ok := true
	after := paint.hooks_counts()
	if after[.Commit] != s.pre[.Commit] || after[.Wait] != s.pre[.Wait] {
		fail("draw must never commit or wait")
		ok = false
	}
	encoded := after[.Encode] - s.pre[.Encode]
	if encoded != (1 if s.res == .None else 0) {
		fail("encode count %d does not match result %s", encoded, error_name(s.res))
		ok = false
	}
	if s.res == .None {
		cmd->retain()
		s.pending = Held{cmd = cmd, tex = tex, expect = expected_pixel(f)}
		s.has_pending = true
	} else {
		tex->release() // a rejected draw drops its fixture command immediately
	}
	return finish(s) && ok
}

act_draw :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_draw(s, row, false)
}

act_draw_fault :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_draw(s, row, true)
}

// ---- capture ------------------------------------------------------------------------------------------------

capture_site :: proc(site: int) -> paint.Site {
	switch site {
	case 1:
		return .Renderer
	case 2:
		return .Pipeline
	case 3:
		return .Upload
	case 4:
		return .Target
	case 5:
		return .Buffer
	case 6:
		return .Command
	case 7:
		return .Encode
	case 8:
		return .Blit
	case 9:
		return .Completion
	}
	return .None
}

do_capture :: proc(s: ^Sut, row: q.Row, fault: bool) -> bool {
	name := "capture_fault" if fault else "capture"
	lo := []int{0, 0, 1, 1, 0, 0, 1 if fault else 0}
	hi := []int{1, 4, 4, 2, 4, 3, 9 if fault else 0}
	if !begin_step(s, name, row, 7, lo, hi) {
		return false
	}
	gens := GEN_VALUES
	lws, lhs := LOGICAL_W, LOGICAL_H
	slot, g, z, sc, l, f, site := s.args[0], gens[s.args[1]], s.args[2], s.args[3], s.args[4], s.args[5], s.args[6]
	if s.outs[slot].held {
		fail("capture into an occupied output slot")
		return false
	}
	lw, lh := lws[z], lhs[z]
	win: ui.Window
	if !build_scene(&win, lw, lh, f) {
		fail("scene fixture failed")
		ui.window_close(&win)
		return false
	}
	defer ui.window_close(&win)
	var_labels: [3]paint.Label
	scene := paint.Scene {
		scene      = &win,
		generation = g,
		width      = f64(lw),
		height     = f64(lh),
		scale      = f64(sc),
		clear      = {0, 0, 1, 1},
		labels     = fill_labels(&var_labels, l),
	}
	if fault {
		paint.hooks_arm(capture_site(site))
		g_faults[1][site] += 1
	}
	pending_before := s.has_pending
	px, err := paint.capture(&s.painter, scene)
	s.res = err
	ok := true
	after := paint.hooks_counts()
	if err == .None {
		pw, ph := lw * sc, lh * sc
		if px.format != .BGRA8_Unorm || px.width != pw || px.height != ph || px.stride != 4 * pw ||
		   len(px.data) != px.stride * ph || px.data == nil {
			fail("capture result layout: %dx%d stride %d bytes %d format %v", px.width, px.height, px.stride, len(px.data), px.format)
			ok = false
		}
		if ok {
			want := expected_pixel(f)
			got := [4]u8{px.data[0], px.data[1], px.data[2], px.data[3]}
			if got != want {
				fail("capture pixel (0,0): expected %v, actual %v", want, got)
				ok = false
			}
		}
		if after[.Commit] - s.pre[.Commit] != 1 || after[.Wait] - s.pre[.Wait] != 1 ||
		   after[.Output_New] - s.pre[.Output_New] != 1 {
			fail("a successful capture must commit, wait and allocate its output exactly once")
			ok = false
		}
		if ok {
			dup := make([]byte, len(px.data))
			mem.copy(raw_data(dup), raw_data(px.data), len(px.data))
			s.outs[slot] = Out_Slot{px = px, held = true, copy = dup}
		} else {
			paint.release(&px)
		}
	} else {
		if px.data != nil || px.width != 0 || px.height != 0 || px.stride != 0 || px.format != .Invalid {
			fail("a failed capture must return zero Pixels")
			ok = false
			paint.release(&px)
		}
		if after[.Output_New] != s.pre[.Output_New] && err != .GPU && err != .Metal {
			fail("a rejected capture must not allocate an output")
			ok = false
		}
	}
	// Capture waits internally and never touches draw ownership: the pending draw state is unchanged.
	if s.has_pending != pending_before {
		fail("capture must not touch a pending draw command")
		ok = false
	}
	return finish(s) && ok
}

act_capture :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_capture(s, row, false)
}

act_capture_fault :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_capture(s, row, true)
}

// ---- trace start and teardown -------------------------------------------------------------------------------

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arr, ok := row["args"].(json.Array); !ok || len(arr) != 0 {
		fail("bad argument args for init (want an empty list)")
		return false
	}
	if !teardown(s) {
		return false
	}
	s^ = Sut{steps = s.steps, traces = s.traces}
	if status, reason := metal.renderer_init_checked(&s.renderer); status != .Ready {
		fail("renderer: %s", reason)
		delete(reason)
		return false
	}
	s.up = true
	paint.hooks_reset()
	s.op, s.nargs, s.res = "init", 0, .None
	s.pre = paint.hooks_counts()
	return true
}

// Abandons a pending command, drains, releases outputs, destroys the painter and renderer and
// checks that every acquisition balanced. A failed drain keeps resources alive on purpose.
teardown :: proc(s: ^Sut) -> bool {
	if !s.up {
		return true
	}
	if s.has_pending {
		drop_held(&s.pending)
		s.has_pending = false
		s.abandoned += 1
	}
	if !drain(s) {
		fmt.eprintln("teardown: drain failure; resources deliberately not reclaimed")
		os.exit(4)
	}
	delete(s.inflight)
	for i in 0 ..< len(s.outs) {
		release_out(s, i)
	}
	paint.destroy(&s.painter)
	metal.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	// Exiting here keeps the only handles until the process ends; returning would drop them.
	if !metal.renderer_destroy_checked(&s.renderer) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
	c := paint.hooks_counts()
	good := balanced(c)
	if !good {
		fmt.eprintfln(
			"unbalanced resources: pipelines %d/%d renderers %d/%d retains %d/%d sprites %d/%d targets %d/%d buffers %d/%d",
			c[.Pipeline_New], c[.Pipeline_Free], c[.Renderer_New], c[.Renderer_Free], c[.Retain],
			c[.Release], c[.Sprite_New], c[.Sprite_Free], c[.Target_New], c[.Target_Free],
			c[.Buffer_New], c[.Buffer_Free],
		)
	}
	if c[.Commit] != c[.Wait] {
		fmt.eprintfln("commit/wait mismatch: %d/%d", c[.Commit], c[.Wait])
		good = false
	}
	s.up = false
	return good
}

// ---- comparison -----------------------------------------------------------------------------------------------

compare_int :: proc(ok: ^bool, row: q.Row, name: string, actual: int) {
	v, present := row[name]
	if !present {
		fail("  malformed: missing expectation for %s", name)
		ok^ = false
		return
	}
	expected, decoded := q.integer(v)
	if !decoded {
		fail("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != i64(actual) {
		fail("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

compare_str :: proc(ok: ^bool, row: q.Row, name: string, actual: string) {
	expected, is_str := row[name].(string)
	if !is_str {
		fail("  malformed: expectation for %s is not a string", name)
		ok^ = false
	} else if expected != actual {
		fail("  field %s: expected %s, actual %s", name, expected, actual)
		ok^ = false
	}
}

compare_list :: proc(ok: ^bool, row: q.Row, name: string, actual: []int) {
	arr, is_arr := row[name].(json.Array)
	if !is_arr {
		fail("  malformed: expectation for %s is not a list", name)
		ok^ = false
		return
	}
	same := len(arr) == len(actual)
	if same {
		for v, i in arr {
			n, decoded := q.integer(v)
			if !decoded {
				fail("  malformed expectation for %s[%d]", name, i)
				ok^ = false
				return
			}
			if n != i64(actual[i]) {
				same = false
			}
		}
	}
	if !same {
		fail("  field %s: expected %v, actual %v", name, arr, actual)
		ok^ = false
	}
}

op_index :: proc(op: string) -> int {
	ops := OPS
	for name, i in ops {
		if name == op {
			return i
		}
	}
	return -1
}

error_index :: proc(e: paint.Error) -> int {
	errs := ERRS
	n := error_name(e)
	for name, i in errs {
		if name == n {
			return i
		}
	}
	return -1
}

gen_symbol :: proc(v: u64) -> int {
	gens := GEN_VALUES
	for g, i in gens {
		if g == v {
			return i
		}
	}
	return -1
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	s.steps += 1
	ok := true
	if oi := op_index(s.op); oi >= 0 {
		g_ops[oi] += 1
		if ei := error_index(s.res); ei >= 0 {
			g_pairs[oi][ei] += 1
		}
	}
	o := paint.observe(&s.painter)

	compare_str(&ok, row, "op", s.op)
	compare_list(&ok, row, "args", s.args[:s.nargs])
	compare_str(&ok, row, "res", error_name(s.res))
	compare_int(&ok, row, "live", 1 if o.live else 0)
	compare_str(&ok, row, "mode", fmt.tprintf("%v", o.mode))
	compare_int(&ok, row, "mq", o.max_quads)
	compare_int(&ok, row, "ml", o.max_labels)
	compare_int(&ok, row, "gen", gen_symbol(o.generation))
	compare_int(&ok, row, "pw", o.pixel_w)
	compare_int(&ok, row, "ph", o.pixel_h)
	ids := make([dynamic]int, 0, 4, context.temp_allocator)
	for i in 0 ..< o.keys {
		k, found := paint.observe_key(&s.painter, i)
		append(&ids, key_id(k) if found else -1)
	}
	compare_list(&ok, row, "ukeys", ids[:])
	compare_int(&ok, row, "tw", o.target_w)
	compare_int(&ok, row, "th", o.target_h)
	compare_int(&ok, row, "blen", o.buffer_len)
	compare_int(&ok, row, "pending", 1 if s.has_pending else 0)
	compare_int(&ok, row, "inflight", len(s.inflight))
	compare_int(&ok, row, "submitted", s.submitted)
	compare_int(&ok, row, "abandoned", s.abandoned)
	compare_int(&ok, row, "retired", s.retired)
	compare_int(&ok, row, "hits", s.hits)
	compare_int(&ok, row, "misses", s.misses)
	if o.session || o.adapter {
		fail("  direct replay must not record an adapter session")
		ok = false
	}

	// Output slots: ownership, dimensions, stride and format, plus the untouched byte copy.
	outs, is_arr := row["outs"].(json.Array)
	if !is_arr || len(outs) != len(s.outs) {
		fail("  malformed: outs is not a list of %d records", len(s.outs))
		return false
	}
	for i in 0 ..< len(s.outs) {
		rec, is_rec := outs[i].(q.Row)
		if !is_rec {
			fail("  malformed: outs[%d] is not a record", i)
			ok = false
			continue
		}
		slot := &s.outs[i]
		held, w, h, stride, fmt_id := 0, 0, 0, 0, 0
		if slot.held {
			held, w, h, stride = 1, slot.px.width, slot.px.height, slot.px.stride
			fmt_id = 1 if slot.px.format == .BGRA8_Unorm else 0
			if len(slot.px.data) != len(slot.copy) || mem.compare(slot.px.data, slot.copy) != 0 {
				fail("  output %d bytes changed after capture", i)
				ok = false
			}
		}
		compare_int(&ok, rec, "held", held)
		compare_int(&ok, rec, "w", w)
		compare_int(&ok, rec, "h", h)
		compare_int(&ok, rec, "stride", stride)
		compare_int(&ok, rec, "fmt", fmt_id)
	}
	return ok
}

// ---- driver -------------------------------------------------------------------------------------------------------

print_summary :: proc(traces, steps: int) {
	ops, errs := OPS, ERRS
	fmt.printf("REPLAY_SUMMARY traces=%d steps=%d actions=", traces, steps)
	fmt.print("{")
	first := true
	for name, i in ops {
		if g_ops[i] > 0 {
			fmt.printf("%s%s=%d", "" if first else ",", name, g_ops[i])
			first = false
		}
	}
	fmt.print("} errors={")
	first = true
	for name, j in errs {
		total := 0
		for i in 0 ..< len(ops) {
			total += g_pairs[i][j]
		}
		if total > 0 {
			fmt.printf("%s%s=%d", "" if first else ",", name, total)
			first = false
		}
	}
	fmt.print("} pairs={")
	first = true
	for name, i in ops {
		for ename, j in errs {
			if g_pairs[i][j] > 0 {
				fmt.printf("%s%s:%s=%d", "" if first else ",", name, ename, g_pairs[i][j])
				first = false
			}
		}
	}
	fmt.print("} faults={")
	first = true
	for site in 1 ..< 10 {
		if g_faults[0][site] > 0 {
			fmt.printf("%sdraw_fault/%d=%d", "" if first else ",", site, g_faults[0][site])
			first = false
		}
	}
	for site in 1 ..< 10 {
		if g_faults[1][site] > 0 {
			fmt.printf("%scapture_fault/%d=%d", "" if first else ",", site, g_faults[1][site])
			first = false
		}
	}
	fmt.println("}")
}

main :: proc() {
	args := os.args[1:]
	negative := false
	if len(args) > 0 && args[0] == "--negative" {
		negative = true
		args = args[1:]
	}
	if len(args) == 0 {
		fmt.eprintfln("usage: %s [--negative] TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"paint_init" = act_paint_init,
			"paint_init_fault" = act_paint_init_fault,
			"draw" = act_draw,
			"draw_fault" = act_draw_fault,
			"capture" = act_capture,
			"capture_fault" = act_capture_fault,
			"submit" = act_submit,
			"abandon" = act_abandon,
			"drain" = act_drain,
			"destroy" = act_destroy,
			"release" = act_release,
		},
		matches  = matches,
	}
	s: Sut
	code := 0
	traces := 0
	for path in args {
		g_diag_len = 0
		ok := false
		balanced_ok := false
		{
			NS.scoped_autoreleasepool() // one pool per trace, spanning every step
			ok = q.replay(model, &s, path)
			balanced_ok = teardown(&s) // always, even after an early failure
		}
		free_all(context.temp_allocator)
		if negative {
			if ok && balanced_ok {
				fmt.eprintln("NEGATIVE fixture was accepted:", path)
				code = 1
			} else {
				fmt.printfln("NEGATIVE trace=%s rejected diag=%q", path, string(g_diag[:g_diag_len]))
			}
			continue
		}
		if !ok || !balanced_ok {
			fmt.eprintln("FAILED trace", path)
			code = 1
			break
		}
		fmt.printfln("REPLAY trace=%s steps=%d ok", path, s.steps - traces_steps_before(&s, traces))
		traces += 1
	}
	delete(model.actions)
	if !negative && code == 0 {
		print_summary(traces, s.steps)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("replay: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}

// Steps of the trace just replayed: the running total minus the total before it started.
g_steps_before: int

traces_steps_before :: proc(s: ^Sut, _traces: int) -> int {
	before := g_steps_before
	g_steps_before = s.steps
	return before
}
