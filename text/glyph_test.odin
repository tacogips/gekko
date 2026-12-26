#+build darwin
#+test
package gekko_text

// raster_glyph against an independent one-glyph CoreText draw: signed box and every byte.

import "core:math"
import "core:mem"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
named_face :: proc(name: cstring, size: f64) -> CT.FontRef {
	s := CF.StringCreateWithCString(nil, name, CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	defer release(rawptr(s))
	return CT.FontCreateWithName(s, CG.Float(size), nil)
}

// The face CoreText falls back to from `base` for the UTF-16 units, and the glyph ID in it.
@(private = "file")
fallback_glyph :: proc(t: ^testing.T, base: CT.FontRef, text: cstring, units: []CF.UniChar) -> (face: CT.FontRef, glyph: u16) {
	s := CF.StringCreateWithCString(nil, text, CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	defer release(rawptr(s))
	face = CT.FontCreateForString(base, s, CF.Range{0, CF.Index(len(units))})
	glyphs: [2]CG.Glyph
	testing.expect(t, CT.FontGetGlyphsForCharacters(face, raw_data(units), &glyphs[0], CF.Index(len(units))))
	return face, u16(glyphs[0])
}

// Draws the one glyph with CoreText into an exactly sized bitmap of its own.
@(private = "file")
independent :: proc(face: CT.FontRef, glyph: u16, phase, scale: [2]f64, rgba: [4]f32) -> (pixels: []u8, left, top, w, h: int) {
	g := CG.Glyph(glyph)
	ink: CG.Rect
	_ = CT.FontGetBoundingRectsForGlyphs(face, .Default, &g, &ink, 1)
	ix, iy := f64(ink.origin.x), f64(ink.origin.y)
	iw, ih := f64(ink.size.width), f64(ink.size.height)
	left = int(math.floor(ix * scale.x + phase.x)) - 2
	top = int(math.floor(-(iy + ih) * scale.y + phase.y)) - 2
	w = int(math.ceil((ix + iw) * scale.x + phase.x)) + 2 - left
	h = int(math.ceil(-iy * scale.y + phase.y)) + 2 - top
	pixels = make([]u8, w * h * 4, context.temp_allocator)
	space := CG.ColorSpaceCreateDeviceRGB()
	defer CG.ColorSpaceRelease(space)
	info := CG.BitmapInfo(u32(CG.ImageAlphaInfo.PremultipliedFirst) | u32(CG.BitmapInfo.ByteOrder32Little))
	ctx := CG.BitmapContextCreate(raw_data(pixels), uint(w), uint(h), 8, uint(w * 4), space, info)
	defer CG.ContextRelease(ctx)
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	CG.ContextSetAllowsFontSmoothing(ctx, false)
	CG.ContextSetShouldSmoothFonts(ctx, false)
	CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
	CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	CG.ContextSetRGBFillColor(ctx, CG.Float(rgba[0]), CG.Float(rgba[1]), CG.Float(rgba[2]), 1)
	// Pen: phase.x from the column `-left`, phase.y below the row `-top`, both in device pixels.
	CG.ContextTranslateCTM(ctx, CG.Float(f64(-left) + phase.x), CG.Float(f64(h + top) - phase.y))
	CG.ContextScaleCTM(ctx, CG.Float(scale.x), CG.Float(scale.y))
	pen := CG.Point{0, 0}
	CT.FontDrawGlyphs(face, &g, &pen, 1, ctx)
	CG.ContextFlush(ctx)
	if rgba[3] < 1 {
		for &p in pixels {p = u8(f32(p) * rgba[3] + 0.5)}
	}
	return
}

@(private = "file")
zero_record :: proc(bm: Bitmap) -> bool {
	return bm.allocator.procedure == nil && bm.pixels == nil && bm.stride == 0 && bm.width == 0 &&
		bm.height == 0 && bm.scale == {} && bm.left == 0 && bm.top == 0
}

@(test)
glyph_matches_an_independent_draw :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	latin := named_face("Helvetica", 23)
	defer release(rawptr(latin))
	q := [1]CF.UniChar{'Q'}
	qg: [1]CG.Glyph
	testing.expect(t, CT.FontGetGlyphsForCharacters(latin, &q[0], &qg[0], 1))

	Case :: struct {
		name:  string,
		face:  CT.FontRef,
		glyph: u16,
		rgba:  [4]f32,
	}
	kanji := [1]CF.UniChar{0x6F22}
	alef := [1]CF.UniChar{0x05D0}
	smile := [2]CF.UniChar{0xD83D, 0xDE00}
	kf, kg := fallback_glyph(t, latin, "漢", kanji[:])
	hf, hg := fallback_glyph(t, latin, "א", alef[:])
	ef, eg := fallback_glyph(t, latin, "😀", smile[:])
	defer release(rawptr(kf))
	defer release(rawptr(hf))
	defer release(rawptr(ef))
	cases := [?]Case {
		{"latin", latin, u16(qg[0]), {1, 1, 1, 1}},
		{"fallback", kf, kg, {0.2, 0.4, 0.9, 1}},
		{"right to left", hf, hg, {1, 0, 0, 0.5}},
		{"emoji", ef, eg, {1, 1, 1, 0.37}},
		{"partial alpha", latin, u16(qg[0]), {0.9, 0.5, 0.1, 0.6}},
	}
	for c in cases {
		for phase in ([3][2]f64{{0, 0}, {0.25, 0.75}, {0.6, 0.1}}) {
			for scale in ([2][2]f64{{1, 1}, {2, 3}}) {
				bm, err := raster_glyph(c.face, c.glyph, phase, scale, c.rgba)
				defer bitmap_destroy(&bm)
				if !testing.expectf(t, err == .None, "%s: %v", c.name, err) {continue}
				want, left, top, w, h := independent(c.face, c.glyph, phase, scale, c.rgba)
				got := [4]int{bm.left, bm.top, bm.width, bm.height}
				testing.expectf(t, got == {left, top, w, h}, "%s %v %v: box %v want %v", c.name, phase, scale, got, [4]int{left, top, w, h})
				testing.expect_value(t, bm.stride, w * 4)
				testing.expect_value(t, bm.scale, scale)
				testing.expectf(t, len(bm.pixels) == len(want) && mem.compare(bm.pixels, want) == 0, "%s %v %v: bytes differ", c.name, phase, scale)
				inked := false
				for b in want {inked |= b != 0}
				testing.expectf(t, inked, "%s: the reference has no ink", c.name)
			}
		}
	}
	// The fraction of the pen position reaches the pixels.
	a, _ := raster_glyph(latin, u16(qg[0]), {0, 0}, {1, 1}, {1, 1, 1, 1})
	b, _ := raster_glyph(latin, u16(qg[0]), {0.5, 0}, {1, 1}, {1, 1, 1, 1})
	defer bitmap_destroy(&a)
	defer bitmap_destroy(&b)
	testing.expect(t, a.width != b.width || mem.compare(a.pixels, b.pixels) != 0, "a half pixel changed nothing")
}

@(test)
glyph_without_ink_and_bad_input :: proc(t: ^testing.T) {
	face := named_face("Helvetica", 16)
	defer release(rawptr(face))
	units := [2]CF.UniChar{' ', 'A'}
	g: [2]CG.Glyph
	testing.expect(t, CT.FontGetGlyphsForCharacters(face, &units[0], &g[0], 2))
	space, a := u16(g[0]), u16(g[1])
	white := [4]f32{1, 1, 1, 1}
	one := [2]f64{1, 1}

	for empty in ([2]struct {glyph: u16, alpha: f32}{{space, 1}, {a, 0}}) {
		bm, err := raster_glyph(face, empty.glyph, {}, one, {1, 1, 1, empty.alpha})
		testing.expect_value(t, err, Error.None)
		testing.expect(t, bitmap_empty(&bm) && bm.pixels == nil)
		bitmap_destroy(&bm)
	}

	bad :: proc(t: ^testing.T, face: CT.FontRef, glyph: u16, phase, scale: [2]f64, rgba: [4]f32, want: Error, loc := #caller_location) {
		bm, err := raster_glyph(face, glyph, phase, scale, rgba)
		testing.expect_value(t, err, want, loc = loc)
		testing.expect(t, zero_record(bm), "an error returned a partial bitmap", loc = loc)
	}
	bad(t, nil, a, {}, one, white, .Bad_Input)
	not_a_font := CF.StringCreateWithCString(nil, "no font", CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	defer release(rawptr(not_a_font))
	bad(t, CT.FontRef(rawptr(not_a_font)), a, {}, one, white, .Bad_Input)
	nan, inf := math.nan_f64(), math.inf_f64(1)
	for phase in ([4][2]f64{{-0.1, 0}, {0, 1}, {nan, 0}, {0, inf}}) {
		bad(t, face, a, phase, one, white, .Bad_Input)
	}
	for scale in ([5][2]f64{{0, 1}, {1, -1}, {64.5, 1}, {nan, 1}, {1, inf}}) {
		bad(t, face, a, {}, scale, white, .Bad_Input)
		// Zero alpha does not excuse invalid input.
		bad(t, face, a, {}, scale, {1, 1, 1, 0}, .Bad_Input)
	}
	for rgba in ([3][4]f32{{1.1, 0, 0, 1}, {0, -0.1, 0, 1}, {0, 0, 0, math.nan_f32()}}) {
		bad(t, face, a, {}, one, rgba, .Bad_Input)
	}
	// Past the bitmap dimension, and past the coordinate limit.
	for size in ([2]f64{2000, 1e9}) {
		huge := named_face("Helvetica", size)
		defer release(rawptr(huge))
		bad(t, huge, a, {}, {64, 64}, white, .Too_Large)
		if size != 2000 {continue}
		// The same call with zero alpha needs no pixels, so no size limit applies to it.
		bm, err := raster_glyph(huge, a, {}, {64, 64}, {1, 1, 1, 0}, context.temp_allocator)
		testing.expect_value(t, err, Error.None)
		testing.expect(t, bm.pixels == nil)
		testing.expect_value(t, [4]int{bm.width, bm.height, bm.stride, len(bm.pixels)}, [4]int{})
		testing.expect_value(t, [2]int{bm.left, bm.top}, [2]int{})
		testing.expect_value(t, bm.scale, [2]f64{64, 64})
		testing.expect(t, bm.allocator == context.temp_allocator, "the supplied allocator is not recorded")
		bitmap_destroy(&bm)
	}
}

@(test)
glyph_failures_release_everything :: proc(t: ^testing.T) {
	face := named_face("Helvetica", 16)
	defer release(rawptr(face))
	units := [1]CF.UniChar{'A'}
	g: [1]CG.Glyph
	testing.expect(t, CT.FontGetGlyphsForCharacters(face, &units[0], &g[0], 1))
	a := u16(g[0])

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)
	refuse := mem.Allocator {
		procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			return nil, .Out_Of_Memory
		},
	}
	bm, err := raster_glyph(face, a, {}, {1, 1}, {1, 1, 1, 1}, refuse)
	testing.expect_value(t, err, Error.Allocation)
	testing.expect(t, zero_record(bm))
	testing.expect_value(t, glyph_live, 0)
	for fault in ([2]Glyph_Fault{.Color_Space, .Context}) {
		glyph_fault = fault
		bm, err = raster_glyph(face, a, {}, {1, 1}, {1, 1, 1, 1}, alloc)
		testing.expect_value(t, err, Error.Native)
		testing.expect(t, zero_record(bm))
		testing.expect_value(t, glyph_live, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	glyph_fault = .None

	// Success: the caller owns one allocation from the allocator it passed.
	bm, err = raster_glyph(face, a, {}, {1, 1}, {1, 1, 1, 1}, alloc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(track.allocation_map), 1)
	testing.expect_value(t, glyph_live, 0)
	bitmap_destroy(&bm)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
