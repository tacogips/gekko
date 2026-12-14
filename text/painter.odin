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

// Per-draw constants copied in batches with setVertexBytes. Mirrors MSL `SpriteConstants`.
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
	allocator:     runtime.Allocator,
	renderer:      ^metal.Renderer,
	pipeline:      ^MTL.RenderPipelineState,
	encode_passes: u64, // actual render encoders created by `encode`
	detail_buf:    [DETAIL_CAP]u8,
	detail_len:    int,
	ready:         bool,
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
	pl, _, visible, err = plan_draw_with_clip(d, lw, lh, w, h, scale)
	return
}

// Maps a finite logical clip rectangle to its half-open target pixel box using the
// exact same rounding as `metal.quad_pixel_box` for bounds `{0, 0, lw, lh}`, avoiding
// redundant struct packing, repeated finiteness checks and divisions on clamped edges.
@(private)
clip_pixel_box :: proc(c: metal.Rect, lw, lh: f64, w, h: int) -> (box: metal.Pixel_Box, ok: bool) {
	if !finite(lw) || !finite(lh) || !(lw > 0) || !(lh > 0) || w <= 0 || h <= 0 {
		return {}, false
	}
	if !(c.width > 0) || !(c.height > 0) {
		return {}, false
	}
	left := max(c.x, 0.0)
	top := max(c.y, 0.0)
	right := min(c.x + c.width, lw)
	bottom := min(c.y + c.height, lh)
	if left >= right || top >= bottom {
		return {}, false
	}
	box = metal.Pixel_Box {
		left   = 0 if left == 0 else metal.edge_to_pixel(left, lw, w),
		top    = 0 if top == 0 else metal.edge_to_pixel(top, lh, h),
		right  = w if right == lw else metal.edge_to_pixel(right, lw, w),
		bottom = h if bottom == lh else metal.edge_to_pixel(bottom, lh, h),
	}
	if box.left >= box.right || box.top >= box.bottom {
		return {}, false
	}
	return box, true
}

@(private)
plan_draw_with_clip :: proc(
	d: Draw,
	lw, lh: f64,
	w, h: int,
	scale: [2]f64,
) -> (
	pl: Placement,
	clip_box: metal.Pixel_Box,
	visible: bool,
	err: Error,
) {
	sp := d.sprite
	if sp == nil || !sp.ready {
		return {}, {}, false, .Not_Ready
	}
	if !finite(d.baseline.x) || !finite(d.baseline.y) {
		return {}, {}, false, .Bad_Input
	}
	c := d.clip
	if !finite(c.x) || !finite(c.y) || !finite(c.width) || !finite(c.height) || !finite(c.x + c.width) || !finite(c.y + c.height) {
		return {}, {}, false, .Bad_Input
	}
	px := d.baseline.x * scale.x
	py := d.baseline.y * scale.y
	LIMIT :: 1.0e9
	if !(abs(px) < LIMIT) || !(abs(py) < LIMIT) {
		return {}, {}, false, .Bad_Input
	}
	if sp.texture == nil {
		return {}, {}, false, .None
	}
	// Snap the baseline once per axis; keep glyph advances fractional inside the sprite.
	ox := int(math.floor(px + 0.5)) + sp.left
	oy := int(math.floor(py + 0.5)) + sp.top
	box, ok := clip_pixel_box(c, lw, lh, w, h)
	if !ok {
		return {}, {}, false, .None
	}
	l := max(box.left, ox, 0)
	t := max(box.top, oy, 0)
	r := min(box.right, ox + sp.width, w)
	b := min(box.bottom, oy + sp.height, h)
	if l >= r || t >= b {
		return {}, {}, false, .None
	}
	return Placement{origin = {ox, oy}, scissor = {l, t, r, b}}, box, true, .None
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

	consts_buf: [SPRITE_BATCH_CAP]Sprite_Constants = ---
	binds_buf: [SPRITE_BATCH_CAP]Draw_Bind = ---
	visible_count, saved_count, tail_start, perr := preflight_draws(
		device,
		nil,
		lw,
		lh,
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
	p.encode_passes += 1
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	tail := draws[tail_start:] if visible_count > saved_count else nil
	emit_sprites(p, enc, {lw, lh}, {w, h}, scale, &consts_buf, &binds_buf, saved_count, tail)
	enc->endEncoding()
	return .None
}

// Capacity of the stack buffers used for both preflight placement reuse and batched
// inline vertex constant uploads. 127 * 32 = 4064 bytes stays strictly below Metal's
// 4096-byte setVertexBytes limit.
@(private)
SPRITE_BATCH_CAP :: 127
#assert(size_of([SPRITE_BATCH_CAP]Sprite_Constants) == 4064)
#assert(size_of([SPRITE_BATCH_CAP]Sprite_Constants) < 4096)

@(private)
Scissor_Box :: [4]u32 // left, top, right, bottom in target pixels

@(private)
Draw_Bind :: struct {
	texture: ^MTL.Texture,
	scissor: Scissor_Box,
}

@(private)
make_sprite_constants :: proc(ox, oy, sw, sh, w, h: int) -> Sprite_Constants {
	return Sprite_Constants {
		rect   = {
			metal.ndc_x(ox, w),
			metal.ndc_y(oy, h),
			metal.ndc_x(ox + sw, w),
			metal.ndc_y(oy + sh, h),
		},
		origin = {i32(ox), i32(oy)},
		size   = {i32(sw), i32(sh)},
	}
}

@(private)
to_scissor_box :: proc(b: metal.Pixel_Box) -> Scissor_Box {
	return {u32(b.left), u32(b.top), u32(b.right), u32(b.bottom)}
}

// Read-only validation of every draw, in slice order, before any pass is touched.
// Returns how many draws are visible, how many were saved into `consts`/`binds`, and the
// slice index immediately after the last saved draw (used only when visible_count > saved_count).
// With `strict_target` non-nil (the fused composite) each sprite is additionally checked
// to be internally consistent and a texture that can be sampled while `strict_target` is
// rendered to. The standalone `encode` passes nil and keeps its original, narrower checks.
@(private)
preflight_draws :: proc(
	device: ^MTL.Device,
	strict_target: ^MTL.Texture,
	lw, lh: f64,
	w, h: int,
	scale: [2]f64,
	draws: []Draw,
	consts: []Sprite_Constants,
	binds: []Draw_Bind,
) -> (
	visible_count: int,
	saved_count: int,
	tail_start: int,
	err: Error,
) {
	tail_start = len(draws)
	prev_tex: ^MTL.Texture = nil
	prev_tex_w, prev_tex_h: int
	for d, idx in draws {
		sp := d.sprite
		if sp == nil || !sp.ready {
			return 0, 0, 0, .Not_Ready
		}
		if sp.device != device {
			return 0, 0, 0, .Metal
		}
		if !scale_matches(sp.scale, scale) {
			return 0, 0, 0, .Stale_Scale
		}
		tex := sp.texture
		if tex != nil && tex != prev_tex && tex->device() != device {
			return 0, 0, 0, .Metal
		}
		if strict_target != nil {
			// Bounds first so placement arithmetic cannot overflow.
			if sp.left < -MAX_BITMAP_OFFSET || sp.left > MAX_BITMAP_OFFSET ||
			   sp.top < -MAX_BITMAP_OFFSET || sp.top > MAX_BITMAP_OFFSET ||
			   sp.width < 0 || sp.height < 0 || sp.width > MAX_BITMAP_DIM || sp.height > MAX_BITMAP_DIM {
				return 0, 0, 0, .Bad_Input
			}
			if tex == nil {
				// Only the empty form produced by upload has no texture.
				if sp.width != 0 || sp.height != 0 {
					return 0, 0, 0, .Bad_Input
				}
			} else if tex == prev_tex {
				// Immutable MTLTexture properties were already verified for this pointer in
				// this call; still check this Sprite record's own dimensions.
				if sp.width == 0 || sp.height == 0 || prev_tex_w != sp.width || prev_tex_h != sp.height {
					return 0, 0, 0, .Bad_Input
				}
			} else {
				if tex == strict_target {
					return 0, 0, 0, .Bad_Input
				}
				tw := int(tex->width())
				th := int(tex->height())
				if sp.width == 0 || sp.height == 0 || tw != sp.width || th != sp.height {
					return 0, 0, 0, .Bad_Input
				}
				if tex->pixelFormat() != metal.PIXEL_FORMAT || tex->sampleCount() != 1 ||
				   tex->textureType() != ._2D || .ShaderRead not_in tex->usage() {
					return 0, 0, 0, .Metal
				}
				prev_tex = tex
				prev_tex_w = tw
				prev_tex_h = th
			}
		} else if tex != nil && tex != prev_tex {
			prev_tex = tex
		}
		pl, clip_box, visible, perr := plan_draw_with_clip(d, lw, lh, w, h, scale)
		if perr != .None {
			return 0, 0, 0, perr
		}
		if visible {
			visible_count += 1
			if saved_count < len(consts) {
				consts[saved_count] = make_sprite_constants(pl.origin.x, pl.origin.y, sp.width, sp.height, w, h)
				binds[saved_count] = Draw_Bind{texture = tex, scissor = to_scissor_box(clip_box)}
				saved_count += 1
				if saved_count == len(consts) {
					tail_start = idx + 1
				}
			}
		}
	}
	return visible_count, saved_count, tail_start, .None
}

// Uploads constants for `consts[:len(binds)]` in one setVertexBytes call and emits one
// TriangleStrip per entry with vertexStart = i * 4. Hardware scissor is set to `scissor`
// (`clip ∩ target`) only on change, while vertex bounds and fragment bounds check enforce
// sprite extents.
@(private)
flush_sprite_batch :: proc(
	enc: ^MTL.RenderCommandEncoder,
	consts: []Sprite_Constants,
	binds: []Draw_Bind,
	bound_tex: ^^MTL.Texture,
	bound_scissor: ^Scissor_Box,
	stats: ^Sprite_Stats = nil,
) {
	n := len(binds)
	if n == 0 {
		return
	}
	nbytes := n * size_of(Sprite_Constants)
	enc->setVertexBytes(([^]byte)(raw_data(consts))[:nbytes], 0)
	cur_tex := bound_tex^
	cur_scissor := bound_scissor^
	for b, i in binds {
		sc := b.scissor
		if sc != cur_scissor {
			enc->setScissorRect(
				MTL.ScissorRect {
					x = NS.UInteger(sc[0]),
					y = NS.UInteger(sc[1]),
					width = NS.UInteger(sc[2] - sc[0]),
					height = NS.UInteger(sc[3] - sc[1]),
				},
			)
			cur_scissor = sc
		}
		tex := b.texture
		if tex != cur_tex {
			enc->setFragmentTexture(tex, 0)
			cur_tex = tex
		}
		enc->drawPrimitives(.TriangleStrip, NS.UInteger(i * 4), 4)
	}
	bound_tex^ = cur_tex
	bound_scissor^ = cur_scissor
	if stats != nil {
		stats.uploads += 1
		stats.draws += u64(n)
		stats.bytes += u64(nbytes)
	}
}

// Borrowed-encoder loop shared by `encode`, `encode_composite` and `emit_draws`. `enc` is
// an active encoder over a `pixels`-sized target with the full-target viewport and full
// pixel scissor set. It binds the sprite pipeline, emits every preflight-saved visible
// draw in order, and on overflow replans and emits the remaining suffix in batches. When
// `restore_scissor` is true, any narrow scissor left by the last draw is restored to the
// full target before returning. Never opens, ends or releases `enc`; cannot fail. Makes
// no heap allocation.
@(private)
emit_sprites :: proc(
	p: ^Painter,
	enc: ^MTL.RenderCommandEncoder,
	logical_size: [2]f64,
	pixels: [2]int,
	scale: [2]f64,
	consts_buf: ^[SPRITE_BATCH_CAP]Sprite_Constants,
	binds_buf: ^[SPRITE_BATCH_CAP]Draw_Bind,
	saved_count: int,
	tail: []Draw,
	stats: ^Sprite_Stats = nil,
	restore_scissor := false,
) {
	lw, lh := logical_size.x, logical_size.y
	w, h := pixels.x, pixels.y
	enc->setRenderPipelineState(p.pipeline)
	bound_tex: ^MTL.Texture = nil
	full_scissor := Scissor_Box{0, 0, u32(w), u32(h)}
	bound_scissor := full_scissor
	flush_sprite_batch(enc, consts_buf[:saved_count], binds_buf[:saved_count], &bound_tex, &bound_scissor, stats)
	if len(tail) > 0 {
		count := 0
		for d in tail {
			pl, clip_box, visible, _ := plan_draw_with_clip(d, lw, lh, w, h, scale)
			if !visible {
				continue
			}
			sp := d.sprite
			consts_buf[count] = make_sprite_constants(pl.origin.x, pl.origin.y, sp.width, sp.height, w, h)
			binds_buf[count] = Draw_Bind{texture = sp.texture, scissor = to_scissor_box(clip_box)}
			count += 1
			if count == SPRITE_BATCH_CAP {
				flush_sprite_batch(enc, consts_buf[:count], binds_buf[:count], &bound_tex, &bound_scissor, stats)
				count = 0
			}
		}
		if count > 0 {
			flush_sprite_batch(enc, consts_buf[:count], binds_buf[:count], &bound_tex, &bound_scissor, stats)
		}
	}
	if restore_scissor && bound_scissor != full_scissor {
		enc->setScissorRect(MTL.ScissorRect{x = 0, y = 0, width = NS.UInteger(w), height = NS.UInteger(h)})
	}
}

@(private)
scale_matches :: proc(a, b: [2]f64) -> bool {
	return abs(a.x - b.x) <= 1e-9 * max(1.0, abs(b.x)) && abs(a.y - b.y) <= 1e-9 * max(1.0, abs(b.y))
}
