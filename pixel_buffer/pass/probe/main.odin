#+build darwin
package main

import pb "../.."
import gpu "../../../gpu"

// Compile and link the public host contract without any test fixture.
paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	return .Ok
}

body :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	r := (^gpu.Renderer)(user)
	if status := pb.paint_in_pass(cell, id, r, paint, nil); status != .Ok {return status}
	result, _ := pb.draw_region_in_pass(cell, id, r, nil, {}, .Straight, {})
	return result
}

main :: proc() {
	// Invalid native handles must return before the callback or any Metal work.
	pool: pb.Pool
	_, status := pb.acquire(&pool, nil, .Direct_Only)
	if status != .Closed {panic("closed pool accepted a frame")}
	if pb.with_pass(nil, nil, nil, {}, body, nil) != .Input {panic("accepted nil handles")}
}
