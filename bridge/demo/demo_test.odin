#+test
#+build darwin
package main

// Headless: the fake window backend stands in for AppKit and Metal. No window, no GPU.

import "core:testing"
import gm "../../metal"
import ui "../../ui"
import win "../../window"
import MTL "vendor:darwin/Metal"

@(private = "file")
encode_ok :: proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string) {
	return true, ""
}

@(private = "file")
encode_refused :: proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string) {
	return false, "refused"
}

@(private = "file")
frame :: proc(w: ^win.Window) {
	win.window_request_display(w)
	win.window_frame_cycle(w)
}

@(private = "file")
run :: proc(t: ^testing.T, d: ^Demo, f: ^win.Fake, script: proc(w: ^win.Window, f: ^win.Fake)) -> win.Result {
	testing.expect(t, model_init(&d.model))
	f.loop_script = script
	cfg := config(true)
	cfg.backend = &f.b
	res := win.run(cfg, hooks(), d)
	model_close(&d.model)
	return res
}

@(private = "file")
Seen :: struct {
	d:                                           ^Demo,
	first_quads, focus_quads, drag_quads:        int,
	focused, dragging, settled, cancelled, held: bool,
	order:                                       [4]ui.Color,
	card_rect:                                   gm.Rect,
}

@(private = "file")
seen: Seen

@(private = "file")
pointer :: proc(w: ^win.Window, kind: win.Pointer_Kind, p: ui.Point) {
	win.window_deliver_pointer(w, win.Pointer{kind = kind, x = f64(p.x), y = f64(p.y)})
}

@(test)
drag_focus_cancel_quad_order_and_close :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	f.complete_on_commit = 1
	d := Demo{encode = encode_ok}
	seen = {d = &d}
	defer seen = {}
	res := run(t, &d, &f, proc(w: ^win.Window, f: ^win.Fake) {
		d := seen.d
		frame(w)
		seen.first_quads = d.frame_quads
		for i in 0 ..< 4 {seen.order[i] = d.model.quads[i].rgba}
		lay := layout_for(d.model.published_w, d.model.published_h, d.model.published_card)
		a := ui.Point{lay.a.left + lay.a.width / 2, lay.a.top + lay.a.height / 2}
		pointer(w, .Down, a)
		pointer(w, .Up, a)
		frame(w)
		seen.focused = ui.window_focus(&d.model.win) == d.model.id_a
		seen.focus_quads = d.frame_quads
		press := ui.Point{lay.card.left + 0.5 * lay.u, lay.card.top + 0.25 * lay.u}
		to := ui.Point{press.x + 0.5 * lay.u, press.y + 1.5 * lay.u}
		start := d.model.published_card
		pointer(w, .Down, press)
		pointer(w, .Drag, to)
		frame(w)
		seen.dragging = d.model.drag.active && d.frame_card == start + (to - press)
		seen.card_rect = d.frame_card_rect
		seen.drag_quads = d.frame_quads
		seen.settled = frame_settled(d, win.gpu_snapshot(w))
		// Focus loss mid-drag cancels before anything else can move the card.
		win.window_deliver_focus(w, false)
		seen.cancelled = !d.model.drag.active && ui.window_capture(&d.model.win) == ui.NO_ID &&
			ui.window_focus(&d.model.win) == ui.NO_ID
		win.window_deliver_focus(w, true)
		win.request_close(w)
	})
	testing.expect(t, win.result_ok(res))
	testing.expect_value(t, seen.first_quads, 5)
	testing.expect_value(t, seen.order[0], PANEL_COLOR)
	testing.expect_value(t, seen.order[1], A_COLOR)
	testing.expect_value(t, seen.order[2], B_COLOR)
	testing.expect_value(t, seen.order[3], CARD_COLOR)
	testing.expect(t, seen.focused)
	testing.expect_value(t, seen.focus_quads, 9)
	testing.expect(t, seen.dragging && seen.settled, "the dragged card must be in a settled frame")
	testing.expect(t, seen.card_rect.width > 0 && seen.card_rect.height > 0)
	testing.expect(t, seen.cancelled)
	testing.expect_value(t, d.closes, 1)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect(t, !d.model.win.initialized)
}

@(test)
encode_failure_commits_nothing :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	d := Demo{encode = encode_refused}
	res := run(t, &d, &f, proc(w: ^win.Window, f: ^win.Fake) {frame(w)})
	testing.expect_value(t, res.failure, win.Failure.Draw_Rejected)
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, d.frames, 0)
	testing.expect_value(t, d.closes, 1)
}

// Each final-fence outcome through the real release branch of an initialized offscreen renderer.
@(test)
final_fence_decides_the_exit :: proc(t: ^testing.T) {
	for fault in ([?]gm.Drain_Fault{.None, .No_Fence, .Failed_Fence}) {
		f: win.Fake
		win.fake_init(&f)
		defer win.fake_destroy(&f)
		status, reason := gm.renderer_init_checked(&f.renderer)
		defer delete(reason)
		if !testing.expect_value(t, status, gm.Init_Status.Ready) {return}
		f.owns_renderer = true
		defer gm.renderer_destroy(&f.renderer) // for a run that never acquired the slot
		gm.drain_fault_arm(fault)
		defer gm.drain_fault_arm(.None)
		f.complete_on_commit = 1
		d := Demo{encode = encode_ok}
		released := gm.released_references()
		res := run(t, &d, &f, proc(w: ^win.Window, f: ^win.Fake) {
			frame(w)
			win.request_close(w)
		})
		testing.expect_value(t, res.gpu.completed, u32(1))
		testing.expectf(t, exit_ok(&d, &res) == (fault == .None), "%v: failure %v", fault, res.failure)
		testing.expect_value(t, gm.released_references() - released, 4)
		testing.expect_value(t, f.renderer.state, gm.Renderer_State.Empty)
		testing.expect_value(t, d.closes, 1)
		testing.expect_value(t, f.counts[.Close_Native], 1)
	}
}

// A fence fault never replaces the failure the run already had.
@(test)
earlier_failure_survives_a_failed_fence :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	status, reason := gm.renderer_init_checked(&f.renderer)
	defer delete(reason)
	if !testing.expect_value(t, status, gm.Init_Status.Ready) {return}
	f.owns_renderer = true
	defer gm.renderer_destroy(&f.renderer) // for a run that never acquired the slot
	gm.drain_fault_arm(.No_Fence)
	defer gm.drain_fault_arm(.None)
	d := Demo{encode = encode_refused}
	res := run(t, &d, &f, proc(w: ^win.Window, f: ^win.Fake) {frame(w)})
	testing.expect_value(t, res.failure, win.Failure.Draw_Rejected)
	testing.expect_value(t, win.result_diag(&res), "draw hook rejected the frame")
	testing.expect(t, !exit_ok(&d, &res))
}

@(test)
bad_viewport_defers_without_submitting :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	f.metrics.width = 1e40 // positive and finite, but not representable in f32
	d := Demo{encode = encode_ok}
	res := run(t, &d, &f, proc(w: ^win.Window, f: ^win.Fake) {
		frame(w)
		win.request_close(w)
	})
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, d.frames, 0)
	testing.expect_value(t, res.failure, win.Failure.None)
}
