package gekko_pixel_buffer_decisions

// Pixel_Box is a half-open parent clip in target coordinates.
Pixel_Box :: struct {left, top, right, bottom: i64}

// prepare_scoped_region preserves the original destination when restricting the
// visible plan, so the source mapping does not change with the parent clip.
prepare_scoped_region :: proc "contextless" (
	s: ^State, ticket: Ticket, preflight: Draw_Fail, tw, th: u64,
	destination, clip: Pixel_Rect, orientation: u8, parent: Pixel_Box,
) -> Region_Request {
	failure := preflight
	if failure == .None {
		if tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS ||
			parent.left < 0 || parent.top < 0 || parent.right < parent.left ||
			parent.bottom < parent.top || parent.right > i64(tw) || parent.bottom > i64(th) {
			failure = .Target
		}
	}
	request := prepare_region(s, ticket, failure, tw, th, destination, clip, orientation)
	if request.plan.status != .Ok || !request.plan.visible {return request}
	plan := request.plan
	left := max(i64(plan.x), parent.left)
	top := max(i64(plan.y), parent.top)
	right := min(i64(plan.x)+i64(plan.width), parent.right)
	bottom := min(i64(plan.y)+i64(plan.height), parent.bottom)
	if right <= left || bottom <= top {
		request.plan = {}
		return request
	}
	if left == i64(plan.x) && top == i64(plan.y) &&
		right == i64(plan.x)+i64(plan.width) && bottom == i64(plan.y)+i64(plan.height) {
		return request
	}
	request.plan = plan_region(tw, th, destination, {left, top, right-left, bottom-top}, orientation)
	return request
}
