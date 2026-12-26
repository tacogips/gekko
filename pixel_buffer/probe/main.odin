#+build darwin
package main

// Minimal production-only link probe. It names every public procedure of pixel_buffer so the
// dependency closure and linked frameworks of a real application can be inspected with
// deps.py and otool. It imports no test harness, no window, UI or AppKit package.
//
// Exit 0 only when every rejection below matches its documented status.

import "core:fmt"
import "core:os"
import ObjC "core:sys/darwin/ObjectiveC"
import "../../gpu"
import pb "../"

main :: proc() {
	r: gpu.Renderer
	if status, err := gpu.renderer_init_checked(&r, context.allocator); status != .Ready {
		fmt.eprintfln("renderer unavailable: %s", err)
		delete(err)
		os.exit(2)
	}
	defer gpu.renderer_destroy(&r)

	// Runtime evidence of Metal validation: the device class is an MTLDebug* wrapper under
	// MTL_DEBUG_LAYER=1. check.py requires it for validated runs.
	device_class := ObjC.class_getName(ObjC.object_getClass(ObjC.id(rawptr(gpu.borrow_device(&r)))))
	fmt.printfln("VALIDATION device_class=%s command_class=none", device_class)

	pool: pb.Pool
	ok := true
	check :: proc(ok: ^bool, what: string, got, want: pb.Status) {
		if got != want {
			fmt.eprintfln("%s: got %v want %v", what, got, want)
			ok^ = false
		}
	}
	check(&ok, "acquire on closed pool", func_acquire(&pool), .Closed)
	check(&ok, "init", pb.init(&pool, &r, 2), .Ok)
	check(&ok, "acquire nil", func_acquire(&pool), .Input)
	ticket := pb.Ticket{owner = 1, generation = 1, slot = 0}
	check(&ok, "draw", pb.draw(&pool, ticket, &r, nil, nil, .Straight), .Stale)
	rect := pb.Pixel_Rect{0, 0, 1, 1}
	region := pb.Region{rect, rect, pb.Orientation.CW90}
	st, encoded := pb.draw_region(&pool, ticket, &r, nil, nil, .Straight, region)
	check(&ok, "draw_region", st, .Stale)
	if encoded {ok = false}
	check(&ok, "cancel", pb.cancel(&pool, ticket), .Stale)
	check(&ok, "poll", pb.poll(&pool, ticket), .Stale)
	check(&ok, "destroy", pb.destroy(&pool), .Ok)
	c := pb.counters()
	pb.reset_counters()
	fmt.printfln("PROBE ok=%v cache_made=%d", ok, c.cache_made)
	if !ok {os.exit(1)}
}

func_acquire :: proc(p: ^pb.Pool) -> pb.Status {
	_, st := pb.acquire(p, nil, .Direct_Only)
	return st
}
