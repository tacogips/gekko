#+build darwin
#+test
package gekko_text

// Regression tests for review findings 1 to 5: unsafe hit-test hints, malformed bitmap
// validation and upload unwinding, nil guards, painter failure ownership and the
// rejection paths of encode. Everything that can be decided without a driver is tested
// first; the GPU tests only send inputs that validation already accepted.

import "core:math"
import "core:mem"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// ---------------------------------------------------------------------------------
// Finding 1: hints are accepted only when they equal a safe stop exactly

@(test)
review_safe_hint_ignores_unsafe_offsets :: proc(t: ^testing.T) {
	// "a😀é" style layout: stops at UTF-16 offsets 0, 1, 3, 4. Offset 2 is inside the
	// surrogate pair.
	stops := [?]Stop{{byte_offset = 0, utf16_offset = 0}, {byte_offset = 1, utf16_offset = 1}, {byte_offset = 5, utf16_offset = 3}, {byte_offset = 6, utf16_offset = 4}}
	testing.expect_value(t, safe_hint(stops[:], 0), 0)
	testing.expect_value(t, safe_hint(stops[:], 1), 1)
	testing.expect_value(t, safe_hint(stops[:], 3), 2)
	testing.expect_value(t, safe_hint(stops[:], 4), 3)
	// Interior, negative and out-of-range hints are ignored, not floored.
	testing.expect_value(t, safe_hint(stops[:], 2), -1)
	testing.expect_value(t, safe_hint(stops[:], -1), -1)
	testing.expect_value(t, safe_hint(stops[:], min(int)), -1)
	testing.expect_value(t, safe_hint(stops[:], 5), -1)
	testing.expect_value(t, safe_hint(stops[:], max(int)), -1)
	testing.expect_value(t, safe_hint(nil, 0), -1)
}

@(test)
review_hit_test_never_returns_unsafe_stop :: proc(t: ^testing.T) {
	// Surrogates, combining marks, ZWJ and bidi: every result must be a listed stop,
	// including at exact stop boundaries where the hint is the tie breaker.
	texts := [?]string{"a😀b", "éx", "👨‍👩‍👧z", "ab אבג cd", "漢字a"}
	for text in texts {
		line: Line
		if !testing.expect_value(t, line_init(&line, text, "", 17), Error.None) {
			continue
		}
		defer line_destroy(&line)
		for s in line_stops(&line) {
			for dx in ([?]f64{-0.5, 0, 0.5}) {
				for x in ([?]f64{s.primary + dx, s.secondary + dx}) {
					c, err := hit_test(&line, x)
					testing.expect_value(t, err, Error.None)
					found := false
					for q in line_stops(&line) {
						if q.byte_offset == c.byte_offset && q.utf16_offset == c.utf16_offset {
							found = true
						}
					}
					testing.expectf(t, found, "%q x=%v gave unlisted offset %d", text, x, c.byte_offset)
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------------
// Finding 2: bitmap validation (no driver involved)

@(private = "file")
valid_bitmap :: proc(pixels: []byte) -> Bitmap {
	return Bitmap{pixels = pixels, stride = 8, width = 2, height = 2, scale = {2, 2}}
}

@(test)
review_bitmap_validate_rejects_malformed :: proc(t: ^testing.T) {
	buf: [16]byte
	good := valid_bitmap(buf[:])
	testing.expect_value(t, bitmap_validate(&good), Error.None)
	testing.expect_value(t, bitmap_validate(nil), Error.Bad_Input)

	neg_w := good
	neg_w.width = -1
	testing.expect_value(t, bitmap_validate(&neg_w), Error.Bad_Input)
	neg_h := good
	neg_h.height = -1
	testing.expect_value(t, bitmap_validate(&neg_h), Error.Bad_Input)
	neg_both := Bitmap{width = -1, height = 1, stride = 0, scale = {1, 1}}
	testing.expect_value(t, bitmap_validate(&neg_both), Error.Bad_Input)

	big := good
	big.width = MAX_BITMAP_DIM + 1
	testing.expect_value(t, bitmap_validate(&big), Error.Bad_Input)
	big = good
	big.height = MAX_BITMAP_DIM + 1
	testing.expect_value(t, bitmap_validate(&big), Error.Bad_Input)

	short_stride := good
	short_stride.stride = 7
	testing.expect_value(t, bitmap_validate(&short_stride), Error.Bad_Input)
	zero_stride := good
	zero_stride.stride = 0
	testing.expect_value(t, bitmap_validate(&zero_stride), Error.Bad_Input)
	short_pixels := good
	short_pixels.pixels = buf[:15]
	testing.expect_value(t, bitmap_validate(&short_pixels), Error.Bad_Input)

	// stride * height would wrap a signed int to a small or negative value.
	overflow := Bitmap{pixels = buf[:], stride = max(int) / 2 + 1, width = 2, height = 2, scale = {1, 1}}
	testing.expect_value(t, bitmap_validate(&overflow), Error.Bad_Input)
	overflow.stride = max(int)
	testing.expect_value(t, bitmap_validate(&overflow), Error.Bad_Input)

	for bad in ([?]f64{0, -1, math.INF_F64, 0h7FF8000000000000}) {
		b := good
		b.scale = {bad, 1}
		testing.expect_value(t, bitmap_validate(&b), Error.Bad_Input)
		b.scale = {1, bad}
		testing.expect_value(t, bitmap_validate(&b), Error.Bad_Input)
	}
	// A zero bitmap has no scale and is not a valid sprite source.
	zero: Bitmap
	testing.expect_value(t, bitmap_validate(&zero), Error.Bad_Input)

	far := good
	far.left = max(int)
	testing.expect_value(t, bitmap_validate(&far), Error.Bad_Input)
	far = good
	far.top = min(int)
	testing.expect_value(t, bitmap_validate(&far), Error.Bad_Input)

	// Empty but well formed bitmaps are accepted.
	empty := Bitmap{scale = {1, 1}}
	testing.expect_value(t, bitmap_validate(&empty), Error.None)
}

@(test)
review_upload_rejects_before_driver :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	buf: [16]byte
	cases: [5]Bitmap
	cases[0] = Bitmap{width = -1, height = 1, stride = 0, scale = {1, 1}}
	cases[1] = Bitmap{pixels = buf[:], stride = max(int), width = 2, height = 2, scale = {1, 1}}
	cases[2] = Bitmap{pixels = buf[:], stride = 8, width = 2, height = 2} // zero scale
	cases[3] = Bitmap{pixels = buf[:], stride = 8, width = 2, height = 2, scale = {1, 1}, left = max(int)}
	cases[4] = Bitmap{pixels = buf[:8], stride = 8, width = 2, height = 2, scale = {1, 1}} // short pixels
	for &bm, i in cases {
		sp := Sprite {
			width = 99, // dirty record: upload must reset it and leave it zero
			ready = true,
		}
		err := upload(&sp, &g.painter, &bm)
		testing.expectf(t, err != .None, "case %d accepted", i)
		testing.expectf(t, sp == Sprite{}, "case %d left a dirty sprite", i)
		sprite_destroy(&sp) // safe after failure
	}
	sp: Sprite
	testing.expect_value(t, upload(&sp, &g.painter, nil), Error.Bad_Input)
	testing.expect_value(t, upload(nil, &g.painter, &cases[0]), Error.Bad_Input)
	testing.expect_value(t, upload(&sp, nil, &cases[0]), Error.Not_Ready)

	// A valid upload after the failures still works and cleans up.
	ok_bm := valid_bitmap(buf[:])
	testing.expect_value(t, upload(&sp, &g.painter, &ok_bm), Error.None)
	testing.expect(t, sp.ready && sp.texture != nil && sp.width == 2 && sp.height == 2)
	sprite_destroy(&sp)
	testing.expect(t, sp == Sprite{})
}

// ---------------------------------------------------------------------------------
// Finding 3: nil guards and painter failure ownership

@(test)
review_nil_guards :: proc(t: ^testing.T) {
	testing.expect_value(t, table_byte_to_utf16(nil, 1), 0)
	testing.expect_value(t, table_utf16_to_byte(nil, 1), 0)
	_, known := scalar_for_unit(nil, 0)
	testing.expect(t, !known)
	testing.expect_value(t, line_init(nil, "a", "", 12), Error.Bad_Input)
	line_destroy(nil)
	_, cerr := caret_at(nil, 0)
	testing.expect_value(t, cerr, Error.Bad_Input)
	_, herr := hit_test(nil, 0)
	testing.expect_value(t, herr, Error.Bad_Input)
	testing.expect_value(t, line_metrics(nil), Metrics{})
	testing.expect(t, line_stops(nil) == nil)
	testing.expect_value(t, byte_to_utf16(nil, 5), 0)
	testing.expect_value(t, utf16_to_byte(nil, 5), 0)

	line: Line
	testing.expect_value(t, line_init(&line, "ab", "", 12), Error.None)
	defer line_destroy(&line)
	bm: Bitmap
	testing.expect_value(t, rasterize(nil, &line, {0, 0, 0, 1}, {1, 1}), Error.Bad_Input)
	testing.expect_value(t, rasterize(&bm, nil, {0, 0, 0, 1}, {1, 1}), Error.Bad_Input)
	bitmap_destroy(nil)
	testing.expect(t, bitmap_empty(nil))

	testing.expect_value(t, index_table_init(nil, "a"), Error.Bad_Input)
	index_table_destroy(nil)
	units, uerr := caret_stop_units("a", nil, []int{0, 1}, context.allocator)
	testing.expect_value(t, uerr, Error.Bad_Input)
	testing.expect(t, units == nil)

	testing.expect_value(t, painter_init(nil, nil), Error.Bad_Input)
	painter_destroy(nil)
	sprite_destroy(nil)
	testing.expect_value(t, painter_detail(nil), "")
	testing.expect_value(t, encode(nil, nil, nil, {1, 1}, nil), Error.Not_Ready)
}

@(test)
review_painter_failed_init_owns_nothing :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// An uninitialized renderer fails before any driver call.
	r: metal.Renderer
	p := Painter {
		detail_len = 5, // stale state must be cleared by a retry
		ready      = true,
	}
	testing.expect_value(t, painter_init(&p, &r, alloc), Error.Not_Ready)
	testing.expect(t, !p.ready && p.pipeline == nil && p.renderer == nil)
	testing.expect_value(t, painter_detail(&p), "")
	testing.expect_value(t, painter_init(&p, nil, alloc), Error.Not_Ready)
	painter_destroy(&p)
	painter_destroy(&p) // idempotent
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	// A corrupt length never produces an out-of-range slice.
	p.detail_len = DETAIL_CAP + 1
	testing.expect_value(t, painter_detail(&p), "")
	p.detail_len = -3
	testing.expect_value(t, painter_detail(&p), "")
	copy(p.detail_buf[:], "boom")
	p.detail_len = 4
	testing.expect_value(t, painter_detail(&p), "boom")
	painter_destroy(&p)
	testing.expect_value(t, painter_detail(&p), "")
}

@(test)
review_encode_rejects_invalid_use :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	// An empty-text sprite is valid input that draws nothing.
	scale := [2]f64{2, 2}
	empty := Bitmap {
		scale = scale,
	}
	sp: Sprite
	testing.expect_value(t, upload(&sp, &g.painter, &empty), Error.None)
	defer sprite_destroy(&sp)
	draws := [?]Draw{{sprite = &sp, baseline = {0, 0}, clip = {0, 0, 10, 10}}}

	make_target :: proc(g: ^Gpu, format: MTL.PixelFormat, usage: MTL.TextureUsage) -> ^MTL.Texture {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, 20, 20, false)
		td->setUsage(usage)
		td->setStorageMode(.Private)
		return g.renderer.device->newTextureWithDescriptor(td)
	}
	good := make_target(&g, metal.PIXEL_FORMAT, {.RenderTarget})
	wrong_format := make_target(&g, .RGBA8Unorm, {.RenderTarget})
	read_only := make_target(&g, metal.PIXEL_FORMAT, {.ShaderRead})
	if !testing.expect(t, good != nil && wrong_format != nil && read_only != nil) {
		return
	}
	defer good->release()
	defer wrong_format->release()
	defer read_only->release()

	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil) {
		return
	}
	// Nothing below encodes an encoder, so the command buffer is never committed.
	testing.expect_value(t, encode(&g.painter, nil, good, {10, 10}, draws[:]), Error.Bad_Input)
	testing.expect_value(t, encode(&g.painter, cmd, nil, {10, 10}, draws[:]), Error.Bad_Input)
	testing.expect_value(t, encode(&g.painter, cmd, wrong_format, {10, 10}, draws[:]), Error.Metal)
	testing.expect_value(t, encode(&g.painter, cmd, read_only, {10, 10}, draws[:]), Error.Metal)
	testing.expect_value(t, encode(&g.painter, cmd, good, {0, 10}, draws[:]), Error.Bad_Input)
	testing.expect_value(t, encode(&g.painter, cmd, good, {10, 0h7FF8000000000000}, draws[:]), Error.Bad_Input)
	// An unready or stale-scale sprite anywhere in the list rejects the whole call.
	unready: Sprite
	mixed := [?]Draw{draws[0], {sprite = &unready, clip = {0, 0, 10, 10}}}
	testing.expect_value(t, encode(&g.painter, cmd, good, {10, 10}, mixed[:]), Error.Not_Ready)
	stale := [?]Draw{draws[0], {sprite = &sp, clip = {0, 0, 10, 10}}}
	testing.expect_value(t, encode(&g.painter, cmd, good, {10, 5}, stale[:]), Error.Stale_Scale)
	nan_draw := [?]Draw{{sprite = &sp, baseline = {0h7FF8000000000000, 0}, clip = {0, 0, 10, 10}}}
	testing.expect_value(t, encode(&g.painter, cmd, good, {10, 10}, nan_draw[:]), Error.Bad_Input)

	// A destroyed painter rejects upload and encode.
	painter_destroy(&g.painter)
	var_sp: Sprite
	testing.expect_value(t, upload(&var_sp, &g.painter, &empty), Error.Not_Ready)
	testing.expect_value(t, encode(&g.painter, cmd, good, {10, 10}, draws[:]), Error.Not_Ready)
}
