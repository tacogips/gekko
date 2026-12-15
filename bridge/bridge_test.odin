#+test
package bridge

// Windowless tests: CPU geometry and simulated input only. No AppKit, no GPU.

import "core:math"
import "core:mem"
import "core:testing"
import metal "../metal"
import ui "../ui"

@(private = "file")
new_window :: proc(w: ^ui.Window, vp: ui.Rect, allocator := context.allocator) -> bool {
	ui.window_init(w, allocator)
	return ui.begin_frame(w, vp) == .None
}

@(private = "file")
commit :: proc(t: ^testing.T, w: ^ui.Window) {
	fx, err := ui.commit_frame(w)
	testing.expect_value(t, err, ui.Frame_Error.None)
	testing.expect_value(t, fx.count, 0)
}

@(private = "file")
rect_is :: proc(r: metal.Rect, x0, y0, x1, y1: f64) -> bool {
	return r.x == x0 && r.y == y0 && r.x + r.width == x1 && r.y + r.height == y1
}

@(private = "file")
expect_quad :: proc(t: ^testing.T, q: metal.Quad, x0, y0, x1, y1: f64, c: ui.Color, loc := #caller_location) {
	testing.expectf(t, rect_is(q.bounds, x0, y0, x1, y1), "bounds %v want %v %v %v %v", q.bounds, x0, y0, x1, y1, loc = loc)
	testing.expectf(t, q.clip == q.bounds, "clip must equal bounds, got %v", q.clip, loc = loc)
	testing.expectf(t, q.rgba == c, "color %v want %v", q.rgba, c, loc = loc)
}

@(private = "file")
same_quads :: proc(a, b: []metal.Quad) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

RED :: ui.Color{1, 0, 0, 1}
GREEN :: ui.Color{0, 1, 0, 1}
BLUE :: ui.Color{0, 0, 1, 1}
YELLOW :: ui.Color{1, 1, 0, 1}
WHITE :: ui.Color{1, 1, 1, 1}

// ---- nested clip and paint order -------------------------------------------

@(test)
nested_clip_and_paint_order :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	id1, _ := ui.window_allocate_id(&w)

	ui.add_decoration(&w, {0, 0, 50, 50}, .Ordinary, RED) // A, root clip
	ui.push_clip(&w, {10, 10, 60, 60}) // [10,70]
	ui.push_clip(&w, {30, 30, 60, 60}) // [30,70]
	ui.add_target(&w, id1, {0, 0, 100, 100}, .Ordinary, false, GREEN) // B
	ui.push_clip(&w, {80, 80, 10, 10}) // disjoint: empty
	ui.add_decoration(&w, {0, 0, 100, 100}, .Ordinary, BLUE) // C, dropped
	ui.pop_clip(&w)
	ui.add_blocker(&w, {0, 0, 40, 40}, .Ordinary, YELLOW) // D, restored [30,70]
	ui.pop_clip(&w)
	ui.add_decoration(&w, {0, 0, 20, 20}, .Ordinary, WHITE) // E, restored [10,70]
	ui.pop_clip(&w)
	ui.add_decoration(&w, {90, 90, 20, 20}, .Ordinary, BLUE) // F, root clip [0,100]
	commit(t, &w)

	dst: [8]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 5)
	if n != 5 {return}
	expect_quad(t, dst[0], 0, 0, 50, 50, RED)
	expect_quad(t, dst[1], 30, 30, 70, 70, GREEN)
	expect_quad(t, dst[2], 30, 30, 40, 40, YELLOW)
	expect_quad(t, dst[3], 10, 10, 20, 20, WHITE)
	expect_quad(t, dst[4], 90, 90, 100, 100, BLUE)

	// The disjoint overlay still occludes nothing and the target is pickable.
	testing.expect_value(t, ui.window_pick(&w, {35, 45}).id, id1)
	testing.expect_value(t, ui.window_pick(&w, {35, 35}).kind, ui.Pick_Kind.Blocker)
}

@(test)
translucent_overlap_order_is_preserved :: proc(t: ^testing.T) {
	x := ui.Color{1, 0, 0, 0.5}
	y := ui.Color{0, 0, 1, 0.5}
	for flip in 0 ..< 2 {
		w: ui.Window
		testing.expect(t, new_window(&w, {0, 0, 100, 100}))
		first, second := x, y
		if flip == 1 {
			first, second = y, x
		}
		ui.add_decoration(&w, {0, 0, 60, 60}, .Ordinary, first)
		ui.add_blocker(&w, {20, 20, 60, 60}, .Ordinary, second)
		commit(t, &w)
		dst: [4]metal.Quad
		n, err := project(&w, dst[:])
		testing.expect_value(t, err, Project_Error.None)
		testing.expect_value(t, n, 2)
		testing.expect_value(t, dst[0].rgba, first)
		testing.expect_value(t, dst[1].rgba, second)
		ui.window_close(&w)
	}
}

// ---- edges, empties, invalid colors ----------------------------------------

@(test)
touching_clips_and_zero_width_have_no_fill_but_closed_hits :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	over, _ := ui.window_allocate_id(&w)
	ord, _ := ui.window_allocate_id(&w)
	zw, _ := ui.window_allocate_id(&w)

	ui.push_clip(&w, {0, 0, 10, 10})
	ui.push_clip(&w, {10, 0, 10, 10}) // shares only the line x = 10
	ui.add_target(&w, over, {0, 0, 100, 100}, .Overlay, false, RED)
	ui.add_target(&w, ord, {0, 0, 100, 100}, .Ordinary, false, GREEN)
	ui.pop_clip(&w)
	ui.pop_clip(&w)
	ui.add_target(&w, zw, {50, 50, 0, 10}, .Overlay, false, BLUE) // zero width
	ui.add_blocker(&w, {60, 60, 10, 10}, .Ordinary, ui.Color{1, 1, 1, 0}) // transparent
	ui.add_decoration(&w, {70, 70, 10, 10}, .Ordinary, ui.Color{math.nan_f32(), 0, 0, 1})
	ui.add_decoration(&w, {75, 75, 10, 10}, .Ordinary, ui.Color{0, 0, 2, 1})
	ui.add_decoration(&w, {80, 80, 10, 10}, .Ordinary, ui.Color{0, 0, 0, -0.5})
	commit(t, &w)

	dst: [8]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 0)

	// Input is decided by the window, not by the output slice.
	testing.expect_value(t, ui.window_pick(&w, {10, 5}).id, over)
	testing.expect_value(t, ui.window_pick(&w, {50, 55}).id, zw)
	testing.expect_value(t, ui.window_pick(&w, {65, 65}).kind, ui.Pick_Kind.Blocker)
	testing.expect_value(t, ui.window_pick(&w, {5, 5}).kind, ui.Pick_Kind.Miss)
	testing.expect_value(t, ui.window_pick(&w, {15, 5}).kind, ui.Pick_Kind.Miss)
}

// ---- floating-point endpoints ----------------------------------------------

@(test)
f32_endpoints_collapse_and_reconstruct :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 1e9, 1e9}))
	defer ui.window_close(&w)

	// 16777216 + 1 rounds to 16777216 in f32: the fill collapses.
	ui.add_decoration(&w, {16777216, 0, 1, 10}, .Ordinary, RED)
	// Endpoints 1 and 33554432. The f32 extent is 33554432, and 1 + 33554432
	// would overshoot by one if the extent were widened instead.
	ui.add_decoration(&w, {1, 0, 33554432, 10}, .Ordinary, GREEN)
	commit(t, &w)
	dst: [4]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 1)
	if n != 1 {return}
	expect_quad(t, dst[0], 1, 0, 33554432, 10, GREEN)
	testing.expect_value(t, dst[0].bounds.width, 33554431.0)
}

@(test)
overflow_is_clipped_to_a_finite_edge :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 3e38, 100}))
	defer ui.window_close(&w)
	// 1e38 + 3e38 overflows f32 to +Inf; the root clip's finite edge wins.
	ui.add_decoration(&w, {1e38, 0, 3e38, 10}, .Ordinary, RED)
	// Both far edges infinite and the near edge past the clip: dropped.
	ui.add_decoration(&w, {3e38, 0, 3e38, 10}, .Ordinary, GREEN)
	commit(t, &w)
	dst: [4]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 1)
	if n != 1 {return}
	lo: f32 = 1e38
	hi: f32 = 3e38
	expect_quad(t, dst[0], f64(lo), 0, f64(hi), 10, RED)
}

@(test)
negative_clip_minimum_is_clamped_first :: proc(t: ^testing.T) {
	// A viewport starting at a huge negative origin: the lower edge clamps to 0
	// before the extent is formed, so no cancellation occurs.
	w: ui.Window
	testing.expect(t, new_window(&w, {-1e30, 0, 2e30, 100}))
	defer ui.window_close(&w)
	ui.add_decoration(&w, {-5e29, 0, 1e30, 10}, .Ordinary, RED)
	commit(t, &w)
	dst: [2]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 1)
	if n != 1 {return}
	a: f32 = -5e29
	b: f32 = 1e30
	va: f32 = -1e30
	vb: f32 = 2e30
	hi := min(a + b, va + vb)
	testing.expect_value(t, dst[0].bounds.x, 0.0)
	testing.expect_value(t, dst[0].bounds.x + dst[0].bounds.width, f64(hi))
}

@(test)
pixel_boxes_at_two_scales :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 128, 128}))
	defer ui.window_close(&w)
	ui.add_decoration(&w, {10.25, 20.5, 30, 40}, .Ordinary, RED)
	commit(t, &w)
	dst: [2]metal.Quad
	n, _ := project(&w, dst[:])
	testing.expect_value(t, n, 1)
	if n != 1 {return}
	b1, ok1 := metal.quad_pixel_box(dst[0], 128, 128, 128, 128)
	testing.expect(t, ok1)
	testing.expect_value(t, b1, metal.Pixel_Box{10, 20, 40, 60})
	b2, ok2 := metal.quad_pixel_box(dst[0], 128, 128, 256, 256)
	testing.expect(t, ok2)
	testing.expect_value(t, b2, metal.Pixel_Box{20, 41, 80, 121})
}

// ---- lifetimes -------------------------------------------------------------

@(test)
short_output_writes_nothing :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	for i in 0 ..< 4 {
		ui.add_decoration(&w, {f32(i) * 10, 0, 5, 5}, .Ordinary, RED)
	}
	commit(t, &w)
	sentinel := metal.Quad {
		bounds = {-7, -7, -7, -7},
		clip   = {-7, -7, -7, -7},
		rgba   = {0.25, 0.5, 0.75, 1},
	}
	dst: [3]metal.Quad
	for &q in dst {q = sentinel}
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.Short_Output)
	testing.expect_value(t, n, 4)
	for q in dst {
		testing.expect(t, q == sentinel, "sentinel overwritten")
	}
	n, err = project(&w, dst[:0])
	testing.expect_value(t, err, Project_Error.Short_Output)
	testing.expect_value(t, n, 4)
}

@(test)
empty_and_closed_windows :: proc(t: ^testing.T) {
	w: ui.Window
	ui.window_init(&w)
	n, err := project(&w, nil)
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 0)
	ui.window_close(&w)
	n, err = project(&w, nil)
	testing.expect_value(t, err, Project_Error.Closed)
	testing.expect_value(t, n, 0)
	n, err = project(nil, nil)
	testing.expect_value(t, err, Project_Error.Closed)
	zero: ui.Window
	n, err = project(&zero, nil)
	testing.expect_value(t, err, Project_Error.Closed)
}

@(test)
quads_outlive_buffer_reuse_and_close :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	w1, w2: ui.Window
	ui.window_init(&w1, alloc)
	ui.window_init(&w2, alloc)

	saved: [3][4]metal.Quad
	counts: [3]int
	for round in 0 ..< 3 {
		testing.expect_value(t, ui.begin_frame(&w1, {0, 0, 100, 100}), ui.Frame_Error.None)
		testing.expect_value(t, ui.begin_frame(&w2, {0, 0, 50, 50}), ui.Frame_Error.None)
		ui.add_decoration(&w1, {f32(round), 1, 10, 10}, .Ordinary, RED)
		ui.add_decoration(&w1, {f32(round), 20, 10, 10}, .Ordinary, GREEN)
		ui.add_decoration(&w2, {0, 0, 5, f32(round + 1)}, .Ordinary, BLUE)
		commit(t, &w1)
		commit(t, &w2)
		var1: [4]metal.Quad
		n, err := project(&w1, var1[:])
		testing.expect_value(t, err, Project_Error.None)
		saved[round] = var1
		counts[round] = n
		var2: [4]metal.Quad
		n2, err2 := project(&w2, var2[:])
		testing.expect_value(t, err2, Project_Error.None)
		testing.expect_value(t, n2, 1)
		testing.expect_value(t, var2[0].bounds.height, f64(round + 1))
		// Independent windows do not share output.
		testing.expect(t, var2[0].rgba == BLUE)
	}
	// Earlier copies still match what the committed scene produced then.
	for round in 0 ..< 3 {
		testing.expect_value(t, counts[round], 2)
		testing.expect_value(t, saved[round][0].bounds.x, f64(round))
		testing.expect(t, saved[round][1].rgba == GREEN)
	}
	ui.window_close(&w1)
	ui.window_close(&w2)
	// The copies stay valid after the buffers were freed.
	testing.expect_value(t, saved[2][0].bounds.x, 2.0)
	_, e1 := project(&w1, saved[0][:])
	testing.expect_value(t, e1, Project_Error.Closed)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ---- rollback --------------------------------------------------------------

@(test)
rejected_builds_leave_the_committed_scene :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	id1, _ := ui.window_allocate_id(&w)
	ui.add_target(&w, id1, {10, 10, 30, 30}, .Ordinary, true, RED)
	commit(t, &w)
	fx := ui.input_down(&w, {20, 20})
	testing.expect_value(t, fx.count, 2) // Focus, Down
	testing.expect_value(t, ui.window_capture(&w), id1)

	before: [4]metal.Quad
	nb, _ := project(&w, before[:])
	testing.expect_value(t, nb, 1)

	check :: proc(t: ^testing.T, w: ^ui.Window, id1: ui.ID, before: []metal.Quad, nb: int) {
		after: [4]metal.Quad
		na, err := project(w, after[:])
		testing.expect_value(t, err, Project_Error.None)
		testing.expect_value(t, na, nb)
		testing.expect(t, same_quads(before[:nb], after[:na]), "committed scene changed")
		testing.expect_value(t, ui.window_capture(w), id1)
		testing.expect_value(t, ui.window_focus(w), id1)
		testing.expect_value(t, ui.window_pick(w, {20, 20}).id, id1)
	}

	// Abort a different staged scene.
	testing.expect_value(t, ui.begin_frame(&w, {0, 0, 100, 100}), ui.Frame_Error.None)
	ui.add_decoration(&w, {0, 0, 99, 99}, .Ordinary, GREEN)
	check(t, &w, id1, before[:], nb)
	ui.abort_frame(&w)
	check(t, &w, id1, before[:], nb)

	// Duplicate IDs.
	testing.expect_value(t, ui.begin_frame(&w, {0, 0, 100, 100}), ui.Frame_Error.None)
	ui.add_target(&w, id1, {0, 0, 5, 5}, .Ordinary, true, GREEN)
	testing.expect_value(t, ui.add_target(&w, id1, {0, 0, 5, 5}, .Ordinary, true, GREEN), ui.Frame_Error.Duplicate_Id)
	fx2, err := ui.commit_frame(&w)
	testing.expect_value(t, err, ui.Frame_Error.Duplicate_Id)
	testing.expect_value(t, fx2.count, 0)
	check(t, &w, id1, before[:], nb)

	// Unbalanced clips.
	testing.expect_value(t, ui.begin_frame(&w, {0, 0, 100, 100}), ui.Frame_Error.None)
	ui.push_clip(&w, {0, 0, 5, 5})
	ui.add_target(&w, id1, {0, 0, 5, 5}, .Ordinary, true, GREEN)
	fx2, err = ui.commit_frame(&w)
	testing.expect_value(t, err, ui.Frame_Error.Unbalanced_Clips)
	testing.expect_value(t, fx2.count, 0)
	check(t, &w, id1, before[:], nb)

	// Bad viewport never opens a builder.
	testing.expect_value(t, ui.begin_frame(&w, {0, 0, math.nan_f32(), 10}), ui.Frame_Error.Invalid_Viewport)
	check(t, &w, id1, before[:], nb)
}

// ---- interaction through the model ----------------------------------------

VW :: 800.0
VH :: 600.0
U :: f32(75) // min(VW, VH) / 8

@(private = "file")
new_model :: proc(t: ^testing.T, m: ^Model, allocator := context.allocator) {
	testing.expect(t, model_init(m, allocator))
	testing.expect_value(t, model_build(m, VW, VH), Build_Error.None)
	m.log_count = 0
}

@(private = "file")
expect_log :: proc(t: ^testing.T, m: ^Model, want: []ui.Effect_Kind, ids: []ui.ID, loc := #caller_location) {
	testing.expect_value(t, m.log_count, len(want), loc = loc)
	if m.log_count != len(want) {return}
	for i in 0 ..< len(want) {
		testing.expect_value(t, m.log[i].kind, want[i], loc = loc)
		testing.expect_value(t, m.log[i].id, ids[i], loc = loc)
	}
}

CARD_PRESS :: ui.Point{5.5 * U, 2.2 * U}

@(private = "file")
off :: proc(p: ui.Point, dx, dy: f32) -> ui.Point {
	return ui.Point{p.x + dx, p.y + dy}
}

@(test)
press_focuses_and_releases_outside :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U}) // inside A
	testing.expect_value(t, ui.window_focus(&m.win), m.id_a)
	testing.expect_value(t, ui.window_capture(&m.win), m.id_a)
	testing.expect(t, m.dirty, "focus change must request a redraw")
	model_move(&m, {-50, 2000}) // outside the view: preserved, still captured
	model_up(&m, {-50, 2000})
	expect_log(t, &m, {.Focus, .Down, .Move, .Up}, {m.id_a, m.id_a, m.id_a, m.id_a})
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
	testing.expect_value(t, ui.window_focus(&m.win), m.id_a) // focus survives release
	// Stale release: no duplicate terminal event.
	model_up(&m, {1, 1})
	testing.expect_value(t, m.log_count, 4)
	// Redraw draws the outline from window_focus.
	n, berr, perr := model_frame(&m, VW, VH)
	testing.expect_value(t, berr, Build_Error.None)
	testing.expect_value(t, perr, Project_Error.None)
	testing.expect_value(t, n, 9) // panel, A, B, card, blocker and four outline strips
	testing.expect(t, !m.dirty)
}

@(test)
drag_uses_original_offset_even_over_other_targets :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	start := m.card
	model_down(&m, CARD_PRESS)
	testing.expect_value(t, ui.window_capture(&m.win), m.id_card)
	testing.expect_value(t, ui.window_focus(&m.win), ui.NO_ID) // card is not focusable
	testing.expect(t, m.drag.active)
	// Move over A: the captured owner still receives the drag.
	over_a := ui.Point{2 * U, 1.5 * U}
	model_move(&m, over_a)
	d1 := over_a - CARD_PRESS
	testing.expect_value(t, m.card, start + d1)
	// Rebuild mid-drag and send the card far away, clipped out of the panel.
	far := off(CARD_PRESS, 500, 50)
	model_move(&m, far)
	_, berr, _ := model_frame(&m, VW, VH)
	testing.expect_value(t, berr, Build_Error.None)
	testing.expect_value(t, ui.window_capture(&m.win), m.id_card) // clipped but registered
	model_up(&m, far)
	testing.expect_value(t, m.card, start + ui.Point{500, 50})
	testing.expect(t, !m.drag.active)
	last := m.log[m.log_count - 1]
	testing.expect_value(t, last.kind, ui.Effect_Kind.Up)
	testing.expect_value(t, last.id, m.id_card)
	_, berr, _ = model_frame(&m, VW, VH)
	testing.expect_value(t, berr, Build_Error.None)
	testing.expect_value(t, m.published_card, m.card)
}

@(test)
reorder_keeps_capture_and_identity :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, CARD_PRESS)
	m.reorder = true // card now painted below B, same ID
	testing.expect_value(t, model_build(&m, VW, VH), Build_Error.None)
	testing.expect_value(t, ui.window_capture(&m.win), m.id_card)
	model_up(&m, off(CARD_PRESS, 3, 3))
	testing.expect_value(t, m.log[m.log_count - 1].kind, ui.Effect_Kind.Up)
	testing.expect_value(t, m.log[m.log_count - 1].id, m.id_card)
}

@(test)
removal_cancels_before_blur_and_drops_anchor :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	start := m.card
	model_down(&m, CARD_PRESS)
	model_move(&m, off(CARD_PRESS, 40, 10))
	m.log_count = 0
	m.card_visible = false
	testing.expect_value(t, model_build(&m, VW, VH), Build_Error.None)
	expect_log(t, &m, {.Cancel}, {m.id_card})
	testing.expect(t, !m.drag.active)
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
	// The last published position is kept, not the unpublished drag position.
	testing.expect_value(t, m.card, start)
	testing.expect_value(t, m.published_card, start)
	model_up(&m, CARD_PRESS) // orphan release
	testing.expect_value(t, m.log_count, 1)
}

@(test)
deactivation_cancels_then_blurs_and_suppresses_input :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U}) // focus + capture A
	m.log_count = 0
	model_resign(&m)
	expect_log(t, &m, {.Cancel, .Blur}, {m.id_a, m.id_a})
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
	testing.expect_value(t, ui.window_focus(&m.win), ui.NO_ID)
	// Inactive: no input, and the late release is not duplicated.
	model_up(&m, {2 * U, 1.5 * U})
	model_down(&m, {2 * U, 1.5 * U})
	model_move(&m, {2 * U, 1.5 * U})
	testing.expect_value(t, m.log_count, 2)
	model_become_key(&m)
	model_down(&m, {2 * U, 1.5 * U})
	testing.expect_value(t, m.log_count, 4)
	testing.expect_value(t, ui.window_focus(&m.win), m.id_a)

	// Mid-drag resignation drops the anchor and restores the published origin.
	model_up(&m, {2 * U, 1.5 * U})
	m.log_count = 0
	model_down(&m, CARD_PRESS)
	model_move(&m, off(CARD_PRESS, 30, 30))
	model_resign(&m)
	testing.expect(t, !m.drag.active)
	testing.expect_value(t, m.card, m.published_card)
	// The nonfocusable card blurs A on press. Resigning cancels only capture.
	expect_log(t, &m, {.Blur, .Down, .Move, .Cancel}, {m.id_a, m.id_card, m.id_card, m.id_card})
}

@(test)
blocker_clears_focus_and_prevents_capture :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U})
	model_up(&m, {2 * U, 1.5 * U})
	m.log_count = 0
	model_down(&m, {2 * U, 2.7 * U}) // blocker strip over A's lower part
	expect_log(t, &m, {.Blur}, {m.id_a})
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
}

@(test)
decoration_never_intercepts :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U})
	model_up(&m, {2 * U, 1.5 * U})
	_, berr, _ := model_frame(&m, VW, VH) // draws the focus outline
	testing.expect_value(t, berr, Build_Error.None)
	m.log_count = 0
	// The outline strip sits just left of A; it is a decoration, so this misses.
	model_down(&m, {0.95 * U, 1.5 * U})
	expect_log(t, &m, {.Blur}, {m.id_a})
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
}

@(test)
nonfinite_release_cancels :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U})
	m.log_count = 0
	model_up(&m, {math.nan_f32(), 0})
	expect_log(t, &m, {.Cancel}, {m.id_a})
	testing.expect_value(t, ui.window_capture(&m.win), ui.NO_ID)
}

@(test)
tracking_interruption_cancels :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, CARD_PRESS)
	model_move(&m, off(CARD_PRESS, 20, 20))
	model_cancel(&m)
	testing.expect(t, !m.drag.active)
	testing.expect_value(t, m.card, m.published_card)
	testing.expect_value(t, m.log[m.log_count - 1].kind, ui.Effect_Kind.Cancel)
	model_up(&m, CARD_PRESS)
	testing.expect_value(t, m.log[m.log_count - 1].kind, ui.Effect_Kind.Cancel) // no extra Up
}

@(test)
frame_projects_in_paint_order_and_close_balances :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	m: Model
	new_model(t, &m, mem.tracking_allocator(&track))
	n, berr, perr := model_frame(&m, VW, VH)
	testing.expect_value(t, berr, Build_Error.None)
	testing.expect_value(t, perr, Project_Error.None)
	// panel, A, B, card, blocker; no focus outline yet.
	testing.expect_value(t, n, 5)
	if n == 5 {
		lay := layout_for(VW, VH, m.card)
		testing.expect(t, m.quads[0].rgba == PANEL_COLOR)
		testing.expect(t, m.quads[1].rgba == A_COLOR)
		testing.expect(t, m.quads[2].rgba == B_COLOR)
		testing.expect(t, m.quads[3].rgba == CARD_COLOR)
		testing.expect(t, m.quads[4].rgba == BLOCKER_COLOR)
		testing.expect_value(t, m.quads[1].bounds.x, f64(lay.a.left))
	}
	// A collapsed view is rejected and the previous scene survives.
	_, berr, perr = model_frame(&m, 0, VH)
	testing.expect_value(t, berr, Build_Error.Bad_View)
	testing.expect_value(t, perr, Project_Error.None)
	model_close(&m)
	_, _, perr = model_frame(&m, VW, VH)
	testing.expect_value(t, perr, Project_Error.Closed)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ---- review additions: focus transfer, removal, origin, tail, hover, rollback ----

@(test)
focus_transfers_between_targets :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	model_down(&m, {2 * U, 1.5 * U}) // A
	model_up(&m, {2 * U, 1.5 * U})
	m.log_count = 0
	model_down(&m, {4.2 * U, 1.5 * U}) // B, left of the card
	expect_log(t, &m, {.Blur, .Focus, .Down}, {m.id_a, m.id_b, m.id_b})
	testing.expect_value(t, ui.window_focus(&m.win), m.id_b)
	testing.expect_value(t, ui.window_capture(&m.win), m.id_b)
	model_up(&m, {4.2 * U, 1.5 * U})
	// The outline follows focus to B.
	n, berr, _ := model_frame(&m, VW, VH)
	testing.expect_value(t, berr, Build_Error.None)
	testing.expect_value(t, n, 9)
}

@(test)
removal_of_captured_focused_target_cancels_before_blur :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	id, _ := ui.window_allocate_id(&w)
	ui.add_target(&w, id, {10, 10, 20, 20}, .Ordinary, true, RED)
	commit(t, &w)
	fx := ui.input_down(&w, {15, 15})
	testing.expect_value(t, fx.count, 2) // Focus, Down
	testing.expect_value(t, ui.window_capture(&w), id)
	// Rebuild without the target.
	testing.expect_value(t, ui.begin_frame(&w, {0, 0, 100, 100}), ui.Frame_Error.None)
	fx2, err := ui.commit_frame(&w)
	testing.expect_value(t, err, ui.Frame_Error.None)
	testing.expect_value(t, fx2.count, 2)
	if fx2.count == 2 {
		testing.expect_value(t, fx2.items[0].kind, ui.Effect_Kind.Cancel)
		testing.expect_value(t, fx2.items[1].kind, ui.Effect_Kind.Blur)
		testing.expect_value(t, fx2.items[0].id, id)
		testing.expect_value(t, fx2.items[1].id, id)
	}
	testing.expect_value(t, ui.window_capture(&w), ui.NO_ID)
	testing.expect_value(t, ui.window_focus(&w), ui.NO_ID)
}

@(test)
positive_viewport_origin_keeps_absolute_coordinates :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {100, 50, 100, 100}))
	defer ui.window_close(&w)
	ui.add_decoration(&w, {120, 60, 10, 10}, .Ordinary, RED)
	ui.add_decoration(&w, {90, 40, 40, 40}, .Ordinary, GREEN) // clipped to the viewport
	commit(t, &w)
	dst: [4]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 2)
	if n != 2 {return}
	expect_quad(t, dst[0], 120, 60, 130, 70, RED)
	expect_quad(t, dst[1], 100, 50, 130, 80, GREEN)
}

@(test)
success_leaves_destination_tail_untouched :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, new_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	ui.add_decoration(&w, {0, 0, 10, 10}, .Ordinary, RED)
	commit(t, &w)
	sentinel := metal.Quad {
		bounds = {-1, -2, -3, -4},
		clip   = {-5, -6, -7, -8},
		rgba   = {9, 9, 9, 9},
	}
	dst: [4]metal.Quad
	for i in 0 ..< len(dst) {dst[i] = sentinel}
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 1)
	for i in 1 ..< len(dst) {
		testing.expect(t, dst[i] == sentinel, "tail slot written")
	}
}

@(test)
hover_does_not_move_the_card :: proc(t: ^testing.T) {
	m: Model
	new_model(t, &m)
	defer model_close(&m)
	start := m.card
	model_move(&m, CARD_PRESS)
	model_move(&m, off(CARD_PRESS, 40, 40))
	testing.expect_value(t, m.card, start)
	expect_log(t, &m, {.Move}, {m.id_card})
	testing.expect(t, !m.drag.active)
	testing.expect(t, !m.dirty)
}

@(test)
rejected_viewport_leaves_card_state_untouched :: proc(t: ^testing.T) {
	inf := math.inf_f64(1)
	for bad in ([?]f64{inf, 1e40, math.nan_f64(), -5}) {
		m: Model
		testing.expect(t, model_init(&m))
		// The very first build is rejected: no card is placed.
		testing.expect_value(t, model_build(&m, bad, VH), Build_Error.Bad_View)
		testing.expect(t, !m.card_placed)
		testing.expect_value(t, m.card, ui.Point{})
		// A valid frame afterwards places the default card normally.
		testing.expect_value(t, model_build(&m, VW, VH), Build_Error.None)
		testing.expect(t, m.card_placed)
		testing.expect_value(t, m.card, default_card(VW, VH))
		model_close(&m)
	}
}
