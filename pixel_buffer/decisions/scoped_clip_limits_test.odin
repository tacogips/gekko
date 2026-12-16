#+test
package gekko_pixel_buffer_decisions

import "core:testing"

// Use signed 128-bit arithmetic for the independent reference. The largest
// forward pixel center exceeds max(i64) despite the tiny target footprint.
@(test)
test_scoped_clip_extreme_centers :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	ticket := Ticket{owner = 1, generation = 1, slot = 0}
	constant :: max(i64)
	d := Pixel_Rect{16384 - constant, 16383 - constant, constant, constant - 1}
	clip := Pixel_Rect{0, 0, 16384, 16384}
	parent := Pixel_Box{16382, 16380, 16384, 16383}
	for o in 0..<8 {
		r := prepare_scoped_region(&s, ticket, .None, 16384, 16384, d, clip, u8(o), parent)
		p := r.plan
		testing.expect(t, r.ticket == ticket && p.status == .Ok && p.visible)
		testing.expect(t, p.x == 16382 && p.y == 16380 && p.width == 2 && p.height == 2)
		for y in 0..<2 {
			for x in 0..<2 {
				// Absolute coordinates in the original destination. Reverse
				// around the far source edge before exchanging axes.
				u := 2 * (i128(16382 + x) - i128(d.x)) + 1
				v := 2 * (i128(16380 + y) - i128(d.y)) + 1
				du, dv := 2 * i128(d.width), 2 * i128(d.height)
				if o == 1 || o == 2 || o == 4 || o == 5 {u = du - u}
				if o == 2 || o == 3 || o == 5 || o == 6 {v = dv - v}
				if o % 2 == 1 {
					u, v = v, u
					du, dv = dv, du
				}
				axes := [2]Region_Axis{p.u, p.v}
				for a, i in axes {
					delta := i128(x) if abs(a.axis) == 1 else i128(y)
					if a.axis < 0 {delta = -delta}
					testing.expect(t, 2 * (i128(a.start) + delta) + 1 == (u if i == 0 else v))
					testing.expect(t, 2 * i128(a.denominator) == (du if i == 0 else dv))
				}
			}
		}
	}
	empty := Pixel_Box{16384, 16384, 16384, 16384}
	overflow := Pixel_Rect{constant, 0, 1, 1}
	testing.expect_value(t, prepare_scoped_region(&s, ticket, .None, 16384, 16384, d, overflow, 0, empty).plan.status, Status.Overflow)
	testing.expect_value(t, prepare_scoped_region(&s, ticket, .None, max(u64), 16384, d, clip, 0, empty).plan.status, Status.Target)
	testing.expect(t, s == before)
}
