#+build darwin
package gekko_paths

// Metal side of the path pipeline: the reusable `Painter` (borrowed renderer plus one
// pipeline built once from embedded MSL) and the `Prepared` immutable geometry owner.

import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

SHADER_SOURCE :: #load("paths.metal", string)

// Per-draw constants copied with setVertexBytes and setFragmentBytes. Mirrors the MSL
// `PathConstants`.
Path_Constants :: struct #align (16) {
	rect:       [4]f32, // draw box in NDC: left, top, right, bottom
	clip:       [4]f32, // half-open clip in target pixels: x0, y0, x1, y1
	color:      [4]f32, // straight RGBA
	rule:       u32, // 0 even-odd, 1 nonzero
	band_count: u32,
	pad:        [2]u32,
}
#assert(size_of(Path_Constants) == 64)
#assert(size_of(Path_Constants) < 4096)
#assert(align_of(Path_Constants) == 16)
#assert(offset_of(Path_Constants, rect) == 0)
#assert(offset_of(Path_Constants, clip) == 16)
#assert(offset_of(Path_Constants, color) == 32)
#assert(offset_of(Path_Constants, rule) == 48)
#assert(offset_of(Path_Constants, band_count) == 52)
#assert(size_of([4]f32) == 16) // one directed edge: float4(x0, y0, x1, y1)
#assert(size_of(u32) == 4) // packed offsets and indices

// Binding slots shared with paths.metal.
SLOT_CONSTANTS :: 0
SLOT_EDGES :: 1
SLOT_OFFSETS :: 2
SLOT_INDICES :: 3

DETAIL_CAP :: 256

// Test hooks for failures that cannot be provoked naturally. All zero in production.
Injection :: struct {
	fail_library:   bool, // pretend library compilation fails
	fail_pipeline:  bool, // pretend pipeline creation fails
	fail_buffer_at: int, // the n-th buffer creation (1 based) fails; 0 disables
	fail_encoder:   bool, // pretend renderCommandEncoder returns nil
}

// Borrows a ready metal.Renderer and owns the path pipeline. The renderer must outlive
// the painter. Create once, reuse for every `prepare` and encode. Not safe for concurrent
// mutation: callers serialize prepare, encode and destroy.
Painter :: struct {
	renderer:   ^metal.Renderer,
	pipeline:   ^MTL.RenderPipelineState,
	limits:     Limits,
	inject:     Injection,
	detail_buf: [DETAIL_CAP]u8,
	detail_len: int,
	ready:      bool,
}

painter_detail :: proc(p: ^Painter) -> string {
	if p == nil || p.detail_len <= 0 || p.detail_len > DETAIL_CAP {
		return ""
	}
	return string(p.detail_buf[:p.detail_len])
}

@(private)
set_detail :: proc(p: ^Painter, e: ^NS.Error) {
	p.detail_len = 0
	if e == nil {return}
	desc := e->localizedDescription()
	if desc == nil {return}
	text := string(desc->odinString())
	n := min(len(text), DETAIL_CAP)
	copy(p.detail_buf[:n], text[:n])
	p.detail_len = n
}

@(private)
painter_usable :: proc(p: ^Painter) -> bool {
	if p == nil || !p.ready || p.pipeline == nil || p.renderer == nil {return false}
	r := p.renderer
	return r.state == .Ready && r.device != nil && r.queue != nil
}

// On failure `p` holds only the inline detail text and owns nothing else. A live painter
// cannot be initialized twice. All temporary Metal objects are released before return.
painter_init :: proc(p: ^Painter, renderer: ^metal.Renderer) -> Error {
	if p == nil {return .Bad_Input}
	if p.ready {return .Already_Initialized}
	inject := p.inject
	p^ = {}
	p.inject = inject
	if renderer == nil || renderer.state != .Ready || renderer.device == nil || renderer.queue == nil {
		return .Not_Ready
	}
	if p.inject.fail_library {
		return .Metal
	}
	NS.scoped_autoreleasepool()
	device := renderer.device

	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	if src == nil {return .Metal}
	options := MTL.CompileOptions.alloc()->init()
	if options == nil {
		src->release()
		return .Metal
	}
	options->setFastMathEnabled(false)
	library, lib_err := device->newLibraryWithSource(src, options)
	options->release()
	src->release()
	if library == nil {
		set_detail(p, lib_err)
		return .Metal
	}
	vfn := library->newFunctionWithName(NS.AT("path_vertex"))
	ffn := library->newFunctionWithName(NS.AT("path_fragment"))
	library->release()
	if vfn == nil || ffn == nil {
		if vfn != nil {vfn->release()}
		if ffn != nil {ffn->release()}
		return .Metal
	}

	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	if desc == nil {
		vfn->release()
		ffn->release()
		return .Metal
	}
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(metal.PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	// Same operations as the quad pipeline: RGB * a + D * (1 - a), a + b * (1 - a).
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
	if pipeline == nil || p.inject.fail_pipeline {
		if pipeline != nil {pipeline->release()}
		set_detail(p, pipe_err)
		return .Metal
	}

	p.renderer = renderer
	p.pipeline = pipeline
	p.limits = DEFAULT_LIMITS
	p.ready = true
	return .None
}

// Releases the pipeline. Never waits for the GPU: in-flight command buffers retain what
// they use. Idempotent, nil-safe, zeroes the owner. Destroy prepared objects first and
// return the renderer to its owner afterwards.
painter_destroy :: proc(p: ^Painter) {
	if p == nil {return}
	if p.pipeline != nil {
		NS.scoped_autoreleasepool()
		p.pipeline->release()
	}
	p^ = {}
}

// ---------------------------------------------------------------------------------
// Prepared
// ---------------------------------------------------------------------------------

Prepared_State :: enum {
	Empty,
	Ready,
}

// Immutable prepared geometry for one path at one target. Initialized in place by
// `prepare`; never shallow copy a live one. Empty geometry (nothing visible) owns no
// buffers. Retains three shared Metal buffers; encoded command buffers retain them too.
Prepared :: struct {
	state:      Prepared_State,
	device:     ^MTL.Device, // identity only, not retained
	target:     Target,
	rule:       Fill_Rule,
	box:        [4]int, // outer pixel box of the geometry inside the target
	band_count: int,
	edge_count: int,
	ref_count:  int,
	edges:      ^MTL.Buffer,
	offsets:    ^MTL.Buffer,
	indices:    ^MTL.Buffer,
	stats:      Build_Stats,
}

// Safe on nil, a zero record and an already destroyed object. Releases buffers in reverse
// creation order and zeroes the owner. Never waits.
prepared_destroy :: proc(pr: ^Prepared) {
	if pr == nil {return}
	if pr.indices != nil || pr.offsets != nil || pr.edges != nil {
		NS.scoped_autoreleasepool()
		if pr.indices != nil {pr.indices->release()}
		if pr.offsets != nil {pr.offsets->release()}
		if pr.edges != nil {pr.edges->release()}
	}
	pr^ = {}
}

@(private)
make_buffer :: proc(p: ^Painter, data: rawptr, bytes: int) -> ^MTL.Buffer {
	if p.inject.fail_buffer_at > 0 {
		p.inject.fail_buffer_at -= 1
		if p.inject.fail_buffer_at == 0 {return nil}
	}
	return p.renderer.device->newBufferWithBytes(data, NS.UInteger(bytes), MTL.ResourceOptions{})
}

// Validates the whole input, builds compact geometry in temporary storage from
// `allocator` and publishes it into the empty `out` only on success. Nothing of
// `commands`, the dash slice or scratch is retained. Geometry or target changes need a
// new preparation. On any error `out` is untouched and every acquired reference has been
// released in reverse order.
prepare :: proc(
	p: ^Painter,
	target: Target,
	commands: []Command,
	style: Style,
	out: ^Prepared,
	allocator := context.allocator,
) -> Error {
	if p == nil || out == nil {return .Bad_Input}
	if out.state != .Empty {return .Already_Initialized}
	if !painter_usable(p) {return .Not_Ready}

	geo, gerr := build_geometry(target, commands, style, p.limits, allocator)
	if gerr != .None {return gerr}
	defer geometry_destroy(&geo, allocator)

	res := Prepared {
		state      = .Ready,
		device     = p.renderer.device,
		target     = target,
		rule       = geo.rule,
		box        = geo.box,
		band_count = geo.band_count,
		stats      = geo.stats,
	}
	if len(geo.edges) == 0 || len(geo.indices) == 0 {
		res.box = {}
		out^ = res
		return .None
	}

	NS.scoped_autoreleasepool()
	device := p.renderer.device
	edge_bytes := len(geo.edges) * size_of([4]f32)
	offset_bytes := len(geo.offsets) * size_of(u32)
	index_bytes := len(geo.indices) * size_of(u32)
	max_len := int(device->maxBufferLength())
	if edge_bytes > max_len || offset_bytes > max_len || index_bytes > max_len {
		return .Limit
	}

	eb := make_buffer(p, raw_data(geo.edges), edge_bytes)
	if eb == nil {return .Metal}
	ob := make_buffer(p, raw_data(geo.offsets), offset_bytes)
	if ob == nil {
		eb->release()
		return .Metal
	}
	ib := make_buffer(p, raw_data(geo.indices), index_bytes)
	if ib == nil {
		ob->release()
		eb->release()
		return .Metal
	}
	res.edges = eb
	res.offsets = ob
	res.indices = ib
	res.edge_count = len(geo.edges)
	res.ref_count = len(geo.indices)
	out^ = res
	return .None
}

// Check the painter binding without exposing native pipeline state.
bound_to :: proc "contextless" (p: ^Painter, r: ^metal.Renderer) -> bool {
	return r != nil && p != nil && p.ready && p.renderer == r && p.pipeline != nil
}
