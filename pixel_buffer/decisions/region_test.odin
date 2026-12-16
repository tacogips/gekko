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

// Enumerate pixel membership independently of the planner's intersection math.
// Compare exact center coordinates against the forward display transforms.
@(test)
test_region_small_grid_oracle :: proc(t: ^testing.T) {
	for dx in -2..<3 {for dy in -2..<3 {for dw in 1..<4 {for dh in 1..<4 {
		for cx in -1..<3 {for cy in -1..<3 {for cw in 0..<3 {for ch in 0..<3 {
			d := Pixel_Rect{i64(dx), i64(dy), i64(dw), i64(dh)}
			c := Pixel_Rect{i64(cx), i64(cy), i64(cw), i64(ch)}
			for code in 0..<8 {
				p := plan_region(3, 3, d, c, u8(code))
				count := 0
				for y in 0..<3 {for x in 0..<3 {
					inside := x >= dx && x < dx+dw && y >= dy && y < dy+dh && x >= cx && x < cx+cw && y >= cy && y < cy+ch
					in_plan := p.visible && x >= int(p.x) && x < int(p.x+p.width) && y >= int(p.y) && y < int(p.y+p.height)
					if inside {count += 1}
					testing.expect(t, inside == in_plan)
					if !inside {continue}
					// a and b are odd numerators over 2*dw and 2*dh.
					a, b := i64(2*(x-dx)+1), i64(2*(y-dy)+1)
					an, bn := i64(2*dw), i64(2*dh)
					un, ud, vn, vd := a, an, b, bn
					switch code {
					case 1: un, ud, vn, vd = b, bn, an-a, an
					case 2: un, ud, vn, vd = an-a, an, bn-b, bn
					case 3: un, ud, vn, vd = bn-b, bn, a, an
					case 4: un, ud, vn, vd = an-a, an, b, bn
					case 5: un, ud, vn, vd = bn-b, bn, an-a, an
					case 6: un, ud, vn, vd = a, an, bn-b, bn
					case 7: un, ud, vn, vd = b, bn, a, an
					}
					for axis, i in ([2]Region_Axis{p.u, p.v}) {
						delta := i64(x)-i64(p.x)
						if axis.axis == 2 || axis.axis == -2 {delta = i64(y)-i64(p.y)}
						if axis.axis < 0 {delta = -delta}
						n, denom := 2*(axis.start+delta)+1, 2*axis.denominator
						if i == 0 {testing.expect(t, n*ud == un*denom)} else {testing.expect(t, n*vd == vn*denom)}
					}
				}}
				testing.expect(t, p.status == .Ok && p.visible == (count > 0))
				if count == 0 {testing.expect(t, p == (Region_Plan{}))}
			}
		}}}}
	}}}}
}

// Each endpoint is checked even when an earlier geometric intersection is empty.
@(test)
test_region_endpoint_overflow_and_precedence :: proc(t: ^testing.T) {
	valid := Pixel_Rect{0, 0, 1, 1}
	bad_endpoints := [4][2]Pixel_Rect{
		{{max(i64), 0, 1, 1}, valid},
		{{0, max(i64), 1, 1}, valid},
		{valid, {max(i64), 0, 1, 1}},
		{valid, {0, max(i64), 1, 1}},
	}
	for pair in bad_endpoints {
		p := plan_region(1, 1, pair[0], pair[1], 0)
		testing.expect(t, p.status == .Overflow && !p.visible)
	}
	// A zero-sized clip is legal, but it does not suppress endpoint validation.
	testing.expect(t, plan_region(1, 1, Pixel_Rect{max(i64), 0, 1, 1}, Pixel_Rect{0, 0, 0, 0}, 0).status == .Overflow)
	testing.expect(t, plan_region(1, 1, Pixel_Rect{max(i64), 0, 0, 1}, valid, 0).status == .Dimensions)
	testing.expect(t, plan_region(1, 1, Pixel_Rect{max(i64), 0, 0, 1}, valid, 8).status == .Input)
	testing.expect(t, plan_region(0, 1, Pixel_Rect{max(i64), 0, 0, 1}, valid, 8).status == .Target)
	// The greatest representable endpoint itself is valid and can be offscreen.
	testing.expect(t, plan_region(1, 1, Pixel_Rect{max(i64)-1, 0, 1, 1}, valid, 0) == (Region_Plan{}))
}

@(test)
test_region_rejection_payload_and_target_limits :: proc(t: ^testing.T) {
	r := Pixel_Rect{0, 0, 1, 1}
	for dims in ([6][2]u64{{0, 1}, {1, 0}, {16385, 1}, {1, 16385}, {max(u64), 1}, {1, max(u64)}}) {
		testing.expect(t, plan_region(dims[0], dims[1], r, r, 255) == (Region_Plan{status = .Target}))
	}
	testing.expect(t, plan_region(16384, 16384, r, r, 0).visible)
	testing.expect(t, plan_region(1, 1, r, r, 255) == (Region_Plan{status = .Input}))
	testing.expect(t, plan_region(1, 1, Pixel_Rect{0, 0, -1, 1}, r, 0) == (Region_Plan{status = .Dimensions}))
	testing.expect(t, plan_region(1, 1, Pixel_Rect{max(i64), 0, 1, 1}, r, 0) == (Region_Plan{status = .Overflow}))
}

@(test)
test_region_ticket_precedence_and_retry :: proc(t: ^testing.T) {
	s := State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	r := Pixel_Rect{0, 0, 1, 1}
	bad := Ticket{owner = 2, generation = 1, slot = 0}
	req := prepare_region(&s, bad, .Device, 0, 0, {}, {}, 255)
	testing.expect(t, req.plan == (Region_Plan{status = .Owner}) && s == before)
	res, encoded := finish_region(&s, req, .None)
	testing.expect(t, res.status == .Owner && res.fx == (Effects{}) && !encoded && s == before)
	ticket := Ticket{owner = 1, generation = 1, slot = 0}
	req = prepare_region(&s, ticket, .Device, 0, 0, {}, {}, 255)
	testing.expect(t, req.plan == (Region_Plan{status = .Device}) && s == before)
	res, encoded = finish_region(&s, req, .None)
	testing.expect(t, res.status == .Device && res.fx == (Effects{}) && !encoded && s == before)
	req = prepare_region(&s, ticket, .None, 1, 1, r, r, 0)
	res, encoded = finish_region(&s, req, .None)
	testing.expect(t, encoded && res.status == .Ok && res.fx == (Effects{cmd_acq = 1}) && s.slots[0].phase == .Bound)
}
