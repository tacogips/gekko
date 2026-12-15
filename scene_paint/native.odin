#+build darwin
package gekko_scene_paint

// Native prevalidation of a borrowed window frame (draw) and the private offscreen
// capture. Draw prevalidation runs before any cold binding, sprite work or encoding.

import metal "../metal"
import window "../window"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Texture extent against the frame metrics. Raw extents are unsigned and are range
// checked before any narrowing: outside 1..16384 is Bad_Input, a different valid size is a
// Metal incompatibility. Used by native_check and directly by tests for extents that cannot
// be constructed on a device.
@(private)
extent_check :: proc(tw, th: NS.UInteger, pixel_w, pixel_h: int) -> Error {
	if tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS {
		return .Bad_Input
	}
	if int(tw) != pixel_w || int(th) != pixel_h {
		return .Metal
	}
	return .None
}

// Ordered native checks of a frame, steps 1 to 3 of the draw table. The caller guarantees
// exclusive, unopened, retained-reference window commands and an exclusive descriptor. No
// status query can establish the absence of an open encoder.
@(private)
native_check :: proc(st: ^State, f: ^window.Frame) -> Error {
	r := f.renderer
	if !renderer_ready(r) {
		return .Not_Ready
	}
	if st.mode == .Draw && (r != st.renderer || r.device != st.device || r.queue != st.queue) {
		return .Metal
	}
	cmd, rpd := f.command_buffer, f.pass
	if cmd == nil || rpd == nil {
		return .Bad_Input
	}
	NS.scoped_autoreleasepool()
	device := r.device
	// Queue and command first.
	if r.queue->device() != device || cmd->device() != device {
		return .Metal
	}
	if cmd->commandQueue() != r.queue || cmd->status() != .NotEnqueued {
		return .Metal
	}
	colors := rpd->colorAttachments()
	if colors == nil {
		return .Bad_Input
	}
	att := colors->object(0)
	if att == nil {
		return .Bad_Input
	}
	tex := att->texture()
	if tex == nil {
		return .Bad_Input
	}
	if tex->device() != device {
		return .Metal
	}
	tw, th := tex->width(), tex->height()
	if e := extent_check(tw, th, f.metrics.pixel_w, f.metrics.pixel_h); e != .None {
		return e
	}
	if tex->pixelFormat() != metal.PIXEL_FORMAT || tex->sampleCount() != 1 || tex->textureType() != ._2D {
		return .Metal
	}
	if .RenderTarget not_in tex->usage() || tex->storageMode() == .Memoryless {
		return .Metal
	}
	if att->level() != 0 || att->slice() != 0 || att->depthPlane() != 0 || att->resolveTexture() != nil {
		return .Metal
	}
	for i in 1 ..< 8 {
		extra := colors->object(NS.UInteger(i))
		if extra != nil && (extra->texture() != nil || extra->resolveTexture() != nil) {
			return .Metal
		}
	}
	depth, stencil := rpd->depthAttachment(), rpd->stencilAttachment()
	if depth != nil && (depth->texture() != nil || depth->resolveTexture() != nil) {
		return .Metal
	}
	if stencil != nil && (stencil->texture() != nil || stencil->resolveTexture() != nil) {
		return .Metal
	}
	rw, rh := rpd->renderTargetWidth(), rpd->renderTargetHeight()
	if (rw != 0 && rw != tw) || (rh != 0 && rh != th) {
		return .Metal
	}
	if rpd->renderTargetArrayLength() > 1 || rpd->rasterizationRateMap() != nil {
		return .Metal
	}
	return .None
}

// ---- capture ----------------------------------------------------------------------------------

// Renders the scene offscreen through the same composite routine as `draw`, waits here for
// completion and returns independently owned premultiplied BGRA pixels. The call is
// synchronous and never opens a window. Nothing is published unless the whole operation
// succeeds: a failed capture leaves the previous generation, extent and cache and returns
// zero Pixels. A first capture that fails leaves the painter unbound.
capture :: proc(p: ^Painter, scene: Scene) -> (out: Pixels, err: Error) {
	NS.scoped_autoreleasepool()
	req: Request
	if e := admit(p, scene, nil, &req); e != .None {
		return {}, e
	}
	st := req.st
	cold := st.mode == .Unbound
	if cold {
		if e := bind_capture(st); e != .None {
			return {}, e
		}
	}
	published := false
	defer if !published && cold {
		unbind(st)
	}
	if e := stage_labels(st, scene.labels, req.scale); e != .None {
		rollback_stage(st)
		return {}, e
	}
	// Everything below until publication owns staged resources.
	staged_target: ^MTL.Texture
	staged_buffer: ^MTL.Buffer
	data: []byte
	cmd: ^MTL.CommandBuffer
	committed := false
	defer if !published {
		if cmd != nil && !committed {
			hook_count(.Drop)
		}
		if staged_buffer != nil {
			staged_buffer->release()
			hook_count(.Buffer_Free)
		}
		if staged_target != nil {
			staged_target->release()
			hook_count(.Target_Free)
		}
		if data != nil {
			delete(data, st.allocator)
		}
		rollback_stage(st)
	}

	device := st.own.device
	target := st.target
	if st.target == nil || st.target_w != req.pw || st.target_h != req.ph {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
			metal.PIXEL_FORMAT,
			NS.UInteger(req.pw),
			NS.UInteger(req.ph),
			false,
		)
		if td == nil || hook_fire(.Target) {
			return {}, .Metal
		}
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		td->setHazardTrackingMode(.Tracked)
		staged_target = device->newTextureWithDescriptor(td)
		if staged_target == nil {
			return {}, .Metal
		}
		hook_count(.Target_New)
		target = staged_target
	}
	buffer := st.buffer
	if st.buffer == nil || st.buffer_len < req.layout.staging {
		if hook_fire(.Buffer) {
			return {}, .Metal
		}
		staged_buffer = device->newBufferWithLength(NS.UInteger(req.layout.staging), MTL.ResourceOptions{.HazardTrackingModeTracked})
		if staged_buffer == nil || staged_buffer->contents() == nil {
			return {}, .Metal
		}
		hook_count(.Buffer_New)
		buffer = staged_buffer
	}
	fresh, derr := make([]byte, req.layout.tight_total, st.allocator)
	if derr != nil {
		return {}, .Allocation
	}
	data = fresh
	hook_count(.Output_New)

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	if rpd == nil {
		return {}, .Metal
	}
	rpd->colorAttachments()->object(0)->setTexture(target)
	cmd = st.own.queue->commandBuffer()
	if cmd == nil || hook_fire(.Command) {
		return {}, .Metal
	}
	if e := encode_scene(st, cmd, rpd, &req, scene.labels); e != .None {
		return {}, e
	}
	if hook_fire(.Blit) {
		return {}, .Metal
	}
	blit := cmd->blitCommandEncoder()
	if blit == nil {
		return {}, .Metal
	}
	hook_count(.Blit)
	blit->copyFromTexture(
		target,
		0,
		0,
		MTL.Origin{0, 0, 0},
		MTL.Size{NS.UInteger(req.pw), NS.UInteger(req.ph), 1},
		buffer,
		0,
		NS.UInteger(req.layout.pitch),
		NS.UInteger(req.layout.staging),
	)
	blit->endEncoding()
	cmd->commit()
	committed = true
	hook_count(.Commit)
	cmd->waitUntilCompleted()
	hook_count(.Wait)
	ok := cmd->status() == .Completed && cmd->error() == nil
	if hook_fire(.Completion) {
		ok = false
	}
	if !ok {
		return {}, .GPU
	}

	// Copy the active row bytes top-down into the tightly packed output.
	src := ([^]byte)(buffer->contents())
	stride, pitch := req.layout.stride, req.layout.pitch
	for y in 0 ..< req.ph {
		copy(data[y * stride:(y + 1) * stride], src[y * pitch:y * pitch + stride])
	}

	// Publish: replacements, cache and extent together.
	if staged_target != nil {
		if st.target != nil {
			st.target->release()
			hook_count(.Target_Free)
		}
		st.target, st.target_w, st.target_h = staged_target, req.pw, req.ph
		staged_target = nil
	}
	if staged_buffer != nil {
		if st.buffer != nil {
			st.buffer->release()
			hook_count(.Buffer_Free)
		}
		st.buffer, st.buffer_len = staged_buffer, req.layout.staging
		staged_buffer = nil
	}
	commit_stage(st)
	st.generation = scene.generation
	st.pixel_w, st.pixel_h = req.pw, req.ph
	published = true
	out = Pixels {
		data      = data,
		width     = req.pw,
		height    = req.ph,
		stride    = stride,
		format    = .BGRA8_Unorm,
		allocator = st.allocator,
	}
	data = nil
	return out, .None
}
