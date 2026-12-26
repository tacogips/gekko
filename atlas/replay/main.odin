#+build darwin
#+feature dynamic-literals
package main

// Replays Quint ITF traces of atlas/lifecycle.qnt through the REAL atlas operations. Build with
// -define:ATLAS_TEST_HOOKS=true (the package then exposes failure injection, device tags and the
// acquisition counters). Each trace starts with `init`: zeroed Pipeline and Texture storage,
// fresh counters and tags. Every other step calls the production operation named by `op` with
// arguments taken from `arg` alone (failure injection is armed from the action name), then
// observes the resulting state INDEPENDENTLY:
//   * liveness from the owner storage, device and extent from the verified fields and the
//     real native texture, tags from the publication snapshots recorded by the production code;
//   * renderer readiness from gpu.ready;
//   * acquisition and release balances from counters incremented at the native call sites.
// Nothing restores state from expected columns and there is no second transition engine.
//
// Device tags: tags 1 and 2 are logical. One physical renderer is used, so wrong-device and
// drift cases are SIMULATED with tags ANDed onto the real pointer comparison; physical
// two-device coverage is reported separately by check.py (not available on one-GPU machines).
//
// Each preflight step opens a transient command buffer and encoder on a real target, discards the
// view and ends the encoder once on every path. Nothing is committed. Cleanup after every
// trace, including early failure: release both slots, destroy the pipeline, require
// acquired == released, detach the hooks, release the fixture target, then the trace pool drains.
//
// Usage: replay TRACE...   Exit codes: 0 ok, 1 replay failure, 2 setup, 3 memory error.
// Prints `REPLAY traces=N steps=M`.

import "core:fmt"
import "core:mem"
import "core:os"
import gpu "../../gpu"
import m "../../metal"
import q "../../vendor/raven/quint-odin"
import atlas ".."
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Extent ids 1..3 (0 is invalid). Id 3 is above the API ceiling.
SIZES :: [4][2]int{{0, 0}, {8, 4}, {5, 9}, {atlas.MAX_DIM + 1, 4}}

TARGET :: 16

Obs :: struct {
	pl, pdev, rdev, rdead, edev: int,
	live, dev, ext:              [2]int,
	acq, rel:                    int,
}

Sut :: struct {
	r:      m.Renderer,
	r_live: bool,
	up:     bool,
	h:      atlas.Test_Hooks,
	p:      atlas.Pipeline,
	t:      [2]atlas.Texture,
	target: ^MTL.Texture,
	op:     string,
	arg:    int,
	res:    int,
	steps:  int,
}

ext_id :: proc(sz: [2]int) -> int {
	sizes := SIZES
	for candidate, i in sizes {
		if i != 0 && candidate == sz {
			return i
		}
	}
	return 0
}

observe :: proc(s: ^Sut) -> Obs {
	o: Obs
	o.pl = 1 if s.p.pipeline != nil else 0
	o.pdev = atlas.test_tag_of(&s.p) if o.pl == 1 else 0
	o.rdev = int(s.h.renderer_tag)
	o.rdead = 0 if gpu.ready(&s.r) else 1
	o.edev = int(s.h.encoder_tag)
	for i in 0 ..< 2 {
		if s.t[i].tex != nil {
			o.live[i] = 1
			o.dev[i] = atlas.test_tag_of(&s.t[i])
			o.ext[i] = ext_id(s.t[i].size)
			// Cross-check the live Metal texture against the recorded extent.
			if int(s.t[i].tex->width()) != s.t[i].size.x || int(s.t[i].tex->height()) != s.t[i].size.y {
				o.ext[i] = 0
			}
		}
	}
	o.acq, o.rel = s.h.acquired, s.h.released
	return o
}

// ---- fixture ---------------------------------------------------------------------------------------

make_target :: proc(s: ^Sut) -> bool {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, TARGET, TARGET, false)
	if td == nil {
		return false
	}
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Private)
	s.target = s.r.device->newTextureWithDescriptor(td)
	return s.target != nil
}

teardown :: proc(s: ^Sut) -> bool {
	if !s.up {
		return true
	}
	if s.r_live {
		s.r.state = .Ready // a trace may end with the renderer marked dead
	}
	atlas.release(&s.t[0])
	atlas.release(&s.t[1])
	atlas.destroy(&s.p)
	ok := s.h.acquired == s.h.released && !s.h.overflow
	if !ok {
		fmt.eprintfln("unbalanced acquisitions: acquired %d released %d overflow %v", s.h.acquired, s.h.released, s.h.overflow)
	}
	atlas.test_detach()
	if s.target != nil {
		s.target->release()
		s.target = nil
	}
	s.up = false
	return ok
}

// ---- actions ---------------------------------------------------------------------------------------

argument :: proc(s: ^Sut, name: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.up {
		fmt.eprintln("operation before init")
		return false
	}
	v, ok := q.integer(row["arg"])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", name, lo, hi)
		return false
	}
	s.op, s.arg, s.res = name, int(v), 0
	return true
}

consumed :: proc(what: string) -> bool {
	if atlas.test_armed() {
		fmt.eprintfln("injected failure %s was not consumed", what)
		return false
	}
	return true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if v, ok := q.integer(row["arg"]); !ok || v != 0 {
		fmt.eprintln("bad argument arg (want 0..0)")
		return false
	}
	if !teardown(s) {
		return false
	}
	s.h = {}
	s.p = {}
	s.t = {}
	atlas.test_attach(&s.h)
	s.h.renderer_tag, s.h.encoder_tag = 1, 1
	s.r.state = .Ready
	if !make_target(s) {
		fmt.eprintln("fixture target allocation failed")
		return false
	}
	s.up = true
	s.op, s.arg, s.res = "init", 0, 0
	return true
}

act_init_p :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "init_p", row, 0, 0) {
		return false
	}
	s.res = int(atlas.init(&s.p, &s.r))
	return true
}

act_init_nil :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "init_nil", row, 1, 7) {
		return false
	}
	atlas.test_arm_nil_at(s.arg)
	s.res = int(atlas.init(&s.p, &s.r))
	return consumed("init_nil") && s.p == (atlas.Pipeline{})
}

act_init_after :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "init_after", row, 1, 7) {
		return false
	}
	atlas.test_arm_fail_after(s.arg)
	s.res = int(atlas.init(&s.p, &s.r))
	return consumed("init_after") && s.p == (atlas.Pipeline{})
}

do_create :: proc(s: ^Sut, row: q.Row, name: string, arm: int) -> bool {
	if !argument(s, name, row, 0, 7) {
		return false
	}
	switch arm {
	case 1:
		atlas.test_arm_nil_descriptor()
	case 2:
		atlas.test_arm_nil_texture()
	case 3:
		atlas.test_arm_reject_texture()
	}
	sizes := SIZES
	slot := s.arg / 4
	was_live := s.t[slot].tex != nil
	s.res = int(atlas.create(&s.p, &s.t[slot], sizes[s.arg % 4]))
	ok := consumed(name)
	if s.res != 0 && !was_live && s.t[slot] != (atlas.Texture{}) {
		fmt.eprintln("a failed create must leave the destination empty")
		ok = false
	}
	if s.res == 0 && (s.t[slot].tex == nil || atlas.borrow_texture(&s.t[slot]) != s.t[slot].tex) {
		fmt.eprintln("a successful create must publish a borrowable texture")
		ok = false
	}
	return ok
}

act_create :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_create(s, row, "create", 0)
}

act_create_nil_desc :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_create(s, row, "create_nil_desc", 1)
}

act_create_nil_tex :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_create(s, row, "create_nil_tex", 2)
}

act_create_reject :: proc(s: ^Sut, row: q.Row) -> bool {
	return do_create(s, row, "create_reject", 3)
}

act_upload :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "upload", row, 0, 3) {
		return false
	}
	slot, bad := s.arg / 2, s.arg % 2
	pixels := [4]byte{1, 2, 3, 4}
	region := atlas.Region{0, 0, 1, 1}
	if bad == 1 {
		region.w = 0
	}
	before := s.p
	s.res = int(atlas.upload(&s.p, &s.t[slot], region, pixels[:], 0, 4))
	return before == s.p
}

act_preflight :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "preflight", row, 0, 3) {
		return false
	}
	NS.scoped_autoreleasepool() // abandoned commands drain with this step
	slot, bad := s.arg / 2, s.arg % 2
	draw := atlas.Draw {
		page    = u32(slot),
		atlas   = {0, 0},
		size    = {1, 1},
		origin  = {0, 0},
		scissor = {0, 0, TARGET, TARGET},
	}
	if bad == 1 {
		draw.size = {0, 1}
	}
	cmd := s.r.queue->commandBuffer()
	if cmd == nil {
		fmt.eprintln("command buffer allocation failed")
		return false
	}
	pass := gpu.overlay_pass(s.target)
	enc := cmd->renderCommandEncoderWithDescriptor(pass) if pass != nil else nil
	if enc == nil {
		fmt.eprintln("encoder allocation failed")
		return false
	}
	draws := [1]atlas.Draw{draw}
	before := s.p
	view, err := atlas.preflight(&s.p, enc, s.target, {TARGET, TARGET}, s.t[:], draws[:])
	s.res = int(err)
	_ = view // lexical borrow: discarded before the pass ends
	enc->endEncoding()
	return before == s.p
}

act_release :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "release", row, 0, 1) {
		return false
	}
	atlas.release(&s.t[s.arg])
	return true
}

act_destroy :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "destroy", row, 0, 0) {
		return false
	}
	atlas.destroy(&s.p)
	return true
}

act_set_rdev :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_rdev", row, 1, 2) {
		return false
	}
	s.h.renderer_tag = u8(s.arg)
	return true
}

act_set_rdead :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_rdead", row, 0, 1) {
		return false
	}
	s.r.state = .Draining if s.arg == 1 else .Ready
	return true
}

act_set_edev :: proc(s: ^Sut, row: q.Row) -> bool {
	if !argument(s, "set_edev", row, 1, 2) {
		return false
	}
	s.h.encoder_tag = u8(s.arg)
	return true
}

// ---- comparison ------------------------------------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: int) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != i64(actual) {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

compare_in :: proc(ok: ^bool, rec: q.Row, prefix, name: string, actual: int) {
	expected, decoded := q.integer(rec[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s.%s", prefix, name)
		ok^ = false
	} else if expected != i64(actual) {
		fmt.eprintfln("  field %s.%s: expected %d, actual %d", prefix, name, expected, actual)
		ok^ = false
	}
}

compare_slot :: proc(ok: ^bool, st: q.Row, name: string, live, dev, ext: int) {
	rec, is_rec := st[name].(q.Row)
	if !is_rec {
		fmt.eprintfln("  malformed record st.%s", name)
		ok^ = false
		return
	}
	compare_in(ok, rec, name, "live", live)
	compare_in(ok, rec, name, "dev", dev)
	compare_in(ok, rec, name, "ext", ext)
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	s.steps += 1
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "res", s.res)
	st, is_rec := row["st"].(q.Row)
	if !is_rec {
		fmt.eprintln("  malformed record st")
		return false
	}
	o := observe(s)
	compare_in(&ok, st, "st", "pl", o.pl)
	compare_in(&ok, st, "st", "pdev", o.pdev)
	compare_in(&ok, st, "st", "rdev", o.rdev)
	compare_in(&ok, st, "st", "rdead", o.rdead)
	compare_in(&ok, st, "st", "edev", o.edev)
	compare_slot(&ok, st, "s0", o.live[0], o.dev[0], o.ext[0])
	compare_slot(&ok, st, "s1", o.live[1], o.dev[1], o.ext[1])
	compare_in(&ok, st, "st", "acq", o.acq)
	compare_in(&ok, st, "st", "rel", o.rel)
	if s.h.overflow {
		fmt.eprintln("  tag or capture table overflow")
		ok = false
	}
	return ok
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	s: Sut
	if status, reason := m.renderer_init_checked(&s.r); status != .Ready {
		fmt.eprintfln("renderer: %s", reason)
		delete(reason)
		os.exit(2)
	}
	s.r_live = true

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"init_p" = act_init_p,
			"init_nil" = act_init_nil,
			"init_after" = act_init_after,
			"create" = act_create,
			"create_nil_desc" = act_create_nil_desc,
			"create_nil_tex" = act_create_nil_tex,
			"create_reject" = act_create_reject,
			"upload" = act_upload,
			"preflight" = act_preflight,
			"release" = act_release,
			"destroy" = act_destroy,
			"set_rdev" = act_set_rdev,
			"set_rdead" = act_set_rdead,
			"set_edev" = act_set_edev,
		},
		matches  = matches,
	}
	code := 0
	traces := 0
	for path in os.args[1:] {
		ok := false
		balanced := false
		{
			NS.scoped_autoreleasepool() // one pool per trace, spanning every step
			ok = q.replay(model, &s, path)
			balanced = teardown(&s) // always, even after an early failure
		}
		free_all(context.temp_allocator)
		if !ok || !balanced {
			fmt.eprintln("FAILED trace", path)
			code = 1
			break
		}
		traces += 1
	}
	delete(model.actions)
	if code == 0 {
		fmt.printfln("REPLAY traces=%d steps=%d", traces, s.steps)
		// Device tags 1 and 2 are always logical here (one renderer); report what the machine could offer.
		physical := 0
		{
			NS.scoped_autoreleasepool()
			devices := MTL.CopyAllDevices()
			if devices != nil {
				physical = int(devices->count())
				devices->release()
			}
		}
		fmt.printfln("REPLAY_DEVICES physical=%d mode=simulated", physical)
	}
	m.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	// Exiting here keeps the only handles until the process ends; returning would drop them.
	if !m.renderer_destroy_checked(&s.r) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("replay: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
