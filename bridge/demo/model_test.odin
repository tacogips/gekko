#+test
#+build darwin
package main

// Windowless model tests: simulated input only. No AppKit, no GPU.

import "core:math"
import "core:mem"
import "core:testing"
import br ".."
import ui "../../ui"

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
	testing.expect_value(t, perr, br.Project_Error.None)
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
	testing.expect_value(t, perr, br.Project_Error.None)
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
	testing.expect_value(t, perr, br.Project_Error.None)
	model_close(&m)
	_, _, perr = model_frame(&m, VW, VH)
	testing.expect_value(t, perr, br.Project_Error.Closed)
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
