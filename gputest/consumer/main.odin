package main

// Independent executable consumer of gputest. It imports only the public gputest and gpu
// packages: no Gekko metal, no Darwin Metal, no native GPU message. Generic synthetic GPU
// checks live here; the fixtures own no scenarios of their own.
//
//   consumer --list                    case names
//   consumer [--only=NAME] [--seed=N]  run cases; prints CASE lines and a SUMMARY
//   consumer --expect FILE             measure the mixed pass and the red clear, compare with
//                                      strict JSON {vertex_bytes, events, pixel}
//
// --expect exit codes: 0 match, 2 decoded mismatch, 3 decode rejection, 1 execution failure.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:thread"
import "../../gpu"
import paths "../../paths"
import text "../../text"
import gt "../"

Ctx :: struct {
	name:         string,
	failed:       bool,
	expectations: int,
	seed:         u64,
	fixture:      ^gt.Fixture,
}

check :: proc(c: ^Ctx, ok: bool, format: string, args: ..any) {
	c.expectations += 1
	if !ok {
		c.failed = true
		fmt.printfln("FAIL %s: %s", c.name, fmt.tprintf(format, ..args))
	}
}

Case :: struct {
	name: string,
	run:  proc(c: ^Ctx),
}

BGRA :: [4]u8

// ---- scenes -------------------------------------------------------------------------------------

Scene_User :: struct {
	f:      ^gt.Fixture,
	desc:   ^gpu.Pass,
	target: ^gpu.Target,
	size:   [2]int,
	clear:  gpu.Clear_Color,
	passes: [][]gpu.Quad,
	scale:  f64,
	stats:  [8]gt.Quad_Stats, // per pass, written by the callback
}

// Quads authored in pixel space are emitted in logical points at `scale` device pixels per
// point. The returned slice is a copy when scale != 1 and must be released with delete.
scaled_quads :: proc(quads: []gpu.Quad, scale: f64) -> []gpu.Quad {
	out := make([]gpu.Quad, len(quads))
	for q, i in quads {
		o := q
		o.bounds = {q.bounds.x / scale, q.bounds.y / scale, q.bounds.width / scale, q.bounds.height / scale}
		o.clip = {q.clip.x / scale, q.clip.y / scale, q.clip.width / scale, q.clip.height / scale}
		out[i] = o
	}
	return out
}

emit_pass_quads :: proc(f: ^gt.Fixture, enc: ^gpu.Encoder, size: [2]int, scale: f64, quads: []gpu.Quad) -> gt.Quad_Stats {
	scaled := scaled_quads(quads, scale)
	defer delete(scaled)
	return gt.emit_quads_counted(gt.renderer(f), enc, {f64(size.x) / scale, f64(size.y) / scale}, size, scaled)
}

observed_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	u := (^Scene_User)(user)
	r := gt.renderer(u.f)
	// A clear-only scene is one empty clear pass, exactly as on the direct route.
	count := max(len(u.passes), 1)
	for i in 0 ..< count {
		enc: ^gpu.Encoder
		if i == 0 {
			enc = gpu.begin_clear(r, cmd, u.desc, u.size, u.clear)
			if enc != nil {gpu.restore_full(enc, u.size)}
		} else {
			enc = gpu.begin_preserving(cmd, u.desc, u.target)
		}
		if enc == nil {return false}
		if len(u.passes) > 0 {
			u.stats[i] = emit_pass_quads(u.f, enc, u.size, u.scale, u.passes[i])
		}
		gpu.end_overlay(enc)
	}
	return true
}

Render :: struct {
	pixels:      []u8,
	counts:      gt.Counts,
	events:      [64]gt.Event,
	event_count: int,
	observed:    gt.Status,
	stats:       [8]gt.Quad_Stats, // independent per-pass emitter statistics
	ok:          bool,
}

// Stage (optionally), commit, wait, read back BGRA and close a recorded command. On failure
// the command is closed or discarded and an expectation failure is recorded.
finish :: proc(c: ^Ctx, k: ^gt.Command, size: [2]int, stage: bool) -> (pixels: []u8, ok: bool) {
	if stage {
		if st := gt.stage_bgra(k, size); st != .Ok {
			check(c, false, "stage: %v", st)
			gt.discard(k)
			return
		}
	}
	if st := gt.commit(k); st != .Ok {
		check(c, false, "commit: %v", st)
		gt.discard(k)
		return
	}
	for {
		st := gt.wait(k)
		if st == .Pending {continue}
		if st != .Ok {
			check(c, false, "wait: %v", st)
			gt.close(k)
			return
		}
		break
	}
	bytes, st := gt.take_bgra(k)
	if st != .Ok {
		check(c, false, "take: %v", st)
		gt.close(k)
		return
	}
	if cst := gt.close(k); cst != .Ok {
		check(c, false, "close: %v", cst)
		delete(bytes)
		return
	}
	return bytes, true
}

// Renders the passes onto `color`. Observed routes lend a proxy command; direct routes use
// the fixture's own encoders. `stage` selects staged readback (required for private colors).
// `scale` is device pixels per logical point: quads are authored in pixels and emitted in points.
render :: proc(c: ^Ctx, f: ^gt.Fixture, color: ^gt.Color, size: [2]int, clear: gpu.Clear_Color, passes: [][]gpu.Quad, observed, stage: bool, scale := 1.0) -> (out: Render) {
	k: gt.Command
	if st := gt.begin(f, &k, color, size); st != .Ok {
		check(c, false, "begin: %v", st)
		return
	}
	if observed {
		desc, st := gt.pass(&k, .Clear, clear)
		if st != .Ok {
			check(c, false, "pass: %v", st)
			gt.discard(&k)
			return
		}
		user := Scene_User{f = f, desc = desc, target = gt.target(color), size = size, clear = clear, passes = passes, scale = scale}
		invoked, cb_ok: bool
		out.counts, out.event_count, invoked, cb_ok, out.observed = gt.observe(&k, observed_cb, &user, out.events[:])
		out.stats = user.stats
		if !invoked || !cb_ok || out.observed != .Ok {
			check(c, false, "observe: invoked=%v ok=%v status=%v", invoked, cb_ok, out.observed)
			gt.discard(&k)
			return
		}
	} else {
		for quads, i in passes {
			enc, st := gt.open(&k, .Clear if i == 0 else .Load, clear)
			if st != .Ok {
				check(c, false, "open: %v", st)
				gt.discard(&k)
				return
			}
			out.stats[i] = emit_pass_quads(f, enc, size, scale, quads)
			if est := gt.end(&k); est != .Ok {
				check(c, false, "end: %v", est)
				gt.discard(&k)
				return
			}
		}
		if len(passes) == 0 {
			// Clear-only scene: one empty clear pass.
			if _, st := gt.open(&k, .Clear, clear); st != .Ok {
				check(c, false, "open clear: %v", st)
				gt.discard(&k)
				return
			}
			if st := gt.end(&k); st != .Ok {
				check(c, false, "end clear: %v", st)
				gt.discard(&k)
				return
			}
		}
	}
	out.pixels, out.ok = finish(c, &k, size, stage)
	return
}

// ---- independent oracle -------------------------------------------------------------------------

to_u8 :: proc(v: f32) -> u8 {
	return u8(math.round(f64(v) * 255))
}

clear_bgra :: proc(c: gpu.Clear_Color) -> BGRA {
	v := transmute([4]f64)c
	return {to_u8(f32(v[2])), to_u8(f32(v[1])), to_u8(f32(v[0])), to_u8(f32(v[3]))}
}

// Opaque, pixel-aligned quads at 1x: the last covering quad wins; clip is honored.
oracle :: proc(size: [2]int, clear: gpu.Clear_Color, passes: [][]gpu.Quad) -> []u8 {
	out := make([]u8, size.x * size.y * 4)
	bg := clear_bgra(clear)
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			px := bg
			for quads in passes {
				for q in quads {
					in_box :: proc(r: gpu.Rect, x, y: int) -> bool {
						return f64(x) >= r.x && f64(x) < r.x + r.width && f64(y) >= r.y && f64(y) < r.y + r.height
					}
					if in_box(q.bounds, x, y) && in_box(q.clip, x, y) {
						px = {to_u8(q.rgba[2]), to_u8(q.rgba[1]), to_u8(q.rgba[0]), 255}
					}
				}
			}
			o := (y * size.x + x) * 4
			copy(out[o:o + 4], px[:])
		}
	}
	return out
}

rect :: proc(x, y, w, h: f64) -> gpu.Rect {
	return {x, y, w, h}
}

solid :: proc(r: gpu.Rect, rgba: [4]f32) -> gpu.Quad {
	return gpu.Quad{bounds = r, clip = r, rgba = rgba}
}

RED :: [4]f32{1, 0, 0, 1}
BLUE :: [4]f32{0, 0, 1, 1}
CLEAR_A :: gpu.Clear_Color{0.2, 0.4, 0.6, 0.8}

diff_count :: proc(a, b: []u8) -> int {
	if len(a) != len(b) {return max(int)}
	n := 0
	for i in 0 ..< len(a) {
		if a[i] != b[i] {n += 1}
	}
	return n
}

with_color :: proc(c: ^Ctx, size: [2]int, storage: gt.Storage, body: proc(c: ^Ctx, color: ^gt.Color, size: [2]int)) {
	color: gt.Color
	if st := gt.make_color(c.fixture, &color, size, storage); st != .Ok {
		check(c, false, "make_color %v %v: %v", size, storage, st)
		return
	}
	body(c, &color, size)
	check(c, gt.release_color(&color) == .Ok, "release_color")
}

// ---- cases -------------------------------------------------------------------------------------

case_clear_channels :: proc(c: ^Ctx) {
	sizes := [?][2]int{{7, 5}, {64, 3}, {65, 2}, {1, 1}, {255, 2}}
	for size in sizes {
		for storage in ([?]gt.Storage{.Shared, .Private}) {
			color: gt.Color
			if st := gt.make_color(c.fixture, &color, size, storage); st != .Ok {
				check(c, false, "make_color %v: %v", size, st)
				continue
			}
			want := oracle(size, CLEAR_A, nil)
			r := render(c, c.fixture, &color, size, CLEAR_A, nil, false, true)
			check(c, r.ok && diff_count(r.pixels, want) == 0, "clear %v %v: %d differing bytes", size, storage, diff_count(r.pixels, want))
			if len(r.pixels) >= 4 {
				check(c, [4]u8{r.pixels[0], r.pixels[1], r.pixels[2], r.pixels[3]} == BGRA{153, 102, 51, 204}, "channels %v", r.pixels[:4])
			}
			delete(r.pixels)
			delete(want)
			check(c, gt.release_color(&color) == .Ok, "release")
		}
	}
}

case_shared_private_parity :: proc(c: ^Ctx) {
	size := [2]int{37, 11}
	quads := [][]gpu.Quad{{solid(rect(2, 1, 20, 6), RED), solid(rect(10, 3, 20, 6), BLUE)}}
	results: [3][]u8
	defer for r in results {delete(r)}
	sc, pc: gt.Color
	if gt.make_color(c.fixture, &sc, size, .Shared) != .Ok || gt.make_color(c.fixture, &pc, size, .Private) != .Ok {
		check(c, false, "make colors")
		return
	}
	a := render(c, c.fixture, &sc, size, CLEAR_A, quads, false, true)
	b := render(c, c.fixture, &pc, size, CLEAR_A, quads, false, true)
	results[0], results[1] = a.pixels, b.pixels
	want := oracle(size, CLEAR_A, quads)
	defer delete(want)
	check(c, diff_count(a.pixels, b.pixels) == 0, "shared staged != private staged")
	check(c, diff_count(a.pixels, want) == 0, "differs from oracle: %d", diff_count(a.pixels, want))
	// Unstaged shared reads the same bytes; unstaged private reports Not_Staged without consuming.
	k: gt.Command
	check(c, gt.begin(c.fixture, &k, &sc, size) == .Ok, "begin shared")
	enc, st := gt.open(&k, .Clear, CLEAR_A)
	check(c, st == .Ok, "open")
	gpu.emit_quads(gt.renderer(c.fixture), enc, {37, 11}, size, quads[0], nil)
	check(c, gt.end(&k) == .Ok, "end")
	check(c, gt.commit(&k) == .Ok && gt.wait(&k) == .Ok, "commit/wait")
	direct, st2 := gt.take_bgra(&k)
	results[2] = direct
	check(c, st2 == .Ok && diff_count(direct, a.pixels) == 0, "unstaged shared differs from staged")
	check(c, gt.close(&k) == .Ok, "close")
	check(c, gt.begin(c.fixture, &k, &pc, size) == .Ok, "begin private")
	check(c, gt.commit(&k) == .Ok && gt.wait(&k) == .Ok, "commit private")
	bytes, st3 := gt.take_bgra(&k)
	check(c, st3 == .Not_Staged && bytes == nil, "unstaged private take: %v", st3)
	check(c, gt.close(&k) == .Ok, "close private")
	check(c, gt.release_color(&sc) == .Ok && gt.release_color(&pc) == .Ok, "release")
}

case_overlap_order :: proc(c: ^Ctx) {
	size := [2]int{12, 9}
	a := solid(rect(1, 1, 6, 5), RED)
	b := solid(rect(4, 3, 6, 5), BLUE)
	fwd := [][]gpu.Quad{{a, b}}
	rev := [][]gpu.Quad{{b, a}}
	color: gt.Color
	if gt.make_color(c.fixture, &color, size, .Private) != .Ok {
		check(c, false, "make_color")
		return
	}
	rf := render(c, c.fixture, &color, size, CLEAR_A, fwd, false, true)
	rr := render(c, c.fixture, &color, size, CLEAR_A, rev, false, true)
	wf, wr := oracle(size, CLEAR_A, fwd), oracle(size, CLEAR_A, rev)
	check(c, diff_count(rf.pixels, wf) == 0, "forward order differs from oracle")
	check(c, diff_count(rr.pixels, wr) == 0, "reverse order differs from oracle")
	o := (4 * size.x + 5) * 4 // overlap pixel (5,4)
	if len(rf.pixels) > o + 3 && len(rr.pixels) > o + 3 {
		check(c, [4]u8{rf.pixels[o], rf.pixels[o + 1], rf.pixels[o + 2], rf.pixels[o + 3]} == BGRA{255, 0, 0, 255}, "later blue quad must win")
		check(c, [4]u8{rr.pixels[o], rr.pixels[o + 1], rr.pixels[o + 2], rr.pixels[o + 3]} == BGRA{0, 0, 255, 255}, "reversed: red wins")
		check(c, diff_count(rf.pixels, rr.pixels) > 0, "reversing draw order must change pixels")
	}
	delete(rf.pixels)
	delete(rr.pixels)
	delete(wf)
	delete(wr)
	check(c, gt.release_color(&color) == .Ok, "release")
}

many_quads :: proc(n: int, allocator := context.allocator) -> []gpu.Quad {
	q := make([]gpu.Quad, n, allocator)
	for i in 0 ..< n {
		q[i] = solid(rect(f64(i), 0, 1, 4), {f32(i) / 255, 0, 0, 1})
	}
	return q
}

case_observed_parity_counts :: proc(c: ^Ctx) {
	size := [2]int{128, 4}
	quads := many_quads(128)
	defer delete(quads)
	one := [][]gpu.Quad{quads}
	split := [][]gpu.Quad{quads[:64], quads[64:]}
	color: gt.Color
	if gt.make_color(c.fixture, &color, size, .Private) != .Ok {
		check(c, false, "make_color")
		return
	}
	d := render(c, c.fixture, &color, size, CLEAR_A, one, false, true)
	o := render(c, c.fixture, &color, size, CLEAR_A, one, true, true)
	s := render(c, c.fixture, &color, size, CLEAR_A, split, true, true)
	want := oracle(size, CLEAR_A, one)
	check(c, diff_count(d.pixels, o.pixels) == 0, "observed differs from direct")
	check(c, diff_count(d.pixels, want) == 0, "direct differs from oracle")
	check(c, diff_count(s.pixels, want) == 0, "split passes differ from oracle")
	// 128 visible quads in one emission: 127 + 1 instances in two uploads and two draws.
	oc := o.counts
	// Independent emitter statistics must equal the measured observer counts.
	want_stats := gt.Quad_Stats{draws = 2, visible = 128, bytes = 4096}
	check(c, d.stats[0] == want_stats && o.stats[0] == want_stats, "emit_quads_counted direct %v observed %v", d.stats[0], o.stats[0])
	check(c, oc.vertex_calls == o.stats[0].draws && oc.vertex_bytes == o.stats[0].bytes && oc.draws == o.stats[0].draws && oc.instances == o.stats[0].visible, "observer counts disagree with emitter statistics: %v vs %v", oc, o.stats[0])
	check(c, oc.opens == 1 && oc.ends == 1, "opens/ends %d/%d", oc.opens, oc.ends)
	check(c, oc.vertex_calls == 2 && oc.vertex_bytes == 4096, "vertex %d calls %d bytes", oc.vertex_calls, oc.vertex_bytes)
	check(c, oc.fragment_calls == 0 && oc.draws == 2 && oc.instances == 128, "frag %d draws %d inst %d", oc.fragment_calls, oc.draws, oc.instances)
	check(c, o.event_count == 6, "event_count %d", o.event_count)
	if o.event_count == 6 {
		e := o.events
		check(c, e[0].kind == .Open && e[0].encoder == 1, "event 0 %v", e[0])
		check(c, e[1].kind == .Vertex && e[1].length == 4064 && e[1].index == 0, "event 1 %v", e[1])
		check(c, e[2].kind == .Draw_Instanced && e[2].vertices == 4 && e[2].instances == 127, "event 2 %v", e[2])
		check(c, e[3].kind == .Vertex && e[3].length == 32, "event 3 %v", e[3])
		check(c, e[4].kind == .Draw_Instanced && e[4].instances == 1, "event 4 %v", e[4])
		check(c, e[5].kind == .End && e[5].encoder == 1, "event 5 %v", e[5])
	}
	// Split across two passes: two encoders, ordinals 1 and 2, ends in order.
	sc := s.counts
	check(c, sc.opens == 2 && sc.ends == 2 && sc.vertex_calls == 2 && sc.draws == 2 && sc.instances == 128, "split counts %v", sc)
	delete(d.pixels)
	delete(o.pixels)
	delete(s.pixels)
	delete(want)
	check(c, gt.release_color(&color) == .Ok, "release")
}

case_invisible_draws :: proc(c: ^Ctx) {
	size := [2]int{16, 8}
	visible := solid(rect(1, 1, 4, 4), RED)
	off := solid(rect(500, 500, 3, 3), BLUE)
	passes := [][]gpu.Quad{{off, visible, off}}
	color: gt.Color
	if gt.make_color(c.fixture, &color, size, .Shared) != .Ok {
		check(c, false, "make_color")
		return
	}
	o := render(c, c.fixture, &color, size, CLEAR_A, passes, true, true)
	check(c, o.counts.vertex_calls == 1 && o.counts.vertex_bytes == 32 && o.counts.draws == 1 && o.counts.instances == 1, "invisible skipped: %v", o.counts)
	want := oracle(size, CLEAR_A, passes)
	check(c, diff_count(o.pixels, want) == 0, "pixels differ")
	delete(o.pixels)
	delete(want)
	check(c, gt.release_color(&color) == .Ok, "release")
}

empty_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	return true
}

false_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	return false
}

Nested :: struct {
	k:      ^gt.Command,
	nested: gt.Status,
	commit: gt.Status,
	close:  gt.Status,
}

nested_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	n := (^Nested)(user)
	_, _, _, _, n.nested = gt.observe(n.k, empty_cb, nil)
	n.commit = gt.commit(n.k)
	n.close = gt.close(n.k)
	return true
}

case_observe_scope_rules :: proc(c: ^Ctx) {
	size := [2]int{8, 8}
	color: gt.Color
	if gt.make_color(c.fixture, &color, size, .Shared) != .Ok {
		check(c, false, "make_color")
		return
	}
	k: gt.Command
	check(c, gt.begin(c.fixture, &k, &color, size) == .Ok, "begin")
	// A separate empty scope counts zero.
	counts, n, invoked, ok, st := gt.observe(&k, empty_cb, nil)
	check(c, st == .Ok && invoked && ok && counts == gt.Counts{} && n == 0, "empty scope: %v %v %v %v", st, invoked, ok, counts)
	// nil callback is rejected before any setup.
	_, _, invoked, ok, st = gt.observe(&k, nil, nil)
	check(c, st == .Bad_Input && !invoked && !ok, "nil callback: %v", st)
	// Read-only callback failure restores recording.
	_, _, invoked, ok, st = gt.observe(&k, false_cb, nil)
	check(c, st == .Ok && invoked && !ok, "false callback: %v %v", st, ok)
	check(c, gt.handle(&k) != nil, "handle after restoration")
	// Nested observe, commit and close through the owner are refused during the callback.
	nested := Nested{k = &k}
	_, _, invoked, ok, st = gt.observe(&k, nested_cb, &nested)
	check(c, st == .Ok && invoked && ok, "nested scope outer: %v", st)
	check(c, nested.nested == .Phase && nested.commit == .Phase && nested.close == .Phase, "owner calls during scope: %v %v %v", nested.nested, nested.commit, nested.close)
	check(c, gt.discard(&k) == .Ok, "discard")
	// Event buffer overflow latches .Observation while totals stay complete.
	check(c, gt.begin(c.fixture, &k, &color, size) == .Ok, "begin 2")
	desc, pst := gt.pass(&k, .Clear, CLEAR_A)
	quads := many_quads(8)
	defer delete(quads)
	user := Scene_User{f = c.fixture, desc = desc, target = gt.target(&color), size = size, clear = CLEAR_A, passes = [][]gpu.Quad{quads}, scale = 1}
	small: [2]gt.Event
	counts, n, invoked, ok, st = gt.observe(&k, observed_cb, &user, small[:])
	check(c, pst == .Ok && st == .Observation && n == 2 && counts.opens == 1 && counts.ends == 1 && counts.draws == 1, "overflow: %v n=%d %v", st, n, counts)
	check(c, gt.commit(&k) == .Phase, "commit after a faulted scope must be refused")
	check(c, gt.discard(&k) == .Ok, "discard faulted")
	check(c, gt.release_color(&color) == .Ok, "release")
	check(c, gt.observer_live_blocks() == 0, "live observer blocks %d", gt.observer_live_blocks())
}

case_invalid_inputs :: proc(c: ^Ctx) {
	f := c.fixture
	before := gt.native_counts(f)
	color: gt.Color
	for size in ([?][2]int{{0, 4}, {4, 0}, {-1, 3}, {3, -1}, {16385, 1}, {1, 16385}}) {
		check(c, gt.make_color(f, &color, size, .Private) == .Bad_Input, "make_color %v", size)
	}
	check(c, gt.make_color(f, &color, {4, 4}, .None) == .Bad_Input, "storage None")
	check(c, gt.native_counts(f).textures_made == before.textures_made, "invalid requests created textures")
	check(c, gt.make_color(f, &color, {16384, 1}, .Private) == .Ok, "16384 x 1")
	check(c, gt.release_color(&color) == .Ok, "release 16384")
	check(c, gt.make_color(f, &color, {1, 16384}, .Private) == .Ok, "1 x 16384")
	check(c, gt.release_color(&color) == .Ok, "release 1x16384")

	check(c, gt.make_color(f, &color, {8, 8}, .Shared) == .Ok, "make_color")
	k: gt.Command
	cmds := gt.native_counts(f).commands_made
	for size in ([?][2]int{{0, 8}, {8, 0}, {9, 8}, {8, 9}, {16385, 1}}) {
		check(c, gt.begin(f, &k, &color, size) == .Bad_Input, "begin %v", size)
	}
	check(c, gt.native_counts(f).commands_made == cmds, "invalid begin acquired a command")
	nan, inf, ninf := math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)
	bad := [?]gpu.Clear_Color{{nan, 0, 0, 1}, {0, inf, 0, 1}, {0, 0, ninf, 1}, {0, 0, 0, nan}, {0, ninf, 0, 1}, {inf, 0, 0, 1}}
	cmds = gt.native_counts(f).commands_made
	for clear in bad {
		check(c, gt.clear_sync(f, &color, {8, 8}, clear) == .Bad_Input, "clear_sync non-finite clear")
	}
	check(c, gt.native_counts(f).commands_made == cmds, "invalid clear_sync started a command")
	check(c, gt.begin(f, &k, &color, {8, 8}) == .Ok, "begin")
	for clear in bad {
		_, st := gt.pass(&k, .Clear, clear)
		check(c, st == .Bad_Input, "pass non-finite clear: %v", st)
		_, st = gt.open(&k, .Clear, clear)
		check(c, st == .Bad_Input, "open non-finite clear: %v", st)
	}
	check(c, gt.native_counts(f).encoders_opened == before.encoders_opened, "invalid clears opened encoders")
	// .Load ignores clear.
	_, st := gt.pass(&k, .Load, bad[0])
	check(c, st == .Ok, ".Load ignores clear: %v", st)
	// Foreign and copied owners.
	copy_k := k
	check(c, gt.commit(&copy_k) == .Owner, "copied command")
	other: gt.Fixture
	k2: gt.Command
	check(c, gt.begin(&other, &k2, &color, {8, 8}) == .Owner, "color from a foreign fixture")
	check(c, gt.make_color(&other, &color, {8, 8}, .Shared) == .Phase, "make_color on an uninitialized fixture")
	// Submitted handles and duplicate operations.
	check(c, gt.stage_bgra(&k, {8, 8}) == .Ok, "stage")
	check(c, gt.stage_bgra(&k, {8, 8}) == .Phase, "duplicate stage")
	check(c, gt.commit(&k) == .Ok, "commit")
	check(c, gt.commit(&k) == .Phase, "duplicate commit")
	check(c, gt.handle(&k) == nil, "submitted handle")
	check(c, gt.discard(&k) == .Phase, "post-submit discard")
	check(c, gt.close(&k) == .Phase, "close before wait")
	_, st = gt.take_bgra(&k)
	check(c, st == .Phase, "premature take %v", st)
	check(c, gt.wait(&k) == .Ok, "wait")
	check(c, gt.wait(&k) == .Phase, "repeated terminal wait")
	check(c, gt.release_color(&color) == .Busy, "release while pinned")
	check(c, gt.destroy(f) == .Busy, "destroy with children")
	bytes, st2 := gt.take_bgra(&k)
	check(c, st2 == .Ok && len(bytes) == 8 * 8 * 4, "take %v", st2)
	delete(bytes)
	_, st = gt.take_bgra(&k)
	check(c, st == .Phase, "second take %v", st)
	check(c, gt.close(&k) == .Ok && gt.close(&k) == .Ok && gt.discard(&k) == .Ok, "repeated cleanup")
	check(c, gt.release_color(&color) == .Ok && gt.release_color(&color) == .Ok, "repeated release")
}

failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free {return nil, nil}
	return nil, .Out_Of_Memory
}

case_allocation_retry :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, {5, 3}, .Shared) == .Ok, "make_color")
	k: gt.Command
	check(c, gt.begin(f, &k, &color, {5, 3}) == .Ok, "begin")
	check(c, gt.commit(&k) == .Ok && gt.wait(&k) == .Ok, "commit/wait")
	fail := mem.Allocator{procedure = failing_allocator}
	bytes, st := gt.take_bgra(&k, fail)
	check(c, st == .Allocation && bytes == nil, "failing allocator: %v", st)
	bytes, st = gt.take_bgra(&k)
	check(c, st == .Ok && len(bytes) == 60, "retry %v", st)
	delete(bytes)
	// Closing without taking frees all storage.
	check(c, gt.close(&k) == .Ok, "close")
	check(c, gt.begin(f, &k, &color, {5, 3}) == .Ok, "begin 2")
	check(c, gt.stage_bgra(&k, {5, 3}) == .Ok, "stage")
	check(c, gt.commit(&k) == .Ok && gt.wait(&k) == .Ok && gt.close(&k) == .Ok, "close untaken")
	name, nst := gt.device_name(f)
	check(c, nst == .Ok && len(name) > 0, "device name")
	delete(name)
	_, nst = gt.device_name(f, fail)
	check(c, nst == .Allocation, "device name allocation failure")
	check(c, gt.release_color(&color) == .Ok, "release")
}

case_lifecycle_balance :: proc(c: ^Ctx) {
	f := c.fixture
	n := gt.native_counts(f)
	check(c, n.textures_made == n.textures_released, "textures %d/%d", n.textures_made, n.textures_released)
	check(c, n.commands_made == n.commands_released, "commands %d/%d", n.commands_made, n.commands_released)
	check(c, n.buffers_made == n.buffers_released, "buffers %d/%d", n.buffers_made, n.buffers_released)
	check(c, n.descriptors_made == n.descriptors_freed, "descriptors %d/%d", n.descriptors_made, n.descriptors_freed)
	check(c, n.encoders_opened == n.encoders_ended, "encoders %d/%d", n.encoders_opened, n.encoders_ended)
	check(c, n.blits_opened == n.blits_ended, "blits %d/%d", n.blits_opened, n.blits_ended)
	sample := gt.memory(f)
	check(c, sample.device_valid && sample.resident_valid && sample.resident_max_valid, "memory validity %v", sample)
}

case_diagnostic_passes :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, {8, 8}, .Shared) == .Ok, "color")
	k: gt.Command
	check(c, gt.begin(f, &k, &color, {8, 8}) == .Ok, "begin")
	for kind in ([?]gt.Diagnostic_Kind{.Missing, .RGBA, .Sample_Only, .BGRA}) {
		d: gt.Diagnostic_Pass
		check(c, gt.make_diagnostic_pass(f, &d, {8, 8}, kind) == .Ok, "make %v", kind)
		desc, st := gt.diagnostic_pass(&d, &k)
		check(c, st == .Ok && desc != nil, "lend %v: %v", kind, st)
		// The attachment itself, not just the descriptor, must have the advertised shape.
		tgt := gpu.color_target(desc)
		cmd := gt.handle(&k)
		r := gt.renderer(f)
		want_err := gpu.Pass_Error.Invalid_Target
		if kind == .BGRA {want_err = .None}
		check(c, (tgt == nil) == (kind == .Missing), "%v attachment presence", kind)
		check(c, cmd != nil && gpu.check_overlay(r, cmd, tgt, {8, 8}) == want_err, "%v check_overlay", kind)
		check(c, gpu.check_overlay(r, cmd, tgt, {9, 8}) == .Invalid_Target, "%v wrong-size check_overlay", kind)
		check(c, gpu.check_overlay(r, cmd, nil, {8, 8}) == .Invalid_Target, "%v nil target", kind)
		if kind == .Missing || kind == .RGBA {
			// Rejected before any encoder is created: nothing opens and the command stays usable.
			opened := gt.native_counts(f).encoders_opened
			ok, why := gpu.encode_quads(r, cmd, desc, 8, 8, nil)
			check(c, !ok && why != "", "%v encode_quads must reject (%q)", kind, why)
			check(c, gt.native_counts(f).encoders_opened == opened && gt.handle(&k) != nil, "%v rejection touched the command", kind)
		}
		// A live diagnostic blocks destroy even with no texture.
		check(c, gt.destroy(f) == .Busy, "destroy with live diagnostic")
		check(c, gt.release_diagnostic_pass(&d) == .Ok && gt.release_diagnostic_pass(&d) == .Ok, "release %v", kind)
	}
	d: gt.Diagnostic_Pass
	check(c, gt.make_diagnostic_pass(f, &d, {0, 8}, .BGRA) == .Bad_Input, "bad extent")
	check(c, gt.discard(&k) == .Ok && gt.release_color(&color) == .Ok, "cleanup")
}

case_reuse_cycles :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, {9, 4}, .Private) == .Ok, "color")
	for i in 0 ..< 25 {
		want := f32(i % 5) / 4
		clear := gpu.Clear_Color{f64(want), 0, 0, 1}
		r := render(c, f, &color, {9, 4}, clear, nil, false, true)
		ok := r.ok && len(r.pixels) == 9 * 4 * 4
		if ok {
			ok = r.pixels[2] == to_u8(want) && r.pixels[3] == 255
		}
		check(c, ok, "cycle %d", i)
		delete(r.pixels)
	}
	// Two commands on different colors close in creation order while the second is pending.
	c2: gt.Color
	check(c, gt.make_color(f, &c2, {9, 4}, .Shared) == .Ok, "second color")
	a, b: gt.Command
	check(c, gt.begin(f, &a, &color, {9, 4}) == .Ok && gt.begin(f, &b, &c2, {9, 4}) == .Ok, "two begins")
	check(c, gt.commit(&a) == .Ok && gt.commit(&b) == .Ok, "commits")
	check(c, gt.wait(&a) == .Ok, "wait a")
	check(c, gt.close(&a) == .Ok, "close first while second pending")
	check(c, gt.close(&b) == .Phase, "second still submitted")
	check(c, gt.wait(&b) == .Ok && gt.close(&b) == .Ok, "second")
	check(c, gt.release_color(&c2) == .Ok && gt.release_color(&color) == .Ok, "release")
}

Worker :: struct {
	index:  int,
	ok:     bool,
	reason: string,
	rejected: bool,
	main_fixture: ^gt.Fixture,
}

worker :: proc(t: ^thread.Thread) {
	w := (^Worker)(t.data)
	f: gt.Fixture
	if gt.init(&f) != .Ok {
		w.reason = "init"
		return
	}
	defer gt.destroy(&f)
	// A main-thread fixture is refused here: owners are bound to their creating thread.
	dummy: gt.Color
	w.rejected = gt.make_color(w.main_fixture, &dummy, {4, 4}, .Shared) == .Owner
	n := 10 * (w.index + 1)
	size := [2]int{n, 2}
	color: gt.Color
	if gt.make_color(&f, &color, size, .Shared) != .Ok {
		w.reason = "color"
		return
	}
	defer gt.release_color(&color)
	quads := many_quads(n)
	defer delete(quads)
	ctx := Ctx{name = "worker", fixture = &f}
	passes := [][]gpu.Quad{quads}
	r := render(&ctx, &f, &color, size, CLEAR_A, passes, true, true)
	defer delete(r.pixels)
	w.ok = r.ok && !ctx.failed && r.counts.instances == u64(n) && r.counts.opens == 1 && r.counts.draws == u64((n + 126) / 127)
	if !w.ok {w.reason = "counts"}
}

case_concurrent_observation :: proc(c: ^Ctx) {
	workers: [4]Worker
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		workers[i] = Worker{index = i, main_fixture = c.fixture}
		threads[i] = thread.create(worker)
		threads[i].data = &workers[i]
	}
	for t in threads {thread.start(t)}
	for t in threads {thread.join(t)}
	for t in threads {thread.destroy(t)}
	for w, i in workers {
		check(c, w.ok, "worker %d failed: %s", i, w.reason)
		check(c, w.rejected, "worker %d was allowed to use the main-thread fixture", i)
	}
	check(c, gt.observer_live_blocks() == 0, "live observer blocks %d", gt.observer_live_blocks())
}

case_zero_allocation :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, {16, 16}, .Private) == .Ok, "color")
	run_once :: proc(f: ^gt.Fixture, color: ^gt.Color) -> bool {
		k: gt.Command
		if gt.begin(f, &k, color, {16, 16}) != .Ok {return false}
		if _, st := gt.pass(&k, .Clear, CLEAR_A); st != .Ok {return false}
		if gt.handle(&k) == nil {return false}
		if _, st := gt.open(&k, .Clear, CLEAR_A); st != .Ok {return false}
		if gt.end(&k) != .Ok {return false}
		if gt.commit(&k) != .Ok {return false}
		for {
			st := gt.wait(&k)
			if st == .Pending {continue}
			if st != .Ok {return false}
			break
		}
		return gt.close(&k) == .Ok
	}
	check(c, run_once(f, &color), "warmup")
	root, temp: mem.Tracking_Allocator
	mem.tracking_allocator_init(&root, context.allocator)
	mem.tracking_allocator_init(&temp, context.temp_allocator)
	saved_root, saved_temp := context.allocator, context.temp_allocator
	context.allocator = mem.tracking_allocator(&root)
	context.temp_allocator = mem.tracking_allocator(&temp)
	ok := true
	for _ in 0 ..< 20 {
		ok &= run_once(f, &color)
	}
	context.allocator, context.temp_allocator = saved_root, saved_temp
	check(c, ok, "loop")
	check(c, root.total_allocation_count == 0 && temp.total_allocation_count == 0, "allocations in a warmed command loop: root %d temp %d", root.total_allocation_count, temp.total_allocation_count)
	mem.tracking_allocator_destroy(&root)
	mem.tracking_allocator_destroy(&temp)
	check(c, gt.release_color(&color) == .Ok, "release")
}

// ---- parity, clear_sync, timing and the mixed quad + path + sprite pass --------------------------

near :: proc(px: []u8, off: int, want: BGRA, tol: int) -> bool {
	if len(px) < off + 4 {return false}
	for i in 0 ..< 4 {
		d := int(px[off + i]) - int(want[i])
		if d < -tol || d > tol {return false}
	}
	return true
}

case_clear_only_and_scale_parity :: proc(c: ^Ctx) {
	// Clear-only: one empty pass observed and direct agree and match the oracle.
	size := [2]int{9, 5}
	color: gt.Color
	if gt.make_color(c.fixture, &color, size, .Private) != .Ok {
		check(c, false, "make_color")
		return
	}
	d := render(c, c.fixture, &color, size, CLEAR_A, nil, false, true)
	o := render(c, c.fixture, &color, size, CLEAR_A, nil, true, true)
	want := oracle(size, CLEAR_A, nil)
	check(c, d.ok && o.ok && diff_count(d.pixels, o.pixels) == 0 && diff_count(d.pixels, want) == 0, "clear-only observed/direct/oracle parity")
	check(c, o.counts == gt.Counts{opens = 1, ends = 1}, "clear-only counts %v", o.counts)
	check(c, o.event_count == 2 && o.events[0].kind == .Open && o.events[1].kind == .End, "clear-only events %d", o.event_count)
	delete(d.pixels)
	delete(o.pixels)
	delete(want)
	check(c, gt.release_color(&color) == .Ok, "release")

	// 1x and 2x of the same pixel image: quads are emitted in points, so only the scale differs.
	size = {64, 32}
	if gt.make_color(c.fixture, &color, size, .Private) != .Ok {
		check(c, false, "make_color 2x")
		return
	}
	quads := [][]gpu.Quad{{solid(rect(2, 2, 20, 10), RED), solid(rect(10, 6, 20, 10), BLUE)}, {solid(rect(40, 20, 12, 8), RED)}}
	want = oracle(size, CLEAR_A, quads)
	d1 := render(c, c.fixture, &color, size, CLEAR_A, quads, false, true, 1)
	d2 := render(c, c.fixture, &color, size, CLEAR_A, quads, false, true, 2)
	o1 := render(c, c.fixture, &color, size, CLEAR_A, quads, true, true, 1)
	o2 := render(c, c.fixture, &color, size, CLEAR_A, quads, true, true, 2)
	check(c, diff_count(d1.pixels, want) == 0, "1x direct differs from oracle")
	check(c, diff_count(d2.pixels, want) == 0, "2x direct differs from oracle: %d", diff_count(d2.pixels, want))
	check(c, diff_count(o1.pixels, d1.pixels) == 0 && diff_count(o2.pixels, d2.pixels) == 0, "observed differs from direct")
	check(c, d1.stats == d2.stats && o1.stats == o2.stats && d1.stats == o1.stats, "emitter statistics depend on scale or route")
	check(c, o2.counts == o1.counts && o2.event_count == o1.event_count, "2x counts %v vs 1x %v", o2.counts, o1.counts)
	check(c, o2.counts.opens == 2 && o2.counts.ends == 2 && o2.counts.draws == 2 && o2.counts.instances == 3, "2x counts %v", o2.counts)
	for r in ([?]Render{d1, d2, o1, o2}) {delete(r.pixels)}
	delete(want)
	check(c, gt.release_color(&color) == .Ok, "release")
}

case_clear_sync_positive :: proc(c: ^Ctx) {
	f := c.fixture
	for storage in ([?]gt.Storage{.Shared, .Private}) {
		size := [2]int{6, 4}
		color: gt.Color
		if gt.make_color(f, &color, size, storage) != .Ok {
			check(c, false, "make_color")
			return
		}
		before := gt.native_counts(f)
		green := gpu.Clear_Color{0, 1, 0, 1}
		check(c, gt.clear_sync(f, &color, size, green) == .Ok, "clear_sync %v", storage)
		after := gt.native_counts(f)
		check(c, after.commands_made == before.commands_made + 1 && after.commands_released == before.commands_released + 1, "clear_sync command balance")
		check(c, after.submits == before.submits + 1 && after.waits > before.waits, "clear_sync submit/wait")
		// The color is unpinned and a subsequent command's workload is preserved: an empty command
		// reads back exactly what clear_sync stored; a second clear replaces it.
		for want in ([?]BGRA{{0, 255, 0, 255}, {0, 0, 255, 255}}) {
			if want[2] == 255 {
				check(c, gt.clear_sync(f, &color, size, gpu.Clear_Color{1, 0, 0, 1}) == .Ok, "second clear_sync")
			}
			k: gt.Command
			if gt.begin(f, &k, &color, size) != .Ok {
				check(c, false, "begin")
				break
			}
			px, ok := finish(c, &k, size, storage == .Private)
			good := ok && len(px) == 6 * 4 * 4
			for i := 0; good && i < len(px); i += 4 {
				good = near(px, i, want, 0)
			}
			check(c, good, "clear_sync pixels %v %v", storage, want)
			delete(px)
		}
		check(c, gt.release_color(&color) == .Ok, "release after clear_sync")
		check(c, gt.clear_sync(f, &color, size, gpu.Clear_Color{}) == .Phase, "clear_sync on a released color")
	}
}

case_gpu_interval :: proc(c: ^Ctx) {
	f := c.fixture
	size := [2]int{256, 256}
	color: gt.Color
	if gt.make_color(f, &color, size, .Private) != .Ok {
		check(c, false, "make_color")
		return
	}
	k: gt.Command
	check(c, gt.begin(f, &k, &color, size) == .Ok, "begin")
	_, _, ok := gt.gpu_interval(&k)
	check(c, !ok, "interval while recording")
	_, st := gt.open(&k, .Clear, CLEAR_A)
	check(c, st == .Ok && gt.end(&k) == .Ok && gt.commit(&k) == .Ok, "encode and commit")
	_, _, ok = gt.gpu_interval(&k)
	check(c, !ok, "interval before wait")
	check(c, gt.wait(&k) == .Ok, "wait")
	t0, t1, vok := gt.gpu_interval(&k)
	check(c, vok && t0 > 0 && t1 > t0 && !math.is_inf(t1) && !math.is_nan(t1), "valid interval %v %v %v", t0, t1, vok)
	check(c, gt.close(&k) == .Ok, "close")
	_, _, ok = gt.gpu_interval(&k)
	check(c, !ok, "interval after close")
	_, _, ok = gt.gpu_interval(nil)
	check(c, !ok, "interval of nil")
	check(c, gt.release_color(&color) == .Ok, "release")
}

// The timed route: the real command, no observer, GPU intervals only. Run alone in a process
// with the debug layer off, the observer must report that nothing was ever registered.
case_unobserved_timing :: proc(c: ^Ctx) {
	f := c.fixture
	size := [2]int{64, 64}
	color: gt.Color
	if gt.make_color(f, &color, size, .Private) != .Ok {
		check(c, false, "make_color")
		return
	}
	quads := many_quads(64)
	defer delete(quads)
	valid := 0
	for _ in 0 ..< 20 {
		k: gt.Command
		if gt.begin(f, &k, &color, size) != .Ok {
			check(c, false, "begin")
			break
		}
		check(c, gt.handle(&k) != nil, "real command handle")
		enc, st := gt.open(&k, .Clear, CLEAR_A)
		if st != .Ok {
			check(c, false, "open: %v", st)
			gt.discard(&k)
			break
		}
		_ = emit_pass_quads(f, enc, size, 1, quads)
		check(c, gt.end(&k) == .Ok && gt.commit(&k) == .Ok, "end and commit")
		check(c, gt.wait(&k) == .Ok, "wait")
		if t0, t1, ok := gt.gpu_interval(&k); ok && t1 > t0 {valid += 1}
		check(c, gt.close(&k) == .Ok, "close")
	}
	check(c, valid == 20, "valid GPU intervals %d of 20", valid)
	check(c, gt.release_color(&color) == .Ok, "release")
	// Reported for the dedicated unobserved process. Observed cases of a full run flip it.
	fmt.printfln("UNOBSERVED registered=%v blocks=%d intervals=%d", gt.observer_classes_registered(), gt.observer_live_blocks(), valid)
}

Mixed :: struct {
	f:        ^gt.Fixture,
	pp:       ^paths.Painter,
	tp:       ^text.Painter,
	quads:    []gpu.Quad,
	prepared: ^paths.Prepared,
	sprite:   ^text.Sprite,
	target:   ^gpu.Target,
	size:     [2]int,
	q:        gt.Quad_Stats,
	p:        paths.Path_Stats,
	s:        text.Sprite_Stats,
}

// The shared scene body: 128 quads (two uploads), one prepared path, one sprite, in order.
mixed_emit :: proc(m: ^Mixed, enc: ^gpu.Encoder) -> bool {
	logical := [2]f64{f64(m.size.x), f64(m.size.y)}
	m.q = gt.emit_quads_counted(gt.renderer(m.f), enc, logical, m.size, m.quads)
	pdraws := [?]paths.Draw{{prepared = m.prepared, clip = rect(0, 0, logical.x, logical.y), color = RED}}
	if err := paths.emit_paths(m.pp, enc, paths.Target{logical = logical, pixels = m.size}, pdraws[:], &m.p); err != .None {
		return false
	}
	sdraws := [?]text.Draw{{sprite = m.sprite, baseline = {80, 40}, clip = rect(0, 0, logical.x, logical.y)}}
	if err := text.emit_draws(m.tp, enc, m.target, logical, sdraws[:], &m.s); err != .None {
		return false
	}
	return true
}

Mixed_User :: struct {
	m:     ^Mixed,
	desc:  ^gpu.Pass,
	clear: gpu.Clear_Color,
	ok:    bool,
}

mixed_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	u := (^Mixed_User)(user)
	enc := gpu.begin_clear(gt.renderer(u.m.f), cmd, u.desc, u.m.size, u.clear)
	if enc == nil {return false}
	gpu.restore_full(enc, u.m.size)
	u.ok = mixed_emit(u.m, enc)
	gpu.end_overlay(enc)
	return u.ok
}

Mixed_Result :: struct {
	direct:   []u8,
	observed: []u8,
	counts:   gt.Counts,
	events:   [32]gt.Event,
	n:        int,
	d_quads:  gt.Quad_Stats,
	o_quads:  gt.Quad_Stats,
	d_paths:  paths.Path_Stats,
	o_paths:  paths.Path_Stats,
	d_sprite: text.Sprite_Stats,
	o_sprite: text.Sprite_Stats,
	ok:       bool,
}

// Renders the mixed scene directly and observed on one private color. Pixel slices are owned
// by the caller.
mixed_run :: proc(c: ^Ctx) -> (res: Mixed_Result) {
	f := c.fixture
	r := gt.renderer(f)
	size := [2]int{128, 64}
	logical := [2]f64{128, 64}
	pp: paths.Painter
	tp: text.Painter
	if err := paths.painter_init(&pp, r); err != .None {
		check(c, false, "paths.painter_init: %v", err)
		return
	}
	defer paths.painter_destroy(&pp)
	if err := text.painter_init(&tp, r); err != .None {
		check(c, false, "text.painter_init: %v", err)
		return
	}
	defer text.painter_destroy(&tp)

	cmds := [?]paths.Command {
		{verb = .Move, p = {{10, 20}, {}, {}}},
		{verb = .Line, p = {{60, 20}, {}, {}}},
		{verb = .Line, p = {{60, 50}, {}, {}}},
		{verb = .Line, p = {{10, 50}, {}, {}}},
		{verb = .Close},
	}
	prepared: paths.Prepared
	if err := paths.prepare(&pp, paths.Target{logical = logical, pixels = size}, cmds[:], paths.fill_style(), &prepared); err != .None {
		check(c, false, "paths.prepare: %v", err)
		return
	}
	defer paths.prepared_destroy(&prepared)

	bm := text.Bitmap {
		allocator = context.allocator,
		pixels    = make([]u8, 8 * 8 * 4),
		stride    = 32,
		width     = 8,
		height    = 8,
		scale     = {1, 1},
		left      = 0,
		top       = -8,
	}
	defer text.bitmap_destroy(&bm)
	for i in 0 ..< 64 {
		bm.pixels[i * 4 + 1] = 255 // opaque green, premultiplied BGRA
		bm.pixels[i * 4 + 3] = 255
	}
	sprite: text.Sprite
	if err := text.upload(&sprite, &tp, &bm); err != .None {
		check(c, false, "text.upload: %v", err)
		return
	}
	defer text.sprite_destroy(&sprite)

	color: gt.Color
	if gt.make_color(f, &color, size, .Private, sampled = false) != .Ok {
		check(c, false, "make_color")
		return
	}
	defer gt.release_color(&color)
	quads := many_quads(128)
	defer delete(quads)
	md := Mixed{f = f, pp = &pp, tp = &tp, quads = quads, prepared = &prepared, sprite = &sprite, target = gt.target(&color), size = size}
	mo := md

	// Direct route through the fixture's own encoder.
	kd: gt.Command
	if gt.begin(f, &kd, &color, size) != .Ok {
		check(c, false, "begin direct")
		return
	}
	enc, st := gt.open(&kd, .Clear, CLEAR_A)
	dok := st == .Ok && enc != nil && mixed_emit(&md, enc)
	check(c, dok && gt.end(&kd) == .Ok, "direct scene")
	if !dok {
		gt.discard(&kd)
		return
	}
	direct, dfin := finish(c, &kd, size, true)
	if !dfin {return}

	// Observed route: one proxy command, real encoders, actual message counts.
	ko: gt.Command
	if gt.begin(f, &ko, &color, size) != .Ok {
		check(c, false, "begin observed")
		return
	}
	desc, pst := gt.pass(&ko, .Clear, CLEAR_A)
	check(c, pst == .Ok, "pass %v", pst)
	user := Mixed_User{m = &mo, desc = desc, clear = CLEAR_A}
	events: [32]gt.Event
	counts, n, invoked, cb_ok, ost := gt.observe(&ko, mixed_cb, &user, events[:])
	if !invoked || !cb_ok || ost != .Ok {
		check(c, false, "observe: invoked=%v cb=%v status=%v", invoked, cb_ok, ost)
		gt.discard(&ko)
		delete(direct)
		return
	}
	observed, ofin := finish(c, &ko, size, true)
	if !ofin {
		delete(direct)
		return
	}
	res = Mixed_Result {
		direct   = direct,
		observed = observed,
		counts   = counts,
		events   = events,
		n        = n,
		d_quads  = md.q,
		o_quads  = mo.q,
		d_paths  = md.p,
		o_paths  = mo.p,
		d_sprite = md.s,
		o_sprite = mo.s,
		ok       = true,
	}
	return
}

case_mixed_observed_pass :: proc(c: ^Ctx) {
	m := mixed_run(c)
	defer delete(m.direct)
	defer delete(m.observed)
	if !m.ok {return}
	direct, counts, events, n := m.direct, m.counts, m.events, m.n
	check(c, diff_count(m.direct, m.observed) == 0, "observed pixels differ from direct: %d bytes", diff_count(m.direct, m.observed))
	// Required oracle: 1 open/end, 4 vertex uploads / 4192 bytes, 1 fragment upload / 64 bytes,
	// 4 draws, 130 instances.
	want := gt.Counts {
		opens          = 1,
		ends           = 1,
		vertex_calls   = 4,
		vertex_bytes   = 4192,
		fragment_calls = 1,
		fragment_bytes = 64,
		draws          = 4,
		instances      = 130,
	}
	check(c, counts == want, "mixed counts %v want %v", counts, want)
	// Independent emitter statistics agree with the measured message counts.
	oq, op, os_ := m.o_quads, m.o_paths, m.o_sprite
	check(c, m.d_quads == gt.Quad_Stats{draws = 2, visible = 128, bytes = 4096} && oq == m.d_quads, "quad stats %v %v", m.d_quads, oq)
	check(c, m.d_paths == paths.Path_Stats{draws = 1, bytes = 64, sample_work = m.d_paths.sample_work} && m.d_paths.sample_work > 0 && op == m.d_paths, "path stats %v %v", m.d_paths, op)
	check(c, m.d_sprite == text.Sprite_Stats{draws = 1, uploads = 1, bytes = 32} && os_ == m.d_sprite, "sprite stats %v %v", m.d_sprite, os_)
	check(c, counts.vertex_calls == oq.draws + op.draws + os_.uploads, "vertex calls vs stats")
	check(c, counts.vertex_bytes == oq.bytes + op.bytes + os_.bytes, "vertex bytes vs stats")
	check(c, counts.fragment_calls == op.draws && counts.fragment_bytes == op.bytes, "fragment vs stats")
	check(c, counts.draws == oq.draws + op.draws + os_.draws, "draws vs stats")
	check(c, counts.instances == oq.visible + op.draws + os_.draws, "instances vs stats")
	// Ordered events of the single encoder.
	Ev :: struct {
		kind:      gt.Event_Kind,
		length:    u64,
		vertices:  u64,
		instances: u64,
	}
	order := [?]Ev {
		{kind = .Open},
		{kind = .Vertex, length = 4064},
		{kind = .Draw_Instanced, vertices = 4, instances = 127},
		{kind = .Vertex, length = 32},
		{kind = .Draw_Instanced, vertices = 4, instances = 1},
		{kind = .Vertex, length = 64},
		{kind = .Fragment, length = 64},
		{kind = .Draw, vertices = 4, instances = 1},
		{kind = .Vertex, length = 32},
		{kind = .Draw, vertices = 4, instances = 1},
		{kind = .End},
	}
	check(c, n == len(order), "event count %d", n)
	for i in 0 ..< min(n, len(order)) {
		e, w := events[i], order[i]
		check(c, e.kind == w.kind && e.encoder == 1 && e.length == w.length && e.vertices == w.vertices && e.instances == w.instances && e.index == 0 && e.start == 0, "event %d: %v want %v", i, e, w)
	}
	// Pixels: quad row, path interior, sprite interior and untouched background.
	at :: proc(x, y, w: int) -> int {return (y * w + x) * 4}
	check(c, near(direct, at(5, 1, 128), BGRA{0, 0, 5, 255}, 1), "quad pixel %v", direct[at(5, 1, 128):at(5, 1, 128) + 4])
	check(c, near(direct, at(30, 35, 128), BGRA{0, 0, 255, 255}, 1), "path pixel %v", direct[at(30, 35, 128):at(30, 35, 128) + 4])
	check(c, near(direct, at(84, 36, 128), BGRA{0, 255, 0, 255}, 1), "sprite pixel %v", direct[at(84, 36, 128):at(84, 36, 128) + 4])
	check(c, near(direct, at(120, 60, 128), BGRA{153, 102, 51, 204}, 1), "background pixel %v", direct[at(120, 60, 128):at(120, 60, 128) + 4])
	check(c, gt.observer_live_blocks() == 0, "live observer blocks %d", gt.observer_live_blocks())
}

// ---- diagnostic targets, absent quad pipeline and completed command ------------------------------
//
// Public API only. gpu.check_overlay is the independent oracle. A prerequisite or capability
// failure fails the case with its cause; nothing is skipped or substituted.

FULL :: [2]int{800, 600}

Diag_User :: struct {
	f:         ^gt.Fixture,
	d:         ^gt.Diagnostic_Pass,
	color:     ^gt.Color,
	calls:     int,
	target_ok: bool,
	overlay:   gpu.Pass_Error,
}

memoryless_observed_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	u := (^Diag_User)(user)
	u.calls += 1
	// The memoryless target is borrowed fresh inside the rejection callback.
	tgt := gt.diagnostic_target(u.d)
	u.target_ok = tgt != nil
	u.overlay = gpu.check_overlay(gt.renderer(u.f), cmd, tgt, FULL)
	return tgt != nil
}

case_diagnostic_targets :: proc(c: ^Ctx) {
	f := c.fixture
	name, _ := gt.device_name(f, context.temp_allocator)
	color: gt.Color
	check(c, gt.make_color(f, &color, FULL, .Private) == .Ok, "full-size color")
	r := gt.renderer(f)
	check(c, gt.diagnostic_target(nil) == nil, "nil diagnostic lends nothing")
	zero: gt.Diagnostic_Pass
	check(c, gt.diagnostic_target(&zero) == nil, "unbound diagnostic lends nothing")

	// Positive control for the oracle: the valid full-size color is accepted.
	k0: gt.Command
	check(c, gt.begin(f, &k0, &color, FULL) == .Ok, "begin")
	check(c, gpu.check_overlay(r, gt.handle(&k0), gt.target(&color), FULL) == .None, "oracle accepts the valid color")
	check(c, gt.discard(&k0) == .Ok, "discard")

	// Multisample: use the target directly and require the exact invalid-target verdict.
	{
		d: gt.Diagnostic_Pass
		st := gt.make_diagnostic_pass(f, &d, FULL, .MSAA4)
		check(c, st == .Ok, "MSAA4 verification failed: device %q size %v status %v", name, FULL, st)
		if st == .Ok {
			tgt := gt.diagnostic_target(&d)
			check(c, tgt != nil, "MSAA4 target is nil, so the negative oracle would be vacuous")
			k: gt.Command
			check(c, gt.begin(f, &k, &color, FULL) == .Ok, "begin")
			check(c, gpu.check_overlay(r, gt.handle(&k), tgt, FULL) == .Invalid_Target, "MSAA4 target must be invalid")
			check(c, gt.discard(&k) == .Ok, "discard before release")
			check(c, gt.release_diagnostic_pass(&d) == .Ok, "release MSAA4")
			check(c, gt.diagnostic_target(&d) == nil, "released diagnostic lends nothing")
		}
	}

	// Memoryless: acquire before observation, borrow inside the rejection callback, then borrow
	// afresh on a separate recording command for the empty-work preflight.
	{
		d: gt.Diagnostic_Pass
		st := gt.make_diagnostic_pass(f, &d, FULL, .Memoryless)
		check(c, st == .Ok, "Memoryless verification failed: device %q size %v status %v", name, FULL, st)
		if st == .Ok {
			k: gt.Command
			check(c, gt.begin(f, &k, &color, FULL) == .Ok, "begin")
			before := gt.native_counts(f)
			u := Diag_User{f = f, d = &d, color = &color}
			counts, _, invoked, ok, ost := gt.observe(&k, memoryless_observed_cb, &u)
			check(c, ost == .Ok && invoked && ok && u.calls == 1, "observe status %v invoked %v ok %v calls %d", ost, invoked, ok, u.calls)
			check(c, u.target_ok, "memoryless target is nil inside the callback")
			check(c, u.overlay == .Unavailable, "memoryless overlay verdict %v", u.overlay)
			after := gt.native_counts(f)
			check(c, counts.opens == 0 && counts.ends == 0, "no encoder opened: %v", counts)
			check(c, after.encoders_opened == before.encoders_opened && after.submits == before.submits, "no encoder or submission")
			check(c, gt.discard(&k) == .Ok, "discard the rejected command")

			check(c, gt.begin(f, &k, &color, FULL) == .Ok, "second begin")
			tgt := gt.diagnostic_target(&d)
			check(c, tgt != nil, "fresh memoryless borrow")
			check(c, gpu.check_overlay(r, gt.handle(&k), tgt, FULL) == .Unavailable, "empty-work preflight must reject")
			check(c, gt.discard(&k) == .Ok, "discard before release")
			check(c, gt.release_diagnostic_pass(&d) == .Ok && gt.release_diagnostic_pass(&d) == .Ok, "release Memoryless")
		}
	}
	// An argument error never reaches the capability query, and exhaustion of nothing changes.
	{
		d: gt.Diagnostic_Pass
		check(c, gt.make_diagnostic_pass(f, &d, {0, 600}, .Memoryless) == .Bad_Input, "invalid width")
		check(c, gt.make_diagnostic_pass(f, &d, {800, 16385}, .MSAA4) == .Bad_Input, "invalid height")
	}
	check(c, gt.release_color(&color) == .Ok, "release color")
	check(c, gt.observer_live_blocks() == 0, "observer blocks %d", gt.observer_live_blocks())
}

Absent_User :: struct {
	f:           ^gt.Fixture,
	k:           ^gt.Command,
	color:       ^gt.Color,
	calls:       int,
	ready:       bool,
	overlay:     gpu.Pass_Error,
	obs_status:  gt.Status,
	obs_invoked: bool,
	obs_ok:      bool,
	counts:      gt.Counts,
	begin:       gt.Status,
	scope:       gt.Status,
	handle_nil:  bool,
}

absent_observed_cb :: proc(cmd: ^gpu.Command, user: rawptr) -> bool {
	u := (^Absent_User)(user)
	u.overlay = gpu.check_overlay(gt.renderer(u.f), cmd, gt.target(u.color), FULL)
	return true
}

absent_scope_cb :: proc(user: rawptr) {
	u := (^Absent_User)(user)
	u.calls += 1
	u.ready = gpu.ready(gt.renderer(u.f))
	u.counts, _, u.obs_invoked, u.obs_ok, u.obs_status = gt.observe(u.k, absent_observed_cb, u)
	k2: gt.Command
	u.begin = gt.begin(u.f, &k2, u.color, FULL)
	u.handle_nil = gt.handle(u.k) == nil
	u.scope = gt.with_absent_quad_pipeline(u.f, u.k, absent_scope_cb, u)
}

case_absent_quad_pipeline :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, FULL, .Private) == .Ok, "full-size color")
	r := gt.renderer(f)
	k: gt.Command
	check(c, gt.begin(f, &k, &color, FULL) == .Ok, "begin")
	// Healthy renderer and valid color before the scope.
	check(c, gpu.ready(r), "renderer ready before entry")
	check(c, gpu.check_overlay(r, gt.handle(&k), gt.target(&color), FULL) == .None, "valid color before entry")
	before := gt.native_counts(f)
	u := Absent_User{f = f, k = &k, color = &color}
	check(c, gt.with_absent_quad_pipeline(f, &k, absent_scope_cb, &u) == .Ok, "scope status")
	check(c, u.calls == 1, "callback ran %d times", u.calls)
	check(c, !u.ready, "renderer is not ready inside the scope")
	check(c, u.obs_status == .Ok && u.obs_invoked && u.obs_ok, "designated observation: %v %v %v", u.obs_status, u.obs_invoked, u.obs_ok)
	check(c, u.overlay == .Unavailable, "overlay inside the scope: %v", u.overlay)
	check(c, u.counts.opens == 0 && u.counts.ends == 0, "no encoder opened: %v", u.counts)
	check(c, u.begin == .Busy, "begin inside the scope: %v", u.begin)
	check(c, u.scope == .Busy, "nested scope: %v", u.scope)
	check(c, u.handle_nil, "handle inside the scope")
	// After restoration the same command validates again: it was never enqueued.
	check(c, gpu.ready(r), "renderer ready after the scope")
	check(c, gpu.check_overlay(r, gt.handle(&k), gt.target(&color), FULL) == .None, "valid color after the scope")
	after := gt.native_counts(f)
	check(c, after.submits == before.submits && after.encoders_opened == before.encoders_opened, "no submission or encoder")
	check(c, gt.with_absent_quad_pipeline(f, &k, nil, nil) == .Bad_Input, "nil callback")
	check(c, gt.discard(&k) == .Ok, "discard")
	check(c, gt.release_color(&color) == .Ok, "release color")
	check(c, gt.observer_live_blocks() == 0, "observer blocks %d", gt.observer_live_blocks())
}

Completed_User :: struct {
	f:          ^gt.Fixture,
	k:          ^gt.Command,
	color:      ^gt.Color,
	calls:      int,
	overlay:    gpu.Pass_Error,
	handle_nil: bool,
	close:      gt.Status,
	take:       gt.Status,
	nested:     gt.Status,
}

completed_scope_cb :: proc(cmd: ^gpu.Command, user: rawptr) {
	u := (^Completed_User)(user)
	u.calls += 1
	u.overlay = gpu.check_overlay(gt.renderer(u.f), cmd, gt.target(u.color), FULL)
	u.handle_nil = gt.handle(u.k) == nil
	u.close = gt.close(u.k)
	_, u.take = gt.take_bgra(u.k)
	u.nested = gt.with_completed_command(u.k, completed_scope_cb, u)
}

case_completed_command :: proc(c: ^Ctx) {
	f := c.fixture
	color: gt.Color
	check(c, gt.make_color(f, &color, FULL, .Shared) == .Ok, "full-size color")
	k: gt.Command
	check(c, gt.begin(f, &k, &color, FULL) == .Ok, "begin")
	_, ost := gt.open(&k, .Clear, gpu.Clear_Color{0, 0, 1, 1})
	check(c, ost == .Ok && gt.end(&k) == .Ok, "clear pass")
	check(c, gt.commit(&k) == .Ok, "commit")
	u := Completed_User{f = f, k = &k, color = &color}
	check(c, gt.with_completed_command(&k, completed_scope_cb, &u) == .Phase, "refused before the wait")
	check(c, gt.wait(&k) == .Ok, "wait")
	check(c, gt.handle(&k) == nil, "handle is nil in Completed")
	check(c, gt.with_completed_command(&k, nil, nil) == .Bad_Input, "nil callback")
	check(c, gt.with_completed_command(&k, completed_scope_cb, &u) == .Ok, "scope status")
	check(c, u.calls == 1, "callback ran %d times", u.calls)
	check(c, u.overlay == .Already_Submitted, "completed command verdict %v", u.overlay)
	check(c, u.handle_nil && gt.handle(&k) == nil, "handle stays nil")
	check(c, u.close == .Busy && u.take == .Busy && u.nested == .Busy, "owner mutation inside the borrow: %v %v %v", u.close, u.take, u.nested)
	check(c, gt.close(&k) == .Ok, "close after the borrow")
	check(c, gt.with_completed_command(&k, completed_scope_cb, &u) == .Phase, "refused after close")
	check(c, gt.release_color(&color) == .Ok, "release color")
}

CASES := [?]Case {
	{"clear_channels", case_clear_channels},
	{"shared_private_parity", case_shared_private_parity},
	{"overlap_order", case_overlap_order},
	{"observed_parity_counts", case_observed_parity_counts},
	{"clear_only_and_scale_parity", case_clear_only_and_scale_parity},
	{"mixed_observed_pass", case_mixed_observed_pass},
	{"clear_sync_positive", case_clear_sync_positive},
	{"gpu_interval", case_gpu_interval},
	{"unobserved_timing", case_unobserved_timing},
	{"invisible_draws", case_invisible_draws},
	{"observe_scope_rules", case_observe_scope_rules},
	{"invalid_inputs", case_invalid_inputs},
	{"allocation_retry", case_allocation_retry},
	{"diagnostic_passes", case_diagnostic_passes},
	{"reuse_cycles", case_reuse_cycles},
	{"concurrent_observation", case_concurrent_observation},
	{"zero_allocation", case_zero_allocation},
	{"diagnostic_targets", case_diagnostic_targets},
	{"absent_quad_pipeline", case_absent_quad_pipeline},
	{"completed_command", case_completed_command},
	{"lifecycle_balance", case_lifecycle_balance},
}

// ---- --expect ---------------------------------------------------------------------------------------

// Measures the mixed observed pass (128 quads + 1 path + 1 sprite) and the opaque red clear.
measure :: proc(c: ^Ctx) -> (counts: gt.Counts, events: [64]gt.Event, n: int, pixel: BGRA, ok: bool) {
	m := mixed_run(c)
	defer delete(m.direct)
	defer delete(m.observed)
	if !m.ok || m.n > len(events) {return}
	counts, n = m.counts, m.n
	for i in 0 ..< m.n {events[i] = m.events[i]}
	red: gt.Color
	if gt.make_color(c.fixture, &red, {4, 4}, .Shared) != .Ok {return}
	rr := render(c, c.fixture, &red, {4, 4}, gpu.Clear_Color{1, 0, 0, 1}, nil, false, true)
	gt.release_color(&red)
	if !rr.ok || len(rr.pixels) < 4 {return}
	pixel = {rr.pixels[0], rr.pixels[1], rr.pixels[2], rr.pixels[3]}
	delete(rr.pixels)
	return counts, events, n, pixel, !c.failed
}

json_int :: proc(v: json.Value) -> (i64, bool) {
	i, ok := v.(json.Integer)
	return i64(i), ok
}

run_expect :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 1
	}
	defer delete(data)
	value, jerr := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if jerr != .None {
		fmt.eprintfln("ITF decode error: %v", jerr)
		return 3
	}
	defer json.destroy_value(value)
	obj, is_obj := value.(json.Object)
	if !is_obj || len(obj) != 3 {
		fmt.eprintln("ITF decode error: expected exactly vertex_bytes, events and pixel")
		return 3
	}
	vb, vb_ok := json_int(obj["vertex_bytes"] or_else nil)
	events_v, ev_ok := (obj["events"] or_else nil).(json.Array)
	pixel_v, px_ok := (obj["pixel"] or_else nil).(json.Array)
	if !vb_ok || !ev_ok || !px_ok || len(pixel_v) != 4 {
		fmt.eprintln("ITF decode error: wrong field types")
		return 3
	}
	want_events := make([]gt.Event, len(events_v))
	defer delete(want_events)
	names := [?]string{"Open", "End", "Vertex", "Fragment", "Draw", "Draw_Instanced"}
	for ev, i in events_v {
		eo, ok := ev.(json.Object)
		if !ok || len(eo) != 7 {
			fmt.eprintfln("ITF decode error: events[%d] must have exactly 7 fields", i)
			return 3
		}
		kind_s, ks_ok := (eo["kind"] or_else nil).(json.String)
		kind := -1
		for nme, ki in names {
			if ks_ok && string(kind_s) == nme {kind = ki}
		}
		fields: [6]i64
		keys := [6]string{"encoder", "length", "index", "start", "vertices", "instances"}
		for key, ki in keys {
			v, vok := json_int(eo[key] or_else nil)
			if !vok || v < 0 {
				fmt.eprintfln("ITF decode error: events[%d].%s", i, key)
				return 3
			}
			fields[ki] = v
		}
		if kind < 0 {
			fmt.eprintfln("ITF decode error: events[%d].kind", i)
			return 3
		}
		want_events[i] = gt.Event{kind = gt.Event_Kind(kind), encoder = u64(fields[0]), length = u64(fields[1]), index = u64(fields[2]), start = u64(fields[3]), vertices = u64(fields[4]), instances = u64(fields[5])}
	}
	want_pixel: BGRA
	for p, i in pixel_v {
		x, ok := json_int(p)
		if !ok || x < 0 || x > 255 {
			fmt.eprintfln("ITF decode error: pixel[%d]", i)
			return 3
		}
		want_pixel[i] = u8(x)
	}

	f: gt.Fixture
	if gt.init(&f) != .Ok {
		fmt.eprintln("execution failure: no Metal device")
		return 1
	}
	defer gt.destroy(&f)
	c := Ctx{name = "expect", fixture = &f}
	counts, events, n, pixel, ok := measure(&c)
	if !ok {
		fmt.eprintln("execution failure: measurement failed")
		return 1
	}
	code := 0
	if i64(counts.vertex_bytes) != vb {
		fmt.eprintfln("MISMATCH vertex_bytes expected %d actual %d", vb, counts.vertex_bytes)
		code = 2
	}
	if n != len(want_events) {
		fmt.eprintfln("MISMATCH events.length expected %d actual %d", len(want_events), n)
		code = 2
	}
	for i in 0 ..< min(n, len(want_events)) {
		a, w := events[i], want_events[i]
		if a.kind != w.kind {
			fmt.eprintfln("MISMATCH events[%d].kind expected %v actual %v", i, w.kind, a.kind)
			code = 2
		}
		if a.encoder != w.encoder || a.length != w.length || a.index != w.index || a.start != w.start || a.vertices != w.vertices || a.instances != w.instances {
			fmt.eprintfln("MISMATCH events[%d] expected %v actual %v", i, w, a)
			code = 2
		}
	}
	channel := [4]string{"B", "G", "R", "A"}
	for i in 0 ..< 4 {
		if pixel[i] != want_pixel[i] {
			fmt.eprintfln("MISMATCH pixel(0,0).%s expected %d actual %d", channel[i], want_pixel[i], pixel[i])
			code = 2
		}
	}
	if code == 0 {fmt.println("MATCH")}
	return code
}

// ---- driver ---------------------------------------------------------------------------------------------

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	only, expect_path: string
	seed: u64 = 1
	list := false
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--list":
			list = true
		case strings.has_prefix(a, "--only="):
			only = a[len("--only="):]
		case strings.has_prefix(a, "--seed="):
			if s, ok := strconv.parse_u64(a[len("--seed="):]); ok {seed = s}
		case a == "--expect":
			if i + 1 >= len(args) {os.exit(3)}
			expect_path = args[i + 1]
			i += 1
		case:
			fmt.eprintfln("unknown argument %q", a)
			os.exit(1)
		}
	}
	if list {
		for cs in CASES {fmt.println(cs.name)}
		os.exit(0)
	}
	if expect_path != "" {
		code := run_expect(expect_path)
		leaked := len(track.allocation_map) > 0 || len(track.bad_free_array) > 0
		if leaked && code == 0 {code = 1}
		os.exit(code)
	}

	f: gt.Fixture
	if st := gt.init(&f); st != .Ok {
		fmt.printfln("FAIL init: %v (a Metal device is required)", st)
		fmt.println("SUMMARY cases=0 failed=1 expectations=0 leaks=0")
		os.exit(1)
	}
	cases, failed, expectations := 0, 0, 0
	for cs in CASES {
		if only != "" && only != cs.name {continue}
		c := Ctx{name = cs.name, seed = seed, fixture = &f}
		cs.run(&c)
		cases += 1
		expectations += c.expectations
		if c.failed {
			failed += 1
			fmt.printfln("CASE %s FAIL", cs.name)
		} else {
			fmt.printfln("CASE %s PASS", cs.name)
		}
	}
	if st := gt.destroy(&f); st != .Ok {
		fmt.printfln("FAIL destroy: %v", st)
		failed += 1
	}
	leaks := len(track.allocation_map) + len(track.bad_free_array)
	for _, entry in track.allocation_map {
		fmt.printfln("leak %d bytes at %v", entry.size, entry.location)
	}
	fmt.printfln("SUMMARY cases=%d failed=%d expectations=%d leaks=%d", cases, failed, expectations, leaks)
	code := 0 if failed == 0 && leaks == 0 && cases > 0 else 1
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
