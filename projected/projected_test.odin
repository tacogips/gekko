#+test
#+build darwin
package gekko_projected

import "core:testing"
import gpu "../gpu"
import lt "lifetime"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
test_vectors_match_lean :: proc(t: ^testing.T) {
	testing.expect_value(t, checked_bytes(0, 0, 1), i64(0))
	testing.expect_value(t, checked_bytes(1, 2, 3), i64(384))
	testing.expect_value(t, checked_bytes(65535, 1, 65536), i64(8388608))
	testing.expect_value(t, checked_bytes(65536, 1, 65536), i64(0))
	testing.expect_value(t, checked_bytes(max(i64), 1, 2), i64(0))
	testing.expect_value(t, checked_bytes(-1, 2, 2), i64(0))
	testing.expect_value(t, checked_axis(-2147483648, 2147483647, 8192), i64(8192))
	testing.expect_value(t, checked_axis(12, 15, 10), i64(0))
	testing.expect_value(t, checked_axis(-2, 3, 10), i64(3))
}

@(test)
test_lifetime_reducer :: proc(t: ^testing.T) {
	st := lt.fresh(4)
	ev := lt.Event{op = 0, i = 0, token = 0, size = 1, obs = 1}
	testing.expect_value(t, lt.apply(&st, ev), 0)
	testing.expect_value(t, st.slots[0].ph, 1)
	testing.expect_value(t, st.slots[0].gen, u64(1))
	// Cancel refused without abandonment evidence keeps phase and gen.
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 0, token = 1, obs = 0}), 3)
	testing.expect_value(t, st.slots[0].ph, 1)
	testing.expect_value(t, st.slots[0].gen, u64(1))
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 1}), 0)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 1, obs = 1}), 0)
	testing.expect_value(t, st.pins[0].gen, u64(1))
	// Poll pending keeps the pin; stale poll keeps the pin.
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 0}), 3)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 9, obs = 1}), 2)
	testing.expect_value(t, st.slots[0].ph, 3)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 2}), 5)
	testing.expect_value(t, st.slots[0].ph, 0)
	testing.expect_value(t, st.pins[0].gen, u64(0))
	// Partial encode moves Reserved to Discard; cancel then releases it.
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, token = 0, size = 2, obs = 1}), 0)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 5, i = 0, token = 2, obs = 1}), 4)
	testing.expect_value(t, st.slots[0].ph, 4)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 0, token = 2, obs = 1}), 0)
	testing.expect_value(t, st.slots[0].ph, 0)
	// Exhaustion at the injected ceiling 4.
	for g in 3 ..= 4 {
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, token = 0, size = 1, obs = 1}), 0)
		testing.expect_value(t, st.slots[0].gen, u64(g))
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 0, token = u64(g), obs = 1}), 0)
	}
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, token = 0, size = 1, obs = 1}), 6)
}

@(test)
test_float_and_clip_validation :: proc(t: ^testing.T) {
	testing.expect(t, float_ok(0) && float_ok(transmute(f32)u32(0x80000000)))
	testing.expect(t, !float_ok(transmute(f32)u32(1))) // smallest subnormal
	testing.expect(t, !float_ok(transmute(f32)u32(0x7fc00000))) // NaN
	testing.expect(t, !float_ok(transmute(f32)u32(0x7f800000))) // infinity
	testing.expect(t, corner_ok({0, 0, 0, 1}))
	testing.expect(t, !corner_ok({0, 0, 0, 0}))
	testing.expect(t, !corner_ok({70000, 0, 0, 1}))
	testing.expect(t, clip_ok(gpu.Pixel_Box{5, 5, 5, 5}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{5, 5, 4, 5}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, 0, int(max(i32)) + 1, 1}))
	box, ok := clamp_box(gpu.Pixel_Box{-4, 2, 10, 20}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{0, 2, 8, 8})
	_, ok2 := clamp_box(gpu.Pixel_Box{20, 0, 30, 8}, {8, 8})
	testing.expect(t, !ok2)
}

@(test)
test_zero_pass_closed :: proc(t: ^testing.T) {
	p: Pass
	s, err := stats(&p)
	testing.expect_value(t, err, Error.Closed)
	testing.expect_value(t, s, Stats{})
	testing.expect_value(t, destroy(&p), Error.Closed)
	_, aerr := acquire(&p, 0, {8, 8})
	testing.expect_value(t, aerr, Error.Closed)
	testing.expect_value(t, cancel(&p, Token{}), Error.Closed)
	testing.expect_value(t, init(&p, nil, 4, context.allocator), Error.Bad_Input)
}

@(private)
test_texture :: proc(r: ^m.Renderer, size: [2]int, usage: MTL.TextureUsage) -> ^gpu.Texture {
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(size.x), NS.UInteger(size.y), false)
	desc->setUsage(usage)
	desc->setStorageMode(.Shared)
	return r.device->newTextureWithDescriptor(desc)
}

@(private)
test_plane :: proc(tex: ^gpu.Texture) -> Plane {
	return Plane {
		corners = {{-1, 1, 0.5, 1}, {1, 1, 0.5, 1}, {1, -1, 0.5, 1}, {-1, -1, 0.5, 1}},
		uv = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		opacity = 1,
		clip = {0, 0, 8, 8},
		texture = tex,
	}
}

@(test)
test_metal_lifecycle_and_faults :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, src != nil && dst != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.Busy)
	tok, aerr := acquire(&p, 0, {8, 8})
	testing.expect_value(t, aerr, Error.None)
	testing.expect_value(t, tok.gen, u64(1))
	_, berr := acquire(&p, 0, {8, 8})
	testing.expect_value(t, berr, Error.Busy)
	_, zerr := acquire(&p, 1, {0, 8})
	testing.expect_value(t, zerr, Error.Bad_Input)

	good := test_plane(src)
	bad := good
	bad.opacity = 2
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{bad}, nil), Error.Bad_Input)
	s0, _ := stats(&p)
	testing.expect_value(t, s0.uploaded_bytes, u64(0))
	testing.expect_value(t, s0.plane_draws, u64(0))
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, nil), Error.None)
	s1, _ := stats(&p)
	testing.expect_value(t, s1.uploaded_bytes, u64(128))
	testing.expect_value(t, s1.plane_draws, u64(1))

	// Submit this encode through the host command and retire it.
	cmd->commit()
	testing.expect_value(t, cancel(&p, tok), Error.Pending)
	testing.expect_value(t, submitted(&p, tok), Error.None)
	cmd->waitUntilCompleted()
	testing.expect_value(t, complete(&p, tok), Error.None)
	testing.expect_value(t, complete(&p, tok), Error.Busy)

	// Descriptor-stage failure: Unavailable, no writes, still Reserved.
	tok2, _ := acquire(&p, 0, {8, 8})
	cmd2 := r.queue->commandBuffer()
	frame2 := Frame{renderer = &r, command = cmd2, target = dst, pixels = {8, 8}}
	fault_begin_overlay = true
	testing.expect_value(t, encode(&p, tok2, frame2, []Plane{good}, nil), Error.Unavailable)
	s2, _ := stats(&p)
	testing.expect_value(t, s2.uploaded_bytes, s1.uploaded_bytes)
	testing.expect_value(t, cancel(&p, tok2), Error.None)

	// Failure after opening: full batch counted, no draw, Discard then cancel.
	tok3, _ := acquire(&p, 0, {8, 8})
	cmd3 := r.queue->commandBuffer()
	frame3 := Frame{renderer = &r, command = cmd3, target = dst, pixels = {8, 8}}
	fault_after_open = true
	testing.expect_value(t, encode(&p, tok3, frame3, []Plane{good}, nil), Error.Discard_Required)
	s3, _ := stats(&p)
	testing.expect_value(t, s3.uploaded_bytes, s1.uploaded_bytes + 128)
	testing.expect_value(t, s3.plane_draws, u64(1))
	testing.expect_value(t, destroy(&p), Error.Busy)
	testing.expect_value(t, cancel(&p, tok3), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
	_, cerr := stats(&p)
	testing.expect_value(t, cerr, Error.Closed)
	p = {}
}
