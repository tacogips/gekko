package gekko_metal

// Metal renderer for ordered, clipped, solid colored quads (macOS only).
// One pass encoder (`encode_quads`) is shared by the AppKit window path and the
// offscreen readback test; only the window path presents a drawable.

import "core:fmt"
import "core:strings"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

SHADER_SOURCE :: #load("shaders.metal", string)

// Per-quad constants copied with setVertexBytes. Mirrors MSL `QuadConstants`.
Quad_Constants :: struct #align (16) {
	rect:  [4]f32, // left, top, right, bottom in NDC
	color: [4]f32, // straight RGBA
}
#assert(size_of(Quad_Constants) == 32)
#assert(offset_of(Quad_Constants, rect) == 0)
#assert(offset_of(Quad_Constants, color) == 16)

Renderer_State :: enum {
	Empty,
	Ready,
	Draining,
}

Renderer :: struct {
	state:    Renderer_State,
	device:   ^MTL.Device,
	queue:    ^MTL.CommandQueue,
	pipeline: ^MTL.RenderPipelineState,
}

PIXEL_FORMAT :: MTL.PixelFormat.BGRA8Unorm

// Creates device, queue, library and pipeline. On failure everything created so far is
// released in reverse order and `err` names the failed stage.
renderer_init :: proc(r: ^Renderer, allocator := context.allocator) -> (err: string) {
	if r.state != .Empty {
		return "renderer already initialized"
	}

	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		return "stage device: no Metal device available"
	}

	queue := device->newCommandQueue()
	if queue == nil {
		device->release()
		return "stage queue: newCommandQueue failed"
	}

	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	library, lib_err := device->newLibraryWithSource(src, nil)
	src->release()
	if library == nil {
		msg := ns_error_text(lib_err)
		queue->release()
		device->release()
		return fmt.aprintf("stage library: %s", msg, allocator = allocator)
	}

	vfn := library->newFunctionWithName(NS.AT("quad_vertex"))
	ffn := library->newFunctionWithName(NS.AT("quad_fragment"))
	library->release()
	if vfn == nil || ffn == nil {
		if vfn != nil {vfn->release()}
		if ffn != nil {ffn->release()}
		queue->release()
		device->release()
		return "stage functions: quad_vertex or quad_fragment not found"
	}

	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceRGBBlendFactor(.SourceAlpha)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)

	pipe_err: ^NS.Error
	pipeline := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	desc->release()
	vfn->release()
	ffn->release()
	if pipeline == nil {
		msg := ns_error_text(pipe_err)
		queue->release()
		device->release()
		return fmt.aprintf("stage pipeline: %s", msg, allocator = allocator)
	}

	r.device = device
	r.queue = queue
	r.pipeline = pipeline
	r.state = .Ready
	return ""
}

// Drains queued GPU work, then releases owned references in reverse creation order.
renderer_destroy :: proc(r: ^Renderer) {
	if r.state == .Empty {
		return
	}
	r.state = .Draining
	// Empty command buffer: once it completes, all earlier work on the queue has too.
	if cmd := r.queue->commandBuffer(); cmd != nil {
		cmd->commit()
		cmd->waitUntilCompleted()
	}
	r.pipeline->release()
	r.queue->release()
	r.device->release()
	r^ = {}
}

@(private)
ns_error_text :: proc(e: ^NS.Error) -> string {
	if e == nil {
		return "unknown error"
	}
	return strings.clone(e->localizedDescription()->odinString(), context.temp_allocator)
}

// Encodes one render pass of `quads` into `cmd` using the color attachment already set
// on `rpd`. Returns false (nothing encoded, or encoder ended) on invalid input.
// `lw`/`lh` are the logical extent in points; pixel extent comes from the attachment.
// The caller owns submission, presentation and any blit appended afterwards.
encode_quads :: proc(
	r: ^Renderer,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	lw, lh: f64,
	quads: []Quad,
	clear := MTL.ClearColor{0, 0, 0, 1},
) -> (ok: bool, err: string) {
	if r.state != .Ready {
		return false, "renderer not ready"
	}
	if cmd == nil || rpd == nil {
		return false, "nil command buffer or pass descriptor"
	}
	att := rpd->colorAttachments()->object(0)
	tex := att->texture()
	if tex == nil {
		return false, "attachment 0 has no texture"
	}
	if tex->device() != r.device {
		return false, "attachment belongs to a different device"
	}
	if tex->pixelFormat() != PIXEL_FORMAT {
		return false, "attachment format is not BGRA8Unorm"
	}
	if tex->sampleCount() != 1 {
		return false, "attachment sample count is not 1"
	}
	// Snapshot extents once for the whole pass.
	w := int(tex->width())
	h := int(tex->height())
	if w <= 0 || h <= 0 {
		return false, "attachment has zero pixel extent"
	}
	if !finite(lw) || !finite(lh) || !(lw > 0) || !(lh > 0) {
		return false, "logical extent must be finite and positive"
	}

	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(clear)

	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {
		return false, "renderCommandEncoderWithDescriptor failed"
	}
	enc->setRenderPipelineState(r.pipeline)
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})

	for q in quads {
		box, visible := quad_pixel_box(q, lw, lh, w, h)
		if !visible {
			continue
		}
		c := Quad_Constants {
			rect  = {
				ndc_x(box.left, w),
				ndc_y(box.top, h),
				ndc_x(box.right, w),
				ndc_y(box.bottom, h),
			},
			color = q.rgba,
		}
		bytes := ([^]byte)(&c)[:size_of(Quad_Constants)]
		enc->setVertexBytes(bytes, 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4)
	}
	enc->endEncoding()
	return true, ""
}
