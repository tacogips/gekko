#+test
#+build darwin
package gekko_pixel_buffer

import "core:testing"
import gpu "../gpu"
import dec "decisions"

@(private = "file")
PASS_SEAMS :: #config(PIXEL_BUFFER_PASS_SEAMS, false)

@(private = "file")
worker_body :: proc(cell: ^Pass_Cell, id: Pass_ID, user: rawptr) -> Status {
	(^bool)(user)^ = true
	return .Ok
}

@(private = "file")
worker_paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> Status {
	(^bool)(user)^ = true
	return .Ok
}

@(test)
test_pass_worker_rejection :: proc(t: ^testing.T) {
	testing.expect_value(t, pthread_main_np(), i32(0))
	called := false
	testing.expect_value(t, with_pass(nil, nil, nil, {}, worker_body, &called), Status.Owner)
	testing.expect_value(t, paint_in_pass(nil, 0, nil, worker_paint, &called), Status.Owner)
	st, issued := draw_region_in_pass(nil, 0, nil, nil, {}, .Straight, {})
	testing.expect_value(t, st, Status.Owner)
	testing.expect(t, !issued && !called)
}

// The default worker run exercises the scalar gate. The inline run additionally
// checks that the actual adapter rejects bad identities before following them.
@(test)
test_pass_private :: proc(t: ^testing.T) {
	state := dec.Pass_State{phase = .Body, active_serial = 7}
	observation := dec.Pass_Admission{main_thread = true}
	testing.expect_value(t, dec.pass_admit(&state, observation), dec.Status.Owner)
	testing.expect_value(t, state.first_error, dec.Status.Ok)
	when PASS_SEAMS {
		testing.expect_value(t, pthread_main_np(), i32(1))
		pass_state = {phase = .Body, active_serial = 7}
		pass_cell = 7
		defer {
			pass_state = {}
			pass_cell = 0
			scope = {}
		}
		// Even an uninitialized scope must reject nil without dereferencing it.
		testing.expect_value(t, pass_enter(&pass_cell, 7, nil, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		copied := Pass_Cell(7)
		testing.expect_value(t, pass_enter(&copied, 7, nil, .Painting), Status.Owner)
		testing.expect_value(t, pass_enter(&pass_cell, 8, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		pass_cell = 0
		testing.expect_value(t, pass_enter(&pass_cell, 7, nil, .Painting), Status.Stale)
		testing.expect_value(t, pass_state.first_error, dec.Status.Stale)

		// A foreign renderer masks damage to the registered renderer. Once the
		// registered identity is supplied, the damage is sticky even if repaired.
		pass_state = {phase = .Body, active_serial = 9}
		pass_cell = 9
		registered, other: gpu.Renderer
		scope.renderer = &registered
		scope.snapshot = registered
		registered.state = .Ready
		testing.expect_value(t, pass_enter(&pass_cell, 9, &other, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Ok)
		testing.expect_value(t, pass_enter(&pass_cell, 9, &registered, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.first_error, dec.Status.Owner)
		registered = scope.snapshot
		testing.expect_value(t, pass_enter(&pass_cell, 9, &registered, .Painting), Status.Owner)
		testing.expect_value(t, pass_state.phase, dec.Pass_Phase.Body)

		// An empty parent must not hide an invalid painter. In particular, a
		// nil painter is rejected before observing the (here nil) command.
		pass_state = {phase = .Body, active_serial = 10}
		pass_cell = 10
		scope = {renderer = &registered, snapshot = registered}
		testing.expect_value(t, paint_in_pass(&pass_cell, 10, &registered, nil, nil), Status.Input)
		testing.expect_value(t, pass_state.first_error, dec.Status.Input)
		testing.expect_value(t, pass_state.phase, dec.Pass_Phase.Body)
	}
}
