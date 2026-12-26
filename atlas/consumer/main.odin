#+build darwin
package main

// External consumer of the public atlas API only: no test hooks, no private helper, no CoreText,
// AppKit, window, paths or text import. It plays the host with native Metal calls: it uploads a
// raw padded bitmap into a page texture, draws two regions (one negative-origin, edge clipped)
// into its own offscreen target with a borrowed encoder, submits and waits as the host would,
// and reads every byte back. Exit code 0 only if every check passed. Prints one CONSUMER line.

import "core:fmt"
import "core:mem"
import "core:os"
import atlas ".."
import gpu "../../gpu"
import m "../../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

PAGE :: 8
TARGET :: 16
SRC_W :: 4
SRC_H :: 4
STRIDE :: 4 * SRC_W + 4 // padded rows; the last row needs no padding

src_byte :: proc(i, j, c: int) -> byte {
	switch c {
	case 0:
		return byte(10 + i) // B
	case 1:
		return byte(40 + j) // G
	case 2:
		return byte(70 + i + j) // R
	}
	return 200 // A
}

// Exits while `r` still holds its references when the final drain cannot be proven.
close_renderer :: proc(r: ^m.Renderer) {
	m.drain_fault_arm_named(os.get_env("GEKKO_DRAIN_FAULT", context.temp_allocator))
	if !m.renderer_destroy_checked(r) {
		fmt.eprintln("renderer teardown failed: native references retained")
		os.exit(4)
	}
}

run :: proc() -> (ok: bool) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if status, reason := m.renderer_init_checked(&r); status != .Ready {
		fmt.eprintfln("renderer: %s", reason)
		delete(reason)
		return false
	}
	defer close_renderer(&r)

	pipe: atlas.Pipeline
	if err := atlas.init(&pipe, &r); err != .None {
		fmt.eprintln("init:", err)
		return false
	}
	defer atlas.destroy(&pipe)
	pages: [1]atlas.Texture
	if err := atlas.create(&pipe, &pages[0], {PAGE, PAGE}); err != .None {
		fmt.eprintln("create:", err)
		return false
	}
	defer atlas.release(&pages[0])

	// Zero the page, then place a padded 4x4 bitmap at (2, 2).
	zeros: [4 * PAGE * PAGE]byte
	if err := atlas.upload(&pipe, &pages[0], {0, 0, PAGE, PAGE}, zeros[:], 0, 4 * PAGE); err != .None {
		fmt.eprintln("upload zeros:", err)
		return false
	}
	bitmap: [STRIDE * (SRC_H - 1) + 4 * SRC_W]byte
	for j in 0 ..< SRC_H {
		for i in 0 ..< SRC_W {
			for c in 0 ..< 4 {
				bitmap[j * STRIDE + 4 * i + c] = src_byte(i, j, c)
			}
		}
	}
	if err := atlas.upload(&pipe, &pages[0], {2, 2, SRC_W, SRC_H}, bitmap[:], 0, STRIDE); err != .None {
		fmt.eprintln("upload bitmap:", err)
		return false
	}

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, TARGET, TARGET, false)
	if td == nil {
		return false
	}
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private) // never CPU visible: read back only through the blit below
	target := r.device->newTextureWithDescriptor(td)
	if target == nil {
		fmt.eprintln("target allocation failed")
		return false
	}
	defer target->release()
	readback := r.device->newBufferWithLength(NS.UInteger(4 * TARGET * TARGET), MTL.ResourceOptions{})
	if readback == nil {
		fmt.eprintln("readback buffer allocation failed")
		return false
	}
	defer readback->release()

	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := pass->colorAttachments()->object(0)
	att->setTexture(target)
	att->setLoadAction(.Clear)
	att->setClearColor(MTL.ClearColor{0, 0, 0, 0})
	att->setStoreAction(.Store)
	cmd := r.queue->commandBuffer()
	enc := cmd->renderCommandEncoderWithDescriptor(pass)
	if enc == nil {
		fmt.eprintln("encoder allocation failed")
		return false
	}
	gpu.restore_full(enc, {TARGET, TARGET})
	draws := [2]atlas.Draw {
		{page = 0, atlas = {2, 2}, size = {SRC_W, SRC_H}, origin = {3, 5}, scissor = {0, 0, TARGET, TARGET}},
		{page = 0, atlas = {2, 2}, size = {SRC_W, SRC_H}, origin = {-2, -2}, scissor = {0, 0, TARGET, TARGET}},
	}
	stats: atlas.Stats
	view, perr := atlas.preflight(&pipe, enc, target, {TARGET, TARGET}, pages[:], draws[:])
	eerr := atlas.Error.None
	if perr == .None {
		eerr = atlas.emit_prepared(&view, 0, len(draws), &stats)
	}
	enc->endEncoding()
	if perr != .None || eerr != .None {
		fmt.eprintln("preflight/emit:", perr, eerr)
		return false
	}
	// The host's own blit copies the target into CPU-visible storage inside the same submission.
	blit := cmd->blitCommandEncoder()
	blit->copyFromTexture(
		target, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{TARGET, TARGET, 1},
		readback, 0, NS.UInteger(4 * TARGET), NS.UInteger(4 * TARGET * TARGET),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if cmd->status() != .Completed {
		fmt.eprintln("command did not complete")
		return false
	}

	out := ([^]byte)(readback->contents())[:4 * TARGET * TARGET]
	ok = true
	for y in 0 ..< TARGET {
		for x in 0 ..< TARGET {
			want: [4]byte
			// Region A: target (3 + i, 5 + j) shows source texel (i, j).
			if i, j := x - 3, y - 5; i >= 0 && i < SRC_W && j >= 0 && j < SRC_H {
				want = {src_byte(i, j, 0), src_byte(i, j, 1), src_byte(i, j, 2), src_byte(i, j, 3)}
			}
			// Region B at (-2, -2): only local (2..3, 2..3) is visible at target (0..1, 0..1).
			if i, j := x + 2, y + 2; i >= 0 && i < SRC_W && j >= 0 && j < SRC_H {
				want = {src_byte(i, j, 0), src_byte(i, j, 1), src_byte(i, j, 2), src_byte(i, j, 3)}
			}
			got := [4]byte{out[4 * (y * TARGET + x)], out[4 * (y * TARGET + x) + 1], out[4 * (y * TARGET + x) + 2], out[4 * (y * TARGET + x) + 3]}
			if got != want {
				fmt.eprintfln("pixel (%d,%d): got %v want %v", x, y, got, want)
				ok = false
			}
		}
	}
	want_stats := atlas.Stats {
		draws          = 2,
		flushes        = 1,
		pipeline_binds = 1,
		texture_binds  = 1,
		constant_bytes = 96,
		draw_calls     = 1,
		instances      = 2,
	}
	if stats != want_stats {
		fmt.eprintfln("stats %v want %v", stats, want_stats)
		ok = false
	}
	return ok
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ok := run()
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	code := 0 if ok && outstanding == 0 else 1
	fmt.printfln("CONSUMER ok=%d outstanding=%d code=%d", 1 if ok else 0, outstanding, code)
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
