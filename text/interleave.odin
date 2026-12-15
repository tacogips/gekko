#+build darwin
package gekko_text

// Borrowed-encoder sprite validation and emission for host-owned Metal render passes.
// Allows a host to interleave path, quad and sprite spans in strict order on one active
// MTLRenderCommandEncoder without closing and reopening passes around each sprite span.
// See interleave-design.md for the full ownership, preflight and state-handoff contract.

import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Deterministic counts of what borrowed sprite emission actually issued.
// Additive across calls; the caller owns and zeroes it.
Sprite_Stats :: struct {
	draws:   u64, // drawPrimitives calls (visible sprites emitted)
	uploads: u64, // setVertexBytes batch uploads
	bytes:   u64, // constant bytes passed to setVertexBytes
}

@(private)
painter_interleave_ready :: proc(p: ^Painter) -> bool {
	if p == nil || !p.ready || p.pipeline == nil || p.renderer == nil {
		return false
	}
	r := p.renderer
	return r.state == .Ready && r.device != nil && r.queue != nil && r.pipeline != nil
}

@(private)
validate_interleave_target :: proc(
	device: ^MTL.Device,
	target: ^MTL.Texture,
	logical_size: [2]f64,
) -> (
	w, h: int,
	scale: [2]f64,
	err: Error,
) {
	if target == nil {
		return 0, 0, {}, .Bad_Input
	}
	if target->device() != device {
		return 0, 0, {}, .Metal
	}
	if target->pixelFormat() != metal.PIXEL_FORMAT || target->sampleCount() != 1 {
		return 0, 0, {}, .Metal
	}
	if .RenderTarget not_in target->usage() || target->textureType() != ._2D {
		return 0, 0, {}, .Metal
	}
	w = int(target->width())
	h = int(target->height())
	ok: bool
	scale, ok = scale_for_target(logical_size.x, logical_size.y, w, h)
	if !ok {
		return 0, 0, {}, .Bad_Input
	}
	return w, h, scale, .None
}

// Validates a host render pass descriptor, uncommitted command buffer and target before
// opening a shared pass. Requires color attachment zero to bind `target` at level, slice
// and depth plane zero with no resolves, extra colors, depth, stencil, rate map or
// layered rendering, width/height overrides zero or matching `target`, non-memoryless
// storage compatible with Load/Store, and finite clear components when `clear_pass` is
// true. Read-only: never mutates `rpd` or `cmd`, and makes no Odin heap allocations.
validate_pass_descriptor :: proc(
	p: ^Painter,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: ^MTL.Texture,
	logical_size: [2]f64,
	clear_pass: bool,
	clear := MTL.ClearColor{0, 0, 0, 1},
) -> Error {
	if !painter_interleave_ready(p) {
		return .Not_Ready
	}
	if cmd == nil || rpd == nil || target == nil {
		return .Bad_Input
	}
	NS.scoped_autoreleasepool()

	device := p.renderer.device
	if cmd->device() != device || cmd->status() != .NotEnqueued {
		return .Metal
	}
	w, h, _, terr := validate_interleave_target(device, target, logical_size)
	if terr != .None {
		return terr
	}
	if target->storageMode() == .Memoryless {
		return .Metal
	}

	colors := rpd->colorAttachments()
	att := colors->object(0)
	if att->texture() != target {
		return .Bad_Input
	}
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
	rw, rh := rpd->renderTargetWidth(), rpd->renderTargetHeight()
	if (rw != 0 && rw != NS.UInteger(w)) || (rh != 0 && rh != NS.UInteger(h)) ||
	   rpd->renderTargetArrayLength() > 1 || rpd->rasterizationRateMap() != nil {
		return .Metal
	}
	if clear_pass {
		if !finite(clear.red) || !finite(clear.green) || !finite(clear.blue) || !finite(clear.alpha) {
			return .Bad_Input
		}
	}
	return .None
}

// Read-only preflight of `draws` against `p`, actual `target` texture and `logical_size`
// without an encoder. Accepts empty slices after painter and target validation. Uses the
// exact same strict per-draw checks as `emit_draws`, including invisible entries, overflow
// tails and direct target self-sampling. Makes no Odin heap allocations.
validate_draws :: proc(
	p: ^Painter,
	target: ^MTL.Texture,
	logical_size: [2]f64,
	draws: []Draw,
) -> Error {
	if !painter_interleave_ready(p) {
		return .Not_Ready
	}
	device := p.renderer.device
	w, h, scale, terr := validate_interleave_target(device, target, logical_size)
	if terr != .None {
		return terr
	}
	_, _, _, perr := preflight_draws(
		device,
		target,
		logical_size.x,
		logical_size.y,
		w,
		h,
		scale,
		draws,
		nil,
		nil,
	)
	return perr
}

// Borrowed-encoder sprite emission for one ordered span. Checks painter, renderer,
// encoder, target and every entry of `draws` before issuing any encoder setter: on any
// returned error or when no draw is visible, `enc` is untouched.
//
// For visible work this sets the full-target viewport and full pixel scissor before
// binding the sprite pipeline and uploading batches via `emit_sprites`, and restores the
// full pixel scissor on exit (leaving viewport full, and pipeline, vertex slot zero and
// fragment texture zero dirty). Never opens, ends, retains, releases or caches `enc`,
// never changes attachments, commits, waits, uploads or reads back. Zero Odin allocations.
//
// Host obligations: `enc` must be an exclusively borrowed active encoder over `target`
// (validated with `validate_pass_descriptor` before opening the pass) with default raster
// state; inputs must stay frozen across validation and emission, and sprite textures must
// have independent storage (not aliasing `target`).
emit_draws :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	target: ^MTL.Texture,
	logical_size: [2]f64,
	draws: []Draw,
	stats: ^Sprite_Stats = nil,
) -> Error {
	if !painter_interleave_ready(p) {
		return .Not_Ready
	}
	if enc == nil || target == nil {
		return .Bad_Input
	}
	device := p.renderer.device
	if enc->device() != device {
		return .Metal
	}
	w, h, scale, terr := validate_interleave_target(device, target, logical_size)
	if terr != .None {
		return terr
	}

	consts_buf: [SPRITE_BATCH_CAP]Sprite_Constants = ---
	binds_buf: [SPRITE_BATCH_CAP]Draw_Bind = ---
	visible_count, saved_count, tail_start, perr := preflight_draws(
		device,
		target,
		logical_size.x,
		logical_size.y,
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
	if visible_count == 0 {
		return .None
	}

	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h)})
	tail := draws[tail_start:] if visible_count > saved_count else nil
	emit_sprites(p, enc, logical_size, {w, h}, scale, &consts_buf, &binds_buf, saved_count, tail, stats, true)
	return .None
}

// Check the painter binding without exposing native pipeline state.
bound_to :: proc "contextless" (p: ^Painter, r: ^metal.Renderer) -> bool {
	return r != nil && p != nil && p.ready && p.renderer == r && p.pipeline != nil
}
