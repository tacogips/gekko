#+build darwin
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
//
// Error ownership: a non-empty `err` is ALWAYS a heap string allocated with `allocator`;
// the caller must `delete(err, allocator)` it. An empty `err` means success. (This differs
// from `encode_quads`, whose error strings are static literals and must never be freed.)
// Objective-C temporaries are scoped to an internal autorelease pool, so this is safe to
// call from any thread.
renderer_init :: proc(r: ^Renderer, allocator := context.allocator) -> (err: string) {
	if r == nil {
		return strings.clone("renderer_init: nil renderer", allocator)
	}
	if r.state != .Empty {
		return strings.clone("renderer already initialized", allocator)
	}
	NS.scoped_autoreleasepool()

	device := MTL.CreateSystemDefaultDevice() // +1 (Create)
	if device == nil {
		return strings.clone("stage device: no Metal device available", allocator)
	}

	queue := device->newCommandQueue() // +1
	if queue == nil {
		device->release()
		return strings.clone("stage queue: newCommandQueue failed", allocator)
	}

	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE) // +1
	if src == nil {
		queue->release()
		device->release()
		return strings.clone("stage library: shader source string allocation failed", allocator)
	}
	library, lib_err := device->newLibraryWithSource(src, nil) // +1; error is autoreleased
	src->release()
	if library == nil {
		msg := fmt.aprintf("stage library: %s", ns_error_text(lib_err), allocator = allocator)
		queue->release()
		device->release()
		return msg
	}

	vfn := library->newFunctionWithName(NS.AT("quad_vertex")) // +1
	ffn := library->newFunctionWithName(NS.AT("quad_fragment")) // +1
	library->release()
	if vfn == nil || ffn == nil {
		if vfn != nil {vfn->release()}
		if ffn != nil {ffn->release()}
		queue->release()
		device->release()
		return strings.clone("stage functions: quad_vertex or quad_fragment not found", allocator)
	}

	desc := MTL.RenderPipelineDescriptor.alloc()->init() // +1
	if desc == nil {
		vfn->release()
		ffn->release()
		queue->release()
		device->release()
		return strings.clone("stage pipeline: descriptor allocation failed", allocator)
	}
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
	pipeline := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err) // +1
	desc->release()
	vfn->release()
	ffn->release()
	if pipeline == nil {
		msg := fmt.aprintf("stage pipeline: %s", ns_error_text(pipe_err), allocator = allocator)
		queue->release()
		device->release()
		return msg
	}

	r.device = device
	r.queue = queue
	r.pipeline = pipeline
	r.state = .Ready
	return ""
}

// Drains queued GPU work, then releases owned references in reverse creation order.
// Idempotent and nil-safe; safe from any thread.
renderer_destroy :: proc(r: ^Renderer) {
	if r == nil || r.state == .Empty {
		return
	}
	NS.scoped_autoreleasepool()
	r.state = .Draining
	// Empty command buffer: once it completes, all earlier work on the queue has too.
	if r.queue != nil {
		if cmd := r.queue->commandBuffer(); cmd != nil {
			cmd->commit()
			cmd->waitUntilCompleted()
		}
	}
	if r.pipeline != nil {r.pipeline->release()}
	if r.queue != nil {r.queue->release()}
	if r.device != nil {r.device->release()}
	r^ = {}
}

// Borrowed text of `e`; valid only until the enclosing autorelease pool drains.
@(private)
ns_error_text :: proc(e: ^NS.Error) -> string {
	if e == nil {
		return "unknown error"
	}
	return e->localizedDescription()->odinString()
}

// Instances per inline draw. 127 * 32 = 4064 bytes stays strictly below Metal's 4096-byte
// setVertexBytes limit (a 128th record would reach it).
QUAD_BATCH_CAPACITY :: 127
#assert(size_of([QUAD_BATCH_CAPACITY]Quad_Constants) == 4064)
#assert(size_of([QUAD_BATCH_CAPACITY]Quad_Constants) < 4096)
#assert(size_of([QUAD_BATCH_CAPACITY + 1]Quad_Constants) == 4096)

// Deterministic counts of what one encode call actually issued to the encoder
// (independent of GPU completion). Owned by the caller; no global state.
Encode_Stats :: struct {
	draws:   u64, // drawPrimitives calls
	visible: u64, // instances submitted (sum of per-draw counts)
	bytes:   u64, // bytes passed to setVertexBytes
}

// One inline upload plus one instanced strip draw for the live prefix batch[:n].
// Metal copies the bytes during the call, so the caller may reuse `batch` immediately.
@(private)
flush_quad_batch :: proc(
	enc: ^MTL.RenderCommandEncoder,
	batch: ^[QUAD_BATCH_CAPACITY]Quad_Constants,
	n: int,
	stats: ^Encode_Stats,
) {
	nbytes := n * size_of(Quad_Constants)
	enc->setVertexBytes(([^]byte)(&batch[0])[:nbytes], 0)
	enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))
	if stats != nil {
		stats.draws += 1
		stats.visible += u64(n)
		stats.bytes += u64(nbytes)
	}
}

// Encodes one render pass of `quads` into `cmd` using the color attachment already set
// on `rpd`. Returns false (nothing encoded, or encoder ended) on invalid input.
// `lw`/`lh` are the logical extent in points; pixel extent comes from the attachment.
// The caller owns submission, presentation and any blit appended afterwards.
// Error strings returned here are static literals: never free them. A zero pixel extent is
// reported as an error; window callers should skip such frames before encoding.
// Visible quads are appended in paint order to a stack batch of QUAD_BATCH_CAPACITY
// records; each full batch (and the final partial one) is one setVertexBytes plus one
// instanced draw.
encode_quads :: proc(
	r: ^Renderer,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	lw, lh: f64,
	quads: []Quad,
	clear := MTL.ClearColor{0, 0, 0, 1},
) -> (ok: bool, err: string) {
	return encode_quads_stats(r, cmd, rpd, lw, lh, quads, nil, clear)
}

// Same as `encode_quads`, additionally reporting actual encoded counts into `stats`
// (nil disables accounting). `stats` is zeroed first, so it stays all zero when
// validation fails before the encoder is created.
encode_quads_stats :: proc(
	r: ^Renderer,
	cmd: ^MTL.CommandBuffer,
	rpd: ^MTL.RenderPassDescriptor,
	lw, lh: f64,
	quads: []Quad,
	stats: ^Encode_Stats,
	clear := MTL.ClearColor{0, 0, 0, 1},
) -> (ok: bool, err: string) {
	if stats != nil {
		stats^ = {}
	}
	if r == nil || r.state != .Ready {
		return false, "renderer not ready"
	}
	NS.scoped_autoreleasepool()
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
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	emit_quads(r, enc, {lw, lh}, {w, h}, quads, stats)
	enc->endEncoding()
	return true, ""
}

// Borrowed-encoder form of the quad loop, shared by `encode_quads_stats` and the fused
// text composite. The pass owner supplies a fresh, active encoder for a BGRA8Unorm
// single-sample attachment of `pixels` size, with the full-target viewport already set
// and the default full scissor. The borrow lasts only for this call: it binds the quad
// pipeline, issues the batched draws and never opens, ends, releases or returns `enc`.
// Quad bindings are left dirty, so a following pipeline must rebind everything it uses.
// `stats` is additive here (nil disables accounting); only the standalone wrapper zeroes
// it. The caller has validated `r`, `logical_size` and `pixels`. Makes no heap allocation.
emit_quads :: proc(
	r: ^Renderer,
	enc: ^MTL.RenderCommandEncoder,
	logical_size: [2]f64,
	pixels: [2]int,
	quads: []Quad,
	stats: ^Encode_Stats,
) {
	if len(quads) == 0 || r == nil || enc == nil || r.pipeline == nil {return}
	target := pack_target(logical_size.x, logical_size.y, pixels.x, pixels.y)
	enc->setRenderPipelineState(r.pipeline)
	// An invalid target makes every quad miss. The candidates hoist that test (after the
	// bind, so the pipeline state is identical); variant 0 keeps the per-quad test.
	when QUAD_PACK_VARIANT != 0 {
		if !target.ok {return}
	}

	// Live prefix is batch[:count]; entries past `count` are never uploaded.
	batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---
	count := 0
	for i in 0 ..< len(quads) {
		// A miss writes nothing, consumes no slot and never flushes. A hit initializes all
		// 32 bytes of batch[count] before `count` advances.
		if !pack_quad(&quads[i], &target, &batch[count]) {
			continue
		}
		count += 1
		if count == QUAD_BATCH_CAPACITY {
			flush_quad_batch(enc, &batch, count, stats)
			count = 0
		}
	}
	if count > 0 {
		flush_quad_batch(enc, &batch, count, stats)
	}
}
