#+test
package gekko_pixel_buffer_decisions

import "core:testing"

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
