#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(test)
test_pass_admission_and_exit :: proc(t: ^testing.T) {
	s := Pass_State{}
	good := Pass_Admission{true, true, true, true, true, true}
	testing.expect(t, pass_admit(&s, good) == .Closed)
	testing.expect(t, pass_reserve(&s) == .Ok && s.active_serial == 1)
	testing.expect(t, pass_admit(&s, good) == .Busy)
	s.phase = .Body
	bad := good
	bad.id_matches, bad.cell_intact = false, false
	testing.expect(t, pass_admit(&s, bad) == .Stale && s.first_error == .Ok)
	bad = good
	bad.renderer_matches, bad.renderer_intact = false, false
	testing.expect(t, pass_admit(&s, bad) == .Owner && s.first_error == .Ok)
	bad = good
	bad.cell_intact = false
	testing.expect(t, pass_admit(&s, bad) == .Stale && s.first_error == .Stale)
	bad = good
	bad.renderer_intact = false
	testing.expect(t, pass_admit(&s, bad) == .Owner && s.first_error == .Stale)
	testing.expect(t, pass_body_exit(&s, false, false, 255) == .Stale)
	testing.expect(t, s.phase == .Closing && s.active_serial == 0)
	testing.expect(t, pass_normalize(22) == .GPU_Error && pass_normalize(23) == .Input)
	s = {last_serial = max(u64)}
	testing.expect(t, pass_reserve(&s) == .Exhausted && s.phase == .Idle)
}

@(test)
test_pass_lifecycle :: proc(t: ^testing.T) {
	s := Pass_State{}
	good := Pass_Admission{true, true, true, true, true, true}
	testing.expect(t, pass_reserve(&s) == .Ok)
	testing.expect(t, pass_open_result(&s, false, .Input) == .Input)
	testing.expect(t, !pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Input && s.phase == .Idle)
	testing.expect(t, pass_reserve(&s) == .Ok && s.active_serial == 2)
	testing.expect(t, pass_open_result(&s, true, .Owner) == .Owner)
	testing.expect(t, pass_finish_close(&s) == .Busy)
	testing.expect(t, pass_take_end(&s) && !pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Owner)
	testing.expect(t, pass_reserve(&s) == .Ok && s.active_serial == 3)
	testing.expect(t, pass_open_result(&s, true, .Ok) == .Ok)
	testing.expect(t, pass_child_enter(&s, good, .Painting) == .Ok)
	testing.expect(t, pass_body_exit(&s, false, false, 255) == .Busy && s.phase == .Painting)
	testing.expect(t, pass_child_enter(&s, good, .Drawing) == .Busy)
	testing.expect(t, pass_child_exit(&s, 255) == .Input)
	testing.expect(t, pass_child_enter(&s, good, .Drawing) == .Input)
	testing.expect(t, pass_body_exit(&s, true, true, 0) == .Input)
	testing.expect(t, pass_take_end(&s) && !pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Input && s.last_serial == 3)
	testing.expect(t, pass_admit(&s, good) == .Closed)
}

@(test)
test_pass_missing_encoder_is_encoding_failure :: proc(t: ^testing.T) {
	s := Pass_State{}
	testing.expect(t, pass_reserve(&s) == .Ok)
	testing.expect(t, pass_open_result(&s, false, .Ok) == .Encoding)
	testing.expect(t, s.phase == .Closing && s.active_serial == 0)
	testing.expect(t, !pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Encoding)
	testing.expect(t, pass_reserve(&s) == .Ok && s.active_serial == 2)
}

@(test)
test_pass_paint_preflight_before_empty_skip :: proc(t: ^testing.T) {
	good := Pass_Admission{true, true, true, true, true, true}
	for mask in 0 ..< 8 {
		s := Pass_State{}
		testing.expect(t, pass_reserve(&s) == .Ok)
		testing.expect(t, pass_open_result(&s, true, .Ok) == .Ok)
		testing.expect(t, pass_child_enter(&s, good, .Painting) == .Ok)
		has_paint := mask & 1 != 0
		command_ready := mask & 2 != 0
		parent_nonempty := mask & 4 != 0
		decision := pass_prepare_paint(&s, has_paint, command_ready, parent_nonempty)
		expected := Status.Ok
		if !has_paint {expected = .Input} else if !command_ready {expected = .Phase}
		testing.expect(t, decision.status == expected)
		testing.expect(t, decision.invoke == (expected == .Ok && parent_nonempty))
		testing.expect(t, s.first_error == expected)
	}
	s := Pass_State{}
	decision := pass_prepare_paint(&s, true, true, true)
	testing.expect(t, decision.status == .Busy && !decision.invoke && s.first_error == .Ok)
}

@(test)
test_pass_open_observation_precedence :: proc(t: ^testing.T) {
	for mask in 0 ..< 8 {
		device_ok := mask & 1 != 0
		command_ready := mask & 2 != 0
		target_ok := mask & 4 != 0
		expected := Status.Ok
		if !device_ok {expected = .Device} else if !command_ready {expected = .Phase} else if !target_ok {expected = .Target}
		testing.expect(t, pass_open_observation(device_ok, command_ready, target_ok) == expected)
	}
}
