#+build darwin
package main

// External consumer of the public surface API only: no test hooks, no private helper, no
// application or window import. It plays the window owner with native Metal calls, produces a
// frame with a borrowed painter, composites it 1:1 into its own destination and reads every
// byte back. Exit code 0 only if every check passed. Prints one CONSUMER line.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import gpu "../../gpu"
import m "../../metal"
import surface ".."
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Mail :: struct {
	done: u32,
	bad:  u32,
}

done_cb :: proc "c" (user: rawptr, cmd: ^gpu.Command) {
	context = runtime.default_context()
	mb := (^Mail)(user)
	if gpu.completed(cmd) {
		intrinsics.atomic_add(&mb.done, 1)
	} else {
		intrinsics.atomic_add(&mb.bad, 1)
	}
}

await :: proc(mb: ^Mail) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 500 * time.Millisecond {
		if intrinsics.atomic_load(&mb.done) == 1 && intrinsics.atomic_load(&mb.bad) == 0 {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

// One frame of the given size: red corner pixel (0,0) over a blue clear, composited into a
// magenta destination. Returns false on any mismatch.
frame :: proc(r: ^gpu.Renderer, c: ^surface.Compositor, t: ^surface.Target, size: surface.Size) -> bool {
	NS.scoped_autoreleasepool()
	if err := surface.ensure(c, t, size); err != .None {
		fmt.eprintln("ensure:", err)
		return false
	}
	p: surface.Producer
	enc, tex, err := surface.begin(c, t, surface.Clear{0, 0, 1, 1}, &p)
	if err != .None || enc == nil || tex == nil {
		fmt.eprintln("begin:", err)
		return false
	}
	quad := [1]gpu.Quad{{bounds = {0, 0, 1, 1}, clip = {0, 0, f64(size.x), f64(size.y)}, rgba = {1, 0, 0, 1}}}
	gpu.emit_quads(r, enc, {f64(size.x), f64(size.y)}, {size.x, size.y}, quad[:], nil)

	prod, pres: Mail
	pblock := NS.Block_createLocalWithParam(&prod, done_cb)
	wblock := NS.Block_createLocalWithParam(&pres, done_cb)
	defer pblock->release()
	defer wblock->release()
	cmd, aerr := surface.end_attach(&p, pblock)
	if aerr != .None || cmd == nil {
		surface.discard(&p)
		fmt.eprintln("end_attach:", aerr)
		return false
	}
	surface.commit(&p)

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, NS.UInteger(size.x), NS.UInteger(size.y), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Shared)
	dest := r.device->newTextureWithDescriptor(td)
	if dest == nil {
		fmt.eprintln("destination")
		return false
	}
	defer dest->release()
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := pass->colorAttachments()->object(0)
	att->setTexture(dest)
	att->setLoadAction(.Clear)
	att->setClearColor(MTL.ClearColor{1, 0, 1, 1})
	att->setStoreAction(.Store)
	win := r.queue->commandBuffer()
	if cerr := surface.composite(c, t, win, pass, size, wblock); cerr != .None {
		fmt.eprintln("composite:", cerr)
		return false
	}
	win->commit()
	cmd->waitUntilCompleted()
	win->waitUntilCompleted()
	if !await(&prod) || !await(&pres) {
		fmt.eprintln("missing completion callback")
		return false
	}
	ok := true
	px := make([]u8, size.x * size.y * 4)
	defer delete(px)
	dest->getBytes_bytesPerRow_fromRegion_mipmapLevel(
		raw_data(px),
		NS.UInteger(size.x * 4),
		MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(size.x), NS.UInteger(size.y), 1}},
		0,
	)
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			i := (y * size.x + x) * 4
			want := surface.Pixel{255, 0, 0, 255} // BGRA of the blue clear
			if x == 0 && y == 0 {
				want = {0, 0, 255, 255} // BGRA of the red quad
			}
			got := surface.Pixel{px[i], px[i + 1], px[i + 2], px[i + 3]}
			src, perr := surface.probe(t, x, y)
			if got != want || src != want || perr != .None {
				fmt.eprintfln("pixel (%d,%d): dest %v source %v want %v (%v)", x, y, got, src, want, perr)
				ok = false
			}
		}
	}
	if _, perr := surface.probe(t, size.x, 0); perr != .Invalid_Argument {
		fmt.eprintln("probe at x == width must fail:", perr)
		ok = false
	}
	return ok
}

exercise :: proc() -> bool {
	NS.scoped_autoreleasepool()
	r: gpu.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		fmt.eprintln("renderer:", reason)
		delete(reason)
		return false
	}
	defer m.renderer_destroy(&r)
	c: surface.Compositor
	if err := surface.init(&c, &r); err != .None {
		fmt.eprintln("init:", err)
		return false
	}
	defer surface.destroy(&c)
	t: surface.Target
	defer surface.release(&t)
	ok := true
	for size in ([?]surface.Size{{3, 5}, {3, 5}, {4, 2}, {1, 1}}) {
		ok = frame(&r, &c, &t, size) && ok
	}
	if surface.size_of_target(&t) != (surface.Size{1, 1}) {
		ok = false
	}
	return ok
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ok := exercise()
	code := 0 if ok else 1
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	if outstanding != 0 {
		code = 3
	}
	fmt.printfln("CONSUMER ok=%d outstanding=%d code=%d", 1 if ok else 0, outstanding, code)
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
