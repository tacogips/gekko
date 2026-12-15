#+test
package gekko_metal

// Offscreen GPU readback: the same encode_quads pass as the window path, rendered into
// a private BGRA8Unorm texture, blitted to a shared buffer, read on the CPU.
// No window or drawable is involved; a missing GPU fails the test.

import "core:math"
import "core:testing"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

Readback :: struct {
	bytes:  []byte, // borrowed from buffer->contents(); valid until `buffer` is released
	stride: int,
	w, h:   int,
	buffer: ^MTL.Buffer,
}

@(private)
align_up :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

// Renders `quads` into a fresh w x h target and returns the bytes. Caller releases
// `rb.buffer` after comparison.
@(private)
render_offscreen :: proc(
	t: ^testing.T,
	r: ^Renderer,
	lw, lh: f64,
	w, h: int,
	quads: []Quad,
	clear: MTL.ClearColor,
	stats: ^Encode_Stats = nil,
) -> (
	rb: Readback,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	// Validate the size before any allocation; checked arithmetic for stride = align_up(4*w, 256).
	if !testing.expectf(t, w > 0 && h > 0 && w <= 1 << 14 && h <= 1 << 14, "target size %dx%d out of range", w, h) {
		return
	}
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := r.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "texture allocation") {
		return
	}
	defer tex->release()

	stride := align_up(4 * w, 256)
	if !testing.expect(t, stride >= 4 * w && stride % 256 == 0 && stride * h / h == stride, "stride arithmetic") {
		return
	}
	buffer := r.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		return
	}

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)

	cmd := r.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		buffer->release()
		return
	}
	enc_ok: bool
	err: string
	if stats == nil {
		enc_ok, err = encode_quads(r, cmd, rpd, lw, lh, quads, clear)
	} else {
		enc_ok, err = encode_quads_stats(r, cmd, rpd, lw, lh, quads, stats, clear)
	}
	if !testing.expectf(t, enc_ok, "encode_quads: %s", err) {
		buffer->release()
		return
	}

	blit := cmd->blitCommandEncoder()
	if !testing.expect(t, blit != nil, "blit encoder") {
		buffer->release()
		return
	}
	blit->copyFromTexture(
		tex,
		0,
		0,
		MTL.Origin{0, 0, 0},
		MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
		buffer,
		0,
		NS.UInteger(stride),
		NS.UInteger(stride * h),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expectf(t, cmd->status() == .Completed, "command status %v", cmd->status()) {
		buffer->release()
		return
	}

	rb = Readback {
		bytes  = ([^]byte)(buffer->contents())[:stride * h],
		stride = stride,
		w      = w,
		h      = h,
		buffer = buffer,
	}
	return rb, true
}

// RGBA at pixel (x, y); the texture stores BGRA.
@(private)
pixel :: proc(rb: Readback, x, y: int) -> [4]int {
	o := y * rb.stride + 4 * x
	return {int(rb.bytes[o + 2]), int(rb.bytes[o + 1]), int(rb.bytes[o + 0]), int(rb.bytes[o + 3])}
}

@(private)
near :: proc(t: ^testing.T, got: [4]int, want: [4]int, what: string, tol := 1) {
	for i in 0 ..< 4 {
		d := got[i] - want[i]
		if d < 0 {d = -d}
		testing.expectf(t, d <= tol, "%s: got %v want %v", what, got, want)
		if d > tol {return}
	}
}

@(private = "file")
RED :: Quad{bounds = {0, 0, 8, 6}, clip = {1, 1, 4, 3}, rgba = {1, 0, 0, 1}}
@(private = "file")
BLUE :: Quad{bounds = {3, 2, 4, 3}, clip = {0, 0, 8, 6}, rgba = {0, 0, 1, 0.5}}

@(private = "file")
check_scene :: proc(t: ^testing.T, r: ^Renderer) {
	// 8x6 points rendered at 16x12 pixels (2x); probe positions are chosen for 2x and
	// verified again at 1x by the caller with their own expectations.
	quads := [?]Quad{RED, BLUE}
	rb, ok := render_offscreen(t, r, 8, 6, 16, 12, quads[:], {0, 0, 0, 1})
	if !ok {return}
	defer rb.buffer->release()
	near(t, pixel(rb, 1, 2), {0, 0, 0, 255}, "outside clip is black")
	near(t, pixel(rb, 2, 2), {255, 0, 0, 255}, "red")
	near(t, pixel(rb, 6, 4), {128, 0, 128, 255}, "blue over red")
	near(t, pixel(rb, 10, 4), {0, 0, 128, 255}, "blue over black")
	near(t, pixel(rb, 6, 10), {0, 0, 0, 255}, "below blue")

	rev := [?]Quad{BLUE, RED}
	rb2, ok2 := render_offscreen(t, r, 8, 6, 16, 12, rev[:], {0, 0, 0, 1})
	if !ok2 {return}
	defer rb2.buffer->release()
	near(t, pixel(rb2, 6, 4), {255, 0, 0, 255}, "reversed order: red on top")
}

@(test)
gpu_offscreen_readback :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	check_scene(t, &r)

	// 1x: 8x6 pixels. Red covers x 1..5, y 1..4; blue x 3..7, y 2..5.
	{
		quads := [?]Quad{RED, BLUE}
		rb, ok := render_offscreen(t, &r, 8, 6, 8, 6, quads[:], {0, 0, 0, 1})
		if ok {
			defer rb.buffer->release()
			near(t, pixel(rb, 0, 2), {0, 0, 0, 255}, "1x outside clip")
			near(t, pixel(rb, 2, 2), {255, 0, 0, 255}, "1x red")
			near(t, pixel(rb, 3, 2), {128, 0, 128, 255}, "1x overlap")
			near(t, pixel(rb, 6, 3), {0, 0, 128, 255}, "1x blue over black")
			near(t, pixel(rb, 3, 5), {0, 0, 0, 255}, "1x outside blue")
		}
	}

	// New odd-sized target: stale dimensions would misplace or clip the result.
	{
		quads := [?]Quad{{bounds = {0, 0, 8, 6}, clip = {0, 0, 8, 6}, rgba = {0, 1, 0, 1}}}
		rb, ok := render_offscreen(t, &r, 8, 6, 13, 7, quads[:], {0, 0, 0, 1})
		if ok {
			defer rb.buffer->release()
			near(t, pixel(rb, 0, 0), {0, 255, 0, 255}, "odd target first pixel")
			near(t, pixel(rb, 12, 6), {0, 255, 0, 255}, "odd target last pixel")
		}
	}

	// Empty list still clears and stores.
	{
		rb, ok := render_offscreen(t, &r, 8, 6, 16, 12, nil, {0, 0, 1, 1})
		if ok {
			defer rb.buffer->release()
			near(t, pixel(rb, 7, 5), {0, 0, 255, 255}, "empty list keeps clear color")
		}
	}

	// Translucent destination distinguishes alpha factors: source-over gives
	// a + b*(1-a) = 0.75 -> 191, not 1.0 (One/One, as in the Rust reference).
	{
		quads := [?]Quad{BLUE}
		rb, ok := render_offscreen(t, &r, 8, 6, 16, 12, quads[:], {0, 0, 0, 0.5})
		if ok {
			defer rb.buffer->release()
			near(t, pixel(rb, 10, 4), {0, 0, 128, 191}, "translucent destination alpha")
		}
	}
}

// Differential: every pixel of the GPU result must match a CPU model built from
// quad_pixel_box plus source-over blending, at several fractional and odd scales.
// Opaque and translucent quads, clipped and unclipped, one sliver covering no center.
@(test)
gpu_matches_cpu_model :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	quads := [?]Quad {
		{bounds = {0.25, 0.25, 5.5, 3.25}, clip = {0, 0, 8, 6}, rgba = {1, 0, 0, 1}},
		// Covers no pixel center at any tested size: skipped between two drawn quads.
		{bounds = {2, 2, 0.01, 0.01}, clip = {0, 0, 8, 6}, rgba = {1, 1, 1, 1}},
		{bounds = {-2, 1.125, 6.75, 9}, clip = {1.25, 0.75, 5.125, 4.25}, rgba = {0, 1, 0, 0.5}},
		// Invalid (NaN) input is skipped too and must not disturb the order of its neighbors.
		{bounds = {math.nan_f64(), 0, 4, 4}, clip = {0, 0, 8, 6}, rgba = {1, 1, 1, 1}},
		{bounds = {3.875, 2.25, 10, 1.625}, clip = {0, 0, 8, 6}, rgba = {0, 0, 1, 0.25}},
	}
	sizes := [?][2]int{{16, 12}, {8, 6}, {11, 7}, {13, 5}, {1, 1}}
	for s in sizes {
		w, h := s[0], s[1]
		rb, ok := render_offscreen(t, &r, 8, 6, w, h, quads[:], {0, 0, 0, 1})
		if !ok {
			continue
		}
		defer rb.buffer->release()

		cpu := make([][4]f32, w * h)
		defer delete(cpu)
		for &p in cpu {
			p = {0, 0, 0, 1}
		}
		for q in quads {
			box, visible := quad_pixel_box(q, 8, 6, w, h)
			if !visible {
				continue
			}
			a := q.rgba[3]
			for y in box.top ..< box.bottom {
				for x in box.left ..< box.right {
					p := &cpu[y * w + x]
					for i in 0 ..< 3 {
						p[i] = q.rgba[i] * a + p[i] * (1 - a)
					}
					p[3] = a + p[3] * (1 - a)
				}
			}
		}

		mismatches := 0
		for y in 0 ..< h {
			for x in 0 ..< w {
				p := cpu[y * w + x]
				want := [4]int{int(p[0] * 255 + 0.5), int(p[1] * 255 + 0.5), int(p[2] * 255 + 0.5), int(p[3] * 255 + 0.5)}
				got := pixel(rb, x, y)
				for i in 0 ..< 4 {
					d := got[i] - want[i]
					if d < 0 {d = -d}
					if d > 2 && mismatches < 4 {
						testing.expectf(t, false, "size %v pixel (%d,%d): got %v want %v", s, x, y, got, want)
						mismatches += 1
						break
					}
				}
			}
		}
	}
}
