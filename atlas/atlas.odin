#+build darwin
package gekko_atlas

// Reusable native atlas GPU backend for macOS Metal.
//
// The package owns one compiled sprite pipeline (Pipeline), caller-stored texture owners
// (Texture), checked subregion uploads and prepared sprite emission on a borrowed encoder. It
// owns no allocation policy: placement, regions, LRU, budgets, generations, layout, frame
// order and tickets stay with the host (Emaki). Nothing here clears, opens, ends, commits,
// presents, waits, reads back or submits, and nothing allocates on the heap per frame.
//
// Contract (see atlas/design.md and atlas/implementation.md):
//   * All operations run serialized on one host thread. No reentry, no ownership copies.
//     Keep the renderer and every owner at a stable address while they are in use.
//   * Zero-initialize Pipeline, Texture and Prepared. Their fields are internal by convention.
//   * init, create, destroy and release scope their own autorelease pool. upload, preflight and
//     emit_prepared open no pool and create no Objective-C temporaries.
//   * A Prepared view owns nothing. It is valid until the last emission, the next mutation of
//     any referenced owner or input, or the end of the encoder. Generation checks belong to
//     the host.
//   * The host never writes any texel of a page a submitted reader can still execute, and
//     never resets, overwrites or releases a referenced page before completion.

import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private)
ATLAS_SOURCE :: #load("atlas.metal", string)

// Mirrors MSL `AtlasConstants`: float4 + 3 x int2 + padding, 48 bytes, offsets 0, 16, 24, 32, 40.
@(private)
Atlas_Constants :: struct #align (16) {
	rect:   [4]f32, // left, top, right, bottom of the sprite in NDC
	origin: [2]i32, // sprite top-left in target pixels (may be negative)
	size:   [2]i32, // region size in texels
	atlas:  [2]i32, // region top-left in the page
	pad:    [2]i32,
}
#assert(align_of(Atlas_Constants) == 16)
#assert(size_of(Atlas_Constants) == 48)
#assert(offset_of(Atlas_Constants, rect) == 0)
#assert(offset_of(Atlas_Constants, origin) == 16)
#assert(offset_of(Atlas_Constants, size) == 24)
#assert(offset_of(Atlas_Constants, atlas) == 32)
#assert(offset_of(Atlas_Constants, pad) == 40)
#assert(ATLAS_BATCH_CAP * size_of(Atlas_Constants) == 4080)
#assert((ATLAS_BATCH_CAP + 1) * size_of(Atlas_Constants) > 4096)

// A destination rectangle of a texture.
Region :: struct {
	x, y, w, h: int,
}

// One placed region draw, fully resolved by the host. `page` indexes the borrowed texture
// array. `scissor` is the half-open pixel box left, top, right, bottom the draw is clipped to.
// The origin is the target pixel of the region's top-left corner and may be negative.
Draw :: struct {
	page:    u32,
	atlas:   [2]i32,
	size:    [2]i32,
	origin:  [2]i32,
	scissor: [4]u32,
}

// Additive caller-owned totals of the native work actually issued. The caller zeroes them and
// provides headroom; no overflow check is made.
Stats :: struct {
	draws:         u64, // records emitted
	flushes:       u64, // vertex-bytes uploads
	page_switches: u64, // texture rebinds after the first of a span
	scissor_sets:  u64, // scissor writes, not counting the final restore
	pipeline_binds, texture_binds, constant_bytes, draw_calls, instances, restores: u64,
}

// One compiled pipeline on the renderer's device. The renderer is borrowed and must outlive
// every operation that uses it; `device` is a retained +1 reference.
Pipeline :: struct {
	renderer: ^gpu.Renderer,
	device:   ^gpu.Device,
	pipeline: ^MTL.RenderPipelineState,
}

// One owned page texture with its immutable verified facts. The extent and device identity are
// those verified at creation.
Texture :: struct {
	tex:    ^gpu.Texture,
	device: ^gpu.Device,
	size:   [2]int,
}

@(private)
PREPARED_MARK :: u64(0x4154_4c41_5350_5250)

// A lexical borrow produced by preflight. It captures the validated pipeline, encoder, pixel
// extent and the slice headers. The zero value is invalid.
Prepared :: struct {
	mark:     u64,
	owner:    ^Pipeline,
	pipeline: ^MTL.RenderPipelineState,
	device:   ^gpu.Device,
	enc:      ^gpu.Encoder,
	pixels:   [2]int,
	textures: []Texture,
	draws:    []Draw,
}

// ---- pipeline lifecycle ---------------------------------------------------------------------------

// Intermediate +1 references of init. Every non-nil field is released on exit.
@(private)
Acq :: struct {
	device: ^gpu.Device,
	src:    ^NS.String,
	lib:    ^MTL.Library,
	vfn:    ^MTL.Function,
	ffn:    ^MTL.Function,
	desc:   ^MTL.RenderPipelineDescriptor,
	pso:    ^MTL.RenderPipelineState,
}

// Releases the five scratch objects in reverse acquisition order (device and pso stay).
@(private)
release_scratch :: proc(a: ^Acq) {
	if a.desc != nil {
		a.desc->release()
		a.desc = nil
		hook_put()
	}
	if a.ffn != nil {
		a.ffn->release()
		a.ffn = nil
		hook_put()
	}
	if a.vfn != nil {
		a.vfn->release()
		a.vfn = nil
		hook_put()
	}
	if a.lib != nil {
		a.lib->release()
		a.lib = nil
		hook_put()
	}
	if a.src != nil {
		a.src->release()
		a.src = nil
		hook_put()
	}
}

// Acquires the seven references in order and stops at the first failure. A nil result at
// acquisition i counts i - 1 successes. After a success a Fail_After fault takes the ordinary
// unwind. The caller releases whatever was obtained.
@(private)
build_pipeline :: proc(a: ^Acq, r: ^gpu.Renderer) -> bool {
	// 1: retained device
	if hook_fault(.Nil_At, 1) {
		return false
	}
	a.device = gpu.retain_device(r.device)
	hook_got()
	if hook_fault(.Fail_After, 1) {
		return false
	}
	// 2: shader source string. alloc is checked; init consumes its receiver even on nil.
	if hook_fault(.Nil_At, 2) {
		return false
	}
	text := NS.String.alloc()
	if text == nil {
		return false
	}
	a.src = text->initWithOdinString(ATLAS_SOURCE)
	if a.src == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 2) {
		return false
	}
	// 3: library
	if hook_fault(.Nil_At, 3) {
		return false
	}
	a.lib, _ = a.device->newLibraryWithSource(a.src, nil)
	if a.lib == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 3) {
		return false
	}
	// 4, 5: vertex then fragment function
	if hook_fault(.Nil_At, 4) {
		return false
	}
	a.vfn = a.lib->newFunctionWithName(NS.AT("atlas_vertex"))
	if a.vfn == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 4) {
		return false
	}
	if hook_fault(.Nil_At, 5) {
		return false
	}
	a.ffn = a.lib->newFunctionWithName(NS.AT("atlas_fragment"))
	if a.ffn == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 5) {
		return false
	}
	// 6: pipeline descriptor
	if hook_fault(.Nil_At, 6) {
		return false
	}
	pd := MTL.RenderPipelineDescriptor.alloc()
	if pd == nil {
		return false
	}
	a.desc = pd->init()
	if a.desc == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 6) {
		return false
	}
	a.desc->setVertexFunction(a.vfn)
	a.desc->setFragmentFunction(a.ffn)
	a.desc->setRasterSampleCount(1)
	att := a.desc->colorAttachments()->object(0) // +0
	if att == nil {
		return false
	}
	att->setPixelFormat(m.PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	// Premultiplied source-over, the same as Gekko sprites.
	att->setSourceRGBBlendFactor(.One)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	// 7: pipeline state
	if hook_fault(.Nil_At, 7) {
		return false
	}
	pipe_err: ^NS.Error // +0
	a.pso = a.device->newRenderPipelineStateWithDescriptor_error(a.desc, &pipe_err)
	if a.pso == nil {
		return false
	}
	hook_got()
	if hook_fault(.Fail_After, 7) {
		return false
	}
	return true
}

// init compiles the embedded shader once and retains the renderer's device. A failed fresh
// init leaves the owner empty and retryable. Success acquires 7 references and releases 5.
init :: proc(p: ^Pipeline, r: ^gpu.Renderer) -> Error {
	if p == nil {
		return .Bad_Input
	}
	if p^ != (Pipeline{}) {
		return .Already_Live
	}
	if r == nil {
		return .Bad_Input
	}
	if !gpu.ready(r) {
		return .Not_Ready
	}
	NS.scoped_autoreleasepool()
	a: Acq
	built := build_pipeline(&a, r)
	release_scratch(&a)
	if !built {
		if a.pso != nil {
			a.pso->release()
			hook_put()
		}
		if a.device != nil {
			gpu.release_device(&a.device)
			hook_put()
		}
		return .Metal
	}
	p^ = Pipeline {
		renderer = r,
		device   = a.device,
		pipeline = a.pso,
	}
	tag_publish(p)
	return .None
}

// destroy releases the pipeline and the retained device exactly once and zeroes the owner. It
// never reads through the renderer, so it is safe after renderer teardown. Tolerates nil and
// repeated cleanup.
destroy :: proc(p: ^Pipeline) {
	if p == nil {
		return
	}
	NS.scoped_autoreleasepool()
	if p.pipeline != nil {
		p.pipeline->release()
		hook_put()
	}
	if p.device != nil {
		gpu.release_device(&p.device)
		hook_put()
	}
	hook_tag_clear(p)
	p^ = {}
}

// pipeline_check: a nonempty, ready pipeline whose renderer still has the retained device.
@(private)
pipeline_check :: proc(p: ^Pipeline) -> Error {
	if p == nil {
		return .Bad_Input
	}
	if p.pipeline == nil || p.device == nil || !gpu.ready(p.renderer) {
		return .Not_Ready
	}
	if p.renderer.device != p.device || tag_foreign_renderer(p) {
		return .Foreign
	}
	return .None
}

// ---- texture lifecycle -----------------------------------------------------------------------------

@(private)
texture_facts :: proc(t: ^MTL.Texture, device: ^gpu.Device, unified: bool) -> Facts {
	storage := 2
	#partial switch t->storageMode() {
	case .Shared:
		storage = 0
	case .Managed:
		storage = 1
	}
	return Facts {
		device_same  = t->device() == device,
		type_2d      = t->textureType() == ._2D,
		format_ok    = t->pixelFormat() == m.PIXEL_FORMAT,
		w            = uint(t->width()),
		h            = uint(t->height()),
		depth        = uint(t->depth()),
		levels       = uint(t->mipmapLevelCount()),
		samples      = uint(t->sampleCount()),
		array_length = uint(t->arrayLength()),
		shader_read  = .ShaderRead in t->usage(),
		unified      = unified,
		storage      = storage,
		fb_only      = bool(t->isFramebufferOnly()),
	}
}

// create allocates one BGRA8 texture of `size` on the pipeline's device and verifies the real
// descriptor properties before publishing. The texture is a positive rectangular 2D, one level,
// one sample, shader-read texture with CPU-writable storage (Shared on unified memory, Managed
// otherwise). Failure leaves `dst` empty and retryable.
create :: proc(p: ^Pipeline, dst: ^Texture, size: [2]int) -> Error {
	if err := pipeline_check(p); err != .None {
		return err
	}
	if dst == nil {
		return .Bad_Input
	}
	if dst^ != (Texture{}) {
		return .Already_Live
	}
	if size.x <= 0 || size.y <= 0 {
		return .Bad_Input
	}
	if size.x > MAX_DIM || size.y > MAX_DIM {
		return .Unsupported
	}
	NS.scoped_autoreleasepool()
	td: ^MTL.TextureDescriptor // +0
	if !hook_fault(.Nil_Descriptor) {
		td = MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
			m.PIXEL_FORMAT,
			NS.UInteger(size.x),
			NS.UInteger(size.y),
			false,
		)
	}
	if td == nil {
		return .Metal
	}
	unified := bool(p.device->hasUnifiedMemory())
	td->setUsage({.ShaderRead})
	td->setStorageMode(MTL.StorageMode.Shared if unified else MTL.StorageMode.Managed)
	tex: ^MTL.Texture
	if !hook_fault(.Nil_Texture) {
		tex = p.device->newTextureWithDescriptor(td) // +1
	}
	if tex == nil {
		return .Metal
	}
	hook_got()
	if hook_fault(.Reject_Texture) || !facts_ok(texture_facts(tex, p.device, unified), size.x, size.y) {
		gpu.release_texture(&tex)
		hook_put()
		return .Unsupported
	}
	dst^ = Texture {
		tex    = tex,
		device = p.device,
		size   = size,
	}
	tag_inherit(dst, p)
	return .None
}

// release gives the one +1 reference back and clears the owner. Independent of pipeline
// state. Tolerates nil, empty owners and repeated cleanup. The host calls it only after the
// last GPU borrow has retired.
release :: proc(t: ^Texture) {
	if t == nil {
		return
	}
	NS.scoped_autoreleasepool()
	if t.tex != nil {
		gpu.release_texture(&t.tex)
		hook_put()
	}
	hook_tag_clear(t)
	t^ = {}
}

// borrow_texture lends the native texture (nil for an empty slot). A borrowed pointer confers
// no authority to release or modify the resource.
borrow_texture :: proc(t: ^Texture) -> ^gpu.Texture {
	if t == nil {
		return nil
	}
	return t.tex
}

// slot_check: a live slot created on the retained device.
@(private)
slot_check :: proc(p: ^Pipeline, t: ^Texture) -> Error {
	if t.tex == nil || t.device == nil {
		return .Not_Ready
	}
	if t.device != p.device || tag_foreign_slot(p, t) {
		return .Foreign
	}
	return .None
}

// ---- checked upload --------------------------------------------------------------------------------

// upload replaces `dst` of the texture with `stride`-pitched premultiplied BGRA rows read from
// src[offset:], top row first, with one replaceRegion call and no copy, conversion or flip. Only
// the bytes of complete rows are read: the last row needs no trailing padding. An invalid call
// issues no replacement. Metal's void call supplies no completion guarantee, so the host must
// not call this on any page a submitted reader can still execute. The source is borrowed only
// for the call.
upload :: proc(p: ^Pipeline, t: ^Texture, dst: Region, src: []byte, offset, stride: int) -> Error {
	if err := pipeline_check(p); err != .None {
		return err
	}
	if t == nil {
		return .Bad_Input
	}
	if err := slot_check(p, t); err != .None {
		return err
	}
	data := raw_data(src)
	span, err := upload_check(t.size.x, t.size.y, dst.x, dst.y, dst.w, dst.h, offset, stride, len(src), data != nil, uintptr(data))
	if err != .None {
		return err
	}
	region := MTL.Region {
		origin = {NS.UInteger(dst.x), NS.UInteger(dst.y), 0},
		size   = {NS.UInteger(dst.w), NS.UInteger(dst.h), 1},
	}
	trace(.Replace, nil, dst.x, dst.y, dst.w, dst.h, offset, stride, span)
	t.tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, rawptr(uintptr(data) + uintptr(offset)), NS.UInteger(stride))
	return .None
}

// ---- preflight -------------------------------------------------------------------------------------

// alias reports whether drawing `target` while sampling `source` could read the attachment.
// Exactly: same texture, either is a view of the other, or the roots coincide. IOSurface
// backing alone is allowed.
@(private)
alias :: proc(source, target: ^MTL.Texture) -> bool {
	if source == target {
		return true
	}
	if source->parentTexture() == target || target->parentTexture() == source {
		return true
	}
	r := source->rootResource()
	q := target->rootResource()
	if r == (^MTL.Resource)(target) || q == (^MTL.Resource)(source) {
		return true
	}
	return r != nil && r == q
}

// preflight validates the encoder, the actual attachment `target` the host opened it with, and
// the whole supplied draw slice before any encoder mutation. It writes nothing and returns a
// zero view on error. Empty input is validated and marked. The host guarantees the attachment
// is level 0, slice 0, with no extra attachments, resolve, layering or rate map and default
// raster state; Metal cannot reveal that through the encoder.
preflight :: proc(
	p: ^Pipeline,
	enc: ^gpu.Encoder,
	target: ^gpu.Target,
	pixels: [2]int,
	textures: []Texture,
	draws: []Draw,
) -> (
	view: Prepared,
	err: Error,
) {
	if e := pipeline_check(p); e != .None {
		return {}, e
	}
	if enc == nil || target == nil {
		return {}, .Bad_Input
	}
	if len(textures) < 0 || (len(textures) > 0 && raw_data(textures) == nil) || len(draws) < 0 || (len(draws) > 0 && raw_data(draws) == nil) {
		return {}, .Bad_Input
	}
	if enc->device() != p.device || tag_foreign_encoder(p) {
		return {}, .Foreign
	}
	if target->device() != p.device || tag_foreign_target(p) {
		return {}, .Foreign
	}
	if !target_native_ok(uint(target->width()), uint(target->height()), target->storageMode() == .Memoryless) {
		return {}, .Unsupported
	}
	extent, ok := gpu.encoder_extent(p.renderer, enc, target)
	if !ok {
		return {}, .Unsupported
	}
	if pixels.x <= 0 || pixels.y <= 0 {
		return {}, .Bad_Input
	}
	if pixels.x > MAX_DIM || pixels.y > MAX_DIM {
		return {}, .Unsupported
	}
	if pixels != extent {
		return {}, .Bad_Input
	}
	have_page := false
	current: u32
	for i in 0 ..< len(draws) {
		d := &draws[i]
		if int(d.page) >= len(textures) {
			return {}, .Bad_Input
		}
		slot := &textures[d.page]
		if !have_page || d.page != current {
			if e := slot_check(p, slot); e != .None {
				return {}, e
			}
			if alias(slot.tex, target) {
				return {}, .Bad_Input
			}
			current = d.page
			have_page = true
		}
		if e := draw_geometry(slot.size.x, slot.size.y, d^, pixels.x, pixels.y); e != .None {
			return {}, e
		}
	}
	return Prepared {
			mark = PREPARED_MARK,
			owner = p,
			pipeline = p.pipeline,
			device = p.device,
			enc = enc,
			pixels = pixels,
			textures = textures,
			draws = draws,
		},
		.None
}

// ---- prepared emission -----------------------------------------------------------------------------

// Span-local binding state: the actual bound texture and scissor, and the observed totals.
@(private)
Run :: struct {
	enc:       ^gpu.Encoder,
	textures:  []Texture,
	bound_tex: ^MTL.Texture,
	bound_sc:  [4]u32,
	st:        Stats,
}

@(private)
set_scissor :: proc(r: ^Run, sc: [4]u32) {
	r.enc->setScissorRect(
		MTL.ScissorRect{x = NS.UInteger(sc[0]), y = NS.UInteger(sc[1]), width = NS.UInteger(sc[2] - sc[0]), height = NS.UInteger(sc[3] - sc[1])},
	)
	trace(.Scissor, nil, int(sc[0]), int(sc[1]), int(sc[2] - sc[0]), int(sc[3] - sc[1]))
	r.bound_sc = sc
	r.st.scissor_sets += 1
}

// flush uploads the live prefix once, binds the page texture only on change and draws. Uniform
// scissor: one instanced strip. Mixed: one strip per maximal equal-scissor run, a single strip
// at vertex 4*i for a run of one and a base-instance strip otherwise. Never combines a nonzero
// vertex start with several instances.
@(private)
flush :: proc(r: ^Run, consts: []Atlas_Constants, scissors: [][4]u32, uniform: bool, page: u32) {
	n := len(consts)
	enc := r.enc
	enc->setVertexBytes(([^]byte)(raw_data(consts))[:n * size_of(Atlas_Constants)], 0)
	trace(.Constants, nil, n, n * size_of(Atlas_Constants))
	trace_records(consts, scissors)
	r.st.flushes += 1
	r.st.draws += u64(n)
	r.st.constant_bytes += u64(n * size_of(Atlas_Constants))
	tex := r.textures[page].tex
	if r.bound_tex != tex {
		enc->setFragmentTexture(tex, 0)
		trace(.Texture, tex, int(page))
		if r.bound_tex != nil {
			r.st.page_switches += 1
		}
		r.st.texture_binds += 1
		r.bound_tex = tex
	}
	if uniform {
		if scissors[0] != r.bound_sc {
			set_scissor(r, scissors[0])
		}
		enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))
		trace(.Draw, nil, 0, 4, n, 0, 1) // overload 1: instanced
		r.st.draw_calls += 1
		r.st.instances += u64(n)
		return
	}
	i := 0
	for i < n {
		sc := scissors[i]
		run := 1
		for i + run < n && scissors[i + run] == sc {
			run += 1
		}
		if sc != r.bound_sc {
			set_scissor(r, sc)
		}
		if run == 1 {
			enc->drawPrimitives(.TriangleStrip, NS.UInteger(i * 4), 4)
			trace(.Draw, nil, i * 4, 4, 1, 0, 0) // overload 0: single strip
		} else {
			base := i // the shader selects (vertex_id >> 2) + instance_id, which includes the base
			enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(run), NS.UInteger(base))
			trace(.Draw, nil, 0, 4, run, base, 2) // overload 2: base instance
		}
		r.st.draw_calls += 1
		r.st.instances += u64(run)
		i += run
	}
}

// emit packs and draws one nonempty span of prepared records in input order. It makes no heap
// allocation, no native query and no callback. The pipeline is bound once; the scissor is
// assumed full on entry and restored to full once on exit when it was narrowed.
@(private)
emit :: proc(v: ^Prepared, draws: []Draw, stats: ^Stats) {
	w, h := v.pixels.x, v.pixels.y
	run := Run {
		enc      = v.enc,
		textures = v.textures,
		bound_sc = {0, 0, u32(w), u32(h)},
	}
	full := run.bound_sc
	run.enc->setRenderPipelineState(v.pipeline)
	trace(.Pipeline, nil)
	run.st.pipeline_binds = 1
	consts: [ATLAS_BATCH_CAP]Atlas_Constants = ---
	scissors: [ATLAS_BATCH_CAP][4]u32 = ---
	n := 0
	page: u32
	uniform := true
	for i in 0 ..< len(draws) {
		d := &draws[i]
		if batch_flush(n, page, d.page) {
			flush(&run, consts[:n], scissors[:n], uniform, page)
			n = 0
		}
		page = d.page
		if n == 0 {
			uniform = true
		} else if d.scissor != scissors[0] {
			uniform = false
		}
		ox, oy := int(d.origin.x), int(d.origin.y)
		consts[n] = Atlas_Constants {
			rect   = {
				m.ndc_x(ox, w),
				m.ndc_y(oy, h),
				m.ndc_x(ox + int(d.size.x), w),
				m.ndc_y(oy + int(d.size.y), h),
			},
			origin = d.origin,
			size   = d.size,
			atlas  = d.atlas,
		}
		scissors[n] = d.scissor
		n += 1
	}
	flush(&run, consts[:n], scissors[:n], uniform, page)
	if run.bound_sc != full {
		run.enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h)})
		trace(.Restore, nil)
		run.st.restores += 1
	}
	if stats != nil {
		stats.draws += run.st.draws
		stats.flushes += run.st.flushes
		stats.page_switches += run.st.page_switches
		stats.scissor_sets += run.st.scissor_sets
		stats.pipeline_binds += run.st.pipeline_binds
		stats.texture_binds += run.st.texture_binds
		stats.constant_bytes += run.st.constant_bytes
		stats.draw_calls += run.st.draw_calls
		stats.instances += run.st.instances
		stats.restores += run.st.restores
	}
}

// emit_prepared replays draws[first : first + count] of a preflighted view on the borrowed
// encoder. Calls with count zero do no work. The span starts from a full viewport and scissor
// (the host restores after foreign drawing, for example with gpu.restore_full) and returns with
// a full scissor. The pipeline, vertex bytes at slot 0 and fragment texture 0 are dirty on
// return and must be rebound by the next painter. Validation here is constant time; the whole
// slice was validated by preflight, so no fallible operation remains in the loop.
emit_prepared :: proc(view: ^Prepared, first, count: int, stats: ^Stats = nil) -> Error {
	if view == nil {
		return .Bad_Input
	}
	if view.mark != PREPARED_MARK || view.owner == nil || view.enc == nil || view.pipeline == nil {
		return .Not_Ready
	}
	o := view.owner
	if o.pipeline != view.pipeline || o.device != view.device {
		return .Not_Ready
	}
	if err := pipeline_check(o); err != .None {
		return err
	}
	n := len(view.draws)
	if first < 0 || first > n {
		return .Bad_Input
	}
	if count < 0 || count > n - first {
		return .Bad_Input
	}
	if count == 0 {
		return .None
	}
	emit(view, view.draws[first:first + count], stats)
	return .None
}
