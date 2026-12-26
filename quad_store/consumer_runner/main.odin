#+build darwin
package main

// Host fixture for the independent quad_store client in ../consumer. This program owns every
// native step the client must never see: the Metal device through gpu.renderer_init, the render
// target, the command buffer, the encoder, the immediate reference render, submission, waits,
// readback and cleanup. The client receives only public gpu handles and ordinary data. Built
// WITHOUT test hooks.
//
// For 1x and 2x surfaces it renders the same ordered, overlapping, translucent scene twice: once
// with the immediate renderer (gpu.emit_quads) and once through the client's persistent store with
// an independent immediate draw between spans, and requires every BGRA byte to be identical. It
// then rebuilds a larger frame (growth), re-encodes the cached frame without rebuilding, and
// rebuilds an invisible frame (zero draws). It prints `CONSUMER ok=1 outstanding=0 code=0` only
// when every check passed and every allocation was released.

import "core:fmt"
import "core:mem"
import "core:os"
import gpu "../../gpu"
import consumer "../consumer"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Host :: struct {
	r:      gpu.Renderer,
	target: ^MTL.Texture,
	w, h:   int,
	lw, lh: f64,
}

// Setup fault seam, set by setup_test.odin or GEKKO_SETUP_FAULT. A normal run leaves it .None.
Setup_Fault :: enum {
	None,
	Descriptor, // the target texture descriptor is nil
	Target, // the target texture is nil
}

@(thread_local)
setup_fault: Setup_Fault
// Frames this thread started to encode, so a test can require that a failed setup drew nothing.
@(thread_local)
draw_calls: int

fail :: proc(code: ^int, format: string, args: ..any) {
	fmt.eprintfln(format, ..args)
	code^ = 1
}

host_up :: proc(h: ^Host, scale: int) -> bool {
	h.lw, h.lh = 64, 48
	h.w, h.h = 64 * scale, 48 * scale
	if status, reason := gpu.renderer_init_checked(&h.r); status != .Ready {
		fmt.eprintfln("renderer: %s", reason)
		delete(reason)
		return false
	}
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(h.w), NS.UInteger(h.h), false)
	if td == nil || setup_fault == .Descriptor {
		return false
	}
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Shared)
	h.target = nil if setup_fault == .Target else h.r.device->newTextureWithDescriptor(td)
	return h.target != nil
}

host_down :: proc(h: ^Host) {
	gpu.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	// Exiting here keeps the only handles until the process ends; returning would drop them.
	if !gpu.renderer_destroy_checked(&h.r) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
	if h.target != nil {
		h.target->release()
		h.target = nil
	}
}

// Open a clear pass through the public gpu helper.
open_pass :: proc(h: ^Host, clear: gpu.Clear_Color) -> (cmd: ^gpu.Command, enc: ^gpu.Encoder) {
	draw_calls += 1
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	pass->colorAttachments()->object(0)->setTexture(h.target)
	cmd = h.r.queue->commandBuffer()
	enc = gpu.begin_clear(&h.r, cmd, pass, {h.w, h.h}, clear)
	if enc != nil {
		gpu.restore_full(enc, {h.w, h.h})
	}
	return
}

finish :: proc(h: ^Host, cmd: ^gpu.Command, enc: ^gpu.Encoder) -> []u8 {
	gpu.end_overlay(enc)
	cmd->commit()
	cmd->waitUntilCompleted()
	if !gpu.completed(cmd) {
		return nil
	}
	buf := make([]u8, h.w * h.h * 4)
	h.target->getBytes_bytesPerRow_fromRegion_mipmapLevel(
		raw_data(buf),
		NS.UInteger(h.w * 4),
		MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(h.w), NS.UInteger(h.h), 1}},
		0,
	)
	return buf
}

item :: proc(run: int, x, y, w, h: f64, rgba: [4]f32) -> consumer.Item {
	return {quad = {bounds = {x, y, w, h}, clip = {0, 0, 64, 48}, rgba = rgba}, run = run}
}

quads_of :: proc(items: []consumer.Item, run: int) -> [dynamic]gpu.Quad {
	out := make([dynamic]gpu.Quad)
	for it in items {
		if it.run == run {
			append(&out, it.quad)
		}
	}
	return out
}

// The scene: three runs of overlapping translucent fills plus an independent draw between runs.
scene :: proc(extra: int) -> [dynamic]consumer.Item {
	items := make([dynamic]consumer.Item)
	append(&items, item(0, 4, 4, 30, 20, {1, 0, 0, 0.5}))
	append(&items, item(0, 20, 10, 30, 20, {0, 0, 1, 0.5}))
	append(&items, item(0, 10.25, 6.5, 12.5, 40.25, {0, 1, 0, 0.75}))
	append(&items, item(1, 2, 30, 50, 10.75, {1, 1, 0, 0.3}))
	append(&items, item(1, 5, 5, 8, 8, {0, 0, 0, 0})) // a transparent miss inside a run
	append(&items, item(1, 30.5, 2.5, 20, 40, {1, 0, 1, 0.6}))
	append(&items, item(2, 40.25, 20.5, 20, 25, {0.2, 0.8, 0.4, 0.5}))
	for k in 0 ..< extra {
		append(&items, item(3, f64(k % 20) * 2.5, f64((k / 20) % 12) * 3.25, 7.5, 6.25, {0.5, 0.25, 0.75, 0.4}))
	}
	return items
}

// Reference: the immediate renderer, run by run with the same independent draw between runs.
reference :: proc(h: ^Host, items: []consumer.Item, runs: int, mid: []gpu.Quad, clear: gpu.Clear_Color) -> []u8 {
	NS.scoped_autoreleasepool()
	cmd, enc := open_pass(h, clear)
	if enc == nil {
		return nil
	}
	for run in 0 ..< runs {
		q := quads_of(items, run)
		gpu.emit_quads(&h.r, enc, {h.lw, h.lh}, {h.w, h.h}, q[:], nil)
		delete(q)
		if run + 1 < runs {
			gpu.emit_quads(&h.r, enc, {h.lw, h.lh}, {h.w, h.h}, mid, nil)
		}
	}
	return finish(h, cmd, enc)
}

// Client: draw each accepted span from the persistent store with the same draw between runs.
through_store :: proc(h: ^Host, f: ^consumer.Frame, runs: int, mid: []gpu.Quad, clear: gpu.Clear_Color) -> []u8 {
	NS.scoped_autoreleasepool()
	if consumer.frame_validate(f) != .None {
		return nil
	}
	cmd, enc := open_pass(h, clear)
	if enc == nil {
		return nil
	}
	for i in 0 ..< len(f.spans) {
		if consumer.frame_encode_span(f, enc, i) != .None {
			gpu.end_overlay(enc)
			return nil
		}
		if i + 1 < runs {
			gpu.emit_quads(&h.r, enc, {h.lw, h.lh}, {h.w, h.h}, mid, nil)
		}
	}
	return finish(h, cmd, enc)
}

same :: proc(a, b: []u8) -> int {
	if a == nil || b == nil || len(a) != len(b) {
		return -2
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return i
		}
	}
	return -1
}

run_scale :: proc(scale: int, code: ^int) {
	h: Host
	// Registered on the empty owner: a failed setup still tears down a renderer that reached Ready.
	defer host_down(&h)
	if !host_up(&h, scale) {
		fail(code, "scale %d: host setup failed", scale)
		return
	}
	f: consumer.Frame
	if e := consumer.frame_init(&f, &h.r); e != .None {
		fail(code, "scale %d: frame_init: %v", scale, e)
		return
	}
	defer consumer.frame_destroy(&f)
	clear := gpu.Clear_Color{0.1, 0.2, 0.3, 0.5}
	mid := [?]gpu.Quad{{bounds = {0, 20, 64, 3.5}, clip = {0, 0, 64, 48}, rgba = {1, 1, 1, 0.5}}}

	// Small frame, then a frame large enough to grow the buffer (extra = 300 -> more than 4096 bytes).
	for extra in ([?]int{0, 300, 40}) {
		items := scene(extra)
		defer delete(items)
		if e := consumer.frame_build(&f, items[:], {h.lw, h.lh}, {h.w, h.h}); e != .None {
			fail(code, "scale %d extra %d: frame_build: %v", scale, extra, e)
			return
		}
		runs := 4 if extra > 0 else 3
		want := reference(&h, items[:], runs, mid[:], clear)
		got := through_store(&h, &f, runs, mid[:], clear)
		if d := same(want, got); d != -1 {
			fail(code, "scale %d extra %d: store differs from the reference at byte %d", scale, extra, d)
			delete(want)
			delete(got)
			return
		}
		// A cached frame re-encodes with no rebuild and no upload.
		uploads := f.uploads
		again := through_store(&h, &f, runs, mid[:], clear)
		if d := same(want, again); d != -1 || f.uploads != uploads {
			fail(code, "scale %d extra %d: cached re-encode differs at byte %d or uploaded", scale, extra, d)
		}
		delete(want)
		delete(got)
		delete(again)
	}
	// An invisible frame has no spans: nothing is drawn and the clear color remains.
	hidden := [?]consumer.Item{item(0, 4, 4, 10, 10, {1, 0, 0, 0})}
	if e := consumer.frame_build(&f, hidden[:], {h.lw, h.lh}, {h.w, h.h}); e != .None || len(f.spans) != 0 {
		fail(code, "scale %d: an invisible frame produced spans or failed: %v", scale, e)
		return
	}
	if e := consumer.frame_encode_span(&f, nil, 0); e != .Invalid_Range {
		fail(code, "scale %d: encoding a span of an invisible frame: %v", scale, e)
	}
	fmt.printfln("CONSUMER scale=%d creations=%d uploads=%d bytes=%d", scale, f.creations, f.uploads, f.bytes)
}

main :: proc() {
	base := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, base)
	context.allocator = mem.tracking_allocator(&track)
	code := 0
	switch os.get_env("GEKKO_SETUP_FAULT", context.temp_allocator) {
	case "descriptor":
		setup_fault = .Descriptor
	case "target":
		setup_fault = .Target
	}
	{
		NS.scoped_autoreleasepool()
		run_scale(1, &code)
		run_scale(2, &code)
	}
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	context.allocator = base
	mem.tracking_allocator_destroy(&track)
	if outstanding != 0 {
		code = 3
	}
	fmt.printfln("CONSUMER ok=%d outstanding=%d code=%d", 1 if code == 0 else 0, outstanding, code)
	os.exit(code)
}
