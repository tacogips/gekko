package main

import "core:fmt"
import gpu "../../../gpu"
import gt "../../../gputest"
import pb "../.."

Probe :: struct {
	r: ^gpu.Renderer,
	cell: ^pb.Pass_Cell,
	id: pb.Pass_ID,
	mode: int,
	calls: int,
	pool: pb.Pool,
	ticket: pb.Ticket,
}

paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	p := (^Probe)(user)
	require(pb.paint_in_pass(p.cell, p.id, r, nil, nil) == .Busy)
	p.calls += 1
	q := [1]gpu.Quad{{{0, 0, 8, 6}, {0, 0, 8, 6}, {0, 1, 0, 1}}}
	if p.calls == 2 {q[0].bounds.width = 2}
	gpu.emit_quads(r, enc, {8, 6}, pixels, q[:], nil)
	return .Ok
}

body :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	p := (^Probe)(user)
	if p.cell != nil {
		require(p.cell == cell && id > p.id)
		require(pb.paint_in_pass(cell, p.id, p.r, paint, user) == .Stale)
	}
	p.cell, p.id = cell, id
	copy := cell^
	require(pb.paint_in_pass(&copy, id, p.r, paint, user) == .Owner)
	zero: pb.Pool
	require(pb.destroy(&zero) == .Busy)
	require(pb.init(&zero, p.r, 1) == .Busy)
	require(pb.with_pass(nil, nil, nil, {}, nil, nil) == .Busy)
	if p.mode == 2 {
		cell^ = 0
		return .Ok
	}
	if p.mode == 3 {
		require(pb.paint_in_pass(cell, id, p.r, nil, nil) == .Input)
		return .Device
	}
	if p.mode == 4 {
		require(pb.paint_in_pass(cell, id, p.r, paint, user) == .Ok)
		region := pb.Region{destination = {0, 0, 8, 6}, clip = {0, 0, 1, 1}}
		st, issued := pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.ticket, .Straight, region)
		require(st == .Ok && !issued)
		region.clip = {0, 0, 5, 6}
		st, issued = pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.ticket, .Straight, region)
		require(st == .Ok && issued)
		require(pb.cancel(&p.pool, p.ticket) == .Busy)
		require(pb.poll(&p.pool, p.ticket) == .Busy)
	}
	return pb.paint_in_pass(cell, id, p.r, paint, user)
}

run :: proc(f: ^gt.Fixture, p: ^Probe, mode: int) {
	p.mode, p.calls = mode, 0
	c: gt.Color
	k: gt.Command
	o := pb.Pass_Options{pixels = {8, 6}, parent = {1, 2, 6, 5}, load = .Clear, clear = {1, 0, 0, 1}}
	if mode == 1 || mode == 3 {o.parent = {}}
	require(gt.make_color(f, &c, o.pixels, .Shared) == .Ok)
	defer gt.release_color(&c)
	require(gt.begin(f, &k, &c, o.pixels) == .Ok)
	if mode == 4 {
		src := blue_source()
		img, acquired := pb.acquire(&p.pool, pb.Buffer(src), .Allow_Copy)
		CFRelease(src)
		require(acquired == .Ok)
		p.ticket = img.ticket
	}
	start := pb.counters()
	st := pb.with_pass(p.r, gt.handle(&k), gt.target(&c), o, body, p)
	require(pb.paint_in_pass(p.cell, p.id, p.r, paint, p) == .Closed)
	end := pb.counters()
	require(end.encoder_begins == start.encoder_begins+1 && end.encoder_ends == start.encoder_ends+1)
	require(end.command_retained == start.command_retained+u64(mode == 4))
	require(end.draw_calls == start.draw_calls+u64(mode == 4))
	require(p.calls == int(mode == 0)+2*int(mode == 4))
	if mode == 2 || mode == 3 {
		require(st == (mode == 2 ? pb.Status.Stale : pb.Status.Input))
		require(gt.discard(&k) == .Ok)
		return
	}
	require(st == .Ok)
	require(gt.stage_bgra(&k, o.pixels) == .Ok)
	require(gt.commit(&k) == .Ok && gt.wait(&k) == .Ok)
	defer gt.close(&k)
	if mode == 4 {
		require(pb.poll(&p.pool, p.ticket) == .Ok)
		require(pb.counters().command_released == start.command_released+1)
	}
	data, status := gt.take_bgra(&k)
	require(status == .Ok && len(data) == 8*6*4)
	defer delete(data)
	for y in 0 ..< 6 {
		for x in 0 ..< 8 {
			i := (y*8+x)*4
			inside := (mode == 0 || mode == 4) && x >= 1 && x < 6 && y >= 2 && y < 5
			blue := inside && mode == 4 && x >= 2 && x < 5
			green := inside && !blue
			require(data[i] == (blue ? 255 : 0) && data[i+3] == 255)
			require(data[i+1] == (green ? 255 : 0) && data[i+2] == (inside ? 0 : 255))
		}
	}
}

main :: proc() {
	f: gt.Fixture
	init_status := gt.init(&f)
	if init_status != .Ok {fmt.eprintln("fixture initialization failed:", init_status)}
	require(init_status == .Ok)
	p := Probe{r = gt.renderer(&f)}
	require(pb.init(&p.pool, p.r, 1) == .Ok)
	for mode in ([6]int{0, 1, 2, 3, 0, 4}) {run(&f, &p, mode)}
	require(pb.destroy(&p.pool) == .Ok)
	require(gt.destroy(&f) == .Ok)
	fmt.println("scoped pass: 6 scopes, 192 pixels, paint/video/paint, 2 discarded commands")
}

require :: proc(ok: bool, loc := #caller_location) {
	if !ok {panic("readback failure", loc)}
}
