#+test
#+build darwin
package main

// Headless: the fake window backend stands in for AppKit and Metal. No window, no GPU.

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import gm ".."
import win "../../window"
import MTL "vendor:darwin/Metal"

@(private = "file")
encode_ok :: proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string) {
	return len(quads) == 6, ""
}

@(private = "file")
encode_refused :: proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string) {
	return false, "refused"
}

@(private = "file")
session :: proc(d: ^Demo, f: ^win.Fake) -> win.Result {
	cfg := config(true)
	cfg.backend = &f.b
	return win.run(cfg, hooks(), d)
}

@(private = "file")
frame :: proc(w: ^win.Window) {
	win.window_request_display(w)
	win.window_frame_cycle(w)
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
		f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
			frame(w)
			win.request_close(w)
		}
		d := Demo{encode = encode_ok}
		released := gm.released_references()
		res := session(&d, &f)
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
	gm.drain_fault_arm(.Failed_Fence)
	defer gm.drain_fault_arm(.None)
	f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		frame(w)
	}
	d := Demo{encode = encode_refused}
	res := session(&d, &f)
	testing.expect_value(t, res.failure, win.Failure.Draw_Rejected)
	testing.expect_value(t, win.result_diag(&res), "draw hook rejected the frame")
	testing.expect(t, !exit_ok(&d, &res))
}

// The interactive demo redraws on its own: two cycles, no second external request.
@(test)
interactive_draw_schedules_the_next_one :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	f.complete_on_commit = 1
	d := Demo{encode = encode_ok}
	stale_state = {d = &d}
	defer stale_state = {}
	f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		d := stale_state.d
		win.window_frame_cycle(w) // the startup request
		stale_state.fresh = d.last_seq == 1 && frame_settled(d, win.gpu_snapshot(w))
		win.window_frame_cycle(w)
		stale_state.settled = d.last_seq == 2 && frame_settled(d, win.gpu_snapshot(w))
		win.request_close(w)
	}
	res := session(&d, &f)
	testing.expect(t, stale_state.fresh, "the first frame must settle")
	testing.expect(t, stale_state.settled, "the draw hook must have requested a second frame")
	testing.expect_value(t, res.gpu.submitted, u32(2))
}

@(test)
encode_failure_commits_nothing :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		frame(w)
	}
	d := Demo{encode = encode_refused}
	res := session(&d, &f)
	testing.expect_value(t, res.failure, win.Failure.Draw_Rejected)
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, res.gpu.submitted, 0)
	testing.expect_value(t, d.frames, 0)
	testing.expect_value(t, d.closes, 1)
}

@(private = "file")
Stale_State :: struct {
	d:                    ^Demo,
	fresh, stale, settled: bool,
}

@(private = "file")
stale_state: Stale_State

@(test)
abandoned_sequence_is_not_settled :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	f.complete_on_commit = 1
	d := Demo{encode = encode_ok}
	stale_state = {d = &d}
	defer stale_state = {}
	f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		frame(w)
		d := stale_state.d
		stale_state.fresh = frame_settled(d, win.gpu_snapshot(w))
		f.fail_attach = true // the next frame is drawn but never submitted
		frame(w)
		stale_state.stale = d.last_seq == 2 && !frame_settled(d, win.gpu_snapshot(w))
	}
	res := session(&d, &f)
	testing.expect(t, stale_state.fresh, "a committed, completed frame must settle")
	testing.expect(t, stale_state.stale, "an abandoned sequence must not settle")
	testing.expect_value(t, res.gpu.submitted, 1)
}

@(private = "file")
Late :: struct {
	posted: sync.Sema,
	worker: ^thread.Thread,
	completed_at_close: bool,
}

@(private = "file")
late: Late

@(test)
late_completion_is_awaited_before_one_close :: proc(t: ^testing.T) {
	f: win.Fake
	win.fake_init(&f)
	defer win.fake_destroy(&f)
	late = {}
	d := Demo{encode = encode_ok}
	f.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		frame(w)
		// lifetime: run_session frees the window only after its drain barrier, which awaits this thread.
		late.worker = thread.create_and_start_with_poly_data(w, proc(w: ^win.Window) {
			sync.sema_wait(&late.posted)
			time.sleep(20 * time.Millisecond)
			win.fake_complete(w, true)
		})
		// Without the thread nothing would complete the submission the drain awaits.
		if late.worker == nil {win.fake_complete(w, true)}
		win.request_close(w)
	}
	h := hooks()
	h.quiesce = proc(user: rawptr, reason: win.Reason) {
		sync.sema_post(&late.posted)
	}
	h.close = proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {
		snap := win.gpu_snapshot(w)
		late.completed_at_close = snap.settled && snap.completed == 1
		h_close(w, user, native, reason)
	}
	cfg := config(false)
	cfg.backend = &f.b
	res := win.run(cfg, h, &d)
	testing.expect(t, late.worker != nil)
	if late.worker != nil {thread.destroy(late.worker)}
	testing.expect(t, late.completed_at_close, "close ran before the submission completed")
	testing.expect_value(t, d.closes, 1)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect(t, win.result_ok(res))
	testing.expect_value(t, res.gpu.submitted, 1)
}
