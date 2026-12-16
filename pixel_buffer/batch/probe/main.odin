package main

// Minimal production-only external link probe for pixel_buffer draw_layers and
// the full public lifecycle. Imports no gputest, Metal, CoreVideo, window, UI, or
// replay packages so deps.py and otool -L can verify the exact production closure.

import "core:fmt"
import "core:os"
import ObjC "core:sys/darwin/ObjectiveC"
import "../../../gpu"
import pb "../../"

main :: proc() {
	r: gpu.Renderer
	if err := gpu.renderer_init(&r, context.allocator); err != "" {
		fmt.eprintfln("renderer unavailable: %s", err)
		delete(err)
		os.exit(2)
	}
	defer gpu.renderer_destroy(&r)

	dev_cls := ObjC.class_getName(ObjC.object_getClass(ObjC.id(rawptr(gpu.borrow_device(&r)))))
	fmt.printfln("VALIDATION device_class=%s command_class=none", dev_cls)

	pool: pb.Pool
	ok := true
	check :: proc(ok: ^bool, what: string, got, want: pb.Status) {
		if got != want {
			fmt.eprintfln("%s: got %v want %v", what, got, want)
			ok^ = false
		}
	}

	// Verify MAX_LAYERS, Layer, Batch_Result, and draw_layers public API surface.
	#assert(pb.MAX_LAYERS == 16)
	rect := pb.Pixel_Rect{0, 0, 4, 4}
	region := pb.Region{destination = rect, clip = rect, orientation = .CW90}
	ticket := pb.Ticket{owner = 1, generation = 1, slot = 0}
	one := [1]pb.Layer{{ticket = ticket, alpha = .Straight, region = region}}

	st_closed, res_closed := pb.draw_layers(&pool, &r, nil, nil, one[:])
	check(&ok, "draw_layers closed", st_closed, .Closed)
	if res_closed != (pb.Batch_Result{}) {ok = false}

	check(&ok, "init", pb.init(&pool, &r, 4), .Ok)
	_, acq_st := pb.acquire(&pool, nil, .Direct_Only)
	check(&ok, "acquire nil", acq_st, .Input)

	st_empty, res_empty := pb.draw_layers(&pool, &r, nil, nil, nil)
	check(&ok, "draw_layers empty", st_empty, .Input)
	if res_empty != (pb.Batch_Result{}) {ok = false}

	st_nil, res_nil := pb.draw_layers(&pool, &r, nil, nil, one[:])
	check(&ok, "draw_layers nil cmd/target", st_nil, .Input)
	if res_nil != (pb.Batch_Result{}) {ok = false}

	check(&ok, "draw", pb.draw(&pool, ticket, &r, nil, nil, .Straight), .Stale)
	st_reg, enc_reg := pb.draw_region(&pool, ticket, &r, nil, nil, .Straight, region)
	check(&ok, "draw_region", st_reg, .Stale)
	if enc_reg {ok = false}

	check(&ok, "cancel", pb.cancel(&pool, ticket), .Stale)
	check(&ok, "poll", pb.poll(&pool, ticket), .Stale)
	check(&ok, "destroy", pb.destroy(&pool), .Ok)

	c := pb.counters()
	pb.reset_counters()
	fmt.printfln("BATCH_PROBE ok=%v max_layers=%d cache_made=%d pipeline_binds=%d", ok, pb.MAX_LAYERS, c.cache_made, c.pipeline_binds)
	if !ok {os.exit(1)}
}
