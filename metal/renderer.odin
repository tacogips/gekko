#+build darwin
package gekko_metal

// Metal renderer for ordered, clipped, solid colored quads (macOS only).
// One pass encoder (`encode_quads`) is shared by the AppKit window path and the
// offscreen readback test; only the window path presents a drawable.

import "core:mem"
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
	triangle_pipeline: ^MTL.RenderPipelineState,
}

PIXEL_FORMAT :: MTL.PixelFormat.BGRA8Unorm

// Outcome of an initialization attempt. The zero value is not success.
Init_Status :: enum {
	Not_Run,
	Ready, // this call made the renderer Ready
	Nil_Renderer,
	Already_Initialized,
	Device,
	Queue,
	Library,
	Functions,
	Pipeline,
}

// Test seam: makes one stage report a failed acquisition and counts the references the
// attempt took and gave back.
@(private)
Init_Trace :: struct {
	fail:               Init_Status,
	acquired, released: int,
}

// Creates device, queue, library and pipeline. On failure everything created so far is
// released in reverse order and `status` names the failed stage.
//
// `status` is authoritative: it needs no allocation, and only `.Ready` means this call
// initialized `r`. `err` is an optional diagnostic: a non-empty `err` is ALWAYS a heap string
// allocated with `allocator` (the caller must `delete(err, allocator)` it), and it is empty on
// success and also when the diagnostic itself could not be allocated. (This differs from
// `encode_quads`, whose error strings are static literals and must never be freed.)
// Objective-C temporaries are scoped to an internal autorelease pool, so this is safe to
// call from any thread.
renderer_init_checked :: proc(r: ^Renderer, allocator := context.allocator) -> (status: Init_Status, err: string) {
	trace := &armed_init if armed_init.fail != .Not_Run else nil
	return renderer_init_traced(r, allocator, trace)
}

// The diagnostic-only form. Neither an empty result nor a Ready renderer proves that THIS call
// succeeded: the diagnostic allocation can fail, and a second init leaves the earlier renderer
// Ready. A caller must see that `r` is non-nil and `.Empty` before the call and `.Ready` after it,
// or use `renderer_init_checked`. A non-empty result is freed with `allocator`.
renderer_init :: proc(r: ^Renderer, allocator := context.allocator) -> (err: string) {
	_, err = renderer_init_checked(r, allocator)
	return
}

// Empty when the allocator refuses.
@(private)
diagnostic :: proc(allocator: mem.Allocator, stage: string, detail := "") -> string {
	text, alloc_err := strings.concatenate({stage, detail}, allocator)
	return text if alloc_err == nil else ""
}

// Takes ownership of a +1 result (nil stays nil), or gives it straight back for an injected stage.
@(private)
taken :: proc(trace: ^Init_Trace, stage: Init_Status, obj: ^$T) -> ^T {
	if trace == nil || obj == nil {
		return obj
	}
	trace.acquired += 1
	if stage != .Not_Run && trace.fail == stage {
		given(trace, obj)
		return nil
	}
	return obj
}

@(private)
given :: proc(trace: ^Init_Trace, obj: ^$T) {
	if obj == nil {
		return
	}
	(^NS.Object)(obj)->release()
	if trace != nil {
		trace.released += 1
	}
}

@(private)
renderer_init_traced :: proc(
	r: ^Renderer,
	allocator: mem.Allocator,
	trace: ^Init_Trace,
) -> (
	status: Init_Status,
	err: string,
) {
	if r == nil {
		return .Nil_Renderer, diagnostic(allocator, "renderer_init: nil renderer")
	}
	if r.state != .Empty {
		return .Already_Initialized, diagnostic(allocator, "renderer already initialized")
	}
	NS.scoped_autoreleasepool()
	published := false

	device := taken(trace, .Device, MTL.CreateSystemDefaultDevice()) // +1 (Create)
	if device == nil {
		return .Device, diagnostic(allocator, "stage device: no Metal device available")
	}
	defer if !published {given(trace, device)}

	queue := taken(trace, .Queue, device->newCommandQueue()) // +1
	if queue == nil {
		return .Queue, diagnostic(allocator, "stage queue: newCommandQueue failed")
	}
	defer if !published {given(trace, queue)}

	src := taken(trace, .Not_Run, NS.String.alloc()->initWithOdinString(SHADER_SOURCE)) // +1
	if src == nil {
		return .Library, diagnostic(allocator, "stage library: shader source string allocation failed")
	}
	lib_err: ^NS.Error
	made, native_err := device->newLibraryWithSource(src, nil) // +1; error is autoreleased
	lib_err = native_err
	library := taken(trace, .Library, made)
	given(trace, src)
	if library == nil {
		return .Library, diagnostic(allocator, "stage library: ", ns_error_text(lib_err))
	}

	vfn := taken(trace, .Functions, library->newFunctionWithName(NS.AT("quad_vertex"))) // +1
	ffn := taken(trace, .Not_Run, library->newFunctionWithName(NS.AT("quad_fragment"))) // +1
	tvfn := taken(trace, .Not_Run, library->newFunctionWithName(NS.AT("triangle_vertex"))) // +1
	given(trace, library)
	defer {
		given(trace, tvfn)
		given(trace, ffn)
		given(trace, vfn)
	}
	if vfn == nil || tvfn == nil || ffn == nil {
		return .Functions, diagnostic(allocator, "stage functions: quad_vertex or quad_fragment not found")
	}

	desc := taken(trace, .Not_Run, MTL.RenderPipelineDescriptor.alloc()->init()) // +1
	if desc == nil {
		return .Pipeline, diagnostic(allocator, "stage pipeline: descriptor allocation failed")
	}
	defer given(trace, desc)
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
	pipeline := taken(trace, .Not_Run, device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)) // +1
	triangle_pipeline: ^MTL.RenderPipelineState
	if pipeline != nil {
		desc->setVertexFunction(tvfn)
		triangle_pipeline = taken(trace, .Pipeline, device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err))
	}
	if pipeline == nil || triangle_pipeline == nil {
		given(trace, pipeline)
		return .Pipeline, diagnostic(allocator, "stage pipeline: ", ns_error_text(pipe_err))
	}

	r.device = device
	r.queue = queue
	r.pipeline = pipeline
	r.triangle_pipeline = triangle_pipeline
	r.state = .Ready
	published = true
	return .Ready, ""
}

// The two native steps of the teardown fence, replaceable by tests.
@(private)
Fence :: struct {
	make:   proc(queue: ^MTL.CommandQueue) -> ^MTL.CommandBuffer,
	status: proc(cmd: ^MTL.CommandBuffer) -> MTL.CommandBufferStatus,
}

@(private)
native_fence :: Fence {
	make = proc(queue: ^MTL.CommandQueue) -> ^MTL.CommandBuffer {
		return nil if armed_drain == .No_Fence else queue->commandBuffer()
	},
	status = proc(cmd: ^MTL.CommandBuffer) -> MTL.CommandBufferStatus {
		return .Error if armed_drain == .Failed_Fence else cmd->status()
	},
}

// Drains queued GPU work, then releases owned references in reverse creation order.
// Returns true once `r` is Empty (also for nil and an already empty renderer). False means
// the drain could not be established: nothing was released, `r` stays in `.Draining` (it
// refuses to draw and to be initialized) and the caller must keep whatever earlier
// submissions use, then retry. Safe from any thread.
renderer_destroy_checked :: proc(r: ^Renderer) -> bool {
	return renderer_destroy_fenced(r, native_fence)
}

// Teardown without an outcome, for callers that look at `r.state` afterwards: it retired the
// renderer only if `r` is `.Empty` on return. When the drain is uncertain the renderer is retained
// in `.Draining`, so a caller that records a release, reuses the storage of `r`, frees dependent
// storage or lets `r` leave scope uses `renderer_destroy_checked`.
renderer_destroy :: proc(r: ^Renderer) {
	_ = renderer_destroy_checked(r)
}

@(private)
renderer_destroy_fenced :: proc(r: ^Renderer, fence: Fence) -> bool {
	if r == nil || r.state == .Empty {
		return true
	}
	NS.scoped_autoreleasepool()
	r.state = .Draining
	// Empty command buffer: once it completes, all earlier work on the queue has too.
	if r.queue != nil {
		cmd := fence.make(r.queue)
		if cmd == nil {
			return false
		}
		cmd->commit()
		cmd->waitUntilCompleted()
		if fence.status(cmd) != .Completed {
			return false
		}
	}
	renderer_release_drained(r)
	return true
}

// Releases the owned references in reverse creation order and leaves `r` Empty, without a
// fence. Nil and an empty renderer are no-ops.
//
// Precondition: no submission on the queue of `r` can still be in flight. The caller has its own
// proof of that (it submitted nothing, or it waited for every command buffer it and its host
// committed). Without such proof use `renderer_destroy_checked`.
renderer_release_drained :: proc(r: ^Renderer) {
	if r == nil || r.state == .Empty {
		return
	}
	NS.scoped_autoreleasepool()
	drop :: proc(obj: ^$T) {
		if obj != nil {
			(^NS.Object)(obj)->release()
			released_refs += 1
		}
	}
	drop(r.triangle_pipeline)
	drop(r.pipeline)
	drop(r.queue)
	drop(r.device)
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
	batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---
	remaining := quads
	for len(remaining) > 0 {
		consumed, written := pack_visible_prefix(remaining, &target, batch[:])
		if written > 0 {
			flush_quad_batch(enc, &batch, written, stats)
		}
		remaining = remaining[consumed:]
	}
}

// Inline triangle records match TriangleConstants in the shader.
Triangle_Constants :: struct #align (16) {
    xy01: [4]f32,
    xy2: [4]f32,
    color: [4]f32,
}
TRIANGLE_BATCH_CAPACITY :: 85
#assert(size_of(Triangle_Constants) == 48)
#assert(offset_of(Triangle_Constants, color) == 32)
#assert(size_of([TRIANGLE_BATCH_CAPACITY]Triangle_Constants) == 4080)
#assert(size_of([TRIANGLE_BATCH_CAPACITY + 1]Triangle_Constants) > 4096)

// Validate the borrowed stream before modifying a render pass.
triangles_valid :: proc(r: ^Renderer, triangles: []Triangle, quad_count, w, h: int) -> bool {
    if len(triangles) == 0 {return true}
    if r == nil || r.state != .Ready || r.triangle_pipeline == nil || quad_count < 0 || w <= 0 || h <= 0 {return false}
    previous := 0
    for t in triangles {
        b := t.scissor
        if t.quad_count < previous || t.quad_count > quad_count || b.left < 0 || b.top < 0 || b.left >= b.right || b.top >= b.bottom || b.right > w || b.bottom > h {return false}
        previous = t.quad_count
    }
    return true
}

// Optional module-local observation of the arguments passed to Metal.
@(private)
Triangle_Probe :: struct {
    draws: int,
    upload_bytes: [128]int,
    vertices: [128]int,
    instances: [128]int,
}

// Caller validates the stream and owns the active encoder and viewport.
emit_ordered :: proc(r: ^Renderer, enc: ^MTL.RenderCommandEncoder, logical: [2]f64, pixels: [2]int, quads: []Quad, triangles: []Triangle, stats: ^Encode_Stats, probe: ^Triangle_Probe = nil) {
    if len(triangles) == 0 {emit_quads(r, enc, logical, pixels, quads, stats); return}
    qi, i := 0, 0
    for i < len(triangles) {
        index := triangles[i].quad_count
        if index > qi {
            enc->setScissorRect(MTL.ScissorRect{0, 0, NS.UInteger(pixels.x), NS.UInteger(pixels.y)})
            emit_quads(r, enc, logical, pixels, quads[qi:index], stats)
            qi = index
        }
        box := triangles[i].scissor
        enc->setScissorRect(MTL.ScissorRect{NS.UInteger(box.left), NS.UInteger(box.top), NS.UInteger(box.right-box.left), NS.UInteger(box.bottom-box.top)})
        enc->setRenderPipelineState(r.triangle_pipeline)
        batch: [TRIANGLE_BATCH_CAPACITY]Triangle_Constants = ---
        n := 0
        for i < len(triangles) && n < TRIANGLE_BATCH_CAPACITY {
            t := triangles[i]
            if t.quad_count != index || t.scissor != box {break}
            batch[n] = {xy01 = {t.vertices[0].x, t.vertices[0].y, t.vertices[1].x, t.vertices[1].y}, xy2 = {t.vertices[2].x, t.vertices[2].y, 0, 0}, color = t.rgba}
            n += 1
            i += 1
        }
        bytes := n * size_of(Triangle_Constants)
        upload := ([^]byte)(&batch[0])[:bytes]
        vertices := 3
        instances := NS.UInteger(n)
        enc->setVertexBytes(upload, 0)
        enc->drawPrimitives(.Triangle, 0, NS.UInteger(vertices), instances)
        if probe != nil {
            if probe.draws < len(probe.upload_bytes) {
                probe.upload_bytes[probe.draws] = len(upload)
                probe.vertices[probe.draws] = vertices
                probe.instances[probe.draws] = int(instances)
            }
            probe.draws += 1
        }
        if stats != nil {stats.draws += 1; stats.visible += u64(n); stats.bytes += u64(bytes)}
    }
    enc->setScissorRect(MTL.ScissorRect{0, 0, NS.UInteger(pixels.x), NS.UInteger(pixels.y)})
    emit_quads(r, enc, logical, pixels, quads[qi:], stats)
}
