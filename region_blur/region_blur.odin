#+build darwin
package gekko_region_blur

// Gaussian blur of a rounded region of an offscreen surface, composited into a
// caller-owned pass with premultiplied replacement: m * C + (1 - m) * D.
// See docs/migration/gekko-region-blur.md.
//
// Contract:
//   * Blurrer is caller-owned, zero-initialized, never copied while live, and
//     used only on the renderer owner's thread.
//   * draw borrows everything else for the call, never commits, and leaves the
//     pass descriptor's load and store actions unchanged. The source producer
//     must be committed and base content already encoded in cmd.
//   * Every ticket is retired by the host after its command completed, failed or
//     was abandoned. There is no completion callback: Metal may run handlers on
//     abandoned commands, so a handler could outlive the owner.

import "base:intrinsics"
import "core:math"
import gpu "../gpu"
import m "../metal"
import surface "../surface"
import "lifetime"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

SHADER_SOURCE :: #load("region_blur.metal", string)

MAX_RADIUS :: 256.0
MAX_REGIONS :: 16
MAX_FRAMES :: 8

// Keep the public bound and the ledger's fixed storage in step.
#assert(MAX_FRAMES <= lifetime.MAX_CAPACITY)

@(private)
MAX_CORNER :: 16384.0
@(private)
EDGE_LIMIT :: 1e7
@(private)
SCRATCH_FORMAT :: MTL.PixelFormat.RGBA16Float
// Largest serial issued per instance. A serial is never reused or wrapped.
@(private)
SERIAL_CEILING :: max(u64) - 1

Error :: enum {
	None,
	Invalid_Argument, // nil, nonfinite, negative or out-of-range input
	Invalid_Use, // uninitialized, destroyed or initialized twice
	Unavailable, // renderer not ready or replaced since init
	Incompatible, // stale or foreign source, ticket, command or destination
	Busy, // frames outstanding, or MAX_FRAMES reached
	Allocation,
	Compilation,
	Encoding, // a pass could not open: the caller must abandon the command
}

// Device pixels, top-left origin.
Region :: struct {
	bounds:        gpu.Rect,
	clip:          gpu.Rect,
	corner_radius: f64, // limited to half the shorter side
	radius:        f64, // Gaussian standard deviation
	tint:          [4]f32, // straight RGBA
	opacity:       f32, // 0 ..= 1
}

Ticket :: struct {
	owner, serial: u64,
} // zero: nothing was encoded

@(private)
Pipe :: enum {
	Down,
	Across_Source,
	Across,
	Down_Rows,
	Resolve_Source,
	Resolve,
}

Blurrer :: struct {
	renderer:  ^gpu.Renderer, // borrowed; must stay ready and unchanged
	device:    ^MTL.Device, // retained +1
	queue:     ^MTL.CommandQueue, // retained +1
	pipelines: [Pipe]^MTL.RenderPipelineState, // owned
	scratch:   [2]^MTL.Texture, // owned; A and B share one capacity
	capacity:  [2]int,
	ledger:    lifetime.Ledger,
}

// Mirrors Constants in region_blur.metal.
@(private)
Constants :: struct #align (16) {
	source:  [4]i32, // width, height, factor, half taps
	cells:   [4]i32, // need x, y, count x, count y
	rows:    [4]i32, // run y, run y count, run x, run x count
	bounds:  [4]f32,
	cover:   [4]f32,
	tint:    [4]f32, // premultiplied
	mixing:  [4]f32, // corner radius, opacity, 0, 0
	weights: [7][4]f32,
}
#assert(size_of(Constants) == 224)
#assert(align_of(Constants) == 16)
#assert(offset_of(Constants, source) == 0)
#assert(offset_of(Constants, cells) == 16)
#assert(offset_of(Constants, rows) == 32)
#assert(offset_of(Constants, bounds) == 48)
#assert(offset_of(Constants, cover) == 64)
#assert(offset_of(Constants, tint) == 80)
#assert(offset_of(Constants, mixing) == 96)
#assert(offset_of(Constants, weights) == 112)

@(private)
owner_high_water: u64

// ---- owner -----------------------------------------------------------------------------------

init :: proc(b: ^Blurrer, r: ^gpu.Renderer) -> Error {
	if b == nil || r == nil {
		return .Invalid_Argument
	}
	if b^ != (Blurrer{}) {
		return .Invalid_Use
	}
	if !gpu.ready(r) {
		return .Unavailable
	}
	NS.scoped_autoreleasepool()

	// Publish into b only when everything exists.
	next: Blurrer
	next.renderer, next.device, next.queue = r, r.device, r.queue
	next.device->retain()
	hook_count(.Retain)
	next.queue->retain()
	hook_count(.Retain)

	err := build_pipelines(&next)
	if err == .None {
		owner := intrinsics.atomic_add(&owner_high_water, 1) + 1
		if lifetime.open(&next.ledger, owner, MAX_FRAMES, SERIAL_CEILING) != .Ok {
			err = .Allocation
		}
	}
	if err != .None {
		release_native(&next)
		return err
	}
	b^ = next
	return .None
}

@(private)
build_pipelines :: proc(b: ^Blurrer) -> Error {
	src := NS.String.alloc()->initWithOdinString(SHADER_SOURCE)
	if src == nil {
		return .Allocation
	}
	library, _ := b.device->newLibraryWithSource(src, nil)
	src->release()
	if library != nil && hook_fire(.Library) {
		library->release()
		library = nil
	}
	if library == nil {
		return .Compilation
	}
	defer library->release()

	vertex := library->newFunctionWithName(NS.AT("blur_vertex"))
	if vertex == nil {
		return .Compilation
	}
	defer vertex->release()

	names := [Pipe]^NS.String {
		.Down           = NS.AT("blur_down"),
		.Across_Source  = NS.AT("blur_across_source"),
		.Across         = NS.AT("blur_across"),
		.Down_Rows      = NS.AT("blur_down_rows"),
		.Resolve_Source = NS.AT("blur_resolve_source"),
		.Resolve        = NS.AT("blur_resolve"),
	}
	sites := [Pipe]Hook {
		.Down           = .Pipeline_Down,
		.Across_Source  = .Pipeline_Across_Source,
		.Across         = .Pipeline_Across,
		.Down_Rows      = .Pipeline_Down_Rows,
		.Resolve_Source = .Pipeline_Resolve_Source,
		.Resolve        = .Pipeline_Resolve,
	}
	for name, pipe in names {
		fragment := library->newFunctionWithName(name)
		if fragment == nil {
			return .Compilation
		}
		defer fragment->release()
		desc := MTL.RenderPipelineDescriptor.alloc()->init()
		if desc == nil {
			return .Allocation
		}
		defer desc->release()
		desc->setVertexFunction(vertex)
		desc->setFragmentFunction(fragment)
		desc->setRasterSampleCount(1)
		att := desc->colorAttachments()->object(0)
		att->setWriteMask(MTL.ColorWriteMasks_All)
		if pipe == .Resolve_Source || pipe == .Resolve {
			// Replacement, not source-over: m * C + (1 - m) * D in all channels.
			att->setPixelFormat(m.PIXEL_FORMAT)
			att->setBlendingEnabled(true)
			att->setRgbBlendOperation(.Add)
			att->setAlphaBlendOperation(.Add)
			att->setSourceRGBBlendFactor(.One)
			att->setSourceAlphaBlendFactor(.One)
			att->setDestinationRGBBlendFactor(.OneMinusSource1Color)
			att->setDestinationAlphaBlendFactor(.OneMinusSource1Alpha)
		} else {
			att->setPixelFormat(SCRATCH_FORMAT)
			att->setBlendingEnabled(false)
		}
		pipe_err: ^NS.Error
		made := b.device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
		if made != nil && hook_fire(sites[pipe]) {
			made->release()
			made = nil
		}
		if made == nil {
			return .Compilation
		}
		hook_count(.Pipeline_New)
		b.pipelines[pipe] = made
	}
	return .None
}

@(private)
release_scratch :: proc(b: ^Blurrer) {
	for &tex in b.scratch {
		if tex != nil {
			tex->release()
			tex = nil
			hook_count(.Texture_Free)
		}
	}
	b.capacity = {}
}

// Releases everything b holds natively; tolerates a partially built owner.
@(private)
release_native :: proc(b: ^Blurrer) {
	release_scratch(b)
	for &p in b.pipelines {
		if p != nil {
			p->release()
			p = nil
			hook_count(.Pipeline_Free)
		}
	}
	if b.queue != nil {
		b.queue->release()
		b.queue = nil
		hook_count(.Release)
	}
	if b.device != nil {
		b.device->release()
		b.device = nil
		hook_count(.Release)
	}
}

// Busy leaves b unchanged. Nil and empty owners are a successful no-op.
destroy :: proc(b: ^Blurrer) -> Error {
	if b == nil || !b.ledger.live {
		return .None
	}
	if lifetime.close(&b.ledger) == .Busy {
		return .Busy
	}
	release_native(b)
	b^ = {}
	return .None
}

// Releases scratch textures while no frame is outstanding.
trim :: proc(b: ^Blurrer) -> Error {
	if b == nil {
		return .Invalid_Argument
	}
	#partial switch lifetime.trim(&b.ledger) {
	case .Invalid_Use:
		return .Invalid_Use
	case .Busy:
		return .Busy
	}
	release_scratch(b)
	return .None
}

// The host calls this only after the ticket's command completed, failed or was abandoned.
retire :: proc(b: ^Blurrer, t: Ticket) -> Error {
	if b == nil {
		return .Invalid_Argument
	}
	if t == (Ticket{}) {
		return .None
	}
	#partial switch lifetime.retire(&b.ledger, t.owner, t.serial) {
	case .Invalid_Use:
		return .Invalid_Use
	case .Incompatible:
		return .Incompatible
	}
	return .None
}

// Only after the window has drained: retires every outstanding frame.
retire_all :: proc(b: ^Blurrer) {
	if b != nil {
		lifetime.retire_all(&b.ledger)
	}
}

outstanding :: proc(b: ^Blurrer) -> int {
	return b.ledger.count if b != nil else 0
}

// Convert a region in points to device pixels. Tint and opacity are unchanged.
scaled :: proc(r: Region, scale: f64) -> Region {
	out := r
	out.bounds = {r.bounds.x * scale, r.bounds.y * scale, r.bounds.width * scale, r.bounds.height * scale}
	out.clip = {r.clip.x * scale, r.clip.y * scale, r.clip.width * scale, r.clip.height * scale}
	out.corner_radius = r.corner_radius * scale
	out.radius = r.radius * scale
	return out
}

// ---- regions ---------------------------------------------------------------------------------

@(private)
finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

@(private)
extent_rect_valid :: proc(r: gpu.Rect) -> bool {
	return(
		finite(r.x) &&
		finite(r.y) &&
		finite(r.width) &&
		finite(r.height) &&
		r.width >= 0 &&
		r.height >= 0 &&
		finite(r.x + r.width) &&
		finite(r.y + r.height) \
	)
}

@(private)
limited_corner :: proc(r: Region) -> f64 {
	return min(r.corner_radius, min(r.bounds.width, r.bounds.height) / 2)
}

// Every test is written so that NaN fails. Invisible regions are valid.
@(private)
region_valid :: proc(r: Region) -> bool {
	if !extent_rect_valid(r.bounds) || !extent_rect_valid(r.clip) {
		return false
	}
	if !finite(r.corner_radius) || !(r.corner_radius >= 0) || !(limited_corner(r) <= MAX_CORNER) {
		return false
	}
	if !(r.radius >= 0 && r.radius <= MAX_RADIUS) {
		return false
	}
	return gpu.color_valid(r.tint) && r.opacity >= 0 && r.opacity <= 1
}

@(private)
Prepared :: struct {
	constants: Constants,
	box:       gpu.Pixel_Box,
	blur:      bool,
	factor:    int,
	axis:      [2]Axis,
}

// False when the region draws nothing.
@(private)
prepare :: proc(r: Region, size: [2]int) -> (p: Prepared, visible: bool) {
	left := max(r.bounds.x, r.clip.x, 0)
	top := max(r.bounds.y, r.clip.y, 0)
	right := min(r.bounds.x + r.bounds.width, r.clip.x + r.clip.width, f64(size.x))
	bottom := min(r.bounds.y + r.bounds.height, r.clip.y + r.clip.height, f64(size.y))
	if !(left < right && top < bottom) || r.opacity == 0 {
		return {}, false
	}
	p.box = {
		left   = int(math.floor(left)),
		top    = int(math.floor(top)),
		right  = int(math.ceil(right)),
		bottom = int(math.ceil(bottom)),
	}

	edge :: proc(v: f64) -> f32 {
		return f32(clamp(v, -EDGE_LIMIT, EDGE_LIMIT))
	}
	c := &p.constants
	c.bounds = {
		edge(r.bounds.x),
		edge(r.bounds.y),
		edge(r.bounds.x + r.bounds.width),
		edge(r.bounds.y + r.bounds.height),
	}
	c.cover = {f32(left), f32(top), f32(right), f32(bottom)}
	a := r.tint.a
	c.tint = {r.tint.r * a, r.tint.g * a, r.tint.b * a, a}
	c.mixing = {f32(limited_corner(r)), r.opacity, 0, 0}

	p.blur = r.radius > 0
	p.factor = 1
	half := 0
	if p.blur {
		p.factor = factor_for(r.radius)
		half = half_taps(r.radius, p.factor)
		c.weights = weights(r.radius, p.factor, half)
	}
	p.axis.x = axis_plan(p.box.left, p.box.right, size.x, p.factor, half)
	p.axis.y = axis_plan(p.box.top, p.box.bottom, size.y, p.factor, half)
	x, y := p.axis.x, p.axis.y
	c.source = {i32(size.x), i32(size.y), i32(p.factor), i32(half)}
	c.cells = {i32(x.need_lo), i32(y.need_lo), i32(x.need_n), i32(y.need_n)}
	c.rows = {i32(y.run_lo), i32(y.run_n), i32(x.run_lo), i32(x.run_n)}
	return p, true
}

// ---- destination -----------------------------------------------------------------------------

// Validates the borrowed destination without opening an encoder.
@(private)
check_destination :: proc(
	b: ^Blurrer,
	source: ^MTL.Texture,
	cmd: ^gpu.Command,
	pass: ^gpu.Pass,
	size: [2]int,
) -> bool {
	colors := pass->colorAttachments()
	att := colors->object(0)
	dest := att->texture()
	if dest == nil {
		return false
	}
	if att->level() != 0 || att->slice() != 0 || att->depthPlane() != 0 ||
	   att->storeAction() != .Store || att->resolveTexture() != nil {
		return false
	}
	for i in 1 ..< 8 {
		if colors->object(NS.UInteger(i))->texture() != nil {
			return false
		}
	}
	if pass->depthAttachment()->texture() != nil || pass->stencilAttachment()->texture() != nil {
		return false
	}
	raw_w, raw_h := dest->width(), dest->height()
	if raw_w > MAX_EXTENT || raw_h > MAX_EXTENT || size != {int(raw_w), int(raw_h)} {
		return false
	}
	rw, rh := pass->renderTargetWidth(), pass->renderTargetHeight()
	if (rw != 0 && rw != raw_w) || (rh != 0 && rh != raw_h) ||
	   pass->renderTargetArrayLength() > 1 || pass->rasterizationRateMap() != nil {
		return false
	}
	if cmd->commandQueue() != b.queue || !bool(cmd->retainedReferences()) {
		return false
	}
	if gpu.check_overlay(b.renderer, cmd, dest, size) != .None {
		return false
	}
	// No aliasing of the source: not the same texture, a view of it, or a shared root.
	if dest == source || dest->rootResource() == (^MTL.Resource)(source) {
		return false
	}
	ancestor := dest->parentTexture()
	for _ in 0 ..< 64 {
		if ancestor == nil {
			break
		}
		if ancestor == source {
			return false
		}
		ancestor = ancestor->parentTexture()
	}
	return true
}

// ---- scratch ---------------------------------------------------------------------------------

@(private)
make_scratch :: proc(b: ^Blurrer, size: [2]int, site: Hook) -> ^MTL.Texture {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
		SCRATCH_FORMAT,
		NS.UInteger(size.x),
		NS.UInteger(size.y),
		false,
	)
	if td == nil {
		return nil
	}
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Private)
	td->setHazardTrackingMode(.Tracked)
	tex := b.device->newTextureWithDescriptor(td)
	if tex != nil && hook_fire(site) {
		tex->release()
		tex = nil
	}
	if tex != nil {
		hook_count(.Texture_New)
	}
	return tex
}

// Both new textures exist before either old one is released.
@(private)
grow_scratch :: proc(b: ^Blurrer, need: [2]int) -> bool {
	cap := capacity_for(b.capacity, need)
	if cap == b.capacity && b.scratch[0] != nil {
		return true
	}
	a := make_scratch(b, cap, .Texture_A)
	if a == nil {
		return false
	}
	other := make_scratch(b, cap, .Texture_B)
	if other == nil {
		a->release()
		hook_count(.Texture_Free)
		return false
	}
	release_scratch(b)
	b.scratch = {a, other}
	b.capacity = cap
	return true
}

// ---- encoding --------------------------------------------------------------------------------

@(private)
end_encoder :: proc(enc: ^gpu.Encoder) {
	gpu.end_overlay(enc)
	hook_count(.Encoder_End)
}

@(private)
draw_triangle :: proc(
	enc: ^gpu.Encoder,
	pipeline: ^MTL.RenderPipelineState,
	c: ^Constants,
	texture: ^MTL.Texture,
) {
	enc->setRenderPipelineState(pipeline)
	enc->setFragmentBytes(([^]byte)(c)[:size_of(Constants)], 0)
	enc->setFragmentTexture(texture, 0)
	enc->drawPrimitives(.Triangle, 0, 3)
}

// One pass into a scratch texture, restricted to the used extent at the origin.
@(private)
scratch_pass :: proc(
	b: ^Blurrer,
	cmd: ^gpu.Command,
	target: ^MTL.Texture,
	extent: [2]int,
	pipe: Pipe,
	c: ^Constants,
	input: ^MTL.Texture,
) -> bool {
	desc := MTL.RenderPassDescriptor.renderPassDescriptor()
	if desc == nil {
		return false
	}
	att := desc->colorAttachments()->object(0)
	att->setTexture(target)
	att->setLoadAction(.DontCare)
	att->setStoreAction(.Store)
	enc: ^gpu.Encoder
	if !hook_fire(.Scratch_Encoder) {
		enc = cmd->renderCommandEncoderWithDescriptor(desc)
	}
	if enc == nil {
		return false
	}
	hook_count(.Encoder_Begin)
	enc->setViewport({0, 0, f64(extent.x), f64(extent.y), 0, 1})
	enc->setScissorRect({0, 0, NS.UInteger(extent.x), NS.UInteger(extent.y)})
	draw_triangle(enc, b.pipelines[pipe], c, input)
	end_encoder(enc)
	return true
}

@(private)
resolve_pass :: proc(
	b: ^Blurrer,
	cmd: ^gpu.Command,
	pass: ^gpu.Pass,
	size: [2]int,
	p: ^Prepared,
	input: ^MTL.Texture,
) -> bool {
	enc: ^gpu.Encoder
	if !hook_fire(.Destination_Encoder) {
		enc = gpu.begin_preserving(cmd, pass, gpu.color_target(pass))
	}
	if enc == nil {
		return false
	}
	hook_count(.Encoder_Begin)
	ok := gpu.set_clip(enc, size, p.box)
	if ok {
		pipe := Pipe.Resolve if p.blur else Pipe.Resolve_Source
		draw_triangle(enc, b.pipelines[pipe], &p.constants, input)
	}
	end_encoder(enc)
	return ok
}

@(private)
encode_region :: proc(
	b: ^Blurrer,
	cmd: ^gpu.Command,
	pass: ^gpu.Pass,
	size: [2]int,
	p: ^Prepared,
	source: ^MTL.Texture,
) -> bool {
	if !p.blur {
		return resolve_pass(b, cmd, pass, size, p, source)
	}
	a, other := b.scratch[0], b.scratch[1]
	x, y := p.axis.x, p.axis.y
	c := &p.constants
	rows := [2]int{x.need_n, y.run_n}
	if p.factor > 1 {
		if !scratch_pass(b, cmd, a, {x.run_n, y.run_n}, .Down, c, source) ||
		   !scratch_pass(b, cmd, other, rows, .Across, c, a) {
			return false
		}
	} else if !scratch_pass(b, cmd, other, rows, .Across_Source, c, source) {
		return false
	}
	if !scratch_pass(b, cmd, a, {x.need_n, y.need_n}, .Down_Rows, c, other) {
		return false
	}
	return resolve_pass(b, cmd, pass, size, p, a)
}

// Blur the visible regions of `source` into the color attachment of `pass`, in
// slice order. All checks precede the first encoder. On Encoding the caller must
// abandon cmd; every opened encoder has been ended and no ticket is recorded.
draw :: proc(
	b: ^Blurrer,
	source: surface.Source,
	cmd: ^gpu.Command,
	pass: ^gpu.Pass,
	size: [2]int,
	regions: []Region,
) -> (
	Ticket,
	Error,
) {
	if b == nil || cmd == nil || pass == nil {
		return {}, .Invalid_Argument
	}
	if !b.ledger.live {
		return {}, .Invalid_Use
	}
	r := b.renderer
	if !gpu.ready(r) || r.device != b.device || r.queue != b.queue {
		return {}, .Unavailable
	}
	if len(regions) > MAX_REGIONS {
		return {}, .Invalid_Argument
	}
	for region in regions {
		if !region_valid(region) {
			return {}, .Invalid_Argument
		}
	}
	NS.scoped_autoreleasepool()
	view, serr := surface.borrow(source)
	switch serr {
	case .None:
	case .Invalid_Argument:
		return {}, .Invalid_Argument
	case .Invalid_Use:
		return {}, .Invalid_Use
	case .Unavailable:
		return {}, .Unavailable
	case .Incompatible:
		return {}, .Incompatible
	case .Allocation:
		return {}, .Allocation
	case .Compilation:
		return {}, .Compilation
	case .Encoding:
		return {}, .Encoding
	}
	if view.renderer != r {
		return {}, .Incompatible
	}
	if size != view.size || !check_destination(b, view.texture, cmd, pass, size) {
		return {}, .Incompatible
	}

	prepared: [MAX_REGIONS]Prepared = ---
	count := 0
	need: [2]int
	for region in regions {
		p, visible := prepare(region, size)
		if !visible {
			continue
		}
		if p.blur {
			x, y := p.axis.x, p.axis.y
			a := [2]int{x.run_n, y.run_n} if p.factor > 1 else [2]int{x.need_n, y.need_n}
			other := [2]int{x.need_n, y.run_n}
			need = {max(need.x, a.x, other.x), max(need.y, a.y, other.y)}
		}
		prepared[count] = p
		count += 1
	}
	// lifetime: `frame` borrows b, cmd, pass, the source texture and `prepared` for this call only;
	// finish runs its callbacks synchronously and keeps nothing.
	frame := Frame_Encode{b, cmd, pass, size, need, prepared[:count], view.texture}
	owner, serial, res := lifetime.finish(&b.ledger, count > 0, &frame, frame_scratch, frame_encode)
	switch res {
	case .Issued, .Invisible:
		return Ticket{owner = owner, serial = serial}, .None
	case .Invalid_Use:
		return {}, .Invalid_Use
	case .Busy:
		return {}, .Busy
	case .Exhausted, .Scratch_Failed:
		return {}, .Allocation
	case .Encode_Failed:
		return {}, .Encoding
	}
	return {}, .Invalid_Use
}

@(private)
Frame_Encode :: struct {
	b:        ^Blurrer,
	cmd:      ^gpu.Command,
	pass:     ^gpu.Pass,
	size:     [2]int,
	need:     [2]int,
	prepared: []Prepared,
	source:   ^MTL.Texture,
}

@(private)
frame_scratch :: proc(user: rawptr) -> bool {
	f := (^Frame_Encode)(user)
	return f.need == {} || grow_scratch(f.b, f.need)
}

@(private)
frame_encode :: proc(user: rawptr) -> bool {
	f := (^Frame_Encode)(user)
	for &p in f.prepared {
		if !encode_region(f.b, f.cmd, f.pass, f.size, &p, f.source) {
			return false
		}
	}
	return true
}
