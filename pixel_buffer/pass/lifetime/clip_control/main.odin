package main

import "core:fmt"
import "core:os"
import dec "../../../decisions"

// The child already trims the left edge of the destination. Its parent
// removes another two columns, but UV coordinates must still start at x=-2.
main :: proc() {
	s := dec.State{last_epoch = 1, active_owner = 1, capacity = 1}
	s.slots[0] = {phase = .Ready, gen = 1, path = .Direct}
	before := s
	ticket := dec.Ticket{owner = 1, generation = 1, slot = 0}
	dst := dec.Pixel_Rect{-2, -1, 12, 9}
	clip := dec.Pixel_Rect{1, 1, 8, 6}
	skip := dec.prepare_scoped_region(&s, ticket, .None, 10, 8, dst, clip, 0, {0, 0, 1, 8})
	empty, issued := dec.finish_region(&s, skip, .None)
	if issued || empty.status != .Ok || empty.fx != (dec.Effects{}) || s != before {
		os.exit(2)
	}
	req := dec.prepare_scoped_region(&s, ticket, .None, 10, 8, dst, clip, 0, {3, 2, 7, 6})
	p := req.plan
	if req.ticket != ticket || !p.visible || p.status != .Ok || s != before {
		os.exit(2)
	}
	if p.x != 3 || p.y != 2 || p.width != 4 || p.height != 4 {
		fmt.eprintfln("parent-window rect=%d,%d,%d,%d", p.x, p.y, p.width, p.height)
		os.exit(1)
	}
	if p.u != (dec.Region_Axis{1, 5, 12}) || p.v != (dec.Region_Axis{2, 3, 9}) {
		fmt.eprintfln("source-origin u=%d,%d,%d v=%d,%d,%d", p.u.axis, p.u.start, p.u.denominator,
		              p.v.axis, p.v.start, p.v.denominator)
		os.exit(1)
	}
	draw, encoded := dec.finish_region(&s, req, .None)
	if draw.status != .Ok || s.slots[0].phase != .Bound {os.exit(2)}
	cancel := dec.apply(&s, {op = .Cancel, ticket = ticket, cmd = .Not_Enqueued})
	if cancel.status != .Ok || s.slots[0].phase != .Vacant ||
	   cancel.fx != (dec.Effects{input_rel = 1, image_rel = 1, cmd_rel = 1, flush = 1}) {
		os.exit(2)
	}
	if !encoded || draw.fx != (dec.Effects{cmd_acq = 1}) {
		if draw.fx != (dec.Effects{}) {os.exit(2)}
		fmt.eprintfln("visible-retry issued=%v retains=%d releases=%d", encoded, draw.fx.cmd_acq, cancel.fx.cmd_rel)
		os.exit(1)
	}
	fmt.println("scoped parent-window source-origin visible-retry balanced")
}
