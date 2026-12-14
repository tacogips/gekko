#+build darwin
package gekko_text

// Metal composition of rasterized text: texture upload and clipped source-over
// blending into BGRA8Unorm. Reuses the device and queue of ../metal's Renderer.

import "base:runtime"
import "core:math"
import "core:mem"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

SPRITE_SOURCE :: #load("sprite.metal", string)

// Per-draw constants copied with setVertexBytes and setFragmentBytes. Mirrors MSL
// `SpriteConstants`.
Sprite_Constants :: struct #align (16) {
	rect:   [4]f32, // left, top, right, bottom of the full sprite in NDC
	origin: [2]i32, // sprite top-left in target pixels
	size:   [2]i32, // sprite size in pixels
}
#assert(size_of(Sprite_Constants) == 32)
#assert(offset_of(Sprite_Constants, rect) == 0)
#assert(offset_of(Sprite_Constants, origin) == 16)
#assert(offset_of(Sprite_Constants, size) == 24)

DETAIL_CAP :: 256

// Borrows a ready metal.Renderer (device and queue) and owns its sprite pipeline.
// The renderer must outlive the painter. The native error text of a failed painter_init
// is kept inline (truncated to DETAIL_CAP bytes), so a failed painter_init owns no heap
// memory and painter_destroy after it is optional. Read it with painter_detail.
Painter :: struct {
	allocator:  runtime.Allocator,
	renderer:   ^metal.Renderer,
	pipeline:   ^MTL.RenderPipelineState,
	detail_buf: [DETAIL_CAP]u8,
	detail_len: int,
	ready:      bool,
}

// The native error text recorded by a failed painter_init. Borrowed from `p`; empty
// after success, for nil, or after painter_destroy.
painter_detail :: proc(p: ^Painter) -> string {
	if p == nil || p.detail_len <= 0 || p.detail_len > DETAIL_CAP {
		return ""
	}
	return string(p.detail_buf[:p.detail_len])
}

// An immutable texture plus copied placement metadata. Owns its texture only.
Sprite :: struct {
	texture: ^MTL.Texture, // nil for an empty sprite
	device:  ^MTL.Device, // identity only, not retained
	width:   int,
	height:  int,
	left:    int, // pixel offset from the snapped baseline pen to the top-left
	top:     int,
	scale:   [2]f64,
	ready:   bool,
}

// One placed sprite. `baseline` is the pen origin on the baseline in logical points
// (top-left origin, y down). `clip` is the effective clip in logical points.
Draw :: struct {
	sprite:   ^Sprite,
	baseline: [2]f64,
	clip:     metal.Rect,
}

// Copies the native error text into the painter's inline buffer. Must be called with an
// active autorelease pool.
@(private)
set_detail :: proc(p: ^Painter, e: ^NS.Error) {
	p.detail_len = 0
	if e == nil {
		return
	}
	desc := e->localizedDescription()
	if desc == nil {
		return
	}
	text := string(desc->odinString())
	n := min(len(text), DETAIL_CAP)
	copy(p.detail_buf[:n], text[:n])
	p.detail_len = n
}

// On failure `p` holds only the inline detail text and owns nothing else. The allocator
// is recorded for API compatibility; a Painter makes no heap allocations.
painter_init :: proc(p: ^Painter, renderer: ^metal.Renderer, allocator := context.allocator) -> Error {
	if p == nil {
		return .Bad_Input
	}
	p^ = {}
	if renderer == nil || renderer.state != .Ready || renderer.device == nil || renderer.queue == nil {
		return .Not_Ready
	}
	NS.scoped_autoreleasepool()

	device := renderer.device
	src := NS.String.alloc()->initWithOdinString(SPRITE_SOURCE)
	if src == nil {
		return .Metal
	}
	library, lib_err := device->newLibraryWithSource(src, nil)
	src->release()
	if library == nil {
		set_detail(p, lib_err)
		return .Metal
	}
	vfn := library->newFunctionWithName(NS.AT("sprite_vertex"))
	ffn := library->newFunctionWithName(NS.AT("sprite_fragment"))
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
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	// Premultiplied source-over: S + D*(1-a) for color and a + b*(1-a) for alpha.
	att->setSourceRGBBlendFactor(.One)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)

	pipe_err: ^NS.Error
	pipeline := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	desc->release()
	vfn->release()
	ffn->release()
	if pipeline == nil {
		set_detail(p, pipe_err)
		return .Metal
	}

	p.allocator = allocator
	p.renderer = renderer
	p.pipeline = pipeline
	p.ready = true
	return .None
}

// Releases the pipeline. The caller must have drained outstanding submissions that
// reference it, and must destroy the renderer afterwards.
painter_destroy :: proc(p: ^Painter) {
	if p == nil {
		return
	}
	if p.pipeline != nil {
		NS.scoped_autoreleasepool()
		p.pipeline->release()
	}
	p^ = {}
}

// Safe on nil, a zero record and an already destroyed sprite.
sprite_destroy :: proc(s: ^Sprite) {
	if s == nil {
		return
	}
	if s.texture != nil {
		NS.scoped_autoreleasepool()
		s.texture->release()
	}
	s^ = {}
}

// Pixel offsets beyond this magnitude are rejected so placement arithmetic cannot
// overflow.
MAX_BITMAP_OFFSET :: 1 << 30

// Validates a bitmap for upload without touching any driver object: dimensions,
// stride, pixel length, scale and offsets, all with overflow-free arithmetic.
bitmap_validate :: proc(bm: ^Bitmap) -> Error {
	if bm == nil {
		return .Bad_Input
	}
	if !finite(bm.scale.x) || !finite(bm.scale.y) || !(bm.scale.x > 0) || !(bm.scale.y > 0) {
		return .Bad_Input
	}
	// abs(min(int)) overflows. Check both bounds before adding the bearings.
	if bm.left < -MAX_BITMAP_OFFSET || bm.left > MAX_BITMAP_OFFSET ||
	   bm.top < -MAX_BITMAP_OFFSET || bm.top > MAX_BITMAP_OFFSET {
		return .Bad_Input
	}
	if bm.width < 0 || bm.height < 0 || bm.width > MAX_BITMAP_DIM || bm.height > MAX_BITMAP_DIM {
		return .Bad_Input
	}
	if bm.width == 0 || bm.height == 0 {
		return .None
	}
	// width <= MAX_BITMAP_DIM, so width * 4 cannot overflow.
	if bm.stride < bm.width * 4 {
		return .Bad_Input
	}
	// Division instead of stride * height, which could overflow.
	if bm.height > len(bm.pixels) / bm.stride {
		return .Bad_Input
	}
	if bm.height > MAX_BITMAP_BYTES / bm.stride {
		return .Too_Large
	}
	return .None
}

@(private)
align_up :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

// Uploads `bm` into an immutable level-zero texture. An empty bitmap creates a sprite
// without a texture. Uploading is synchronous: the bitmap and any staging storage are
// no longer needed when this returns. `s` must be a zero record.
upload :: proc(s: ^Sprite, p: ^Painter, bm: ^Bitmap) -> (err: Error) {
	if s == nil {
		return .Bad_Input
	}
	s^ = {}
	if p == nil || !p.ready || p.renderer == nil || p.renderer.state != .Ready || p.renderer.device == nil || p.renderer.queue == nil {
		return .Not_Ready
	}
	// Validate everything before any record field is set or any driver call is made.
	if verr := bitmap_validate(bm); verr != .None {
		return verr
	}
	defer if err != .None {
		sprite_destroy(s)
	}
	device := p.renderer.device
	s.device = device
	s.left = bm.left
	s.top = bm.top
	s.scale = bm.scale
	if bitmap_empty(bm) {
		s.ready = true
		return .None
	}

	NS.scoped_autoreleasepool()

	w, h := bm.width, bm.height
	shared := bool(device->hasUnifiedMemory())
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	if td == nil {
		return .Metal
	}
	td->setUsage({.ShaderRead})
	mode := MTL.StorageMode.Shared
	if !shared {
		mode = .Private
	}
	td->setStorageMode(mode)
	tex := device->newTextureWithDescriptor(td)
	if tex == nil {
		return .Metal
	}

	region := MTL.Region {
		origin = {0, 0, 0},
		size   = {NS.UInteger(w), NS.UInteger(h), 1},
	}
	if shared {
		tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, raw_data(bm.pixels), NS.UInteger(bm.stride))
	} else {
		// w <= MAX_BITMAP_DIM and h <= MAX_BITMAP_DIM, so these products fit easily.
		pitch := align_up(4 * w, 256)
		if h > MAX_BITMAP_BYTES / pitch {
			tex->release()
			return .Too_Large
		}
		staging := device->newBufferWithLength(NS.UInteger(pitch * h), MTL.ResourceOptions{})
		if staging == nil {
			tex->release()
			return .Metal
		}
		contents := staging->contents()
		if contents == nil {
			staging->release()
			tex->release()
			return .Metal
		}
		dst := ([^]byte)(contents)[:pitch * h]
		for y in 0 ..< h {
			mem.copy(&dst[y * pitch], &bm.pixels[y * bm.stride], 4 * w)
		}
		cmd := p.renderer.queue->commandBuffer()
		blit: ^MTL.BlitCommandEncoder
		if cmd != nil {
			blit = cmd->blitCommandEncoder()
		}
		if cmd == nil || blit == nil {
			staging->release()
			tex->release()
			return .Metal
		}
		blit->copyFromBuffer(
			staging,
			0,
			NS.UInteger(pitch),
			NS.UInteger(pitch * h),
			MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
			tex,
			0,
			0,
			MTL.Origin{0, 0, 0},
		)
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		ok := cmd->status() == .Completed
		staging->release()
		if !ok {
			tex->release()
			return .Metal
		}
	}
	s.texture = tex
	s.width = w
	s.height = h
	s.ready = true
	return .None
}

// Where one draw lands. All values are device pixels.
Placement :: struct {
	origin:  [2]int, // sprite top-left in target pixels
	scissor: metal.Pixel_Box, // visible region: clip ∩ sprite ∩ target
}

// Pure placement math shared by encode and the tests. `scale` is the target's device
// pixels per point and (w, h) its pixel extent. visible is false for an empty sprite, an
// empty clip or no overlap; err reports invalid numbers.
plan_draw :: proc(
	d: Draw,
	lw, lh: f64,
	w, h: int,
	scale: [2]f64,
) -> (
	pl: Placement,
	visible: bool,
	err: Error,
) {
	sp := d.sprite
	if sp == nil || !sp.ready {
		return {}, false, .Not_Ready
	}
	if !finite(d.baseline.x) || !finite(d.baseline.y) {
		return {}, false, .Bad_Input
	}
	c := d.clip
	if !finite(c.x) || !finite(c.y) || !finite(c.width) || !finite(c.height) || !finite(c.x + c.width) || !finite(c.y + c.height) {
		return {}, false, .Bad_Input
	}
	px := d.baseline.x * scale.x
	py := d.baseline.y * scale.y
	LIMIT :: 1.0e9
	if !(abs(px) < LIMIT) || !(abs(py) < LIMIT) {
		return {}, false, .Bad_Input
	}
	if sp.texture == nil {
		return {}, false, .None
	}
	// Snap the baseline once per axis; keep glyph advances fractional inside the sprite.
	ox := int(math.floor(px + 0.5)) + sp.left
	oy := int(math.floor(py + 0.5)) + sp.top
	box, ok := metal.quad_pixel_box(
		metal.Quad{bounds = {0, 0, lw, lh}, clip = c, rgba = {1, 1, 1, 1}},
		lw,
		lh,
		w,
		h,
	)
	if !ok {
		return {}, false, .None
	}
	l := max(box.left, ox, 0)
	t := max(box.top, oy, 0)
	r := min(box.right, ox + sp.width, w)
	b := min(box.bottom, oy + sp.height, h)
	if l >= r || t >= b {
		return {}, false, .None
	}
	return Placement{origin = {ox, oy}, scissor = {l, t, r, b}}, true, .None
}

// Appends one Load/Store pass to `cmd` that draws `draws` in slice order over the
// initialized single-sample BGRA8Unorm `target` (render-target usage). `logical_size`
// is the target's size in points; the scale is derived from the actual texture extents.
// Never clears. Use metal.encode_quads first on the same target and command buffer for
// backgrounds. The caller commits. Nothing is encoded when any draw is invalid.
encode :: proc(
	p: ^Painter,
	cmd: ^MTL.CommandBuffer,
	target: ^MTL.Texture,
	logical_size: [2]f64,
	draws: []Draw,
) -> Error {
	if p == nil || !p.ready || p.renderer == nil || p.renderer.state != .Ready || p.renderer.device == nil {
		return .Not_Ready
	}
	if cmd == nil || target == nil {
		return .Bad_Input
	}
	NS.scoped_autoreleasepool()
	device := p.renderer.device
	if cmd->device() != device || target->device() != device {
		return .Metal
	}
	if target->pixelFormat() != metal.PIXEL_FORMAT || target->sampleCount() != 1 {
		return .Metal
	}
	usage := target->usage()
	if .RenderTarget not_in usage {
		return .Metal
	}
	// Snapshot extents once for the whole pass.
	w := int(target->width())
	h := int(target->height())
	lw, lh := logical_size.x, logical_size.y
	scale, ok := scale_for_target(lw, lh, w, h)
	if !ok {
		return .Bad_Input
	}

	visible_count, perr := preflight_draws(device, nil, lw, lh, w, h, scale, draws)
	if perr != .None {
		return perr
	}
	if visible_count == 0 {
		return .None
	}

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	if rpd == nil {
		return .Metal
	}
	att := rpd->colorAttachments()->object(0)
	att->setTexture(target)
	att->setLoadAction(.Load)
	att->setStoreAction(.Store)
	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {
		return .Metal
	}
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	emit_sprites(p, enc, {lw, lh}, {w, h}, scale, draws)
	enc->endEncoding()
	return .None
}

// Read-only validation of every draw, in slice order, before any pass is touched.
// Returns how many draws are visible. With `strict_target` non-nil (the fused composite)
// each sprite is additionally checked to be internally consistent and a texture that
// can be sampled while `strict_target` is rendered to. The standalone `encode` passes
// nil and keeps its original, narrower checks.
@(private)
preflight_draws :: proc(
	device: ^MTL.Device,
	strict_target: ^MTL.Texture,
	lw, lh: f64,
	w, h: int,
	scale: [2]f64,
	draws: []Draw,
) -> (
	visible_count: int,
	err: Error,
) {
	for d in draws {
		sp := d.sprite
		if sp == nil || !sp.ready {
			return 0, .Not_Ready
		}
		if sp.device != device {
			return 0, .Metal
		}
		if !scale_matches(sp.scale, scale) {
			return 0, .Stale_Scale
		}
		if sp.texture != nil && sp.texture->device() != device {
			return 0, .Metal
		}
		if strict_target != nil {
			// Bounds first so placement arithmetic cannot overflow.
			if sp.left < -MAX_BITMAP_OFFSET || sp.left > MAX_BITMAP_OFFSET ||
			   sp.top < -MAX_BITMAP_OFFSET || sp.top > MAX_BITMAP_OFFSET ||
			   sp.width < 0 || sp.height < 0 || sp.width > MAX_BITMAP_DIM || sp.height > MAX_BITMAP_DIM {
				return 0, .Bad_Input
			}
			if sp.texture == nil {
				// Only the empty form produced by upload has no texture.
				if sp.width != 0 || sp.height != 0 {
					return 0, .Bad_Input
				}
			} else {
				tex := sp.texture
				if tex == strict_target {
					return 0, .Bad_Input
				}
				if sp.width == 0 || sp.height == 0 ||
				   int(tex->width()) != sp.width || int(tex->height()) != sp.height {
					return 0, .Bad_Input
				}
				if tex->pixelFormat() != metal.PIXEL_FORMAT || tex->sampleCount() != 1 ||
				   tex->textureType() != ._2D || .ShaderRead not_in tex->usage() {
					return 0, .Metal
				}
			}
		}
		_, visible, perr := plan_draw(d, lw, lh, w, h, scale)
		if perr != .None {
			return 0, perr
		}
		if visible {
			visible_count += 1
		}
	}
	return visible_count, .None
}

// Borrowed-encoder loop shared by `encode` and `encode_composite`. `enc` is a fresh,
// active encoder over a `pixels`-sized target with the full-target viewport set. It
// binds the sprite pipeline, then for each visible draw (recomputed from the same
// immutable snapshot that `preflight_draws` validated) sets that draw's own scissor,
// replaces vertex and fragment slot zero and texture zero, and draws. Never opens,
// ends or releases `enc`; cannot fail. Makes no heap allocation.
@(private)
emit_sprites :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	logical_size: [2]f64,
	pixels: [2]int,
	scale: [2]f64,
	draws: []Draw,
) {
	lw, lh := logical_size.x, logical_size.y
	w, h := pixels.x, pixels.y
	enc->setRenderPipelineState(p.pipeline)
	for d in draws {
		pl, visible, _ := plan_draw(d, lw, lh, w, h, scale)
		if !visible {
			continue
		}
		sp := d.sprite
		ox, oy := pl.origin.x, pl.origin.y
		c := Sprite_Constants {
			rect   = {
				metal.ndc_x(ox, w),
				metal.ndc_y(oy, h),
				metal.ndc_x(ox + sp.width, w),
				metal.ndc_y(oy + sp.height, h),
			},
			origin = {i32(ox), i32(oy)},
			size   = {i32(sp.width), i32(sp.height)},
		}
		sc := pl.scissor
		enc->setScissorRect(
			MTL.ScissorRect {
				x = NS.UInteger(sc.left),
				y = NS.UInteger(sc.top),
				width = NS.UInteger(sc.right - sc.left),
				height = NS.UInteger(sc.bottom - sc.top),
			},
		)
		bytes := ([^]byte)(&c)[:size_of(Sprite_Constants)]
		enc->setVertexBytes(bytes, 0)
		enc->setFragmentBytes(bytes, 0)
		enc->setFragmentTexture(sp.texture, 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4)
	}
}

@(private)
scale_matches :: proc(a, b: [2]f64) -> bool {
	return abs(a.x - b.x) <= 1e-9 * max(1.0, abs(b.x)) && abs(a.y - b.y) <= 1e-9 * max(1.0, abs(b.y))
}
