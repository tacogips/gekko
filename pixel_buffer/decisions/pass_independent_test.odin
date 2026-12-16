#+test
package gekko_pixel_buffer_decisions

import "core:testing"

// Closing a scope permits reuse with a fresh serial; exhaustion must never
// wrap the serial or disturb the prior idle state.
@(test)
test_pass_reuse_and_serial_exhaustion :: proc(t: ^testing.T) {
	s := Pass_State{last_serial = max(u64) - 1}
	valid := Pass_Admission{true, true, true, true, true, true}
	testing.expect(t, pass_reserve(&s) == .Ok)
	testing.expect(t, s.active_serial == max(u64) && s.phase == .Opening)
	testing.expect(t, pass_open_result(&s, true, .Ok) == .Ok)
	testing.expect(t, pass_admit(&s, valid) == .Ok)
	testing.expect(t, pass_body_exit(&s, true, true, 0) == .Ok)
	testing.expect(t, pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Ok && s.phase == .Idle)
	before := s
	testing.expect(t, pass_reserve(&s) == .Exhausted && s == before)
}

// Illegal lifecycle operations must leave every field intact, including an
// outstanding native encoder obligation and a previously latched error.
@(test)
test_pass_illegal_transitions_preserve_state :: proc(t: ^testing.T) {
	for phase_value in 0..<6 {
		phase := Pass_Phase(phase_value)
		initial := Pass_State{phase = phase, last_serial = 11, active_serial = 11, first_error = .Phase, end_owed = true}
		if phase != .Idle {
			s := initial
			testing.expect(t, pass_reserve(&s) == .Busy && s == initial)
		}
		if phase != .Opening {
			s := initial
			testing.expect(t, pass_open_result(&s, true, .Ok) == .Busy && s == initial)
		}
		if phase != .Body {
			s := initial
			testing.expect(t, pass_body_exit(&s, false, false, 255) == .Busy && s == initial)
		}
		if phase != .Painting && phase != .Drawing {
			s := initial
			testing.expect(t, pass_child_exit(&s, 255) == .Busy && s == initial)
		}
		if phase != .Closing {
			s := initial
			testing.expect(t, !pass_take_end(&s) && s == initial)
		}
		s := initial
		testing.expect(t, pass_finish_close(&s) == .Busy && s == initial)
	}
}

// Check every combination of identity observations and phase against the
// specified rejection order, including whether an integrity failure latches.
@(test)
test_pass_admission_exhaustive :: proc(t: ^testing.T) {
	for phase_value in 0..<6 {
		for bits in 0..<64 {
			v := Pass_Admission{
				bits & 1 != 0, bits & 2 != 0, bits & 4 != 0,
				bits & 8 != 0, bits & 16 != 0, bits & 32 != 0,
			}
			s := Pass_State{phase = Pass_Phase(phase_value), active_serial = 7}
			want := Status.Ok
			latched := Status.Ok
			switch {
			case !v.main_thread: want = .Owner
			case s.phase == .Idle: want = .Closed
			case s.phase != .Body: want = .Busy
			case !v.cell_matches: want = .Owner
			case !v.id_matches: want = .Stale
			case !v.cell_intact: want = .Stale; latched = .Stale
			case !v.renderer_matches: want = .Owner
			case !v.renderer_intact: want = .Owner; latched = .Owner
			}
			testing.expect(t, pass_admit(&s, v) == want)
			testing.expect(t, s.first_error == latched && s.phase == Pass_Phase(phase_value) && s.active_serial == 7)
		}
	}
}

// Every possible callback byte is either a defined status or Input.
@(test)
test_pass_callback_byte_domain :: proc(t: ^testing.T) {
	for raw in 0..<256 {
		expected := Status.Input
		if raw <= 22 {expected = Status(raw)}
		testing.expect(t, pass_normalize(u8(raw)) == expected)
	}
}

// Enumerate target pixels independently of rectangle intersection.
@(test)
test_scoped_region_pixel_oracle :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	ticket := Ticket{owner = 1, generation = 1, slot = 0}
	for dx in -2..<4 {
		for dy in -2..<4 {
			d := Pixel_Rect{i64(dx), i64(dy), 3, 2}
			for left in 0..<4 {
				for top in 0..<4 {
					parent := Pixel_Box{i64(left), i64(top), 3, 3}
					for orientation in 0..<8 {
						p := prepare_scoped_region(&s, ticket, .None, 3, 3, d, {0, 1, 3, 2}, u8(orientation), parent).plan
						count := 0
						for y in 0..<3 {
							for x in 0..<3 {
								expected := x >= dx && x < dx+3 && y >= dy && y < dy+2 && y >= 1 && x >= left && y >= top
								actual := p.visible && x >= int(p.x) && x < int(p.x+p.width) && y >= int(p.y) && y < int(p.y+p.height)
								testing.expect(t, expected == actual)
								if expected {count += 1}
							}
						}
						testing.expect(t, p.status == .Ok && p.visible == (count > 0))
						if p.visible {
							x, y := i64(p.x)-d.x, i64(p.y)-d.y
							xf, xr := Region_Axis{1, x, 3}, Region_Axis{-1, 2-x, 3}
							yf, yr := Region_Axis{2, y, 2}, Region_Axis{-2, 1-y, 2}
							eu, ev: Region_Axis
							switch orientation {
							case 0: eu, ev = xf, yf
							case 1: eu, ev = yf, xr
							case 2: eu, ev = xr, yr
							case 3: eu, ev = yr, xf
							case 4: eu, ev = xr, yf
							case 5: eu, ev = yr, xr
							case 6: eu, ev = xf, yr
							case 7: eu, ev = yf, xf
							}
							testing.expect(t, p.u == eu && p.v == ev)
						}
					}
				}
			}
		}
	}
	testing.expect(t, s == before)
}

// An admitted preflight failure must remain the result through child exit,
// body exit, and encoder retirement even when later checks also fail.
@(test)
test_pass_paint_failure_survives_cleanup :: proc(t: ^testing.T) {
	s := Pass_State{}
	admission := Pass_Admission{true, true, true, true, true, true}
	testing.expect(t, pass_reserve(&s) == .Ok)
	testing.expect(t, pass_open_result(&s, true, .Ok) == .Ok)
	testing.expect(t, pass_child_enter(&s, admission, .Painting) == .Ok)
	decision := pass_prepare_paint(&s, false, false, false)
	testing.expect(t, decision.status == .Input && !decision.invoke)
	testing.expect(t, pass_child_exit(&s, 22) == .Input)
	testing.expect(t, pass_body_exit(&s, false, false, 255) == .Input)
	testing.expect(t, s.active_serial == 0 && s.end_owed)
	testing.expect(t, pass_finish_close(&s) == .Busy)
	testing.expect(t, pass_take_end(&s) && !pass_take_end(&s))
	testing.expect(t, pass_finish_close(&s) == .Input && s.phase == .Idle)
}

// Exit must inspect both integrity observations before invalidation, while
// preserving any error already reported by an earlier sibling.
@(test)
test_pass_body_exit_precedence_exhaustive :: proc(t: ^testing.T) {
	priors := [?]Status{.Ok, .Phase}
	raw_values := [?]u8{0, 22, 23, 255}
	for prior in priors {
		for bits in 0..<4 {
			for raw in raw_values {
				cell_ok := bits & 1 != 0
				renderer_ok := bits & 2 != 0
				s := Pass_State{phase = .Body, last_serial = 9, active_serial = 9, first_error = prior, end_owed = true}
				want := prior
				if want == .Ok {
					switch {
					case !cell_ok: want = .Stale
					case !renderer_ok: want = .Owner
					case raw > 22: want = .Input
					case: want = Status(raw)
					}
				}
				testing.expect(t, pass_body_exit(&s, cell_ok, renderer_ok, raw) == want)
				testing.expect(t, s.first_error == want && s.phase == .Closing && s.active_serial == 0)
				testing.expect(t, s.last_serial == 9 && s.end_owed)
				testing.expect(t, pass_take_end(&s) && !pass_take_end(&s))
				testing.expect(t, pass_finish_close(&s) == want && s.phase == .Idle)
			}
		}
	}
}
