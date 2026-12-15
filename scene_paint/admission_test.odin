#+build darwin
#+test
package gekko_scene_paint

// Ordered admission through the real init, draw and capture: every row of the design table,
// individual and simultaneous faults, numeric limits and the native frame checks. A
// rejection must acquire nothing: no pipeline, retain, renderer, sprite, target or buffer.

import "core:math"
import "core:strings"
import "core:testing"
import metal "../metal"
import txt "../text"
import ui "../ui"
import window "../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// A rejected call acquired nothing and left the painter unbound and unpublished.
expect_untouched :: proc(t: ^testing.T, p: ^Painter, what: string) {
	testing.expectf(t, cold_acq() == 0, "%s: cold acquisitions on a rejected call", what)
	if p != nil && p.state != nil {
		st := st_of(p)
		testing.expectf(t, st.mode == .Unbound, "%s: painter bound by a rejected call", what)
		testing.expectf(t, st.generation == 0 && st.active_n == 0, "%s: publication changed", what)
	}
}

// ---- init ---------------------------------------------------------------------------------

@(test)
init_rows :: proc(t: ^testing.T) {
	testing.expect_value(t, init(nil, Config{}), Error.Bad_Input)

	p: Painter
	testing.expect_value(t, init(&p, Config{max_quads = -1}), Error.Bad_Input)
	testing.expect_value(t, init(&p, Config{max_labels = -1}), Error.Bad_Input)
	testing.expect(t, p.state == nil, "a rejected init leaves zero state")

	nil_alloc := context.allocator
	nil_alloc.procedure = nil
	testing.expect_value(t, init(&p, Config{max_quads = 1, max_labels = 1}, nil_alloc), Error.Bad_Input)
	testing.expect(t, p.state == nil, "nil allocator procedure leaves zero state")

	// Zero capacities are valid: only the empty lists are permitted.
	testing.expect_value(t, init(&p, Config{}), Error.None)
	first := p.state
	testing.expect(t, first != nil, "initialized")
	// Already initialized beats negative limits and a nil allocator, and changes nothing.
	testing.expect_value(t, init(&p, Config{max_quads = -1}, nil_alloc), Error.Already_Initialized)
	testing.expect_value(t, init(&p, Config{max_quads = 4, max_labels = 4}), Error.Already_Initialized)
	testing.expect(t, p.state == first, "double init leaves the first state")
	testing.expect_value(t, st_of(&p).max_quads, 0)
	destroy(&p)
	testing.expect(t, p.state == nil, "destroy zeroes")
	destroy(&p)
	destroy(nil)
	testing.expect(t, p.state == nil, "destroy is idempotent")
}

@(test)
init_overflow_is_capacity :: proc(t: ^testing.T) {
	p: Painter
	testing.expect_value(t, init(&p, Config{max_quads = max(int)}), Error.Capacity)
	testing.expect_value(t, init(&p, Config{max_labels = max(int)}), Error.Capacity)
	// 2 * max_labels itself overflows.
	testing.expect_value(t, init(&p, Config{max_labels = max(int) / 2 + 1}), Error.Capacity)
	// 2 * max_labels fits, its slot byte product does not.
	testing.expect_value(t, init(&p, Config{max_labels = max(int) / 2}), Error.Capacity)
	testing.expect_value(t, init(&p, Config{max_quads = max(int) / size_of(metal.Quad) + 1}), Error.Capacity)
	testing.expect(t, p.state == nil, "overflow leaves zero state")

	// The storage plan is checked independently of the allocator.
	_, ok := plan_storage(size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot), 0, 0)
	testing.expect(t, ok, "empty plan")
	_, ok = plan_storage(size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot), 1, max(int))
	testing.expect(t, !ok, "overflowing plan")
	plan, pok := plan_storage(size_of(State), size_of(metal.Quad), size_of(txt.Draw), size_of(Slot), 5, 3)
	testing.expect(t, pok, "small plan")
	// Disjoint, ordered, aligned regions.
	offs := [?]int{plan.quads, plan.draws, plan.slots, plan.active, plan.next, plan.label_slot, plan.staged, plan.total}
	for i in 0 ..< len(offs) {
		testing.expectf(t, offs[i] % 16 == 0, "offset %d aligned", offs[i])
		if i > 0 {
			testing.expectf(t, offs[i] >= offs[i - 1], "offsets ordered at %d", i)
		}
	}
	testing.expect(t, plan.quads >= size_of(State), "quads after the header")
	testing.expect(t, plan.draws >= plan.quads + 5 * size_of(metal.Quad), "draws after quads")
	testing.expect(t, plan.slots >= plan.draws + 3 * size_of(txt.Draw), "slots after draws")
	testing.expect(t, plan.active >= plan.slots + 6 * size_of(Slot), "active after 2 * labels slots")
}

@(test)
init_allocation_failure_leaves_zero :: proc(t: ^testing.T) {
	fa := Fail_Alloc {
		fail_at = 1,
	}
	p: Painter
	testing.expect_value(t, init(&p, Config{max_quads = 4, max_labels = 4}, fail_alloc(&fa)), Error.Allocation)
	testing.expect(t, p.state == nil, "failed fresh init leaves zero state")
	testing.expect_value(t, fa.failed, 1)
	// The failure was single-shot: the same allocator now succeeds.
	testing.expect_value(t, init(&p, Config{max_quads = 4, max_labels = 4}, fail_alloc(&fa)), Error.None)
	destroy(&p)
}

// ---- painter and scene guards ---------------------------------------------------------------

@(test)
admit_painter_guards :: proc(t: ^testing.T) {
	reset_hooks()
	// A nil painter beats everything, a zero painter beats the scene.
	_, e := capture(nil, Scene{})
	testing.expect_value(t, e, Error.Bad_Input)
	p: Painter
	_, e = capture(&p, Scene{})
	testing.expect_value(t, e, Error.Not_Ready)
	testing.expect_value(t, draw(nil, window.Frame{}, Scene{}), Error.Bad_Input)
	testing.expect_value(t, draw(&p, window.Frame{}, Scene{}), Error.Not_Ready)

	// After destroy the record is zero again.
	testing.expect_value(t, init(&p, Config{max_quads = 1, max_labels = 1}), Error.None)
	destroy(&p)
	_, e = capture(&p, Scene{})
	testing.expect_value(t, e, Error.Not_Ready)
	testing.expect_value(t, cold_acq(), 0)
}

@(test)
admit_mode_conflict_precedes_scene :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)

	// Draw-bound painter: capture is Not_Ready even for a nil scene.
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	st := st_of(&p)
	testing.expect_value(t, bind_draw(st, &fx.renderer), Error.None)
	_, e := capture(&p, Scene{})
	testing.expect_value(t, e, Error.Not_Ready)
	// Draw itself proceeds to the scene guards.
	testing.expect_value(t, draw(&p, window.Frame{}, Scene{}), Error.Bad_Input)
	unbind(st)

	// Capture-bound painter: draw is Not_Ready even for a zero frame and scene.
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	px, ok := capture_ok(t, &p, mk_scene(&w, 1, nil))
	if !ok {return}
	defer release(&px)
	testing.expect_value(t, st.mode, Mode.Capture)
	testing.expect_value(t, draw(&p, window.Frame{}, Scene{}), Error.Not_Ready)
	testing.expect_value(t, st.mode, Mode.Capture)
	testing.expect_value(t, st.generation, u64(1))
}

@(test)
admit_scene_guards :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)

	_, e := capture(&p, Scene{})
	testing.expect_value(t, e, Error.Bad_Input) // nil scene
	expect_untouched(t, &p, "nil scene")

	// Uninitialized window, also with generation zero and bad geometry: scene row first.
	dead: ui.Window
	_, e = capture(&p, Scene{scene = &dead})
	testing.expect_value(t, e, Error.Not_Ready)
	_, e = capture(&p, Scene{scene = &dead, generation = 0, width = -1})
	testing.expect_value(t, e, Error.Not_Ready)

	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	s := mk_scene(&w, 1, nil)
	w.close_requested = true
	_, e = capture(&p, s)
	testing.expect_value(t, e, Error.Not_Ready)
	w.close_requested = false
	w.close_after = true
	_, e = capture(&p, s)
	testing.expect_value(t, e, Error.Not_Ready)
	w.close_after = false
	expect_untouched(t, &p, "closing window")

	// Generation zero is Bad_Input, before any geometry fault of its own class.
	s.generation = 0
	_, e = capture(&p, s)
	testing.expect_value(t, e, Error.Bad_Input)
	expect_untouched(t, &p, "generation zero")
}

@(test)
admit_geometry_and_clear :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)

	nan := math.nan_f64()
	inf := math.inf_f64(1)
	bad_dims := [?][3]f64{{0, 12, 1}, {-1, 12, 1}, {nan, 12, 1}, {inf, 12, 1}, {16, 0, 1}, {16, -3, 1}, {16, nan, 1}, {16, inf, 1}, {16, 12, 0}, {16, 12, -1}, {16, 12, nan}, {16, 12, inf}}
	for d in bad_dims {
		s := mk_scene(&w, 1, nil, d[2], d[0], d[1])
		_, e := capture(&p, s)
		testing.expectf(t, e == .Bad_Input, "geometry %v: %v", d, e)
	}
	bad_clear := [?]ui.Color{{1.5, 0, 0, 1}, {0, -0.1, 0, 1}, {0, 0, nan_f32(), 1}, {0, 0, 0, 2}, {0, 0, 0, -1}}
	for c in bad_clear {
		s := mk_scene(&w, 1, nil)
		s.clear = c
		_, e := capture(&p, s)
		testing.expectf(t, e == .Bad_Input, "clear %v: %v", c, e)
	}
	expect_untouched(t, &p, "geometry and clear")
}

nan_f32 :: proc() -> f32 {
	return f32(math.nan_f64())
}

// ---- capture dimensions and layout -------------------------------------------------------------

@(test)
admit_capture_dimensions :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)

	// Product outside [0.5, 16384.5) before any conversion: Bad_Input.
	cases := [?][3]f64 {
		{0.4, 12, 1}, // 0.4 < 0.5
		{16385, 12, 1},
		{16384.5, 12, 1}, // exactly the exclusive limit
		{16, 16384.5, 1},
		{16, 12, 1.0e-300},
		{16, 12, 1.0e300},
		{1.0e300, 1.0e300, 1.0e300}, // product is +Inf
		{16, 12, 5.0e-324},
	}
	for c in cases {
		s := mk_scene(&w, 1, nil, c[2], c[0], c[1])
		_, e := capture(&p, s)
		testing.expectf(t, e == .Bad_Input, "dimension %v: %v", c, e)
	}
	// In range axes whose staging exceeds 2^28 are Capacity, never an allocation.
	big := [?][2]f64{{4097, 16380}, {8192, 8193}, {16384, 16384}}
	for c in big {
		s := mk_scene(&w, 1, nil, 1, c[0], c[1])
		_, e := capture(&p, s)
		testing.expectf(t, e == .Capacity, "staging %v: %v", c, e)
	}
	testing.expect_value(t, cnt(.Output_New), 0)
	expect_untouched(t, &p, "capture dimensions")
}

@(test)
layout_decisions :: proc(t: ^testing.T) {
	l, st := layout_for(8192, 8192)
	testing.expect_value(t, st, Layout_Status.Ok)
	testing.expect_value(t, l.staging, 1 << 28)
	testing.expect_value(t, l.stride, 4 * 8192)
	testing.expect_value(t, l.tight_total, 4 * 8192 * 8192)
	_, st = layout_for(8192, 8193)
	testing.expect_value(t, st, Layout_Status.Over)
	_, st = layout_for(8192, 8191)
	testing.expect_value(t, st, Layout_Status.Ok)
	// tight_total fits (268,402,... < 2^28) but the aligned staging does not.
	l, st = layout_for(4097, 16380)
	testing.expect_value(t, st, Layout_Status.Over)
	_, st = layout_for(0, 1)
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	_, st = layout_for(1, 16385)
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	_, st = layout_for(min(int), max(int))
	testing.expect_value(t, st, Layout_Status.Bad_Axis)
	for w in ([?]int{1, 63, 64, 65, 255, 256, 257}) {
		l, st = layout_for(w, 3)
		testing.expect_value(t, st, Layout_Status.Ok)
		testing.expect_value(t, l.stride, 4 * w)
		testing.expect(t, l.pitch >= l.stride && l.pitch % 256 == 0 && l.pitch - l.stride < 256, "aligned pitch")
		testing.expect_value(t, l.staging, l.pitch * 3)
	}
}

@(test)
capture_axis_rounding :: proc(t: ^testing.T) {
	px, ok := capture_axis(1, 0.5)
	testing.expect(t, ok && px == 1, "0.5 rounds up to 1")
	_, ok = capture_axis(1, 0.49999999999999994)
	testing.expect(t, !ok, "below 0.5 rejected")
	px, ok = capture_axis(3, 0.5)
	testing.expect(t, ok && px == 2, "1.5 rounds half up")
	px, ok = capture_axis(1, 16384.4999999)
	testing.expect(t, ok && px == 16384, "just below the limit")
	_, ok = capture_axis(1, 16384.5)
	testing.expect(t, !ok, "limit is exclusive")
	_, ok = capture_axis(math.nan_f64(), 1)
	testing.expect(t, !ok, "NaN rejected")
}

// ---- draw metrics -------------------------------------------------------------------------------

@(test)
admit_draw_metrics :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	s := mk_scene(&w, 1, nil)

	good := window.Metrics{width = 16, height = 12, scale = 1, pixel_w = 16, pixel_h = 12}
	mismatches := [?]window.Metrics {
		{width = 17, height = 12, scale = 1, pixel_w = 16, pixel_h = 12},
		{width = 16, height = 13, scale = 1, pixel_w = 16, pixel_h = 12},
		{width = 16, height = 12, scale = 2, pixel_w = 16, pixel_h = 12},
		{width = 16, height = 12, scale = 1, pixel_w = 0, pixel_h = 12},
		{width = 16, height = 12, scale = 1, pixel_w = 16, pixel_h = 0},
		{width = 16, height = 12, scale = 1, pixel_w = 16385, pixel_h = 12},
		{width = 16, height = 12, scale = 1, pixel_w = 16, pixel_h = -1},
	}
	for m in mismatches {
		testing.expect_value(t, draw(&p, window.Frame{metrics = m}, s), Error.Bad_Input)
	}
	// Matching metrics reach the native checks: a missing or unready renderer is Not_Ready.
	testing.expect_value(t, draw(&p, window.Frame{metrics = good}, s), Error.Not_Ready)
	empty: metal.Renderer
	testing.expect_value(t, draw(&p, window.Frame{renderer = &empty, metrics = good}, s), Error.Not_Ready)
	// Metrics are checked before the scale, label and capacity rows.
	labels := [?]Label{lbl("a"), lbl("b")}
	s2 := mk_scene(&w, 1, labels[:])
	testing.expect_value(t, draw(&p, window.Frame{metrics = mismatches[0]}, s2), Error.Bad_Input)
	expect_untouched(t, &p, "draw metrics")
}

// ---- projection capacity and labels -----------------------------------------------------------

@(test)
admit_capacity_rows :: proc(t: ^testing.T) {
	reset_hooks()
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)

	// Two surviving fills do not fit one quad slot: Short_Output is Capacity.
	p1: Painter
	if !init_ok(t, &p1, 1, 4) {return}
	defer destroy(&p1)
	_, e := capture(&p1, mk_scene(&w, 1, nil))
	testing.expect_value(t, e, Error.Capacity)
	expect_untouched(t, &p1, "short output")

	// More labels than max_labels, even invisible ones, beat invalid text and short output.
	p2: Painter
	if !init_ok(t, &p2, 1, 2) {return}
	defer destroy(&p2)
	labels := [?]Label{lbl("a"), lbl("b"), lbl("\n")}
	_, e = capture(&p2, mk_scene(&w, 1, labels[:]))
	testing.expect_value(t, e, Error.Capacity)
	expect_untouched(t, &p2, "excess labels")

	// Zero capacity permits only the empty list.
	p3: Painter
	if !init_ok(t, &p3, 16, 0) {return}
	defer destroy(&p3)
	one := [?]Label{lbl("a")}
	_, e = capture(&p3, mk_scene(&w, 1, one[:]))
	testing.expect_value(t, e, Error.Capacity)
	expect_untouched(t, &p3, "zero label capacity")

	// An invalid frame metric still beats excess labels (draw rows order).
	bad := window.Frame{metrics = {width = 99, height = 12, scale = 1, pixel_w = 16, pixel_h = 12}}
	testing.expect_value(t, draw(&p2, bad, mk_scene(&w, 1, labels[:])), Error.Bad_Input)
}

@(test)
admit_label_scale_limit :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)

	// Effective scale 1026 / 16 = 64.125 is above 64: rejected for any nonempty label list,
	// even an invisible or textually invalid label, and before the text checks.
	bad_text := [?]Label{lbl("\n")}
	_, e := capture(&p, mk_scene(&w, 1, bad_text[:], 64.1))
	testing.expect_value(t, e, Error.Bad_Input)
	invisible := [?]Label{Label{text = "a", size_pt = 10, tint = {1, 1, 1, 0}, baseline = {2, 10}, clip = {0, 0, 0, 0}}}
	_, e = capture(&p, mk_scene(&w, 1, invisible[:], 64.1))
	testing.expect_value(t, e, Error.Bad_Input)
	expect_untouched(t, &p, "scale limit")
}

@(test)
admit_label_rows_in_slice_order :: proc(t: ^testing.T) {
	reset_hooks()
	p: Painter
	if !init_ok(t, &p, 16, 4) {return}
	defer destroy(&p)
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	nan := math.nan_f64()
	nanf := nan_f32()

	run_many :: proc(t: ^testing.T, p: ^Painter, w: ^ui.Window, ls: []Label, want: Error, what: string) {
		_, e := capture(p, mk_scene(w, 1, ls))
		testing.expectf(t, e == want, "%s: got %v want %v", what, e, want)
	}
	run :: proc(t: ^testing.T, p: ^Painter, w: ^ui.Window, one: [1]Label, want: Error, what: string) {
		l := one
		run_many(t, p, w, l[:], want, what)
	}
	ok := lbl("a")

	tint := ok
	tint.tint = {1.5, 0, 0, 1}
	run(t, &p, &w, {tint}, .Bad_Input, "tint high")
	tint.tint = {0, nanf, 0, 1}
	run(t, &p, &w, {tint}, .Bad_Input, "tint NaN")
	tint.tint = {0, 0, 0, -0.5}
	run(t, &p, &w, {tint}, .Bad_Input, "tint negative alpha")

	clip := ok
	clip.clip = {nanf, 0, 4, 4}
	run(t, &p, &w, {clip}, .Bad_Input, "clip NaN")
	clip.clip = {0, 0, -1, 4}
	run(t, &p, &w, {clip}, .Bad_Input, "clip negative width")
	clip.clip = {0, 0, 4, -1}
	run(t, &p, &w, {clip}, .Bad_Input, "clip negative height")
	clip.clip = {3.4e38, 0, 3.4e38, 4}
	run(t, &p, &w, {clip}, .Bad_Input, "clip endpoint overflows f32")

	pen := ok
	pen.baseline = {nan, 10}
	run(t, &p, &w, {pen}, .Bad_Input, "pen NaN")
	pen.baseline = {2, math.inf_f64(1)}
	run(t, &p, &w, {pen}, .Bad_Input, "pen infinite")
	pen.baseline = {1.0e10, 10}
	run(t, &p, &w, {pen}, .Bad_Input, "pen beyond 1e9")
	pen.baseline = {2, -1.0e10}
	run(t, &p, &w, {pen}, .Bad_Input, "pen negative beyond 1e9")

	size := ok
	for sz in ([?]f64{0, -1, nan, math.inf_f64(1), 4096.5, 5000}) {
		size.size_pt = sz
		run(t, &p, &w, {size}, .Text, "size")
	}
	fam := ok
	long := strings.repeat("a", txt.MAX_FAMILY_BYTES + 1)
	defer delete(long)
	fam.family = long
	run(t, &p, &w, {fam}, .Text, "family too long")
	fam.family = "\xff\xfe"
	run(t, &p, &w, {fam}, .Text, "family invalid UTF-8")

	text_bad := ok
	text_bad.text = "a\xffb"
	run(t, &p, &w, {text_bad}, .Text, "malformed UTF-8")
	for brk in ([?]string{"a\nb", "a\rb", "a\vb", "a\fb", "a\u0085b", "a b", "a b"}) {
		text_bad.text = brk
		run(t, &p, &w, {text_bad}, .Text, "hard break")
	}

	// Slice order: the first failing label decides, an invalid last label rejects the call
	// after valid earlier labels, and within a label input errors precede text errors.
	both := ok
	both.tint = {2, 0, 0, 1}
	both.text = "\n"
	run(t, &p, &w, {both}, .Bad_Input, "tint before text in one label")
	text_first := [?]Label{text_bad, tint}
	run_many(t, &p, &w, text_first[:], .Text, "text label first")
	tint_first := [?]Label{tint, text_bad}
	run_many(t, &p, &w, tint_first[:], .Bad_Input, "tint label first")
	last := [?]Label{lbl("a"), lbl("b"), lbl("c"), text_bad}
	run_many(t, &p, &w, last[:], .Text, "invalid last label")
	expect_untouched(t, &p, "label rows")
	testing.expect_value(t, cnt(.Sprite_New), 0)
	testing.expect_value(t, cnt(.Miss), 0)
}

// ---- native frame checks -----------------------------------------------------------------------------

@(test)
extent_check_rows :: proc(t: ^testing.T) {
	testing.expect_value(t, extent_check(16, 12, 16, 12), Error.None)
	testing.expect_value(t, extent_check(0, 12, 16, 12), Error.Bad_Input)
	testing.expect_value(t, extent_check(16, 0, 16, 12), Error.Bad_Input)
	testing.expect_value(t, extent_check(16385, 12, 16385, 12), Error.Bad_Input)
	testing.expect_value(t, extent_check(16, 16385, 16, 16385), Error.Bad_Input)
	testing.expect_value(t, extent_check(NS.UInteger(max(uint)), 12, 16, 12), Error.Bad_Input)
	testing.expect_value(t, extent_check(16, NS.UInteger(max(uint)), 16, 12), Error.Bad_Input)
	testing.expect_value(t, extent_check(16384, 16384, 16384, 16384), Error.None)
	testing.expect_value(t, extent_check(16, 12, 17, 12), Error.Metal)
	testing.expect_value(t, extent_check(16, 12, 16, 11), Error.Metal)
}

@(test)
native_check_rows :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	p: Painter
	if !init_ok(t, &p) {return}
	defer destroy(&p)
	st := st_of(&p)

	fresh :: proc(t: ^testing.T, fx: ^Fixture) -> (ff: Fixture_Frame, ok: bool) {
		return fixture_frame(t, fx, 16, 12, 1, 16, 12)
	}
	ff, ok := fresh(t, &fx)
	if !ok {return}
	testing.expect_value(t, native_check(st, &ff.frame), Error.None)

	// Renderer rows.
	ff.frame.renderer = nil
	testing.expect_value(t, native_check(st, &ff.frame), Error.Not_Ready)
	empty: metal.Renderer
	ff.frame.renderer = &empty
	testing.expect_value(t, native_check(st, &ff.frame), Error.Not_Ready)
	ff.frame.renderer = &fx.renderer
	// Missing command or pass.
	cmd, rpd := ff.frame.command_buffer, ff.frame.pass
	ff.frame.command_buffer = nil
	testing.expect_value(t, native_check(st, &ff.frame), Error.Bad_Input)
	ff.frame.command_buffer = cmd
	ff.frame.pass = nil
	testing.expect_value(t, native_check(st, &ff.frame), Error.Bad_Input)
	ff.frame.pass = rpd
	// Extent against metrics.
	ff.frame.metrics.pixel_w = 17
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	ff.frame.metrics.pixel_w = 16
	// Descriptor properties.
	att := rpd->colorAttachments()->object(0)
	att->setLevel(1)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	att->setLevel(0)
	att->setSlice(1)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	att->setSlice(0)
	att->setDepthPlane(1)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	att->setDepthPlane(0)
	testing.expect_value(t, native_check(st, &ff.frame), Error.None)

	other := make_texture(&fx.renderer, 16, 12, metal.PIXEL_FORMAT, {.RenderTarget})
	if !testing.expect(t, other != nil, "second texture") {return}
	defer other->release()
	att->setResolveTexture(other)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	att->setResolveTexture(nil)
	extra := rpd->colorAttachments()->object(1)
	extra->setTexture(other)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	extra->setTexture(nil)
	depth := rpd->depthAttachment()
	depth->setTexture(other)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	depth->setTexture(nil)
	stencil := rpd->stencilAttachment()
	stencil->setTexture(other)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	stencil->setTexture(nil)
	rpd->setRenderTargetWidth(8)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	rpd->setRenderTargetWidth(16)
	testing.expect_value(t, native_check(st, &ff.frame), Error.None)
	rpd->setRenderTargetWidth(0)
	rpd->setRenderTargetArrayLength(2)
	testing.expect_value(t, native_check(st, &ff.frame), Error.Metal)
	rpd->setRenderTargetArrayLength(0)
	testing.expect_value(t, native_check(st, &ff.frame), Error.None)
	fixture_drop(&ff)

	// Texture properties: wrong format and wrong usage.
	wrong_format := make_texture(&fx.renderer, 16, 12, .RGBA8Unorm, {.RenderTarget})
	if !testing.expect(t, wrong_format != nil, "RGBA texture") {return}
	defer wrong_format->release()
	ff2, ok2 := fresh(t, &fx)
	if !ok2 {return}
	ff2.frame.pass->colorAttachments()->object(0)->setTexture(wrong_format)
	testing.expect_value(t, native_check(st, &ff2.frame), Error.Metal)
	// A rejected draw acquires nothing.
	w: ui.Window
	if !commit_std(&w) {return}
	defer scene_destroy(&w)
	testing.expect_value(t, draw(&p, ff2.frame, mk_scene(&w, 1, nil)), Error.Metal)
	expect_untouched(t, &p, "wrong format")
	fixture_drop(&ff2)

	shader_only := make_texture(&fx.renderer, 16, 12, metal.PIXEL_FORMAT, {.ShaderRead})
	if !testing.expect(t, shader_only != nil, "shader-read texture") {return}
	defer shader_only->release()
	ff3, ok3 := fresh(t, &fx)
	if !ok3 {return}
	ff3.frame.pass->colorAttachments()->object(0)->setTexture(shader_only)
	testing.expect_value(t, native_check(st, &ff3.frame), Error.Metal)
	fixture_drop(&ff3)

	// Constructible texture and descriptor incompatibilities, each on a fresh frame.
	// Nil attachment-0 texture is a Bad_Input, not a Metal mismatch.
	ffn, okn := fresh(t, &fx)
	if !okn {return}
	ffn.frame.pass->colorAttachments()->object(0)->setTexture(nil)
	testing.expect_value(t, native_check(st, &ffn.frame), Error.Bad_Input)
	fixture_drop(&ffn)

	// Renderbuffer height disagreement (width is covered above).
	ffh, okh := fresh(t, &fx)
	if !okh {return}
	ffh.frame.pass->setRenderTargetHeight(8)
	testing.expect_value(t, native_check(st, &ffh.frame), Error.Metal)
	ffh.frame.pass->setRenderTargetHeight(12)
	testing.expect_value(t, native_check(st, &ffh.frame), Error.None)
	fixture_drop(&ffh)

	// Memoryless storage, multisampling and array textures. Each descriptor is rejected by
	// the property under test; a device that cannot build one fails the test rather than
	// skipping it.
	variant :: proc(t: ^testing.T, fx: ^Fixture, pst: ^State, what: string, build: proc(td: ^MTL.TextureDescriptor)) {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, 16, 12, false)
		if !testing.expectf(t, td != nil, "%s descriptor", what) {return}
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		build(td)
		tex := fx.renderer.device->newTextureWithDescriptor(td)
		if !testing.expectf(t, tex != nil, "%s texture was not constructible on this device", what) {return}
		defer tex->release()
		vff, vok := fixture_frame(t, fx, 16, 12, 1, 16, 12)
		if !vok {return}
		defer fixture_drop(&vff)
		vff.frame.pass->colorAttachments()->object(0)->setTexture(tex)
		testing.expect_value(t, native_check(pst, &vff.frame), Error.Metal)
	}
	variant(t, &fx, st, "memoryless", proc(td: ^MTL.TextureDescriptor) {td->setStorageMode(.Memoryless)})
	// Sample count 4 is the multisample count Apple GPUs construct; any count other than
	// one takes the same rejected branch.
	variant(t, &fx, st, "sampleCount=4", proc(td: ^MTL.TextureDescriptor) {
			td->setTextureType(._2DMultisample)
			td->setSampleCount(4)
		})
	variant(t, &fx, st, "2d array", proc(td: ^MTL.TextureDescriptor) {
			td->setTextureType(._2DArray)
			td->setArrayLength(2)
		})

	// A command that was already committed is not NotEnqueued.
	ff4, ok4 := fresh(t, &fx)
	if !ok4 {return}
	ff4.frame.command_buffer->commit()
	ff4.frame.command_buffer->waitUntilCompleted()
	testing.expect_value(t, native_check(st, &ff4.frame), Error.Metal)
	testing.expect_value(t, draw(&p, ff4.frame, mk_scene(&w, 1, nil)), Error.Metal)
	expect_untouched(t, &p, "committed command")
	fixture_drop(&ff4)

	// Another renderer's command buffer and queue never match this renderer.
	fx2: Fixture
	if !fixture_init(t, &fx2) {return}
	defer fixture_destroy(&fx2)
	ff5, ok5 := fixture_frame(t, &fx2, 16, 12, 1, 16, 12)
	if !ok5 {return}
	ff5.frame.renderer = &fx.renderer // renderer of fx, command of fx2
	testing.expect_value(t, native_check(st, &ff5.frame), Error.Metal)
	fixture_drop(&ff5)

	// Once bound, a different renderer is a Metal mismatch.
	testing.expect_value(t, bind_draw(st, &fx.renderer), Error.None)
	ff6, ok6 := fixture_frame(t, &fx2, 16, 12, 1, 16, 12)
	if !ok6 {return}
	testing.expect_value(t, native_check(st, &ff6.frame), Error.Metal)
	fixture_drop(&ff6)
	ff7, ok7 := fresh(t, &fx)
	if !ok7 {return}
	testing.expect_value(t, native_check(st, &ff7.frame), Error.None)
	fixture_drop(&ff7)
	unbind(st)
}
