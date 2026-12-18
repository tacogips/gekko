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
	// Indices 9..15: Lean nextGen/nextPhase/execute via the production lt
	// reducer (the same transitions production drives).
	{
		// 9: nextGen(0,7,op0,tok0,obs1) = 8 (successful acquire advances gen)
		st := lt.fresh(max(u64))
		st.slots[0].gen = 7
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 0)
		testing.expect_value(t, st.slots[0].gen, u64(8))
		testing.expect_value(t, st.slots[0].ph, 1)
	}
	{
		// 10: nextPhase(0,max,op0,tok0,obs1) = 0 (acquire at ceiling refuses)
		st := lt.fresh(max(u64))
		st.slots[0].gen = max(u64)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 6)
		testing.expect_value(t, st.slots[0].ph, 0)
		testing.expect_value(t, st.slots[0].gen, max(u64))
	}
	{
		// 11: nextPhase(3,8,op4,tok7,obs1) = 3 (stale poll keeps phase)
		st := lt.fresh(max(u64))
		st.slots[0] = lt.Slot{ph = 3, gen = 8, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 7, obs = 1}), 2)
		testing.expect_value(t, st.slots[0].ph, 3)
	}
	{
		// 12: nextPhase(3,8,op4,tok8,obs0) = 3 (pending poll keeps phase)
		st := lt.fresh(max(u64))
		st.slots[0] = lt.Slot{ph = 3, gen = 8, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 8, obs = 0}), 3)
		testing.expect_value(t, st.slots[0].ph, 3)
	}
	{
		// 13: nextPhase(3,8,op4,tok8,obs2) = 0 (terminal error retires)
		st := lt.fresh(max(u64))
		st.slots[0] = lt.Slot{ph = 3, gen = 8, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 8, obs = 2}), 5)
		testing.expect_value(t, st.slots[0].ph, 0)
	}
	{
		// 14: nextPhase(4,8,op3,tok8,obs1) = 4 (submit from discard refused)
		st := lt.fresh(max(u64))
		st.slots[0] = lt.Slot{ph = 4, gen = 8, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 8, obs = 1}), 1)
		testing.expect_value(t, st.slots[0].ph, 4)
	}
	{
		// 15: execute(0,0,[(0,0,1),(1,1,1),(3,1,1),(4,1,1),(0,0,1),(4,1,1)]).1 = 1
		st := lt.fresh(max(u64))
		seq := []lt.Event{
			{op = 0, i = 0, token = 0, size = 1, obs = 1},
			{op = 1, i = 0, token = 1, size = 1, obs = 1},
			{op = 3, i = 0, token = 1, size = 1, obs = 1},
			{op = 4, i = 0, token = 1, size = 1, obs = 1},
			{op = 0, i = 0, token = 0, size = 1, obs = 1},
			{op = 4, i = 0, token = 1, size = 1, obs = 1},
		}
		for ev in seq {lt.apply(&st, ev)}
		testing.expect_value(t, st.slots[0].ph, 1)
		testing.expect_value(t, st.slots[0].gen, u64(2))
	}
}

@(test)
test_pure_dimension_limits :: proc(t: ^testing.T) {
	// Target gate (preflight stage 3): raw unsigned axes in 1..8192 and
	// equal to the reserved extent, checked before narrowing to int.
	testing.expect(t, target_dims_ok(1, 1, {1, 1}))
	testing.expect(t, target_dims_ok(8192, 8192, {8192, 8192}))
	testing.expect(t, !target_dims_ok(0, 8, {0, 8}))
	testing.expect(t, !target_dims_ok(8, 0, {8, 0}))
	testing.expect(t, !target_dims_ok(8193, 8, {8193, 8}))
	testing.expect(t, !target_dims_ok(8, 8193, {8, 8193}))
	testing.expect(t, !target_dims_ok(8, 8, {8, 9}))
	// Above max(int): must be rejected by the range test, not by wrapping
	// through int(w) (which would go negative and could alias a extent).
	testing.expect(t, !target_dims_ok(NS.UInteger(max(u64)), 8, {8, 8}))
	testing.expect(t, !target_dims_ok(NS.UInteger(u64(max(int)) + 1), 8, {8, 8}))
	testing.expect(t, !target_dims_ok(8, NS.UInteger(max(u64)), {8, 8}))
	// Source gate (stage 6): raw unsigned axes in 1..16384.
	testing.expect(t, source_dims_ok(1, 1))
	testing.expect(t, source_dims_ok(16384, 16384))
	testing.expect(t, !source_dims_ok(0, 1))
	testing.expect(t, !source_dims_ok(1, 0))
	testing.expect(t, !source_dims_ok(16385, 1))
	testing.expect(t, !source_dims_ok(1, 16385))
	testing.expect(t, !source_dims_ok(NS.UInteger(max(u64)), 1))
	testing.expect(t, !source_dims_ok(1, NS.UInteger(u64(max(int)) + 1)))
	// checked_axis guards the i64 subtraction too (hi <= lo first), so
	// extreme i64 inputs clamp to 0 instead of wrapping.
	testing.expect_value(t, checked_axis(max(i64), min(i64), 8192), i64(0))
	testing.expect_value(t, checked_axis(min(i64), max(i64), 8192), i64(8192))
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

// Custom-class source texture for stage 5/6 coverage.
@(private)
custom_texture :: proc(r: ^m.Renderer, fmt: MTL.PixelFormat, mipmapped: bool, hazard: MTL.HazardTrackingMode) -> ^gpu.Texture {
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(fmt, 4, 4, mipmapped)
	desc->setUsage({.ShaderRead, .RenderTarget})
	desc->setStorageMode(.Shared)
	desc->setHazardTrackingMode(hazard)
	return r.device->newTextureWithDescriptor(desc)
}

@(private)
retire_cmd :: proc(t: ^testing.T, p: ^Pass, tok: Token, cmd: ^gpu.Command) {
	cmd->commit()
	testing.expect_value(t, submitted(p, tok), Error.None)
	cmd->waitUntilCompleted()
	testing.expect_value(t, complete(p, tok), Error.None)
}

// Stage 6 shareable exclusion and texture-class coverage on real Metal:
// a shareable source (created via newSharedTextureWithDescriptor) is
// Unsupported even though it has no IOSurface; RGBA8Unorm is accepted;
// R8Unorm, mipmapped and explicitly untracked sources are Unsupported.
// Every rejection leaves the slot Reserved with counters unchanged.
@(test)
test_metal_source_classes :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, dst != nil) {return}
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)

	try_reject :: proc(t: ^testing.T, p: ^Pass, r: ^m.Renderer, dst: ^gpu.Texture, tex: ^gpu.Texture, label: string) {
		if !testing.expectf(t, tex != nil, "%s texture created", label) {return}
		tok, aerr := acquire(p, 0, {8, 8})
		testing.expect_value(t, aerr, Error.None)
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(p)
		testing.expect_value(t, encode(p, tok, frame, []Plane{test_plane(tex)}, nil), Error.Unsupported)
		after, _ := stats(p)
		testing.expectf(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws, "%s counters unchanged", label)
		_, busy_err := acquire(p, 0, {8, 8})
		testing.expect_value(t, busy_err, Error.Busy) // still Reserved
		testing.expect_value(t, cancel(p, tok), Error.None)
	}

	// Shareable source via the shared-texture constructor.
	{
		desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 4, 4, false)
		desc->setUsage({.ShaderRead, .RenderTarget})
		// Shared textures reject .Shared storage under Metal validation
		// ("Requested storage mode is not allowed for Shared Textures");
		// their backing is GPU-private.
		desc->setStorageMode(.Private)
		shared := r.device->newSharedTextureWithDescriptor(desc)
		if testing.expect(t, shared != nil) {
			testing.expect(t, bool(shared->isShareable()))
			try_reject(t, &p, &r, dst, shared, "shareable")
			shared->release()
		}
	}
	// Unsupported pixel format, mipmapped, and untracked sources.
	{
		tex := custom_texture(&r, .R8Unorm, false, .Tracked)
		try_reject(t, &p, &r, dst, tex, "R8Unorm")
		if tex != nil {gpu.release_texture(&tex)}
	}
	{
		tex := custom_texture(&r, .BGRA8Unorm, true, .Tracked)
		if tex != nil {testing.expect(t, tex->mipmapLevelCount() > 1)}
		try_reject(t, &p, &r, dst, tex, "mipmapped")
		if tex != nil {gpu.release_texture(&tex)}
	}
	{
		tex := custom_texture(&r, .BGRA8Unorm, false, .Untracked)
		try_reject(t, &p, &r, dst, tex, "untracked")
		if tex != nil {gpu.release_texture(&tex)}
	}
	// RGBA8Unorm sources are admitted and encode cleanly.
	{
		tex := custom_texture(&r, .RGBA8Unorm, false, .Tracked)
		if !testing.expect(t, tex != nil) {return}
		defer gpu.release_texture(&tex)
		tok, _ := acquire(&p, 0, {8, 8})
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		testing.expect_value(t, encode(&p, tok, frame, []Plane{test_plane(tex)}, nil), Error.None)
		retire_cmd(t, &p, tok, cmd)
	}
}

// Descriptor-stage failure (fault_overlay_pass): Unavailable, zero mapped
// writes, counters unchanged, slot still Reserved. Contrasted with a
// fault after one issued draw: full batch counted, exactly one plane
// draw, no link draw, pins retained (destroy Busy; cancel None while
// unsubmitted), slot Discard requiring cancellation.
@(test)
test_metal_descriptor_and_midbatch_faults :: proc(t: ^testing.T) {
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
	good := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}

	// Descriptor failure on a 3-record batch: nothing counted.
	tok, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_overlay_pass = true
		testing.expect_value(t, encode(&p, tok, frame, []Plane{good, good}, []Segment{seg}), Error.Unavailable)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws && after.buffer_reuses == before.buffer_reuses)
		_, busy_err := acquire(&p, 0, {8, 8})
		testing.expect_value(t, busy_err, Error.Busy)
	}
	testing.expect_value(t, cancel(&p, tok), Error.None)

	// Fault after exactly one issued draw (unsubmitted): full 384-byte
	// batch counted, plane_draws +1, link_draws +0, pins retained.
	tok2, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_after_draws = 1
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{good, good}, []Segment{seg}), Error.Discard_Required)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 384)
		testing.expect(t, after.plane_draws == before.plane_draws + 1 && after.link_draws == before.link_draws)
		testing.expect_value(t, submitted(&p, tok2), Error.Busy)
		testing.expect_value(t, complete(&p, tok2), Error.Busy)
		testing.expect_value(t, destroy(&p), Error.Busy) // pins retained
	}
	testing.expect_value(t, cancel(&p, tok2), Error.None) // unsubmitted: releases
	snap, _ := stats(&p)
	testing.expect_value(t, snap.unsafe_reuse, u64(0))

	// Same fault, but the discarded command is committed: cancel is
	// Pending and leaves the slot unchanged. Cleanup forces the slot idle
	// in-package (unpin + phase reset) so destroy can free the state;
	// the Pending assertion above is the behavior under test.
	tok3, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		_ = before
		fault_after_draws = 1
		testing.expect_value(t, encode(&p, tok3, frame, []Plane{good, good}, []Segment{seg}), Error.Discard_Required)
		cmd->commit()
		testing.expect_value(t, cancel(&p, tok3), Error.Pending)
		testing.expect_value(t, destroy(&p), Error.Busy)
		cmd->waitUntilCompleted()
		st, _ := check_handle(&p)
		unpin(st, 0)
		st.life.slots[0].ph = 0
	}
	testing.expect_value(t, destroy(&p), Error.None)
}

// complete() observing a terminal Error: GPU_Error, terminal_failures
// increments exactly once, submitted_current decrements, only that slot
// unpins (the other submitted slot is untouched), duplicate poll is Busy.
@(test)
test_metal_complete_gpu_error :: proc(t: ^testing.T) {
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
	good := test_plane(src)

	tok0, _ := acquire(&p, 0, {8, 8})
	tok1, _ := acquire(&p, 1, {8, 8})
	cmd0 := r.queue->commandBuffer()
	frame0 := Frame{renderer = &r, command = cmd0, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok0, frame0, []Plane{good}, nil), Error.None)
	cmd1 := r.queue->commandBuffer()
	frame1 := Frame{renderer = &r, command = cmd1, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok1, frame1, []Plane{good}, nil), Error.None)
	cmd0->commit()
	cmd1->commit()
	testing.expect_value(t, submitted(&p, tok0), Error.None)
	testing.expect_value(t, submitted(&p, tok1), Error.None)
	before, _ := stats(&p)
	testing.expect(t, before.submitted_current == 2 && before.terminal_failures == 0)

	// Slot 0 polls terminal Error (seam stands in for a failed command,
	// which cannot be produced safely under MTL_DEBUG_LAYER=1).
	fault_complete_error = true
	testing.expect_value(t, complete(&p, tok0), Error.GPU_Error)
	after, _ := stats(&p)
	testing.expect(t, after.terminal_failures == before.terminal_failures + 1)
	testing.expect(t, after.submitted_current == 1 && after.submitted == before.submitted)
	testing.expect_value(t, complete(&p, tok0), Error.Busy) // duplicate poll
	// Slot 1 is still Submitted and pinned (no poll: its command may
	// already have completed, which would retire it legitimately).
	mid, _ := stats(&p)
	testing.expect(t, mid.submitted_current == 1 && mid.terminal_failures == after.terminal_failures)
	// Slot 0 is idle and reusable at the next generation.
	tok0b, aerr := acquire(&p, 0, {8, 8})
	testing.expect_value(t, aerr, Error.None)
	testing.expect(t, tok0b.gen == tok0.gen + 1)
	testing.expect_value(t, cancel(&p, tok0b), Error.None)
	// Slot 1 retires normally on real completion.
	cmd1->waitUntilCompleted()
	testing.expect_value(t, complete(&p, tok1), Error.None)
	cmd0->waitUntilCompleted()
	final, _ := stats(&p)
	testing.expect(t, final.submitted_current == 0 && final.terminal_failures == 1)
}
