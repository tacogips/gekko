#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(test)
test_region_clipping_and_orientation :: proc(t: ^testing.T) {
	d := Pixel_Rect{-2, 1, 6, 3}
	c := Pixel_Rect{0, 0, 2, 4}
	p := plan_region(5, 4, d, c, 0)
	testing.expect(t, p.status == .Ok && p.visible)
	testing.expect(t, p.x == 0 && p.y == 1 && p.width == 2 && p.height == 3)
	testing.expect(t, p.u == (Region_Axis{1, 2, 6}) && p.v == (Region_Axis{2, 0, 3}))
	p = plan_region(5, 4, d, c, 1)
	testing.expect(t, p.u == (Region_Axis{2, 0, 3}) && p.v == (Region_Axis{-1, 3, 6}))
}

@(test)
test_region_rejections :: proc(t: ^testing.T) {
	d := Pixel_Rect{0, 0, 4, 4}
	c := Pixel_Rect{4, 0, 1, 1}
	testing.expect(t, plan_region(4, 4, d, c, 0) == (Region_Plan{}))
	testing.expect(t, plan_region(0, 4, d, c, 255).status == .Target)
	testing.expect(t, plan_region(4, 4, d, c, 255).status == .Input)
	c.width = -1
	testing.expect(t, plan_region(4, 4, d, c, 0).status == .Dimensions)
	c = {max(i64), 0, 1, 1}
	testing.expect(t, plan_region(4, 4, d, c, 0).status == .Overflow)
}

@(test)
test_region_all_orientations_and_clip_invariance :: proc(t: ^testing.T) {
	d := Pixel_Rect{-2, 1, 6, 3}
	c := Pixel_Rect{0, 0, 2, 4}
	expected := [8][2]Region_Axis{
		{{1, 2, 6}, {2, 0, 3}}, {{2, 0, 3}, {-1, 3, 6}},
		{{-1, 3, 6}, {-2, 2, 3}}, {{-2, 2, 3}, {1, 2, 6}},
		{{-1, 3, 6}, {2, 0, 3}}, {{-2, 2, 3}, {-1, 3, 6}},
		{{1, 2, 6}, {-2, 2, 3}}, {{2, 0, 3}, {1, 2, 6}},
	}
	for code in 0..<8 {
		p := plan_region(5, 4, d, c, u8(code))
		testing.expect(t, p.status == .Ok && p.visible)
		testing.expect(t, p.u == expected[code][0] && p.v == expected[code][1])
		q := plan_region(5, 4, d, Pixel_Rect{1, 0, 1, 4}, u8(code))
		testing.expect(t, q.visible && q.x == 1 && q.width == 1)
		// Moving the left scissor edge by one advances only the selected x axis.
		pairs := [2][2]Region_Axis{{p.u, q.u}, {p.v, q.v}}
		for pair in pairs {
			step: i64
			if pair[0].axis == 1 {step = 1} else if pair[0].axis == -1 {step = -1}
			testing.expect(t, pair[1].axis == pair[0].axis && pair[1].denominator == pair[0].denominator)
			testing.expect(t, pair[1].start == pair[0].start + step)
		}
	}
}

@(test)
test_region_half_open_and_large_coordinates :: proc(t: ^testing.T) {
	d := Pixel_Rect{0, 0, 2, 2}
	clips := [4]Pixel_Rect{{2, 0, 1, 1}, {0, 2, 1, 1}, {-1, 0, 1, 1}, {0, -1, 1, 1}}
	for c in clips {
		testing.expect(t, plan_region(4, 4, d, c, 0) == (Region_Plan{}))
	}
	p := plan_region(4, 4, Pixel_Rect{min(i64), 0, max(i64), 1}, Pixel_Rect{0, 0, 1, 1}, 0)
	testing.expect(t, p == (Region_Plan{}))
	p = plan_region(4, 4, Pixel_Rect{-1, 0, max(i64), 1}, Pixel_Rect{0, 0, 1, 1}, 2)
	testing.expect(t, p.visible && p.u.start == max(i64)-2 && p.u.denominator == max(i64))
	testing.expect(t, plan_region(4, 4, Pixel_Rect{1, 0, max(i64), 1}, d, 0).status == .Overflow)
}

@(test)
test_region_transaction :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	ticket := Ticket{owner = 1, generation = 1, slot = 0}
	rect := Pixel_Rect{0, 0, 3, 5}
	empty := Pixel_Rect{0, 5, 3, 1}
	bad := prepare_region(&s, ticket, .Device, 0, 0, {}, {}, 255)
	testing.expect(t, !bad.plan.visible && bad.plan.status == .Device)
	skip := prepare_region(&s, ticket, .None, 3, 5, rect, empty, 0)
	res, encoded := finish_region(&s, skip, .None)
	testing.expect(t, !encoded && res.status == .Ok && s == before && res.fx == (Effects{}))
	req := prepare_region(&s, ticket, .None, 3, 5, rect, rect, 0)
	testing.expect(t, req.plan.visible && s == before)
	res, encoded = finish_region(&s, req, .Encoding)
	testing.expect(t, !encoded && res.status == .Encoding && s == before && res.fx == (Effects{}))
	res, encoded = finish_region(&s, req, .None)
	testing.expect(t, encoded && s.slots[0].phase == .Bound && res.fx == (Effects{cmd_acq = 1}))
	bound := s
	res, encoded = finish_region(&s, req, .None)
	testing.expect(t, !encoded && res.status == .Phase && s == bound && res.fx == (Effects{}))
}
