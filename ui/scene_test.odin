#+test
package ui

// Odin tests for geometry, clips, picking, capture and focus, the frame
// transaction, ownership and effect delivery. Run: odin test ui -out:"$(bin/raven home)/ui-test"

import "core:log"
import "core:mem"
import "core:testing"

// ---- helpers --------------------------------------------------------------

T_DOWN :: int(Effect_Kind.Down)
T_MOVE :: int(Effect_Kind.Move)
T_UP :: int(Effect_Kind.Up)
T_CANCEL :: int(Effect_Kind.Cancel)
T_FOCUS :: int(Effect_Kind.Focus)
T_BLUR :: int(Effect_Kind.Blur)

P33 :: Point{3, 3}
FX_VIEWPORT :: Rect{0, 0, 6, 6}
FX_COLOR :: Color{1, 1, 1, 1}

t_nan :: proc() -> f32 {
	bits: u32 = 0x7FC00000
	return transmute(f32)bits
}

t_inf :: proc(negative: bool) -> f32 {
	bits: u32 = 0xFF800000 if negative else 0x7F800000
	return transmute(f32)bits
}

// Next representable f32 above a positive finite value.
t_next_up :: proc(x: f32) -> f32 {
	bits := transmute(u32)x
	bits += 1
	return transmute(f32)bits
}

t_bad_values :: proc() -> [3]f32 {
	return {t_nan(), t_inf(false), t_inf(true)}
}

t_set_field :: proc(r: Rect, field: int, v: f32) -> Rect {
	out := r
	switch field {
	case 0: out.left = v
	case 1: out.top = v
	case 2: out.width = v
	case 3: out.height = v
	}
	return out
}

fx_a :: proc(w: ^Window) -> Frame_Error {
	return add_target(w, 1, Rect{0, 0, 4, 4}, .Ordinary, true, FX_COLOR)
}

fx_b :: proc(w: ^Window, focusable, disjoint: bool) -> Frame_Error {
	if e := push_clip(w, Rect{2, 2, 3, 3}); e != .None {return e}
	second := Rect{0, 0, 1, 1} if disjoint else Rect{1, 1, 3, 3}
	if e := push_clip(w, second); e != .None {return e}
	if e := add_target(w, 2, Rect{1, 1, 4, 4}, .Overlay, focusable, FX_COLOR); e != .None {return e}
	if e := pop_clip(w); e != .None {return e}
	return pop_clip(w)
}

// Scene kinds 0..6 as in ui/scene.qnt, optionally with a decoration above everything.
fx_scene :: proc(w: ^Window, kind: int, decoration := true) -> Frame_Error {
	if e := begin_frame(w, FX_VIEWPORT); e != .None {return e}
	e: Frame_Error
	switch kind {
	case 0:
	case 1: if e = fx_a(w); e == .None {e = fx_b(w, true, false)}
	case 2: if e = fx_b(w, true, false); e == .None {e = fx_a(w)}
	case 3: e = fx_a(w)
	case 4: if e = fx_a(w); e == .None {e = fx_b(w, false, false)}
	case 5: if e = fx_a(w); e == .None {e = fx_b(w, true, true)}
	case 6:
		if e = fx_a(w); e == .None {
			if e = fx_b(w, true, false); e == .None {
				e = add_blocker(w, Rect{3, 3, 1, 1}, .Ordinary, Color{0, 0, 0, 0})
			}
		}
	}
	if e != .None {return e}
	if decoration {
		return add_decoration(w, FX_VIEWPORT, .Overlay, Color{0, 1, 0, 0.25})
	}
	return .None
}

fx_publish :: proc(t: ^testing.T, w: ^Window, kind: int, loc := #caller_location) -> Effects {
	testing.expect_value(t, fx_scene(w, kind), Frame_Error.None, loc = loc)
	fx, e := commit_frame(w)
	testing.expect_value(t, e, Frame_Error.None, loc = loc)
	return fx
}

expect_fx :: proc(t: ^testing.T, fx: Effects, want: ..[2]int, loc := #caller_location) {
	testing.expect_value(t, fx.count, len(want), loc = loc)
	if fx.count != len(want) {return}
	for i in 0 ..< fx.count {
		testing.expect_value(t, int(fx.items[i].kind), want[i][0], loc = loc)
		testing.expect_value(t, int(fx.items[i].id), want[i][1], loc = loc)
	}
}

// Expected winner, written from the geometry sets and the paint order only.
expected_hit :: proc(kind: int, c: f32) -> ID {
	in_view := c >= 0 && c <= 6
	in_a := in_view && c >= 0 && c < 4
	in_b := in_view && c >= 2 && c <= 4
	in_x := in_view && c >= 3 && c < 4
	switch kind {
	case 0:
		return 0
	case 3, 5:
		return 1 if in_a else 0
	case 2:
		if in_a {return 1}
		return 2 if in_b else 0
	case 6:
		if in_x {return 0}
		if in_b {return 2}
		return 1 if in_a else 0
	case:
		if in_b {return 2}
		return 1 if in_a else 0
	}
}

// Window with B captured and focused: scene AB, press at (3,3).
fx_pressed_b :: proc(t: ^testing.T, w: ^Window) {
	window_init(w)
	fx_publish(t, w, 1)
	expect_fx(t, input_down(w, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
}

// ---- geometry -------------------------------------------------------------

@(test)
test_rect_rejects_nonfinite_and_negative :: proc(t: ^testing.T) {
	for field in 0 ..< 4 {
		for v in t_bad_values() {
			r := t_set_field(Rect{0, 0, 1, 1}, field, v)
			testing.expect(t, !rect_valid(r))
			testing.expect(t, !rect_contains(r, Point{0, 0}))
			testing.expect(t, !overlay_contains(r, Point{0, 0}))
			testing.expect(t, !viewport_valid(r))
		}
	}
	testing.expect(t, !rect_valid(Rect{0, 0, -1, 1}))
	testing.expect(t, !rect_valid(Rect{0, 0, 1, -1}))
	testing.expect(t, !overlay_contains(Rect{0, 0, -1, 1}, Point{0, 0}))
	testing.expect(t, rect_valid(Rect{-5, -5, 0, 0}))
}

@(test)
test_nonfinite_points_always_miss :: proc(t: ^testing.T) {
	r := Rect{-1, -1, 10, 10}
	for axis in 0 ..< 2 {
		for v in t_bad_values() {
			p := Point{1, 1}
			p[axis] = v
			testing.expect(t, !rect_contains(r, p))
			testing.expect(t, !overlay_contains(r, p))
		}
	}
}

@(test)
test_ordinary_and_overlay_edges :: proc(t: ^testing.T) {
	r := Rect{0, 0, 4, 4}
	testing.expect(t, rect_contains(r, Point{0, 0}))
	testing.expect(t, rect_contains(r, Point{3.9, 3.9}))
	testing.expect(t, !rect_contains(r, Point{4, 2}))
	testing.expect(t, !rect_contains(r, Point{2, 4}))
	testing.expect(t, overlay_contains(r, Point{4, 4}))
	testing.expect(t, overlay_contains(r, Point{0, 0}))
	testing.expect(t, !overlay_contains(r, Point{t_next_up(4), 2}))
	testing.expect(t, !overlay_contains(r, Point{-0.001, 2}))
}

@(test)
test_fractional_f32_endpoints :: proc(t: ^testing.T) {
	r := Rect{0.1, 0.2, 0.2, 0.1}
	right := r.left + r.width // f32 sum, as Bukko computes it
	bottom := r.top + r.height
	testing.expect(t, overlay_contains(r, Point{right, bottom}))
	testing.expect(t, !overlay_contains(r, Point{t_next_up(right), bottom}))
	testing.expect(t, !rect_contains(r, Point{right, r.top}))
	testing.expect(t, rect_contains(r, Point{r.left, r.top}))
}

@(test)
test_overflowed_maximum :: proc(t: ^testing.T) {
	r := Rect{3e38, 0, 3e38, 1}
	b, ok := rect_bounds(r)
	testing.expect(t, ok)
	testing.expect(t, b.x1 > F32_MAX) // overflowed to +Inf
	// Every finite coordinate at or above the minimum passes the upper test.
	testing.expect(t, overlay_contains(r, Point{F32_MAX, 0.5}))
	testing.expect(t, overlay_contains(r, Point{3e38, 0.5}))
	testing.expect(t, !overlay_contains(r, Point{2.9e38, 0.5}))
	// Ordinary bounds compare directly against the computed (infinite) maximum.
	testing.expect(t, rect_contains(r, Point{F32_MAX, 0.5}))
}

@(test)
test_viewport_must_be_representable :: proc(t: ^testing.T) {
	testing.expect(t, viewport_valid(Rect{0, 0, 6, 6}))
	testing.expect(t, viewport_valid(Rect{-4, -4, 10, 10}))
	testing.expect(t, !viewport_valid(Rect{3e38, 0, 3e38, 1})) // right edge overflows
	testing.expect(t, !viewport_valid(Rect{0, 3e38, 1, 3e38})) // bottom edge overflows
	w: Window
	window_init(&w)
	defer window_close(&w)
	testing.expect_value(t, begin_frame(&w, Rect{3e38, 0, 3e38, 1}), Frame_Error.Invalid_Viewport)
	testing.expect(t, !w.building)
	testing.expect_value(t, add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR), Frame_Error.Not_Building)
}

@(test)
test_raster_bounds_are_exact :: proc(t: ^testing.T) {
	root, _ := clip_from_viewport(FX_VIEWPORT)
	c := clip_intersect(root, Rect{1, 1, 2, 2})
	out, ok := raster_bounds(Rect{0, 0, 4, 4}, c)
	testing.expect(t, ok)
	testing.expect_value(t, out, Rect{1, 1, 2, 2}) // no one-pixel expansion
	_, line := raster_bounds(Rect{2, 0, 0, 4}, root)
	testing.expect(t, !line) // zero-area fills draw nothing
	_, far := raster_bounds(Rect{3e38, 0, 3e38, 1}, root)
	testing.expect(t, !far)
	_, gone := raster_bounds(Rect{0, 0, 4, 4}, EMPTY_CLIP)
	testing.expect(t, !gone)
}

// Hand-built clips are not validated like window clips; the result must still
// be a finite rect.
@(test)
test_raster_bounds_reject_nonfinite_results :: proc(t: ^testing.T) {
	inf := t_inf(false)
	overflowed := Rect{3e38, 0, 3e38, 1} // maximum x overflows to +Inf
	_, ok := raster_bounds(overflowed, Clip{b = Bounds{0, 0, inf, 10}})
	testing.expect(t, !ok) // width would be +Inf
	_, ok = raster_bounds(Rect{0, 3e38, 1, 3e38}, Clip{b = Bounds{0, 0, 10, inf}})
	testing.expect(t, !ok) // height would be +Inf
	_, ok = raster_bounds(Rect{0, 0, 4, 4}, Clip{b = Bounds{t_nan(), 0, 10, 10}})
	testing.expect(t, !ok)
	out, fine := raster_bounds(Rect{1, 1, 2, 2}, Clip{b = Bounds{0, 0, 10, 10}})
	testing.expect(t, fine)
	testing.expect_value(t, out, Rect{1, 1, 2, 2})
}

// ---- clips and picking ----------------------------------------------------

@(test)
test_clip_snapshots_after_nested_pops :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	testing.expect_value(t, push_clip(&w, Rect{1, 1, 4, 4}), Frame_Error.None)
	add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR)
	testing.expect_value(t, push_clip(&w, Rect{2, 2, 1, 1}), Frame_Error.None)
	add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR)
	testing.expect_value(t, pop_clip(&w), Frame_Error.None)
	add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR)
	testing.expect_value(t, pop_clip(&w), Frame_Error.None)
	add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.None)
	cmds := window_commands(&w)
	testing.expect_value(t, len(cmds), 4)
	testing.expect_value(t, cmds[0].clip, Clip{b = Bounds{1, 1, 5, 5}})
	testing.expect_value(t, cmds[1].clip, Clip{b = Bounds{2, 2, 3, 3}})
	testing.expect_value(t, cmds[2].clip, cmds[0].clip) // pop restores exactly
	testing.expect_value(t, cmds[3].clip, Clip{b = Bounds{0, 0, 6, 6}})
}

@(test)
test_touching_disjoint_and_empty_clips :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	big := Rect{0, 0, 6, 6}
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	push_clip(&w, Rect{1, 1, 4, 4}) // [1,5]
	push_clip(&w, Rect{0, 0, 1, 1}) // touches at 1: nonempty zero-size
	add_target(&w, 1, big, .Overlay, true, FX_COLOR)
	add_target(&w, 2, big, .Ordinary, true, FX_COLOR)
	pop_clip(&w)
	push_clip(&w, Rect{1, 1, 1, 1}) // [1,2]
	push_clip(&w, Rect{3, 3, 1, 1}) // disjoint: empty
	add_target(&w, 3, big, .Overlay, true, FX_COLOR)
	push_clip(&w, big) // empty stays empty until popped
	add_target(&w, 4, big, .Overlay, true, FX_COLOR)
	pop_clip(&w)
	pop_clip(&w)
	pop_clip(&w)
	add_target(&w, 5, big, .Overlay, true, FX_COLOR)
	pop_clip(&w)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.None)
	cmds := window_commands(&w)
	testing.expect_value(t, len(cmds), 5)
	testing.expect(t, !cmds[0].clip.empty)
	testing.expect_value(t, cmds[0].clip.b, Bounds{1, 1, 1, 1})
	testing.expect(t, command_contains(cmds[0], Point{1, 1})) // closed line wins
	testing.expect(t, !command_contains(cmds[1], Point{1, 1})) // half-open [1,1) is empty
	testing.expect(t, cmds[2].clip.empty && cmds[3].clip.empty)
	testing.expect(t, !command_contains(cmds[2], P33) && !command_contains(cmds[3], P33))
	testing.expect_value(t, cmds[4].clip.b, Bounds{1, 1, 5, 5})
	pk := scene_pick(cmds[:2], Point{1, 1})
	testing.expect_value(t, pk.id, ID(1))
	testing.expect_value(t, pk.kind, Pick_Kind.Target)
	// Disjoint targets stay registered even though nothing can hit them.
	testing.expect_value(t, scene_pick(cmds[2:4], P33).kind, Pick_Kind.Miss)
}

@(test)
test_pick_order_decoration_and_blockers :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 6)
	// Transparent blocker over (3,3): picks Blocker with ID 0 and hides B and A.
	pk := window_pick(&w, P33)
	testing.expect_value(t, pk.kind, Pick_Kind.Blocker)
	testing.expect_value(t, pk.id, ID(0))
	// The decoration above everything never wins.
	testing.expect_value(t, window_pick(&w, Point{2, 2}).id, ID(2))
	fx_publish(t, &w, 2)
	testing.expect_value(t, window_pick(&w, Point{2, 2}).id, ID(1)) // later target wins
	testing.expect_value(t, window_pick(&w, Point{4, 4}).id, ID(2)) // A is half-open at 4
}

@(test)
test_fixture_matrix_matches_independent_sets :: proc(t: ^testing.T) {
	coords := [7]f32{0, 1, 2, 3, 4, 5, 7}
	for kind in 0 ..< 7 {
		with_deco, bare: Window
		window_init(&with_deco)
		window_init(&bare)
		testing.expect_value(t, fx_scene(&with_deco, kind, true), Frame_Error.None)
		commit_frame(&with_deco)
		testing.expect_value(t, fx_scene(&bare, kind, false), Frame_Error.None)
		commit_frame(&bare)
		for c in coords {
			p := Point{c, c}
			want := expected_hit(kind, c)
			testing.expect_value(t, window_pick(&with_deco, p).id, want)
			// Adding decoration leaves the winner unchanged.
			testing.expect_value(t, window_pick(&bare, p).id, want)
		}
		window_close(&with_deco)
		window_close(&bare)
	}
}

@(test)
test_shared_edges_zero_sizes_and_negative_origins :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	begin_frame(&w, Rect{-4, -4, 10, 10})
	add_target(&w, 1, Rect{0, 0, 2, 2}, .Ordinary, true, FX_COLOR)
	add_target(&w, 2, Rect{2, 0, 2, 2}, .Ordinary, true, FX_COLOR)
	add_target(&w, 3, Rect{2, 3, 0, 1}, .Overlay, true, FX_COLOR) // closed vertical line
	add_target(&w, 4, Rect{5, 3, 0, 1}, .Ordinary, true, FX_COLOR) // zero-size ordinary: nothing
	add_target(&w, 5, Rect{-3, -3, 2, 2}, .Ordinary, true, FX_COLOR)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.None)
	testing.expect_value(t, window_pick(&w, Point{1, 1}).id, ID(1))
	testing.expect_value(t, window_pick(&w, Point{2, 1}).id, ID(2)) // shared edge: later rect
	testing.expect_value(t, window_pick(&w, Point{2, 3.5}).id, ID(3))
	testing.expect_value(t, window_pick(&w, Point{2.5, 3.5}).id, ID(0))
	testing.expect_value(t, window_pick(&w, Point{5, 3.5}).id, ID(0))
	testing.expect_value(t, window_pick(&w, Point{-3, -3}).id, ID(5))
	testing.expect_value(t, window_pick(&w, Point{-1.5, -1.5}).id, ID(5))
	testing.expect_value(t, window_pick(&w, Point{-1, -1}).id, ID(0)) // half-open maximum
	// Overlay rects sharing an edge: the later one wins at the shared coordinate.
	begin_frame(&w, FX_VIEWPORT)
	add_target(&w, 7, Rect{2, 0, 2, 2}, .Overlay, true, FX_COLOR)
	add_target(&w, 6, Rect{0, 0, 2, 2}, .Overlay, true, FX_COLOR)
	commit_frame(&w)
	testing.expect_value(t, window_pick(&w, Point{2, 1}).id, ID(6))
}

@(test)
test_builder_rejects_nonfinite_geometry_in_every_field :: proc(t: ^testing.T) {
	for field in 0 ..< 4 {
		for v in t_bad_values() {
			bad := t_set_field(Rect{0, 0, 1, 1}, field, v)
			w: Window
			window_init(&w)
			fx_publish(t, &w, 3)
			before := len(window_commands(&w))

			testing.expect_value(t, begin_frame(&w, bad), Frame_Error.Invalid_Viewport)

			testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
			testing.expect_value(t, add_target(&w, 9, bad, .Overlay, true, FX_COLOR), Frame_Error.Invalid_Rect)
			_, e := commit_frame(&w)
			testing.expect_value(t, e, Frame_Error.Invalid_Rect)

			testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
			testing.expect_value(t, push_clip(&w, bad), Frame_Error.Invalid_Rect)
			// A failed push never silently drops the clip: later work is refused.
			testing.expect_value(t, add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR), Frame_Error.Invalid_Rect)
			_, e = commit_frame(&w)
			testing.expect_value(t, e, Frame_Error.Invalid_Rect)

			testing.expect_value(t, len(window_commands(&w)), before)
			window_close(&w)
		}
	}
}

@(test)
test_negative_sizes_are_rejected :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	begin_frame(&w, FX_VIEWPORT)
	testing.expect_value(t, add_target(&w, 1, Rect{0, 0, -1, 1}, .Overlay, true, FX_COLOR), Frame_Error.Invalid_Rect)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Invalid_Rect)
	begin_frame(&w, FX_VIEWPORT)
	testing.expect_value(t, push_clip(&w, Rect{0, 0, 1, -1}), Frame_Error.Invalid_Rect)
	abort_frame(&w)
	testing.expect_value(t, len(window_commands(&w)), 0)
}

// ---- builder errors, rollback and ownership -------------------------------

@(test)
test_builder_error_matrix_and_rollback :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	testing.expect_value(t, add_decoration(&w, FX_VIEWPORT, .Overlay, FX_COLOR), Frame_Error.Not_Building)
	testing.expect_value(t, pop_clip(&w), Frame_Error.Not_Building)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Not_Building)

	// Start from a live press so rollback can be checked against input state.
	window_close(&w)
	fx_pressed_b(t, &w)
	committed := len(window_commands(&w))

	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.Already_Building) // one builder
	testing.expect_value(t, pop_clip(&w), Frame_Error.Clip_Underflow) // the root cannot be popped
	testing.expect_value(t, add_target(&w, 1, FX_VIEWPORT, .Overlay, true, FX_COLOR), Frame_Error.Clip_Underflow)
	fx, ce := commit_frame(&w)
	testing.expect_value(t, ce, Frame_Error.Clip_Underflow)
	expect_fx(t, fx)
	testing.expect_value(t, len(window_commands(&w)), committed)
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))

	// Unfinished clips.
	begin_frame(&w, FX_VIEWPORT)
	push_clip(&w, Rect{1, 1, 1, 1})
	_, ce = commit_frame(&w)
	testing.expect_value(t, ce, Frame_Error.Unbalanced_Clips)

	// Duplicate and missing IDs.
	begin_frame(&w, FX_VIEWPORT)
	testing.expect_value(t, add_target(&w, 4, FX_VIEWPORT, .Overlay, true, FX_COLOR), Frame_Error.None)
	testing.expect_value(t, add_target(&w, 4, FX_VIEWPORT, .Overlay, true, FX_COLOR), Frame_Error.Duplicate_Id)
	_, ce = commit_frame(&w)
	testing.expect_value(t, ce, Frame_Error.Duplicate_Id)
	begin_frame(&w, FX_VIEWPORT)
	testing.expect_value(t, add_target(&w, NO_ID, FX_VIEWPORT, .Overlay, true, FX_COLOR), Frame_Error.Missing_Id)
	_, ce = commit_frame(&w)
	testing.expect_value(t, ce, Frame_Error.Missing_Id)

	// Rollback left everything alone, and a rebuild succeeds.
	testing.expect_value(t, len(window_commands(&w)), committed)
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))
	expect_fx(t, fx_publish(t, &w, 1))
	testing.expect_value(t, window_capture(&w), ID(2))
}

@(test)
test_abort_retains_capacity :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 1)
	testing.expect_value(t, fx_scene(&w, 2), Frame_Error.None)
	stage := 1 - w.committed
	testing.expect(t, cap(w.buffers[stage].commands) > 0)
	abort_frame(&w)
	testing.expect_value(t, len(w.buffers[stage].commands), 0)
	testing.expect(t, cap(w.buffers[stage].commands) > 0)
	testing.expect(t, !w.building)
}

@(test)
test_growth_with_many_targets :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	begin_frame(&w, Rect{0, 0, 1000, 10})
	for i in 0 ..< 300 {
		testing.expect_value(t, add_target(&w, ID(i + 1), Rect{f32(i), 0, 1, 1}, .Ordinary, true, FX_COLOR), Frame_Error.None)
	}
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.None)
	testing.expect_value(t, len(window_commands(&w)), 300)
	testing.expect_value(t, window_pick(&w, Point{150.5, 0.5}).id, ID(151))
}

Fail_Alloc :: struct {
	backing: mem.Allocator,
	budget:  int,
}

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
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.budget <= 0 {
			return nil, .Out_Of_Memory
		}
		f.budget -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_allocation_failure_rolls_back_at_every_point :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	backing := mem.tracking_allocator(&track)

	completed := false
	for budget in 0 ..< 64 {
		fa := Fail_Alloc {
			backing = backing,
			budget  = budget,
		}
		w: Window
		window_init(&w, mem.Allocator{procedure = fail_alloc_proc, data = &fa})
		build := fx_scene(&w, 2)
		commit := Frame_Error.None
		if build == .None {
			_, commit = commit_frame(&w)
		}
		if build != .None || commit != .None {
			testing.expect_value(t, len(window_commands(&w)), 0) // nothing published
			testing.expect_value(t, window_capture(&w), ID(0))
			if build != .None {
				testing.expect_value(t, build, Frame_Error.Allocation_Failed)
				abort_frame(&w)
			}
			testing.expect(t, !w.building)
			fa.budget = 1 << 20
			testing.expect_value(t, fx_scene(&w, 2), Frame_Error.None) // rebuild after failure
			_, again := commit_frame(&w)
			testing.expect_value(t, again, Frame_Error.None)
			testing.expect_value(t, len(window_commands(&w)), 3)
		} else {
			completed = true
		}
		window_close(&w)
		if completed {break}
	}
	testing.expect(t, completed)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_failed_commit_keeps_committed_scene_under_allocation_failure :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fa := Fail_Alloc {
		backing = mem.tracking_allocator(&track),
		budget  = 1 << 20,
	}
	w: Window
	window_init(&w, mem.Allocator{procedure = fail_alloc_proc, data = &fa})
	fx_publish(t, &w, 1)
	fx_publish(t, &w, 1) // both buffers now hold capacity, so begin_frame needs no allocation
	expect_fx(t, input_down(&w, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
	fa.budget = 0 // growth of staging during the build now fails
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	failed := false
	for i in 0 ..< 40 {
		if add_target(&w, ID(100 + i), Rect{0, 0, 1, 1}, .Overlay, true, FX_COLOR) != .None {
			failed = true
			break
		}
	}
	testing.expect(t, failed) // the failure must really occur mid-build
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Allocation_Failed)
	testing.expect(t, !w.building) // failed commit discards staging
	testing.expect_value(t, len(window_commands(&w)), 3) // scene AB plus decoration, unchanged
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))
	window_close(&w)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_teardown_frees_both_buffers_and_zeroes_owner :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))
	fx_publish(t, &w, 1)
	fx_publish(t, &w, 2) // both buffers now hold storage
	testing.expect(t, len(track.allocation_map) > 0)
	fx_scene(&w, 3) // an unfinished build is released too
	window_close(&w)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	testing.expect(t, !w.initialized)
	testing.expect_value(t, cap(w.buffers[0].commands), 0)
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.Not_Initialized)
	expect_fx(t, input_down(&w, P33))
	window_close(&w) // idempotent
}

@(test)
test_two_windows_with_equal_ids_are_isolated :: proc(t: ^testing.T) {
	a, b: Window
	window_init(&a)
	window_init(&b)
	defer window_close(&a)
	defer window_close(&b)
	fx_publish(t, &a, 1)
	fx_publish(t, &b, 3)
	expect_fx(t, input_down(&a, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
	expect_fx(t, input_down(&b, P33), [2]int{T_FOCUS, 1}, [2]int{T_DOWN, 1})
	expect_fx(t, request_focus(&a, 1), [2]int{T_BLUR, 2}, [2]int{T_FOCUS, 1})
	testing.expect_value(t, window_focus(&b), ID(1))
	testing.expect_value(t, window_capture(&a), ID(2))
	testing.expect_value(t, window_capture(&b), ID(1))
	// Removing ID 1 in b leaves a's ID 1 untouched.
	expect_fx(t, fx_publish(t, &b, 0), [2]int{T_CANCEL, 1}, [2]int{T_BLUR, 1})
	testing.expect_value(t, window_focus(&a), ID(1))
	testing.expect_value(t, window_capture(&a), ID(2))
}

@(test)
test_id_allocation_is_unique_and_exhaustible :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	seen: [8]ID
	for i in 0 ..< len(seen) {
		id, ok := window_allocate_id(&w)
		testing.expect(t, ok && id != NO_ID)
		for j in 0 ..< i {
			testing.expect(t, seen[j] != id)
		}
		seen[i] = id
	}
	w.next_id = max(ID)
	last, ok := window_allocate_id(&w)
	testing.expect(t, ok)
	testing.expect_value(t, last, max(ID))
	_, ok = window_allocate_id(&w)
	testing.expect(t, !ok) // exhaustion is an allocation failure
}

// ---- input transitions ----------------------------------------------------

@(test)
test_press_b_reorder_move_outside_release_over_a :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))
	expect_fx(t, fx_publish(t, &w, 2)) // reorder to BA: B stays registered
	testing.expect_value(t, window_pick(&w, P33).id, ID(1)) // A now wins under the pointer
	fx := input_move(&w, Point{7, 7})
	expect_fx(t, fx, [2]int{T_MOVE, 2})
	testing.expect(t, fx.items[0].positional && fx.items[0].point == Point{7, 7})
	expect_fx(t, input_up(&w, Point{1, 1}), [2]int{T_UP, 2}) // only B's Up
	testing.expect_value(t, window_capture(&w), ID(0))
	testing.expect_value(t, window_focus(&w), ID(2)) // retained
	testing.expect_value(t, window_pick(&w, Point{1, 1}).id, ID(1))
}

@(test)
test_removal_cancels_capture_and_blurs_with_old_ids :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, fx_publish(t, &w, 3), [2]int{T_CANCEL, 2}, [2]int{T_BLUR, 2})
	testing.expect_value(t, window_capture(&w), ID(0))
	testing.expect_value(t, window_focus(&w), ID(0))
	expect_fx(t, input_up(&w, P33)) // late Up cannot activate the removed target
}

@(test)
test_fully_clipped_target_stays_registered :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, fx_publish(t, &w, 5)) // B is clipped away, not removed
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))
	testing.expect_value(t, window_pick(&w, P33).id, ID(1))
	expect_fx(t, input_move(&w, P33), [2]int{T_MOVE, 2}) // capture still routes to B
	expect_fx(t, input_up(&w, P33), [2]int{T_UP, 2})
	expect_fx(t, request_focus(&w, 2)) // already focused: unchanged focus emits nothing
}

@(test)
test_duplicate_down_repeated_cancel_late_up :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, input_down(&w, Point{1, 1})) // duplicate press ignored, no focus change
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(2))
	expect_fx(t, input_cancel(&w), [2]int{T_CANCEL, 2})
	expect_fx(t, input_cancel(&w)) // once only
	testing.expect_value(t, window_focus(&w), ID(2)) // cancel keeps focus
	expect_fx(t, input_up(&w, Point{1, 1})) // a later Up cannot activate it
}

@(test)
test_nonfinite_events :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	// Nonfinite Down and Move are ignored entirely.
	for v in t_bad_values() {
		expect_fx(t, input_move(&w, Point{v, 1}))
		expect_fx(t, input_down(&w, Point{1, v}))
	}
	testing.expect_value(t, window_capture(&w), ID(2))
	// Nonfinite Up becomes Cancel, so capture cannot stick.
	expect_fx(t, input_up(&w, Point{t_nan(), 1}), [2]int{T_CANCEL, 2})
	testing.expect_value(t, window_capture(&w), ID(0))
	testing.expect_value(t, window_focus(&w), ID(2))
	expect_fx(t, input_up(&w, Point{t_nan(), 1})) // orphan
	// An ignored nonfinite Down on a fresh window changes nothing, not even focus.
	expect_fx(t, input_down(&w, Point{t_inf(false), 1}))
	testing.expect_value(t, window_focus(&w), ID(2))
}

@(test)
test_down_on_miss_blocker_or_nonfocusable_clears_focus :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 6)
	expect_fx(t, request_focus(&w, 2), [2]int{T_FOCUS, 2})
	// Blocker over (3,3): focus clears, no Down, nothing captured.
	expect_fx(t, input_down(&w, P33), [2]int{T_BLUR, 2})
	testing.expect_value(t, window_capture(&w), ID(0))
	expect_fx(t, request_focus(&w, 1), [2]int{T_FOCUS, 1})
	// A plain miss clears focus too.
	expect_fx(t, input_down(&w, Point{7, 7}), [2]int{T_BLUR, 1})
	testing.expect_value(t, window_capture(&w), ID(0))
	// Down on a nonfocusable target: focus becomes 0, capture moves to the target.
	fx_publish(t, &w, 4)
	expect_fx(t, request_focus(&w, 1), [2]int{T_FOCUS, 1})
	expect_fx(t, input_down(&w, P33), [2]int{T_BLUR, 1}, [2]int{T_DOWN, 2})
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(0))
}

@(test)
test_focus_requests :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 4)
	expect_fx(t, request_focus(&w, 3)) // unregistered
	expect_fx(t, request_focus(&w, 2)) // registered but not focusable
	expect_fx(t, request_focus(&w, 1), [2]int{T_FOCUS, 1})
	expect_fx(t, request_focus(&w, 1)) // unchanged
	expect_fx(t, request_focus(&w, 0), [2]int{T_BLUR, 1})
	expect_fx(t, request_focus(&w, 0))
}

@(test)
test_focus_transfer_during_capture_leaves_capture :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, request_focus(&w, 1), [2]int{T_BLUR, 2}, [2]int{T_FOCUS, 1})
	testing.expect_value(t, window_capture(&w), ID(2))
	expect_fx(t, input_up(&w, P33), [2]int{T_UP, 2})
	testing.expect_value(t, window_focus(&w), ID(1)) // no automatic transfer to the new hit
}

@(test)
test_loss_of_focusability_blurs_but_keeps_capture :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, fx_publish(t, &w, 4), [2]int{T_BLUR, 2}) // B registered, no longer focusable
	testing.expect_value(t, window_capture(&w), ID(2))
	testing.expect_value(t, window_focus(&w), ID(0))
	expect_fx(t, input_up(&w, P33), [2]int{T_UP, 2})
}

@(test)
test_deactivate_with_different_owners :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	expect_fx(t, request_focus(&w, 1), [2]int{T_BLUR, 2}, [2]int{T_FOCUS, 1}) // C = B, F = A
	expect_fx(t, deactivate(&w), [2]int{T_CANCEL, 2}, [2]int{T_BLUR, 1}) // cancel first, then blur
	testing.expect_value(t, window_capture(&w), ID(0))
	testing.expect_value(t, window_focus(&w), ID(0))
	// Input is suppressed until reactivated.
	expect_fx(t, input_down(&w, P33))
	testing.expect_value(t, window_capture(&w), ID(0))
	activate(&w)
	expect_fx(t, input_down(&w, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
	expect_fx(t, deactivate(&w), [2]int{T_CANCEL, 2}, [2]int{T_BLUR, 2})
	expect_fx(t, deactivate(&w)) // nothing left to clear
}

// ---- delivery and close ---------------------------------------------------

Recorder :: struct {
	t:         ^testing.T,
	seen:      [16]Effect,
	count:     int,
	reenter:   bool, // issue reentrant changes on the first Cancel
	build:     bool, // build and commit a frame from inside the sink
	commit_rc: Frame_Error,
}

record_sink :: proc(user: rawptr, w: ^Window, e: Effect) {
	r := (^Recorder)(user)
	if r.count < len(r.seen) {
		r.seen[r.count] = e
		r.count += 1
	}
	if r.reenter && e.kind == .Cancel {
		r.reenter = false
		// Reentrant changes wait until delivery finishes.
		expect_fx(r.t, request_focus(w, 1))
		expect_fx(r.t, input_down(w, Point{1, 1}))
		testing.expect_value(r.t, window_focus(w), ID(0))
		testing.expect_value(r.t, window_capture(w), ID(0))
	}
	if r.build {
		r.build = false
		testing.expect_value(r.t, fx_scene(w, 1), Frame_Error.None)
		_, r.commit_rc = commit_frame(w)
	}
}

@(test)
test_reentrant_changes_are_deferred_in_order :: proc(t: ^testing.T) {
	w: Window
	fx_pressed_b(t, &w)
	defer window_close(&w)
	rec := Recorder {
		t       = t,
		reenter = true,
	}
	fx := fx_publish(t, &w, 3) // Cancel(2), Blur(2) name IDs that are gone
	deliver(&w, fx, record_sink, &rec)
	kinds := [4]Effect_Kind{.Cancel, .Blur, .Focus, .Down}
	ids := [4]ID{2, 2, 1, 1}
	testing.expect_value(t, rec.count, 4)
	for i in 0 ..< min(rec.count, 4) {
		testing.expect_value(t, rec.seen[i].kind, kinds[i])
		testing.expect_value(t, rec.seen[i].id, ids[i])
	}
	testing.expect_value(t, window_capture(&w), ID(1))
	testing.expect_value(t, window_focus(&w), ID(1))
	testing.expect_value(t, w.pending_count, 0)
	testing.expect(t, !w.delivering)
}

@(test)
test_commit_from_sink_is_deferred :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 3)
	expect_fx(t, request_focus(&w, 1), [2]int{T_FOCUS, 1})
	rec := Recorder {
		t     = t,
		build = true,
	}
	deliver(&w, deactivate(&w), record_sink, &rec)
	testing.expect_value(t, rec.commit_rc, Frame_Error.Deferred)
	testing.expect_value(t, w.deferred_error, Frame_Error.None)
	testing.expect_value(t, len(window_commands(&w)), 3) // scene AB plus decoration
	testing.expect_value(t, window_pick(&w, P33).id, ID(2))
}

@(test)
test_close_delivers_effects_then_releases :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))
	fx_publish(t, &w, 1)
	expect_fx(t, input_down(&w, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
	rec := Recorder {
		t = t,
	}
	window_close(&w, record_sink, &rec)
	testing.expect_value(t, rec.count, 2)
	testing.expect_value(t, rec.seen[0].kind, Effect_Kind.Cancel)
	testing.expect_value(t, rec.seen[0].id, ID(2))
	testing.expect_value(t, rec.seen[1].kind, Effect_Kind.Blur)
	testing.expect_value(t, rec.seen[1].id, ID(2))
	testing.expect(t, !w.initialized)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// ---- close and queue saturation corrections ---------------------------------

Saturation :: struct {
	t:             ^testing.T,
	armed:         bool,
	close:         bool, // ask for window_close once the queue is full
	build:         bool, // stage a frame and commit it once the queue is full
	commit_rc:     Frame_Error,
	building_left: bool,
	last:          Effect,
	count:         int,
}

saturating_sink :: proc(user: rawptr, w: ^Window, e: Effect) {
	s := (^Saturation)(user)
	s.last = e
	s.count += 1
	if !s.armed {
		return
	}
	s.armed = false
	for _ in 0 ..< PENDING_CAP {
		request_focus(w, 1) // fills the queue exactly
	}
	testing.expect_value(s.t, w.pending_count, PENDING_CAP)
	if s.build {
		testing.expect_value(s.t, fx_scene(w, 3), Frame_Error.None)
		_, s.commit_rc = commit_frame(w)
		s.building_left = w.building
	}
	if s.close {
		window_close(w)
	}
}

@(test)
test_saturated_queue_reports_failed_deferred_commit :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 1)
	fx := request_focus(&w, 1)
	s := Saturation {
		t     = t,
		armed = true,
		build = true,
	}
	deliver(&w, fx, saturating_sink, &s)
	testing.expect_value(t, s.commit_rc, Frame_Error.Queue_Full) // not Deferred
	testing.expect(t, !s.building_left) // staging discarded
	testing.expect_value(t, w.deferred_error, Frame_Error.Queue_Full)
	testing.expect_value(t, w.pending_dropped, 1)
	testing.expect_value(t, len(window_commands(&w)), 3) // committed scene untouched
	testing.expect_value(t, window_focus(&w), ID(1))
	// The window is usable again: a normal build and commit succeed.
	_ = fx_publish(t, &w, 3)
	testing.expect_value(t, len(window_commands(&w)), 2)
}

@(test)
test_close_is_guaranteed_when_queue_is_saturated :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))
	fx_publish(t, &w, 1)
	fx := input_down(&w, P33) // Focus(2), Down(2)
	s := Saturation {
		t     = t,
		armed = true,
		close = true,
	}
	deliver(&w, fx, saturating_sink, &s)
	testing.expect(t, !w.initialized) // closed although the queue was full
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	// Earlier queued changes ran first, then deactivation: Blur(2) Focus(1) then Cancel(2) Blur(1).
	testing.expect_value(t, s.last.kind, Effect_Kind.Blur)
	testing.expect_value(t, s.last.id, ID(1))
	// A closed window fails closed.
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.Not_Initialized)
}

Closing_Probe :: struct {
	t:          ^testing.T,
	request:    bool, // call window_close from the sink (deliver path)
	armed:      bool,
	begin_rc:   Frame_Error,
	push_rc:    Frame_Error,
	add_rc:     Frame_Error,
	commit_rc:  Frame_Error,
	building:   bool,
}

closing_sink :: proc(user: rawptr, w: ^Window, e: Effect) {
	p := (^Closing_Probe)(user)
	if !p.armed {
		return
	}
	p.armed = false
	if p.request {
		window_close(w)
	}
	p.begin_rc = begin_frame(w, FX_VIEWPORT)
	p.push_rc = push_clip(w, Rect{0, 0, 1, 1})
	p.add_rc = add_target(w, 50, Rect{0, 0, 1, 1}, .Overlay, true, FX_COLOR)
	_, p.commit_rc = commit_frame(w)
	p.building = w.building
}

@(test)
test_builders_are_rejected_while_close_delivers :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))
	fx_publish(t, &w, 1)
	expect_fx(t, input_down(&w, P33), [2]int{T_FOCUS, 2}, [2]int{T_DOWN, 2})
	p := Closing_Probe {
		t     = t,
		armed = true,
	}
	window_close(&w, closing_sink, &p) // sink sees Cancel(2) while close_after is set
	testing.expect_value(t, p.begin_rc, Frame_Error.Not_Initialized)
	testing.expect_value(t, p.push_rc, Frame_Error.Not_Initialized)
	testing.expect_value(t, p.add_rc, Frame_Error.Not_Initialized)
	testing.expect_value(t, p.commit_rc, Frame_Error.Not_Initialized)
	testing.expect(t, !p.building)
	testing.expect(t, !w.initialized)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_open_builder_is_discarded_when_close_is_requested_from_sink :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))
	fx_publish(t, &w, 1)
	expect_fx(t, request_focus(&w, 1), [2]int{T_FOCUS, 1})
	// A builder was already open when the close request arrives from a sink.
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	testing.expect_value(t, add_target(&w, 9, Rect{0, 0, 1, 1}, .Overlay, true, FX_COLOR), Frame_Error.None)
	p := Closing_Probe {
		t       = t,
		armed   = true,
		request = true,
	}
	deliver(&w, deactivate(&w), closing_sink, &p) // Blur(1) reaches the sink
	testing.expect_value(t, p.begin_rc, Frame_Error.Not_Initialized)
	testing.expect_value(t, p.add_rc, Frame_Error.Not_Initialized) // open builder rejects too
	testing.expect_value(t, p.commit_rc, Frame_Error.Not_Initialized) // and never publishes
	testing.expect(t, !p.building) // staging discarded
	testing.expect(t, !w.initialized)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ---- deferred commit identity and queued activation -------------------------

Deferred_Build :: struct {
	t:         ^testing.T,
	armed:     bool,
	abort:     bool, // abandon the accepted build and stage another
	commit_rc: Frame_Error,
	again_rc:  Frame_Error,
	add_rc:    Frame_Error,
	push_rc:   Frame_Error,
	pop_rc:    Frame_Error,
	begin_rc:  Frame_Error,
	pending:   int,
}

deferred_build_sink :: proc(user: rawptr, w: ^Window, e: Effect) {
	s := (^Deferred_Build)(user)
	if !s.armed {
		return
	}
	s.armed = false
	testing.expect_value(s.t, fx_scene(w, 3, false), Frame_Error.None) // A: one target
	_, s.commit_rc = commit_frame(w)
	if s.abort {
		abort_frame(w)
		testing.expect_value(s.t, begin_frame(w, FX_VIEWPORT), Frame_Error.None) // B: empty, unfinished
		testing.expect_value(s.t, add_target(w, 7, Rect{0, 0, 1, 1}, .Overlay, true, FX_COLOR), Frame_Error.None)
	} else {
		s.add_rc = add_target(w, 8, Rect{0, 0, 1, 1}, .Overlay, true, FX_COLOR)
		s.push_rc = push_clip(w, Rect{0, 0, 1, 1})
		s.pop_rc = pop_clip(w)
		s.begin_rc = begin_frame(w, FX_VIEWPORT)
		_, s.again_rc = commit_frame(w)
	}
	s.pending = w.pending_count
}

@(test)
test_abort_cancels_the_deferred_commit :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 1)
	s := Deferred_Build{t = t, armed = true, abort = true}
	deliver(&w, request_focus(&w, 1), deferred_build_sink, &s)
	testing.expect_value(t, s.commit_rc, Frame_Error.Deferred)
	testing.expect_value(t, s.pending, 0) // A's publication went with A
	testing.expect_value(t, len(window_commands(&w)), 3) // nothing published
	testing.expect(t, w.building) // B is still open
	_, err := commit_frame(&w)
	testing.expect_value(t, err, Frame_Error.None)
	testing.expect_value(t, len(window_commands(&w)), 1)
	testing.expect_value(t, window_commands(&w)[0].id, ID(7))
}

@(test)
test_deferred_build_is_sealed :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 1)
	s := Deferred_Build{t = t, armed = true}
	deliver(&w, request_focus(&w, 1), deferred_build_sink, &s)
	testing.expect_value(t, s.commit_rc, Frame_Error.Deferred)
	testing.expect_value(t, s.add_rc, Frame_Error.Not_Building)
	testing.expect_value(t, s.push_rc, Frame_Error.Not_Building)
	testing.expect_value(t, s.pop_rc, Frame_Error.Not_Building)
	testing.expect_value(t, s.begin_rc, Frame_Error.Already_Building)
	testing.expect_value(t, s.again_rc, Frame_Error.Not_Building)
	testing.expect_value(t, s.pending, 1)
	testing.expect_value(t, w.deferred_error, Frame_Error.None) // the accepted frame published once
	testing.expect_value(t, len(window_commands(&w)), 1)
	testing.expect_value(t, window_commands(&w)[0].id, ID(1))
	testing.expect(t, !w.building)
	_ = fx_publish(t, &w, 1) // the next build is not sealed
}

Reactivate :: struct {
	t:     ^testing.T,
	armed: bool,
	close: bool, // request close before reactivating
	seen:  [dynamic]Effect,
}

reactivate_sink :: proc(user: rawptr, w: ^Window, e: Effect) {
	s := (^Reactivate)(user)
	append(&s.seen, e)
	if !s.armed {
		return
	}
	s.armed = false
	deactivate(w)
	if s.close {
		window_close(w)
	}
	activate(w)
	input_down(w, P33)
}

@(test)
test_reentrant_reactivation_matches_direct_order :: proc(t: ^testing.T) {
	direct: Window
	window_init(&direct)
	defer window_close(&direct)
	fx_publish(t, &direct, 1)
	want: [dynamic]Effect
	defer delete(want)
	add :: proc(into: ^[dynamic]Effect, fx: Effects) {
		for i in 0 ..< fx.count {
			append(into, fx.items[i])
		}
	}
	add(&want, request_focus(&direct, 1))
	add(&want, deactivate(&direct))
	activate(&direct)
	add(&want, input_down(&direct, P33))

	w: Window
	window_init(&w)
	defer window_close(&w)
	fx_publish(t, &w, 1)
	s := Reactivate{t = t, armed = true}
	defer delete(s.seen)
	deliver(&w, request_focus(&w, 1), reactivate_sink, &s)
	testing.expect_value(t, len(s.seen), len(want))
	for e, i in s.seen {
		if i < len(want) {
			testing.expect_value(t, e, want[i])
		}
	}
	testing.expect_value(t, w.active, direct.active)
	testing.expect_value(t, w.capture, direct.capture)
	testing.expect_value(t, w.focus, direct.focus)
	testing.expect(t, w.active && w.capture != NO_ID)
}

@(test)
test_close_wins_over_queued_activation :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	fx_publish(t, &w, 1)
	s := Reactivate{t = t, armed = true, close = true}
	defer delete(s.seen)
	deliver(&w, request_focus(&w, 1), reactivate_sink, &s)
	testing.expect(t, !w.initialized)
	for e in s.seen {
		testing.expect(t, e.kind != .Down, "no input after the close request")
	}
}

@(test)
test_target_registration_work_is_linear :: proc(t: ^testing.T) {
	for n in ([3]int{1024, 2048, 4096}) {
		w: Window
		window_init(&w)
		defer window_close(&w)
		registration_work = {}
		testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
		failed := 0
		for i in 1 ..= n {
			failed += 1 if add_target(&w, ID(i), Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR) != .None else 0
		}
		got := registration_work
		testing.expect_value(t, failed, 0)
		log.infof("%d targets: %d probes", n, got.probes)
		_, e := commit_frame(&w)
		testing.expect_value(t, e, Frame_Error.None)
		testing.expect_value(t, len(window_commands(&w)), n)
		testing.expectf(t, got.probes <= 5 * n, "%d targets: %d probes", n, got.probes)
		testing.expectf(t, got.probes >= n - 1, "%d targets: the counter did not count", n)
	}
}

@(test)
test_target_ids_compare_all_bits_and_reset_between_builds :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	w: Window
	window_init(&w, mem.tracking_allocator(&track))

	// IDs sharing their first home slot, and IDs differing only in high or low bits.
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	testing.expect_value(t, add_target(&w, 1, Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.None)
	colliding: [4]ID
	found := 0
	for candidate := ID(2); found < len(colliding); candidate += 1 {
		if id_set_home(&w.staged_ids, candidate) == id_set_home(&w.staged_ids, 1) {
			colliding[found] = candidate
			found += 1
		}
	}
	ids := [?]ID{colliding[0], colliding[1], colliding[2], colliding[3], 1 << 32 | 1, 1 << 63 | 1, max(ID)}
	for id in ids {
		testing.expect_value(t, add_target(&w, id, Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.None)
	}
	// Growth keeps every entry: each one is still a duplicate, also when clipped away.
	for i in 0 ..< 40 {
		testing.expect_value(t, add_target(&w, ID(1000 + i), Rect{100, 100, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.None)
	}
	testing.expect_value(t, add_decoration(&w, Rect{0, 0, 1, 1}, .Ordinary, FX_COLOR), Frame_Error.None)
	testing.expect_value(t, add_blocker(&w, Rect{0, 0, 1, 1}, .Ordinary, FX_COLOR), Frame_Error.None)
	testing.expect_value(t, add_target(&w, max(ID), Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.Duplicate_Id)
	// The first error is sticky, over a later missing ID.
	testing.expect_value(t, add_target(&w, NO_ID, Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.Duplicate_Id)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Duplicate_Id)
	testing.expect_value(t, len(window_commands(&w)), 0)

	// An aborted or committed build leaves no IDs behind, in either buffer.
	for round in 0 ..< 4 {
		testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
		testing.expect_value(t, add_target(&w, 1, Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.None)
		testing.expect_value(t, add_target(&w, colliding[0], Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.None)
		if round == 1 {
			abort_frame(&w)
		} else {
			_, e = commit_frame(&w)
			testing.expect_value(t, e, Frame_Error.None)
		}
	}
	window_close(&w)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Missing before duplicate, and a refused ID set allocation publishes nothing.
@(test)
test_target_id_set_allocation_refusal_is_atomic :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fa := Fail_Alloc {
		backing = mem.tracking_allocator(&track),
		budget  = 1 << 20,
	}
	w: Window
	window_init(&w, mem.Allocator{procedure = fail_alloc_proc, data = &fa})
	testing.expect_value(t, begin_frame(&w, FX_VIEWPORT), Frame_Error.None)
	testing.expect_value(t, add_decoration(&w, Rect{0, 0, 1, 1}, .Ordinary, FX_COLOR), Frame_Error.None)
	fa.budget = 0 // the set has no storage yet
	testing.expect_value(t, add_target(&w, 7, Rect{0, 0, 1, 1}, .Ordinary, false, FX_COLOR), Frame_Error.Allocation_Failed)
	testing.expect_value(t, len(staging(&w).commands), 1)
	testing.expect_value(t, w.staged_ids.count, 0)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Allocation_Failed)
	fa.budget = 1 << 20
	fx_publish(t, &w, 1)
	window_close(&w)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
