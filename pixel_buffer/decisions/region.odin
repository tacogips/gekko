package gekko_pixel_buffer_decisions

// Rectangles use half-open target-pixel coordinates.
Pixel_Rect :: struct {x, y, width, height: i64}
Region_Axis :: struct {axis: i32, start, denominator: i64}
Region_Plan :: struct {
	status: Status,
	visible: bool,
	x, y, width, height: u32,
	u, v: Region_Axis,
}

plan_region :: proc "contextless" (tw, th: u64, d, c: Pixel_Rect, orientation: u8) -> Region_Plan {
	if tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS {return {status = .Target}}
	if orientation > 7 {return {status = .Input}}
	if d.width <= 0 || d.height <= 0 || c.width < 0 || c.height < 0 {return {status = .Dimensions}}
	if d.x > max(i64)-d.width || d.y > max(i64)-d.height || c.x > max(i64)-c.width || c.y > max(i64)-c.height {return {status = .Overflow}}
	dx, dy := d.x+d.width, d.y+d.height
	cx, cy := c.x+c.width, c.y+c.height
	lx, ly := max(i64(0), d.x, c.x), max(i64(0), d.y, c.y)
	hx, hy := min(i64(tw), dx, cx), min(i64(th), dy, cy)
	if hx <= lx || hy <= ly {return {}}
	xf := Region_Axis{1, lx-d.x, d.width}
	xr := Region_Axis{-1, dx-lx-1, d.width}
	yf := Region_Axis{2, ly-d.y, d.height}
	yr := Region_Axis{-2, dy-ly-1, d.height}
	p := Region_Plan{visible = true, x = u32(lx), y = u32(ly), width = u32(hx-lx), height = u32(hy-ly)}
	switch orientation {
	case 0: p.u, p.v = xf, yf
	case 1: p.u, p.v = yf, xr
	case 2: p.u, p.v = xr, yr
	case 3: p.u, p.v = yr, xf
	case 4: p.u, p.v = xr, yf
	case 5: p.u, p.v = yr, xr
	case 6: p.u, p.v = xf, yr
	case 7: p.u, p.v = yf, xf
	}
	return p
}

// prepare_region never publishes a Bound slot. Only finish_region can
// commit it after a successful draw into the host command buffer.
Region_Request :: struct {
	ticket: Ticket,
	plan: Region_Plan,
}

prepare_region :: proc "contextless" (s: ^State, ticket: Ticket, preflight: Draw_Fail, w, h: u64, destination, clip: Pixel_Rect, orientation: u8) -> Region_Request {
	scratch := s^
	gate := apply(&scratch, Step{op = .Draw, ticket = ticket, draw_fail = preflight})
	if gate.status != .Ok {return {ticket, {status = gate.status}}}
	return {ticket, plan_region(w, h, destination, clip, orientation)}
}

finish_region :: proc "contextless" (s: ^State, request: Region_Request, failure: Draw_Fail) -> (result: Result, encoded: bool) {
	if !request.plan.visible || request.plan.status != .Ok {
		return {status = request.plan.status}, false
	}
	result = apply(s, Step{op = .Draw, ticket = request.ticket, draw_fail = failure})
	return result, result.status == .Ok && result.fx.cmd_acq == 1
}
