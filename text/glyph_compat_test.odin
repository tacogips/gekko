#+build darwin
#+test
package gekko_text

// raster_glyph with context_defaults against an independent copy of the rasterizer a host
// used before it: Emaki's odin/rich_paint/raster.odin (glyph_box and raster_glyph), which
// leaves CoreGraphics' subpixel switches alone and puts the pen fraction, divided by the
// scale, into the glyph position. The copy shares no drawing code with the product.

import "core:log"
import "core:math"
import "core:mem"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
PHASES :: 4

// 30 sample characters × 16 phases × 6 scales × 4 colors.
@(private = "file")
TOTAL :: 11520

@(private = "file")
ZERO_PHASE :: 720

// One rasterization of the corpus, as straight values.
@(private = "file")
Input :: struct {
	name:  cstring,
	face:  CT.FontRef,
	glyph: u16,
	phase: [2]int,
	scale: [2]f64,
	color: [4]f32,
}

// The pixel box of the copy: `ok` is false for an ink-less glyph and for a failure.
@(private = "file")
copy_box :: proc(ink: CG.Rect, scale: [2]f64, phase: [2]int) -> (x0, y0, width, height: int, ok, bad: bool) {
	ix, iy := f64(ink.origin.x), f64(ink.origin.y)
	iw, ih := f64(ink.size.width), f64(ink.size.height)
	if !finite(ix) || !finite(iy) || !finite(iw) || !finite(ih) || iw < 0 || ih < 0 {
		return 0, 0, 0, 0, false, true
	}
	if iw == 0 && ih == 0 {
		return 0, 0, 0, 0, false, false
	}
	phx := f64(phase.x) / PHASES
	phy := f64(phase.y) / PHASES
	fx0 := math.floor(ix * scale.x + phx) - 2
	fx1 := math.ceil((ix + iw) * scale.x + phx) + 2
	fy0 := math.floor(-(iy + ih) * scale.y + phy) - 2
	fy1 := math.ceil(-iy * scale.y + phy) + 2
	LIMIT :: 1.0e7
	if !(abs(fx0) < LIMIT) || !(abs(fx1) < LIMIT) || !(abs(fy0) < LIMIT) || !(abs(fy1) < LIMIT) {
		return 0, 0, 0, 0, false, true
	}
	x0, y0 = int(fx0), int(fy0)
	width, height = int(fx1) - x0, int(fy1) - y0
	if width <= 0 || height <= 0 || width > MAX_BITMAP_DIM || height > MAX_BITMAP_DIM ||
	   height > MAX_BITMAP_BYTES / (width * 4) {
		return 0, 0, 0, 0, false, true
	}
	return x0, y0, width, height, true, false
}

// `switches` sets the four subpixel switches as the product's default does; `scaled_pen` puts
// the fraction into the glyph position instead of the translation. The host's own rasterizer
// is neither: switches = false, scaled_pen = true.
@(private = "file")
copy_raster :: proc(t: ^testing.T, in_: Input, switches, scaled_pen: bool) -> (bm: Bitmap, ok: bool) {
	g := CG.Glyph(in_.glyph)
	rect: CG.Rect
	_ = CT.FontGetBoundingRectsForGlyphs(in_.face, .Default, &g, &rect, 1)
	bm.allocator = context.allocator
	bm.scale = in_.scale
	if CG.RectIsNull(rect) {
		return bm, true
	}
	x0, y0, width, height, has_ink, bad := copy_box(rect, in_.scale, in_.phase)
	if bad {
		return {}, false
	}
	if !has_ink || in_.color[3] == 0 {
		return bm, true
	}
	stride := width * 4
	pixels, merr := make([]byte, stride * height, context.allocator)
	if !testing.expect(t, merr == nil) {
		return {}, false
	}
	bm.pixels, bm.stride, bm.width, bm.height, bm.left, bm.top = pixels, stride, width, height, x0, y0
	space := CG.ColorSpaceCreateDeviceRGB()
	if !testing.expect(t, space != nil) {
		bitmap_destroy(&bm)
		return {}, false
	}
	defer CG.ColorSpaceRelease(space)
	info := CG.BitmapInfo(u32(CG.ImageAlphaInfo.PremultipliedFirst) | u32(CG.BitmapInfo.ByteOrder32Little))
	ctx := CG.BitmapContextCreate(raw_data(pixels), uint(width), uint(height), 8, uint(stride), space, info)
	if !testing.expect(t, ctx != nil) {
		bitmap_destroy(&bm)
		return {}, false
	}
	defer CG.ContextRelease(ctx)
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	CG.ContextSetAllowsFontSmoothing(ctx, false)
	CG.ContextSetShouldSmoothFonts(ctx, false)
	if switches {
		CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
		CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
		CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
		CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	}
	CG.ContextSetRGBFillColor(ctx, CG.Float(in_.color[0]), CG.Float(in_.color[1]), CG.Float(in_.color[2]), 1)
	phx := f64(in_.phase.x) / PHASES
	phy := f64(in_.phase.y) / PHASES
	pen := CG.Point{0, 0}
	if scaled_pen {
		CG.ContextTranslateCTM(ctx, CG.Float(-x0), CG.Float(height + y0))
		pen = {phx / in_.scale.x, -phy / in_.scale.y}
	} else {
		CG.ContextTranslateCTM(ctx, CG.Float(f64(-x0) + phx), CG.Float(f64(height + y0) - phy))
	}
	CG.ContextScaleCTM(ctx, CG.Float(in_.scale.x), CG.Float(in_.scale.y))
	CT.FontDrawGlyphs(in_.face, &g, &pen, 1, ctx)
	CG.ContextFlush(ctx)
	if in_.color[3] < 1 {
		for i in 0 ..< len(pixels) {
			pixels[i] = u8(f32(pixels[i]) * in_.color[3] + 0.5)
		}
	}
	return bm, true
}

@(private = "file")
same_bitmap :: proc(a, b: Bitmap) -> bool {
	if a.width != b.width || a.height != b.height || a.stride != b.stride || a.left != b.left ||
	   a.top != b.top || a.scale != b.scale || len(a.pixels) != len(b.pixels) {
		return false
	}
	for v, i in a.pixels {
		if b.pixels[i] != v {
			return false
		}
	}
	return true
}

// Calls `each` for every input of the corpus, in a fixed order. No input is filtered out: a
// character the face lacks draws whatever glyph CoreText answers.
@(private = "file")
corpus :: proc(t: ^testing.T, user: rawptr, each: proc(t: ^testing.T, user: rawptr, in_: Input)) -> (cases: int) {
	Face :: struct {name: cstring, size: f64, sample: string}
	faces := [?]Face{
		{"Helvetica", 13, "Ag j.W"}, {"Menlo-Regular", 12.5, "iW_ 0"}, {"Times-Italic", 31, "fQ "},
		{"AppleColorEmoji", 16, "😀🚀 "}, {"GeezaPro", 15, "سلام "}, {"ArialHebrewScholar", 14, "שלום "},
		{"HiraginoSans-W3", 14, "漢あ "},
	}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.5, 1.5}, {1.25, 3}, {0.7, 0.7}, {2.2, 1.1}}
	colors := [?][4]f32{{0, 0, 0, 1}, {0.8, 0.3, 0.1, 0.5}, {1, 1, 1, 0.13}, {0.2, 0.4, 0.9, 0}}
	for f in faces {
		s := CF.StringCreateWithCString(nil, f.name, CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
		if !testing.expect(t, s != nil) {continue}
		face := CT.FontCreateWithName(s, CG.Float(f.size), nil)
		release(rawptr(s))
		if !testing.expect(t, face != nil) {continue}
		defer release(rawptr(face))
		for r in f.sample {
			units: [2]u16
			n := 1
			units[0] = u16(r)
			if r > 0xffff {
				v := u32(r) - 0x10000
				units = {u16(0xd800 + (v >> 10)), u16(0xdc00 + (v & 0x3ff))}
				n = 2
			}
			glyphs: [2]CG.Glyph
			_ = CT.FontGetGlyphsForCharacters(face, &units[0], &glyphs[0], CF.Index(n))
			for scale in scales {
				for color in colors {
					for px in 0 ..< PHASES {
						for py in 0 ..< PHASES {
							cases += 1
							each(t, user, {f.name, face, u16(glyphs[0]), {px, py}, scale, color})
						}
					}
				}
			}
		}
	}
	return
}

@(private = "file")
Tally :: struct {
	equal, zero, zero_equal, inked, failed: int,
	defaults:                              bool,
	flipped:                               int,
	first:                                 bool, // the first difference was logged
}

@(private = "file")
compare_product :: proc(t: ^testing.T, user: rawptr, in_: Input) {
	n := (^Tally)(user)
	want, ok := copy_raster(t, in_, false, true)
	defer bitmap_destroy(&want)
	phase := [2]f64{f64(in_.phase.x) / PHASES, f64(in_.phase.y) / PHASES}
	got, err := raster_glyph(in_.face, in_.glyph, phase, in_.scale, in_.color, context.allocator, n.defaults)
	defer bitmap_destroy(&got)
	if !ok || err != .None {
		n.failed += 1
		return
	}
	zero := in_.phase == {}
	if zero {n.zero += 1}
	if len(want.pixels) > 0 {n.inked += 1}
	if same_bitmap(want, got) {
		n.equal += 1
		if zero {n.zero_equal += 1}
		// Sensitivity: one flipped byte is a difference.
		if n.flipped == 0 && len(got.pixels) > 0 {
			got.pixels[len(got.pixels) / 2] ~= 1
			testing.expect(t, !same_bitmap(want, got), "a one byte mutation must be rejected")
			n.flipped += 1
		}
	} else if n.defaults && !n.first {
		n.first = true
		log.errorf("first difference: %s glyph %d phase %v scale %v color %v", in_.name, in_.glyph, in_.phase, in_.scale, in_.color)
	}
}

@(test)
glyph_context_defaults_match_the_host_rasterizer :: proc(t: ^testing.T) {
	n := Tally{defaults = true}
	cases := corpus(t, &n, compare_product)
	log.infof("GLYPH_COMPAT defaults=true cases=%d equal=%d zero=%d/%d inked=%d failed=%d", cases, n.equal, n.zero_equal, n.zero, n.inked, n.failed)
	testing.expect_value(t, cases, TOTAL)
	testing.expect_value(t, n.failed, 0)
	testing.expect_value(t, n.zero, ZERO_PHASE)
	testing.expect_value(t, n.zero_equal, ZERO_PHASE)
	testing.expect_value(t, n.equal, TOTAL)
	testing.expect_value(t, n.flipped, 1)
}

// The control for reverting the option: without it the same corpus differs, and only away
// from the whole pen pixel.
@(test)
glyph_default_pixels_differ_from_the_host_rasterizer_only_off_pixel :: proc(t: ^testing.T) {
	n := Tally{}
	cases := corpus(t, &n, compare_product)
	log.infof("GLYPH_COMPAT defaults=false cases=%d equal=%d zero=%d/%d failed=%d", cases, n.equal, n.zero_equal, n.zero, n.failed)
	testing.expect_value(t, cases, TOTAL)
	testing.expect_value(t, n.failed, 0)
	testing.expect_value(t, n.zero_equal, ZERO_PHASE)
	testing.expect(t, n.equal < TOTAL, "the option must be what makes the corpus equal")
}

@(private = "file")
Diagnosis :: struct {
	equal: [2][2]int, // [switches][scaled_pen]
}

@(private = "file")
diagnose :: proc(t: ^testing.T, user: rawptr, in_: Input) {
	d := (^Diagnosis)(user)
	want, ok := copy_raster(t, in_, false, true)
	defer bitmap_destroy(&want)
	for switches in 0 ..< 2 {
		for scaled in 0 ..< 2 {
			got, gok := copy_raster(t, in_, switches == 1, scaled == 1)
			if ok && gok && same_bitmap(want, got) {
				d.equal[switches][scaled] += 1
			}
			bitmap_destroy(&got)
		}
	}
}

// Which of the two differences between the rasterizers changes pixels.
@(test)
glyph_compat_diagnosis :: proc(t: ^testing.T) {
	d: Diagnosis
	cases := corpus(t, &d, diagnose)
	for switches in 0 ..< 2 {
		for scaled in 0 ..< 2 {
			log.infof("GLYPH_DIAG switches=%v scaled_pen=%v equal=%d/%d", switches == 1, scaled == 1, d.equal[switches][scaled], cases)
		}
	}
	testing.expect_value(t, d.equal[0][1], TOTAL) // the copy against itself
}

// A positive subnormal scale passes validation, and phase / scale overflows to infinity. The
// position must be refused before anything is allocated or drawn.
@(test)
glyph_context_defaults_refuse_an_unrepresentable_position :: proc(t: ^testing.T) {
	s := CF.StringCreateWithCString(nil, "Helvetica", CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	if !testing.expect(t, s != nil) {return}
	defer release(rawptr(s))
	face := CT.FontCreateWithName(s, 16, nil)
	if !testing.expect(t, face != nil) {return}
	defer release(rawptr(face))
	units := [2]CF.UniChar{' ', 'A'}
	glyphs: [2]CG.Glyph
	if !testing.expect(t, CT.FontGetGlyphsForCharacters(face, &units[0], &glyphs[0], 2)) {return}
	space, a := u16(glyphs[0]), u16(glyphs[1])
	tiny := transmute(f64)u64(1) // 2^-1074
	white := [4]f32{1, 1, 1, 1}

	attempts := 0
	counting := mem.Allocator {
		procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			(^int)(data)^ += 1
			return nil, .Out_Of_Memory
		},
		data = &attempts, // lifetime: this frame; the allocator does not outlive the test
	}
	Case :: struct {phase, scale: [2]f64}
	for c in ([3]Case{{{0.5, 0}, {tiny, tiny}}, {{0, 0.5}, {tiny, tiny}}, {{0.5, 0.5}, {tiny, tiny}}}) {
		attempts = 0
		bm, err := raster_glyph(face, a, c.phase, c.scale, white, counting, true)
		testing.expect_value(t, err, Error.Too_Large)
		testing.expect(t, zero_record(bm), "an error returned a partial bitmap")
		testing.expect_value(t, attempts, 0)
		testing.expect_value(t, glyph_live, 0)
		// A draw would meet the armed fault and answer .Native.
		glyph_fault = .Color_Space
		bm, err = raster_glyph(face, a, c.phase, c.scale, white, context.allocator, true)
		glyph_fault = .None
		testing.expect_value(t, err, Error.Too_Large)
		testing.expect(t, zero_record(bm))
		bitmap_destroy(&bm)
	}

	// Representable positions reach the allocator: a zero fraction on the tiny axis, and the
	// default mode, which never divides.
	Reaches :: struct {phase, scale: [2]f64, defaults: bool}
	for c in ([3]Reaches{{{}, {tiny, tiny}, true}, {{0.5, 0}, {1, tiny}, true}, {{0.5, 0.5}, {tiny, tiny}, false}}) {
		attempts = 0
		_, err := raster_glyph(face, a, c.phase, c.scale, white, counting, c.defaults)
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, attempts, 1)
		bm, ok_err := raster_glyph(face, a, c.phase, c.scale, white, context.allocator, c.defaults)
		testing.expect_value(t, ok_err, Error.None)
		testing.expect(t, bm.pixels != nil)
		bitmap_destroy(&bm)
		testing.expect_value(t, glyph_live, 0)
	}

	// Empty successes come first: transparent and inkless glyphs need no position.
	Empty :: struct {glyph: u16, alpha: f32}
	for c in ([2]Empty{{a, 0}, {space, 1}}) {
		attempts = 0
		bm, err := raster_glyph(face, c.glyph, {0.5, 0.5}, {tiny, tiny}, {1, 1, 1, c.alpha}, counting, true)
		testing.expect_value(t, err, Error.None)
		testing.expect(t, bm.pixels == nil)
		testing.expect_value(t, attempts, 0)
		bitmap_destroy(&bm)
	}

	// Validation is unchanged.
	_, err := raster_glyph(face, a, {0.5, 0}, {0, 1}, white, context.allocator, true)
	testing.expect_value(t, err, Error.Bad_Input)
}
