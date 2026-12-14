#+build darwin
package gekko_paths

// Encoding of prepared paths. `validate_draws` is read-only, `emit_paths` borrows an
// active encoder, `encode_paths` owns one standalone Clear/Store pass. All three share one
// private emission loop and plan function, so what is validated is what is emitted.
// No Odin heap allocation, upload, pipeline build, wait or readback happens here.

import "core:math"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// One paint of a prepared path. `clip` is the effective logical clip (negative origin is
// legal, zero extent is empty, negative extent is invalid). `color` is straight RGBA in
// [0, 1]. Repeating a handle composites it again on purpose.
Draw :: struct {
	prepared: ^Prepared,
	clip:     metal.Rect,
	color:    [4]f32,
}

// Deterministic counts of what one emission actually issued. Additive; the caller owns it.
Path_Stats :: struct {
	draws:       u64, // drawPrimitives calls
	bytes:       u64, // constant bytes copied to encoder
	sample_work: u64, // 16 * width * rows * band references summed over draws
}

@(private)
Plan :: struct {
	visible: bool,
	box:     [4]int, // integer draw box in target pixels
	clip:    [4]f32, // half-open clip in target pixels
	work:    u64,
}

// Computes the visible box, clip in pixel space and the sample-edge work of one draw.
// Pure apart from reading the immutable offsets buffer. The caller has verified `d`.
@(private)
plan_draw :: proc(d: Draw, target: Target) -> (plan: Plan, e: Error) {
	pr := d.prepared
	if pr == nil {return {}, .Bad_Input}
	if pr.state != .Ready {return {}, .Not_Ready}
	if pr.target != target {return {}, .Bad_Input}
	if !metal.color_valid(d.color) {return {}, .Bad_Input}
	c := d.clip
	if !finite(c.x) || !finite(c.y) || !finite(c.width) || !finite(c.height) {return {}, .Bad_Input}
	if !finite(c.x + c.width) || !finite(c.y + c.height) {return {}, .Bad_Input}
	if c.width < 0 || c.height < 0 {return {}, .Bad_Input}
	if pr.edge_count == 0 || d.color[3] == 0 || c.width == 0 || c.height == 0 {return {}, .None}

	w, h := f64(target.pixels.x), f64(target.pixels.y)
	sx := w / target.logical.x
	sy := h / target.logical.y
	x0 := clamp(c.x * sx, 0, w)
	y0 := clamp(c.y * sy, 0, h)
	x1 := clamp((c.x + c.width) * sx, 0, w)
	y1 := clamp((c.y + c.height) * sy, 0, h)
	if !(x0 < x1) || !(y0 < y1) {return {}, .None}

	box := [4]int {
		max(pr.box[0], int(math.floor(x0))),
		max(pr.box[1], int(math.floor(y0))),
		min(pr.box[2], int(math.ceil(x1))),
		min(pr.box[3], int(math.ceil(y1))),
	}
	if box[0] >= box[2] || box[1] >= box[3] {return {}, .None}

	// Work: for every band touched by the box, rows in band times references times width.
	offsets := ([^]u32)(pr.offsets->contents())
	width := u64(box[2] - box[0])
	work: u64 = 0
	for b := box[1] / BAND_HEIGHT; b <= (box[3] - 1) / BAND_HEIGHT; b += 1 {
		rows := min(box[3], (b + 1) * BAND_HEIGHT) - max(box[1], b * BAND_HEIGHT)
		refs := u64(offsets[b + 1] - offsets[b])
		work += SAMPLES_PER_PIXEL * width * u64(rows) * refs
	}
	plan.visible = true
	plan.box = box
	plan.clip = {f32(x0), f32(y0), f32(x1), f32(y1)}
	plan.work = work
	return plan, .None
}

// Checks the slice and every draw's device, buffers and limits. Read-only: it records
// nothing and calls no encoder setter. Late, transparent and clipped entries are checked
// exactly like visible ones.
validate_draws :: proc(p: ^Painter, target: Target, draws: []Draw) -> Error {
	if !painter_usable(p) {return .Not_Ready}
	if target.pixels.x < 1 || target.pixels.y < 1 ||
	   target.pixels.x > p.limits.target_axis || target.pixels.y > p.limits.target_axis {
		return .Unsupported_Target
	}
	if !finite(target.logical.x) || !finite(target.logical.y) ||
	   !(target.logical.x > 0) || !(target.logical.y > 0) {
		return .Unsupported_Target
	}
	for axis in 0 ..< 2 {
		sc := f64(target.pixels[axis]) / target.logical[axis]
		if !finite(sc) || sc < MIN_SCALE || sc > MAX_SCALE {return .Unsupported_Target}
	}
	if len(draws) > p.limits.draws {return .Limit}
	device := p.renderer.device
	total: u64 = 0
	for d in draws {
		pr := d.prepared
		if pr == nil {return .Bad_Input}
		if pr.state != .Ready {return .Not_Ready}
		if pr.device != device {return .Metal}
		if pr.edge_count > 0 {
			if pr.edges == nil || pr.offsets == nil || pr.indices == nil {return .Not_Ready}
			if int(pr.edges->length()) != pr.edge_count * size_of([4]f32) ||
			   int(pr.offsets->length()) != (pr.band_count + 1) * size_of(u32) ||
			   int(pr.indices->length()) != pr.ref_count * size_of(u32) {
				return .Metal
			}
			if pr.band_count != band_count_for(pr.target.pixels.y) {return .Metal}
		}
		plan, e := plan_draw(d, target)
		if e != .None {return e}
		total += plan.work
		if total > p.limits.sample_tests {return .Limit}
	}
	return .None
}

// Private emission loop over already validated draws. Recomputes cheap bounds from stable
// inputs. Binds the pipeline and full scissor once for the first visible draw.
@(private)
emit_validated :: proc(p: ^Painter, enc: ^MTL.RenderCommandEncoder, target: Target, draws: []Draw, stats: ^Path_Stats) {
	w, h := target.pixels.x, target.pixels.y
	started := false
	last: ^Prepared
	for d in draws {
		plan, e := plan_draw(d, target)
		if e != .None || !plan.visible {continue}
		if !started {
			enc->setRenderPipelineState(p.pipeline)
			// A previous sprite can leave a narrow scissor.
			enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h)})
			started = true
		}
		pr := d.prepared
		consts := Path_Constants {
			rect       = {
				metal.ndc_x(plan.box[0], w),
				metal.ndc_y(plan.box[1], h),
				metal.ndc_x(plan.box[2], w),
				metal.ndc_y(plan.box[3], h),
			},
			clip       = plan.clip,
			color      = d.color,
			rule       = u32(pr.rule),
			band_count = u32(pr.band_count),
		}
		bytes := ([^]byte)(&consts)[:size_of(Path_Constants)]
		enc->setVertexBytes(bytes, SLOT_CONSTANTS)
		enc->setFragmentBytes(bytes, SLOT_CONSTANTS)
		if pr != last {
			enc->setFragmentBuffer(pr.edges, 0, SLOT_EDGES)
			enc->setFragmentBuffer(pr.offsets, 0, SLOT_OFFSETS)
			enc->setFragmentBuffer(pr.indices, 0, SLOT_INDICES)
			last = pr
		}
		enc->drawPrimitives(.TriangleStrip, 0, 4)
		if stats != nil {
			stats.draws += 1
			stats.bytes += size_of(Path_Constants)
			stats.sample_work += plan.work
		}
	}
}

// Borrowed-encoder form. The pass owner supplies an active encoder for a BGRA8Unorm,
// single-sample attachment of `target.pixels` size with the full viewport and default
// raster state. Everything is validated before the first setter: on an error the encoder
// is untouched. Never opens, ends or retains `enc`. Visible work leaves the scissor at
// full size and pipeline and bindings dirty; an empty borrow touches nothing.
emit_paths :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	target: Target,
	draws: []Draw,
	stats: ^Path_Stats = nil,
) -> Error {
	if err := validate_draws(p, target, draws); err != .None {return err}
	if enc == nil {return .Bad_Input}
	if enc->device() != p.renderer.device {return .Metal}
	emit_validated(p, enc, target, draws, stats)
	return .None
}

// Standalone pass: one Clear/Store render pass on `cmd` using attachment zero of `rpd`.
// The caller lends an idle uncommitted command buffer and an exclusive descriptor whose
// attachment zero is a full-size 2D level-zero BGRA8Unorm render target; every other
// attachment is unused. The pass always clears and ends exactly once, even when empty.
// Commit, presentation and any blit belong to the caller. Invalid input leaves the
// descriptor, command stream and attachment untouched; if encoder creation fails the
// previous load, store and clear values are restored.
encode_paths :: proc(
	p: ^Painter,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	target: Target,
	draws: []Draw,
	clear: MTL.ClearColor,
	stats: ^Path_Stats = nil,
) -> Error {
	if !painter_usable(p) {return .Not_Ready}
	if cmd == nil || rpd == nil {return .Bad_Input}
	NS.scoped_autoreleasepool()

	device := p.renderer.device
	colors := rpd->colorAttachments()
	att := colors->object(0)
	tex := att->texture()
	if tex == nil {return .Bad_Input}
	if cmd->device() != device || tex->device() != device {return .Metal}
	if cmd->status() != .NotEnqueued {return .Metal}
	if tex->pixelFormat() != metal.PIXEL_FORMAT || tex->sampleCount() != 1 {return .Unsupported_Target}
	if .RenderTarget not_in tex->usage() || tex->textureType() != ._2D {return .Unsupported_Target}
	if att->level() != 0 || att->slice() != 0 || att->depthPlane() != 0 || att->resolveTexture() != nil {
		return .Unsupported_Target
	}
	for i in 1 ..< 8 {
		extra := colors->object(NS.UInteger(i))
		if extra->texture() != nil || extra->resolveTexture() != nil {return .Unsupported_Target}
	}
	depth, stencil := rpd->depthAttachment(), rpd->stencilAttachment()
	if depth->texture() != nil || depth->resolveTexture() != nil ||
	   stencil->texture() != nil || stencil->resolveTexture() != nil {
		return .Unsupported_Target
	}
	w, h := int(tex->width()), int(tex->height())
	if target.pixels.x != w || target.pixels.y != h {return .Unsupported_Target}
	rw, rh := rpd->renderTargetWidth(), rpd->renderTargetHeight()
	if (rw != 0 && rw != NS.UInteger(w)) || (rh != 0 && rh != NS.UInteger(h)) ||
	   rpd->renderTargetArrayLength() > 1 || rpd->rasterizationRateMap() != nil {
		return .Unsupported_Target
	}
	if !finite(clear.red) || !finite(clear.green) || !finite(clear.blue) || !finite(clear.alpha) {
		return .Bad_Input
	}
	if err := validate_draws(p, target, draws); err != .None {return err}

	// Nothing below can fail except encoder creation.
	prev_load := att->loadAction()
	prev_store := att->storeAction()
	prev_clear := att->clearColor()
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(clear)
	enc: ^MTL.RenderCommandEncoder
	if !p.inject.fail_encoder {
		enc = cmd->renderCommandEncoderWithDescriptor(rpd)
	}
	if enc == nil {
		att->setLoadAction(prev_load)
		att->setStoreAction(prev_store)
		att->setClearColor(prev_clear)
		return .Metal
	}
	defer enc->endEncoding()
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	emit_validated(p, enc, target, draws, stats)
	return .None
}
