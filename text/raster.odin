#+build darwin
package gekko_text

// Rasterizes a shaped CTLine into a top-down, premultiplied BGRA8 bitmap.

import "base:runtime"
import "core:math"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Pixel dimensions, stride and bytes belong to the bitmap; it is independent of the
// Line it came from. `left` and `top` are signed pixel offsets from the snapped
// baseline pen position to the bitmap's top-left corner (top is usually negative).
// Pixel (x, y) is at pixels[y*stride + 4*x] as B, G, R, A with R,G,B <= A.
Bitmap :: struct {
	allocator: runtime.Allocator,
	pixels:    []byte,
	stride:    int,
	width:     int,
	height:    int,
	scale:     [2]f64, // device pixels per logical point (x, y) used for rasterizing
	left:      int,
	top:       int,
}

// Bits for CGBitmapInfo: premultiplied first alpha, 32-bit little endian = BGRA bytes.
@(private)
bitmap_info :: proc() -> CG.BitmapInfo {
	return CG.BitmapInfo(u32(CG.ImageAlphaInfo.PremultipliedFirst) | u32(CG.BitmapInfo.ByteOrder32Little))
}

bitmap_destroy :: proc(bm: ^Bitmap) {
	if bm == nil {
		return
	}
	if bm.pixels != nil {
		delete(bm.pixels, bm.allocator)
	}
	bm^ = {}
}

// True when there are no pixels (empty text or zero opacity).
bitmap_empty :: proc(bm: ^Bitmap) -> bool {
	return bm == nil || bm.width <= 0 || bm.height <= 0
}

// Pixel box of the whole line at `scale`: bearings (x0, y0) from the snapped pen and the
// size. It is the union of ink and typographic bounds, rounded outward and padded by one
// pixel, with the dimension, stride and byte limits. Shared by rasterize and
// rasterize_styled so both allocate identical bitmaps.
@(private)
raster_geometry :: proc(
	line: ^Line,
	space: CG.ColorSpaceRef,
	scale: [2]f64,
	phase_x: f64 = 0,
) -> (
	x0, y0, width, height: int,
	err: Error,
) {
	// Measure ink in a scratch context with identity text matrix and pen at zero.
	scratch := CG.BitmapContextCreate(nil, 1, 1, 8, 4, space, bitmap_info())
	if scratch == nil {
		return 0, 0, 0, 0, .Native
	}
	CG.ContextSetAllowsFontSmoothing(scratch, false)
	CG.ContextSetShouldSmoothFonts(scratch, false)
	CG.ContextSetAllowsFontSubpixelPositioning(scratch, true)
	CG.ContextSetShouldSubpixelPositionFonts(scratch, true)
	CG.ContextSetAllowsFontSubpixelQuantization(scratch, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(scratch, false)
	CG.ContextSetTextMatrix(scratch, CG.AffineTransform{1, 0, 0, 1, 0, 0})
	CG.ContextSetTextPosition(scratch, 0, 0)
	ink := CT.LineGetImageBounds(line.ct_line, scratch)
	CG.ContextRelease(scratch)

	m := line.metrics
	min_x, max_x := 0.0, m.advance
	min_y, max_y := -m.descent, m.ascent // baseline-relative, y up
	if !CG.RectIsNull(ink) {
		ix, iy := f64(ink.origin.x), f64(ink.origin.y)
		iw, ih := f64(ink.size.width), f64(ink.size.height)
		if !finite(ix) || !finite(iy) || !finite(iw) || !finite(ih) || iw < 0 || ih < 0 {
			return 0, 0, 0, 0, .Native
		}
		if iw > 0 || ih > 0 {
			min_x = min(min_x, ix)
			max_x = max(max_x, ix + iw)
			min_y = min(min_y, iy)
			max_y = max(max_y, iy + ih)
		}
	}
	if !finite(min_x) || !finite(max_x) || !finite(min_y) || !finite(max_y) {
		return 0, 0, 0, 0, .Native
	}

	// Device pixel box, padded by one pixel on every side.
	fx0 := math.floor(min_x * scale.x + phase_x) - 1
	fx1 := math.ceil(max_x * scale.x + phase_x) + 1
	fy0 := math.floor(-max_y * scale.y) - 1
	fy1 := math.ceil(-min_y * scale.y) + 1
	LIMIT :: 1.0e7
	if !(abs(fx0) < LIMIT) || !(abs(fx1) < LIMIT) || !(abs(fy0) < LIMIT) || !(abs(fy1) < LIMIT) {
		return 0, 0, 0, 0, .Too_Large
	}
	px0, px1, py0, py1 := int(fx0), int(fx1), int(fy0), int(fy1)
	w := px1 - px0
	h := py1 - py0
	if w <= 0 || h <= 0 || w > MAX_BITMAP_DIM || h > MAX_BITMAP_DIM {
		return 0, 0, 0, 0, .Too_Large
	}
	if h > MAX_BITMAP_BYTES / (w * 4) {
		return 0, 0, 0, 0, .Too_Large
	}
	return px0, py0, w, h, .None
}

// Rasterizes `line` with straight normalized `rgba` (alpha is applied once to all four
// premultiplied channels, including color glyphs). `scale` is device pixels per logical
// point and must be finite and positive. `bm` must be a zero record.
// byte_limit bounds the padded bitmap payload. Empty runs need no payload.
// The package-wide dimension and byte limits always apply.
// phase_x is a physical-pixel offset in the closed range [-0.5, 0.5];
// it defaults to zero and invalid values return .Bad_Input.
rasterize :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	scale: [2]f64,
	allocator := context.allocator,
	byte_limit: int = MAX_BITMAP_BYTES,
	phase_x: f64 = 0, // fractional device-pixel offset from the snapped pen
) -> (
	err: Error,
) {
	if bm == nil {
		return .Bad_Input
	}
	bm^ = {}
	if line == nil || byte_limit < 0 {
		return .Bad_Input
	}
	if !line.ready {
		return .Not_Ready
	}
	if !(abs(phase_x) <= 0.5) {
		return .Bad_Input
	}
	for c in rgba {
		if !(c >= 0 && c <= 1) {
			return .Bad_Input
		}
	}
	if !finite(scale.x) || !finite(scale.y) || !(scale.x > 0) || !(scale.y > 0) || scale.x > 64 || scale.y > 64 {
		return .Bad_Input
	}
	bm.allocator = allocator
	bm.scale = scale
	if line.ct_line == nil || rgba[3] == 0 {
		return .None
	}
	defer if err != .None {
		bitmap_destroy(bm)
	}

	space := CG.ColorSpaceCreateDeviceRGB()
	if space == nil {
		return .Native
	}
	defer CG.ColorSpaceRelease(space)

	x0, y0, width, height, gerr := raster_geometry(line, space, scale, phase_x)
	if gerr != .None {
		return gerr
	}
	stride := width * 4
	if height > byte_limit / stride { return .Too_Large }

	pixels, perr := make([]byte, stride * height, allocator)
	if perr != nil {
		return .Allocation
	}
	bm.pixels = pixels
	bm.stride = stride
	bm.width = width
	bm.height = height
	bm.left = x0
	bm.top = y0

	ctx := CG.BitmapContextCreate(
		raw_data(pixels),
		uint(width),
		uint(height),
		8,
		uint(stride),
		space,
		bitmap_info(),
	)
	if ctx == nil {
		return .Native
	}
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	// Grayscale antialiasing: no LCD smoothing.
	CG.ContextSetAllowsFontSmoothing(ctx, false)
	CG.ContextSetShouldSmoothFonts(ctx, false)
	CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
	CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	CG.ContextSetRGBFillColor(ctx, CG.Float(rgba[0]), CG.Float(rgba[1]), CG.Float(rgba[2]), 1)
	// Default context is y up with the origin at the bottom left. The baseline pen must
	// land at row -top from the top, i.e. y = height + top from the bottom.
	CG.ContextTranslateCTM(ctx, CG.Float(f64(-x0) + phase_x), CG.Float(height + y0))
	CG.ContextScaleCTM(ctx, CG.Float(scale.x), CG.Float(scale.y))
	CG.ContextSetTextMatrix(ctx, CG.AffineTransform{1, 0, 0, 1, 0, 0})
	CG.ContextSetTextPosition(ctx, 0, 0)
	CT.LineDraw(line.ct_line, ctx)
	CG.ContextFlush(ctx)
	CG.ContextRelease(ctx)

	// Apply the requested opacity once to all four premultiplied channels.
	alpha := rgba[3]
	if alpha < 1 {
		for i in 0 ..< len(pixels) {
			pixels[i] = u8(f32(pixels[i]) * alpha + 0.5)
		}
	}
	return .None
}
