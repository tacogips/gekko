#+build darwin
package gekko_text

// One Metal render pass for ordered quad backgrounds followed by CoreText sprites.
// Both pipelines run in a single encoder, so Apple GPUs keep the intermediate image in
// tile memory instead of storing and reloading it between two passes. See
// composite-design.md and composite-implementation.md.

import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Encodes `quads` (straight alpha, slice order) and then `draws` (premultiplied sprites,
// slice order) into one Clear/Store pass on `cmd`, using color attachment zero of `rpd`.
// The pass always clears, even when both slices are empty or nothing survives clipping.
// `logical_size` is the target size in points; the scale comes from the texture extents.
//
// Ownership: the caller lends an encodable, uncommitted command buffer with no open
// encoder and an exclusively mutable descriptor whose attachment zero is a standard
// full-size 2D level-zero BGRA8Unorm render target; every other attachment is unused.
// All inputs and sprite metadata must stay stable until return. The encoder is created,
// borrowed by `metal.emit_quads` and `emit_sprites`, and ended here (deferred) before
// return, so the caller may append a blit or another pass at once. Submission,
// presentation and completion belong to the caller. No Odin heap allocation, upload,
// wait or readback occurs.
//
// Every input error is detected before any descriptor setter or encoder creation: on a
// returned error the descriptor, command buffer and target are untouched. Individual
// malformed quads are skipped exactly as in `metal.encode_quads`; a rejected draw anywhere
// rejects the whole call. `.Metal` from a nil encoder is a driver failure that cannot be
// prevalidated; the previous load/store actions and clear color are restored then.
encode_composite :: proc(
	p: ^Painter,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	logical_size: [2]f64,
	quads: []metal.Quad,
	draws: []Draw,
	clear: MTL.ClearColor,
	triangles: []metal.Triangle = nil,
) -> Error {
	if p == nil || !p.ready || p.pipeline == nil || p.renderer == nil {
		return .Not_Ready
	}
	r := p.renderer
	if r.state != .Ready || r.device == nil || r.queue == nil || r.pipeline == nil {
		return .Not_Ready
	}
	if cmd == nil || rpd == nil {
		return .Bad_Input
	}
	NS.scoped_autoreleasepool()

	colors := rpd->colorAttachments()
	att := colors->object(0)
	tex := att->texture()
	if tex == nil {
		return .Bad_Input
	}
	device := r.device
	if cmd->device() != device || tex->device() != device {
		return .Metal
	}
	if tex->pixelFormat() != metal.PIXEL_FORMAT || tex->sampleCount() != 1 {
		return .Metal
	}
	if .RenderTarget not_in tex->usage() || tex->textureType() != ._2D {
		return .Metal
	}
	// Full-texture placement requires level zero, slice zero, plane zero, no resolve and
	// no other attachment; the caller's attachment binding is never changed.
	if att->level() != 0 || att->slice() != 0 || att->depthPlane() != 0 || att->resolveTexture() != nil {
		return .Metal
	}
	for i in 1 ..< 8 {
		extra := colors->object(NS.UInteger(i))
		if extra->texture() != nil || extra->resolveTexture() != nil {
			return .Metal
		}
	}
	depth, stencil := rpd->depthAttachment(), rpd->stencilAttachment()
	if depth->texture() != nil || depth->resolveTexture() != nil ||
	   stencil->texture() != nil || stencil->resolveTexture() != nil {
		return .Metal
	}

	// Snapshot extents once for the whole pass.
	w := int(tex->width())
	h := int(tex->height())
	// Zero selects the attachment extent. Every scissor is in full-texture pixels.
	rw, rh := rpd->renderTargetWidth(), rpd->renderTargetHeight()
	if (rw != 0 && rw != NS.UInteger(w)) || (rh != 0 && rh != NS.UInteger(h)) ||
	   rpd->renderTargetArrayLength() > 1 || rpd->rasterizationRateMap() != nil {
		return .Metal
	}
	lw, lh := logical_size.x, logical_size.y
	scale, scale_ok := scale_for_target(lw, lh, w, h)
	if !scale_ok {
		return .Bad_Input
	}
	if !finite(clear.red) || !finite(clear.green) || !finite(clear.blue) || !finite(clear.alpha) {
		return .Bad_Input
	}
	consts_buf: [SPRITE_BATCH_CAP]Sprite_Constants = ---
	binds_buf: [SPRITE_BATCH_CAP]Draw_Bind = ---
	visible_sprites, saved_count, tail_start, perr := preflight_draws(
		device,
		tex,
		lw,
		lh,
		w,
		h,
		scale,
		draws,
		consts_buf[:],
		binds_buf[:],
	)
	if perr != .None {
		return perr
	}

	if !metal.triangles_valid(r, triangles, len(quads), w, h) {
		return .Bad_Input
	}

	// Nothing below can fail except encoder creation. Remember the caller's values so
	// that failure leaves the descriptor as it was.
	prev_load := att->loadAction()
	prev_store := att->storeAction()
	prev_clear := att->clearColor()
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(clear)
	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {
		att->setLoadAction(prev_load)
		att->setStoreAction(prev_store)
		att->setClearColor(prev_clear)
		return .Metal
	}
	defer enc->endEncoding()

	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	metal.emit_ordered(r, enc, logical_size, {w, h}, quads, triangles, nil)
	if visible_sprites > 0 {
		tail := draws[tail_start:] if visible_sprites > saved_count else nil
		emit_sprites(p, enc, logical_size, {w, h}, scale, &consts_buf, &binds_buf, saved_count, tail)
	}
	return .None
}
