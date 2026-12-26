#+build darwin
package gekko_text

// Rasterizes one already positioned glyph of an exact face into the same premultiplied BGRA8
// Bitmap the line rasterizer produces. No shaping, font lookup or substitution happens here.

import "core:math"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Clear pixels kept on every side of the ink box.
@(private = "file")
GLYPH_PAD :: 2

// Test seam: a native acquisition that reports failure. A normal run leaves it .None.
@(private)
Glyph_Fault :: enum {
	None,
	Color_Space,
	Context,
}

@(private, thread_local)
glyph_fault: Glyph_Fault
// Native references this thread holds inside raster_glyph; zero between calls.
@(private, thread_local)
glyph_live: int

// Device pixel box of the ink at `scale` and pen fraction `phase`, rows growing downward:
// the signed offset of its top-left corner from the whole pen pixel, and its size.
@(private = "file")
glyph_box :: proc(ink: CG.Rect, phase, scale: [2]f64) -> (left, top, width, height: int, err: Error) {
	ix, iy := f64(ink.origin.x), f64(ink.origin.y)
	iw, ih := f64(ink.size.width), f64(ink.size.height)
	if !finite(ix) || !finite(iy) || !finite(iw) || !finite(ih) || iw < 0 || ih < 0 {
		return 0, 0, 0, 0, .Native
	}
	if iw == 0 && ih == 0 {
		return 0, 0, 0, 0, .None
	}
	fx0 := math.floor(ix * scale.x + phase.x) - GLYPH_PAD
	fx1 := math.ceil((ix + iw) * scale.x + phase.x) + GLYPH_PAD
	fy0 := math.floor(-(iy + ih) * scale.y + phase.y) - GLYPH_PAD
	fy1 := math.ceil(-iy * scale.y + phase.y) + GLYPH_PAD
	LIMIT :: 1.0e7
	if !(abs(fx0) < LIMIT) || !(abs(fx1) < LIMIT) || !(abs(fy0) < LIMIT) || !(abs(fy1) < LIMIT) {
		return 0, 0, 0, 0, .Too_Large
	}
	left, top = int(fx0), int(fy0)
	width, height = int(fx1) - left, int(fy1) - top
	if width <= 0 || height <= 0 || width > MAX_BITMAP_DIM || height > MAX_BITMAP_DIM ||
	   height > MAX_BITMAP_BYTES / (width * 4) {
		return 0, 0, 0, 0, .Too_Large
	}
	return left, top, width, height, .None
}

// Draws into the caller's zeroed `pixels`, releasing every native object before returning.
@(private = "file")
glyph_draw :: proc(
	pixels: []byte,
	face: CT.FontRef,
	glyph: CG.Glyph,
	left, top, width, height: int,
	phase, scale: [2]f64,
	rgb: [3]f32,
	context_defaults: bool,
) -> Error {
	space: CG.ColorSpaceRef
	if glyph_fault != .Color_Space {
		space = CG.ColorSpaceCreateDeviceRGB()
	}
	if space == nil {
		return .Native
	}
	glyph_live += 1
	defer {
		CG.ColorSpaceRelease(space)
		glyph_live -= 1
	}
	ctx: CG.ContextRef
	if glyph_fault != .Context {
		ctx = CG.BitmapContextCreate(raw_data(pixels), uint(width), uint(height), 8, uint(width * 4), space, bitmap_info())
	}
	if ctx == nil {
		return .Native
	}
	glyph_live += 1
	defer {
		CG.ContextRelease(ctx)
		glyph_live -= 1
	}
	coverage_settings(ctx)
	CG.ContextSetRGBFillColor(ctx, CG.Float(rgb[0]), CG.Float(rgb[1]), CG.Float(rgb[2]), 1)
	// The context is y up from the bottom left. The pen sits `phase` device pixels right of and
	// below the pixel corner at column -left, row -top.
	offset := phase // device pixels that the translation carries
	pen := CG.Point{0, 0}
	if context_defaults {
		// The fraction goes into the glyph position, divided by the scale, and CoreGraphics'
		// own subpixel positioning and quantization apply to it.
		offset = {}
		pen = {CG.Float(phase.x / scale.x), CG.Float(-phase.y / scale.y)}
	} else {
		// The pen fraction must reach the pixels unrounded.
		CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
		CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
		CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
		CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	}
	CG.ContextTranslateCTM(ctx, CG.Float(f64(-left) + offset.x), CG.Float(f64(height + top) - offset.y))
	CG.ContextScaleCTM(ctx, CG.Float(scale.x), CG.Float(scale.y))
	g := glyph
	CT.FontDrawGlyphs(face, &g, &pen, 1, ctx)
	CG.ContextFlush(ctx)
	return .None
}

// Rasterizes exactly `glyph_id` of `face`. `face` is borrowed for this call only (a Font's
// `ref`, or the face of a shaped run): nothing keeps it. `phase_px` is the fraction of the pen
// position in device pixels, each axis in [0, 1), y downward; `scale` is device pixels per
// point, each axis in (0, 64]; `rgba` is straight and normalized, its alpha applied once to all
// four premultiplied channels, color glyphs included. `left` and `top` are signed offsets from
// the whole pen pixel. A glyph without ink, or zero alpha, is a successful empty bitmap. On
// error the result is zero and nothing is allocated; otherwise the caller releases it with one
// `bitmap_destroy`, which uses `allocator`.
//
// By default the fraction reaches the pixels unrounded. `context_defaults` leaves the context's
// subpixel positioning and quantization as CoreGraphics creates them and offsets the glyph by
// phase_px / scale, which is what a host drawing into a fresh bitmap context with
// CTFontDrawGlyphs sees. Box, validation, opacity and ownership are the same either way, except
// that with `context_defaults` an inked glyph whose position phase_px / scale is not a finite
// number on either axis is `.Too_Large`, before anything is allocated or drawn.
raster_glyph :: proc(
	face: CT.FontRef,
	glyph_id: u16,
	phase_px, scale: [2]f64,
	rgba: [4]f32,
	allocator := context.allocator,
	context_defaults := false,
) -> (
	Bitmap,
	Error,
) {
	if face == nil || CF.GetTypeID(CF.TypeRef(face)) != CT.FontGetTypeID() {
		return {}, .Bad_Input
	}
	for axis in 0 ..< 2 {
		if !(phase_px[axis] >= 0 && phase_px[axis] < 1) || !(scale[axis] > 0 && scale[axis] <= 64) {
			return {}, .Bad_Input
		}
	}
	for c in rgba {
		if !(c >= 0 && c <= 1) {
			return {}, .Bad_Input
		}
	}
	bm := Bitmap{allocator = allocator, scale = scale}
	// Zero alpha draws nothing, so the ink box and its size limits do not apply.
	if rgba[3] == 0 {
		return bm, .None
	}
	glyph := CG.Glyph(glyph_id)
	ink: CG.Rect
	_ = CT.FontGetBoundingRectsForGlyphs(face, .Default, &glyph, &ink, 1)
	if CG.RectIsNull(ink) {
		return bm, .None
	}
	left, top, width, height, box_err := glyph_box(ink, phase_px, scale)
	if box_err != .None {
		return {}, box_err
	}
	if width == 0 {
		return bm, .None
	}
	// A positive subnormal scale can make phase / scale overflow to infinity.
	if context_defaults && (!finite(phase_px.x / scale.x) || !finite(phase_px.y / scale.y)) {
		return {}, .Too_Large
	}
	pixels, alloc_err := make([]byte, width * height * 4, allocator)
	if alloc_err != nil {
		return {}, .Allocation
	}
	if err := glyph_draw(pixels, face, glyph, left, top, width, height, phase_px, scale, rgba.rgb, context_defaults); err != .None {
		delete(pixels, allocator)
		return {}, err
	}
	apply_opacity(pixels, rgba[3])
	bm.pixels, bm.stride, bm.width, bm.height, bm.left, bm.top = pixels, width * 4, width, height, left, top
	return bm, .None
}
