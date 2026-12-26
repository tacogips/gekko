#+build darwin
package gekko_images

import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private)
SHADER_SOURCE :: #load("images.metal", string)

// Builds the straight and premultiplied pipelines from one library. Returns +1 pipelines
// for the caller to own, or a zero Painter and an error. Safe on any thread: temporaries
// live in an internal autorelease pool and every +1 acquired here is released on all paths.
painter_create :: proc(device: ^MTL.Device) -> (Painter, Error) {
	return painter_create_impl(device, nil)
}

@(private)
painter_create_impl :: proc(device: ^MTL.Device, hook: ^Hook) -> (result: Painter, err: Error) {
	if device == nil {
		return {}, .Bad_Input
	}
	NS.scoped_autoreleasepool()

	// 1: shader source string (+1).
	src: ^NS.String
	if hook_try(hook) {
		src = NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	}
	if src == nil {
		return {}, .Metal
	}
	hook_got(hook)

	// 2: library (+1), released together with the source once functions are resolved.
	library: ^MTL.Library
	if hook_try(hook) {
		library, _ = device->newLibraryWithSource(src, nil)
	}
	src->release()
	hook_put(hook)
	if library == nil {
		return {}, .Metal
	}
	hook_got(hook)

	// 3: vertex function (+1).
	vfn: ^MTL.Function
	if hook_try(hook) {
		vfn = library->newFunctionWithName(NS.AT("image_vertex"))
	}
	if vfn == nil {
		library->release()
		hook_put(hook)
		return {}, .Metal
	}
	hook_got(hook)

	// 4: fragment function (+1).
	ffn: ^MTL.Function
	if hook_try(hook) {
		ffn = library->newFunctionWithName(NS.AT("image_fragment"))
	}
	library->release()
	hook_put(hook)
	if ffn == nil {
		vfn->release()
		hook_put(hook)
		return {}, .Metal
	}
	hook_got(hook)

	// 5 to 7: descriptor and both pipelines.
	straight, premultiplied, build_err := build_pipelines(device, vfn, ffn, hook)
	vfn->release()
	hook_put(hook)
	ffn->release()
	hook_put(hook)
	if build_err != .None {
		return {}, build_err
	}
	return Painter{straight = straight, premultiplied = premultiplied}, .None
}

@(private)
build_pipelines :: proc(
	device: ^MTL.Device,
	vfn, ffn: ^MTL.Function,
	hook: ^Hook,
) -> (
	straight, premultiplied: ^MTL.RenderPipelineState,
	err: Error,
) {
	// 5: descriptor (+1).
	desc: ^MTL.RenderPipelineDescriptor
	if hook_try(hook) {
		desc = MTL.RenderPipelineDescriptor.alloc()->init()
	}
	if desc == nil {
		return nil, nil, .Metal
	}
	hook_got(hook)
	defer {
		desc->release()
		hook_put(hook)
	}
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(metal.PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	// Result alpha is As + Ad * (1 - As) in both modes.
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)

	pipe_err: ^NS.Error
	// 6: straight input multiplies RGB by source alpha.
	att->setSourceRGBBlendFactor(.SourceAlpha)
	if hook_try(hook) {
		straight = device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	}
	if straight == nil {
		return nil, nil, .Metal
	}
	hook_got(hook)

	// 7: premultiplied input already carries RGB * A.
	att->setSourceRGBBlendFactor(.One)
	if hook_try(hook) {
		premultiplied = device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	}
	if premultiplied == nil {
		straight->release()
		hook_put(hook)
		return nil, nil, .Metal
	}
	hook_got(hook)
	return straight, premultiplied, .None
}

// Releases both pipelines and clears the owner. Tolerates nil, a zero Painter and a
// duplicated pipeline handle (released once). Never waits for the GPU: the host must have
// retired every command buffer that refers to the pipelines first.
painter_destroy :: proc(p: ^Painter) {
	if p == nil {
		return
	}
	if p.straight != nil || p.premultiplied != nil {
		NS.scoped_autoreleasepool()
		if p.straight != nil {
			p.straight->release()
		}
		if p.premultiplied != nil && p.premultiplied != p.straight {
			p.premultiplied->release()
		}
	}
	p^ = {}
}

@(private)
Check :: struct {
	device: ^MTL.Device,
	pixels: [2]int,
	scale:  [2]f64,
}

// Painter, encoder, target and logical size checks in contract order.
@(private)
begin_check :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	check_encoder: bool,
	target: ^MTL.Texture,
	logical: [2]f64,
) -> (
	c: Check,
	err: Error,
) {
	if p == nil || p.straight == nil || p.premultiplied == nil || p.straight == p.premultiplied {
		return {}, .Not_Ready
	}
	straight_device := p.straight->device()
	premultiplied_device := p.premultiplied->device()
	identity := identity_guard(p.straight, p.premultiplied, straight_device, premultiplied_device)
	if identity != .None {
		return {}, identity
	}
	encoder_device: ^MTL.Device
	if check_encoder && enc != nil {
		encoder_device = enc->device()
	}
	target_device: ^MTL.Device
	if target != nil {
		target_device = target->device()
	}
	devices := device_guard(check_encoder, enc, target, straight_device, encoder_device, target_device)
	if devices != .None {
		return {}, devices
	}
	size, size_ok := target_compatible(target)
	if !size_ok {
		return {}, .Unsupported
	}
	scale, scale_ok := target_scale(logical, size)
	if !scale_ok {
		return {}, .Bad_Input
	}
	return Check{device = straight_device, pixels = size, scale = scale}, .None
}

// One draw's complete check and plan. A miss is a success with plan.hit false.
@(private)
check_draw :: proc(d: ^Draw, target: ^MTL.Texture, logical: [2]f64, c: ^Check) -> (plan: Plan, err: Error) {
	if d.texture == nil || d.texture == target {
		return {}, .Bad_Input
	}
	if d.texture->device() != c.device {
		return {}, .Device_Mismatch
	}
	if !source_compatible(d.texture) {
		return {}, .Unsupported
	}
	return plan_draw(d, logical, c.scale, c.pixels)
}

// Checks everything emit_draws would check without touching an encoder: painter, target,
// logical size and every draw, in order, including invisible and last entries. The first
// error wins. Success includes empty spans and all-miss spans.
validate_draws :: proc(p: ^Painter, target: ^MTL.Texture, logical: [2]f64, draws: []Draw) -> Error {
	c, err := begin_check(p, nil, false, target, logical)
	if err != .None {
		return err
	}
	for i in 0 ..< len(draws) {
		_, draw_err := check_draw(&draws[i], target, logical, &c)
		if draw_err != .None {
			return draw_err
		}
	}
	return .None
}

// Encodes `draws` in order on the host's live encoder. The first pass is the same as
// validate_draws, so an error leaves the encoder and `stats` untouched. The second pass
// recomputes the infallible plans and issues, per visible entry: pipeline and fragment
// texture only when changed, a scissor only when the integer coverage box changes, one
// inline constants upload and one four vertex strip draw. A narrowed scissor is restored
// to the full target before returning. Pipeline, vertex bytes slot 0 and fragment texture
// slot 0 stay bound for the next painter to rebind. Allocation free; never opens, ends,
// commits, waits or reads back.
emit_draws :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	target: ^MTL.Texture,
	logical: [2]f64,
	draws: []Draw,
	stats: ^Stats = nil,
) -> Error {
	c, err := begin_check(p, enc, true, target, logical)
	if err != .None {
		return err
	}
	for i in 0 ..< len(draws) {
		_, draw_err := check_draw(&draws[i], target, logical, &c)
		if draw_err != .None {
			return draw_err
		}
	}

	w := c.pixels.x
	h := c.pixels.y
	full := metal.Pixel_Box{0, 0, w, h}
	scissor := full
	local: Stats
	bound_pipeline: ^MTL.RenderPipelineState
	bound_texture: ^MTL.Texture
	for i in 0 ..< len(draws) {
		d := &draws[i]
		// Preflight accepted every source, which the host keeps immutable, so only the pure
		// plan is recomputed and no texture property is queried again.
		plan, plan_err := plan_draw(d, logical, c.scale, c.pixels)
		if plan_err != .None || !plan.hit {
			continue
		}
		pipeline := p.straight if d.alpha == .Straight else p.premultiplied
		if pipeline != bound_pipeline {
			enc->setRenderPipelineState(pipeline)
			bound_pipeline = pipeline
			local.pipeline_sets += 1
		}
		if d.texture != bound_texture {
			enc->setFragmentTexture(d.texture, 0)
			bound_texture = d.texture
			local.texture_sets += 1
		}
		if plan.box != scissor {
			set_scissor(enc, plan.box)
			scissor = plan.box
			local.scissor_sets += 1
		}
		constants := Image_Constants {
			rect = {
				metal.ndc_x(plan.box.left, w),
				metal.ndc_y(plan.box.top, h),
				metal.ndc_x(plan.box.right, w),
				metal.ndc_y(plan.box.bottom, h),
			},
			box  = plan.sample,
		}
		enc->setVertexBytes(([^]byte)(&constants)[:size_of(Image_Constants)], 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4, 1)
		local.constant_uploads += 1
		local.draws += 1
	}
	if scissor != full {
		set_scissor(enc, full)
		local.scissor_sets += 1
	}
	if stats != nil {
		stats.draws += local.draws
		stats.constant_uploads += local.constant_uploads
		stats.pipeline_sets += local.pipeline_sets
		stats.texture_sets += local.texture_sets
		stats.scissor_sets += local.scissor_sets
	}
	return .None
}

@(private)
set_scissor :: proc(enc: ^MTL.RenderCommandEncoder, box: metal.Pixel_Box) {
	enc->setScissorRect(
		MTL.ScissorRect {
			x = NS.UInteger(box.left),
			y = NS.UInteger(box.top),
			width = NS.UInteger(box.right - box.left),
			height = NS.UInteger(box.bottom - box.top),
		},
	)
}
