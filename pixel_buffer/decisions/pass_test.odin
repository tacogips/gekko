#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(test)
test_scoped_region_parent_and_precedence :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	ticket := Ticket{owner = 1, generation = 1, slot = 0}
	d := Pixel_Rect{-2, 1, 6, 3}
	clip := Pixel_Rect{0, 0, 5, 4}
	parent := Pixel_Box{1, 1, 2, 4}
	for orientation in 0..<8 {
		r := prepare_scoped_region(&s, ticket, .None, 5, 4, d, clip, u8(orientation), parent)
		expected := plan_region(5, 4, d, {1, 1, 1, 3}, u8(orientation))
		testing.expect(t, r.ticket == ticket && r.plan == expected)
	}
	empty := Pixel_Box{5, 4, 5, 4}
	testing.expect(t, prepare_scoped_region(&s, ticket, .None, 5, 4, d, clip, 0, empty).plan == (Region_Plan{}))
	testing.expect(t, prepare_scoped_region(&s, ticket, .None, 5, 4, d, clip, 255, empty).plan.status == .Input)
	invalid := Pixel_Box{-1, 0, 0, 0}
	testing.expect(t, prepare_scoped_region(&s, ticket, .None, 5, 4, d, clip, 255, invalid).plan.status == .Target)
	testing.expect(t, prepare_scoped_region(&s, ticket, .Device, 5, 4, d, clip, 255, invalid).plan.status == .Device)
	bad_ticket := Ticket{owner = 2, generation = 1, slot = 0}
	testing.expect(t, prepare_scoped_region(&s, bad_ticket, .Device, 5, 4, d, clip, 255, invalid).plan.status == .Owner)
	testing.expect(t, s == before)
}

@(test)
test_scoped_region_preserves_bound_sibling :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 2}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	s.slots[1] = {phase = .Ready, gen = 1, path = .Copy}
	first := Ticket{owner = 1, generation = 1, slot = 0}
	second := Ticket{owner = 1, generation = 1, slot = 1}
	rect := Pixel_Rect{0, 0, 4, 4}
	parent := Pixel_Box{0, 0, 4, 4}
	req := prepare_scoped_region(&s, first, .None, 4, 4, rect, rect, 0, parent)
	result, encoded := finish_region(&s, req, .None)
	testing.expect(t, encoded && result.status == .Ok && result.fx == (Effects{cmd_acq = 1}))
	bound := s
	request := prepare_scoped_region(&s, second, .None, 4, 4, rect, rect, 0, Pixel_Box{4, 4, 4, 4})
	result, encoded = finish_region(&s, request, .None)
	testing.expect(t, !encoded && result.status == .Ok && result.fx == (Effects{}) && s == bound)
	request = prepare_scoped_region(&s, second, .None, 4, 4, rect, rect, 0, parent)
	result, encoded = finish_region(&s, request, .Encoding)
	testing.expect(t, !encoded && result.status == .Encoding && result.fx == (Effects{}) && s == bound)
	result, encoded = finish_region(&s, request, .None)
	testing.expect(t, encoded && result.status == .Ok && result.fx == (Effects{cmd_acq = 1}))
	testing.expect(t, s.slots[0] == bound.slots[0] && s.slots[1].phase == .Bound)
}
