package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import dec "../../decisions"

// Use the rendered record's signed axis and unreduced denominator. A valid
// source cell can be as large as max(i64)-1, so double only after widening.
center :: proc(a: dec.Region_Axis, dx, dy: i64) -> (u64, u64) {
	offset := dx if abs(a.axis) == 1 else dy
	cell := a.start + (offset if a.axis > 0 else -offset)
	return 2 * u64(cell) + 1, 2 * u64(a.denominator)
}

row :: proc(line: string) -> bool {
	cells, _ := strings.split(line, " ", context.temp_allocator)
	if len(cells) != 22 {return false}
	k: [22]u64
	for cell, i in cells {
		if len(cell) == 0 || len(cell) > 20 {return false}
		n: int
		if i >= 2 && i <= 9 || i == 11 || i == 12 {
			v, ok := strconv.parse_i64_of_base(cell, 10, &n)
			if !ok || n != len(cell) || fmt.tprintf("%d", v) != cell {return false}
			k[i] = u64(v)
		} else {
			v, ok := strconv.parse_u64_of_base(cell, 10, &n)
			if !ok || n != len(cell) || fmt.tprintf("%d", v) != cell {return false}
			k[i] = v
		}
	}
	if k[10] > 255 || k[15] > 3 || k[16] > 2 || k[19] > u64(max(u32)) || k[20] > 5 || k[21] > 5 {return false}
	d := dec.Pixel_Rect{i64(k[2]), i64(k[3]), i64(k[4]), i64(k[5])}
	c := dec.Pixel_Rect{i64(k[6]), i64(k[7]), i64(k[8]), i64(k[9])}
	p := dec.plan_region(k[0], k[1], d, c, u8(k[10]))
	x, y := i64(k[11]), i64(k[12])
	un, ud, vn, vd: u64
	if p.visible && x >= i64(p.x) && y >= i64(p.y) && x < i64(p.x+p.width) && y < i64(p.y+p.height) {
		dx, dy := x-i64(p.x), y-i64(p.y)
		un, ud = center(p.u, dx, dy)
		vn, vd = center(p.v, dx, dy)
	}
	s := dec.State{last_epoch = k[13], active_owner = k[13], capacity = 1}
	s.slots[0] = {dec.Phase(k[15]), k[14], dec.Path(k[16])}
	ticket := dec.Ticket{k[17], k[18], u32(k[19])}
	before := s
	req := dec.prepare_region(&s, ticket, dec.Draw_Fail(k[20]), k[0], k[1], d, c, u8(k[10]))
	if s != before || req.ticket != ticket {return false}
	if req.plan != p && req.plan != (dec.Region_Plan{status = req.plan.status}) {return false}
	r, encoded := dec.finish_region(&s, req, dec.Draw_Fail(k[21]))
	after := before
	if encoded {after.slots[0].phase = .Bound}
	if after != s {return false}
	f := r.fx
	fmt.printfln("%s | %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d",
		line, u8(p.status), int(p.visible), p.x, p.y, p.width, p.height, p.u.axis, p.u.start, p.u.denominator,
		p.v.axis, p.v.start, p.v.denominator, un, ud, vn, vd, u8(req.plan.status), int(req.plan.visible),
		u8(r.status), int(encoded), u8(s.slots[0].phase), s.slots[0].gen, u8(s.slots[0].path),
		f.epoch, f.pool_acq, f.pool_rel, f.input_acq, f.input_rel, f.image_acq, f.image_rel, f.cmd_acq, f.cmd_rel, f.submit, f.flush)
	return true
}

run :: proc(path: string) -> bool {
	raw, err := os.read_entire_file(path, context.allocator)
	if err != nil {return false}
	defer delete(raw)
	if len(raw) == 0 || raw[len(raw)-1] != '\n' {return false}
	seen := make(map[string]bool)
	defer delete(seen)
	text := string(raw)
	for line in strings.split_lines_iterator(&text) {
		if seen[line] || !row(line) {return false}
		seen[line] = true
		free_all(context.temp_allocator)
	}
	return len(seen) > 0
}

main :: proc() {
	if len(os.args) != 2 || !run(os.args[1]) {os.exit(3)}
}
