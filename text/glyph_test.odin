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

// The reference's own setup. Each step is checked before its result is used; `fail` refuses one
// acquisition (after `skip` successful ones of the same step) and the counters record what
// was taken and given back.
@(private = "file")
Ref_Step :: enum {
	None,
	String,
	Face,
	Mapping,
	Pixels,
	Color_Space,
	Context,
}

@(private = "file")
Ref_Probe :: struct {
	fail:               Ref_Step,
	skip:               int,
	acquired, released: [Ref_Step]int,
}

@(private = "file")
refused :: proc(p: ^Ref_Probe, step: Ref_Step) -> bool {
	if p.fail != step {
		return false
	}
	if p.skip > 0 {
		p.skip -= 1
		return false
	}
	p.fail = .None
	return true
}

@(private = "file")
give_back :: proc(p: ^Ref_Probe, step: Ref_Step, ref: rawptr) {
	release(ref)
	p.released[step] += 1
}

@(private = "file")
ref_string :: proc(p: ^Ref_Probe, text: cstring) -> (s: CF.StringRef, failed: Ref_Step) {
	if !refused(p, .String) {
		s = CF.StringCreateWithCString(nil, text, CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	}
	if s == nil {
		return nil, .String
	}
	p.acquired[.String] += 1
	return s, .None
}

// Owned by the caller, who gives it back with give_back(p, .Face, ...).
@(private = "file")
named_face :: proc(p: ^Ref_Probe, name: cstring, size: f64) -> (face: CT.FontRef, failed: Ref_Step) {
	s := ref_string(p, name) or_return
	defer give_back(p, .String, rawptr(s))
	made: CT.FontRef
	if !refused(p, .Face) {
		made = CT.FontCreateWithName(s, CG.Float(size), nil)
	}
	if made == nil {
		return nil, .Face
	}
	p.acquired[.Face] += 1
	return made, .None
}

@(private = "file")
mapped :: proc(p: ^Ref_Probe, face: CT.FontRef, units: []CF.UniChar, glyphs: []CG.Glyph) -> Ref_Step {
	if refused(p, .Mapping) || !CT.FontGetGlyphsForCharacters(face, raw_data(units), raw_data(glyphs), CF.Index(len(units))) {
		return .Mapping
	}
	return .None
}

// The face CoreText falls back to from `base` for the UTF-16 units, and the glyph ID in it.
// The face is owned by the caller.
@(private = "file")
fallback_glyph :: proc(p: ^Ref_Probe, base: CT.FontRef, text: cstring, units: []CF.UniChar) -> (face: CT.FontRef, glyph: u16, failed: Ref_Step) {
	s := ref_string(p, text) or_return
	defer give_back(p, .String, rawptr(s))
	made: CT.FontRef
	if !refused(p, .Face) {
		made = CT.FontCreateForString(base, s, CF.Range{0, CF.Index(len(units))})
	}
	if made == nil {
		return nil, 0, .Face
	}
	p.acquired[.Face] += 1
	glyphs: [2]CG.Glyph
	if failed = mapped(p, made, units, glyphs[:]); failed != .None {
		give_back(p, .Face, rawptr(made))
		return nil, 0, failed
	}
	return made, u16(glyphs[0]), .None
}

// Draws the one glyph with CoreText into an exactly sized bitmap of its own. The pixels are
// temporary memory.
@(private = "file")
independent :: proc(p: ^Ref_Probe, face: CT.FontRef, glyph: u16, phase, scale: [2]f64, rgba: [4]f32) -> (pixels: []u8, left, top, w, h: int, failed: Ref_Step) {
	g := CG.Glyph(glyph)
	ink: CG.Rect
	_ = CT.FontGetBoundingRectsForGlyphs(face, .Default, &g, &ink, 1)
	ix, iy := f64(ink.origin.x), f64(ink.origin.y)
	iw, ih := f64(ink.size.width), f64(ink.size.height)
	left = int(math.floor(ix * scale.x + phase.x)) - 2
	top = int(math.floor(-(iy + ih) * scale.y + phase.y)) - 2
	w = int(math.ceil((ix + iw) * scale.x + phase.x)) + 2 - left
	h = int(math.ceil(-iy * scale.y + phase.y)) + 2 - top
	buffer: []u8
	aerr: mem.Allocator_Error
	if !refused(p, .Pixels) {
		buffer, aerr = make([]u8, w * h * 4, context.temp_allocator)
	}
	if aerr != nil || buffer == nil {
		failed = .Pixels
		return
	}
	space: CG.ColorSpaceRef
	if !refused(p, .Color_Space) {
		space = CG.ColorSpaceCreateDeviceRGB()
	}
	if space == nil {
		failed = .Color_Space
		return
	}
	p.acquired[.Color_Space] += 1
	defer {
		CG.ColorSpaceRelease(space)
		p.released[.Color_Space] += 1
	}
	info := CG.BitmapInfo(u32(CG.ImageAlphaInfo.PremultipliedFirst) | u32(CG.BitmapInfo.ByteOrder32Little))
	ctx: CG.ContextRef
	if !refused(p, .Context) {
		ctx = CG.BitmapContextCreate(raw_data(buffer), uint(w), uint(h), 8, uint(w * 4), space, info)
	}
	if ctx == nil {
		failed = .Context
		return
	}
	p.acquired[.Context] += 1
	defer {
		CG.ContextRelease(ctx)
		p.released[.Context] += 1
	}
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
		for &px in buffer {px = u8(f32(px) * rgba[3] + 0.5)}
	}
	pixels = buffer
	return
}

// A setup failure ends the test that needs the reference.
@(private = "file")
setup_ok :: proc(t: ^testing.T, failed: Ref_Step, loc := #caller_location) -> bool {
	return testing.expectf(t, failed == .None, "reference setup failed at %v", failed, loc = loc)
}

@(private)
zero_record :: proc(bm: Bitmap) -> bool {
	return bm.allocator.procedure == nil && bm.pixels == nil && bm.stride == 0 && bm.width == 0 &&
		bm.height == 0 && bm.scale == {} && bm.left == 0 && bm.top == 0
}

@(test)
glyph_matches_an_independent_draw :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p: Ref_Probe
	latin, failed := named_face(&p, "Helvetica", 23)
	if !setup_ok(t, failed) {return}
	defer give_back(&p, .Face, rawptr(latin))
	q := [1]CF.UniChar{'Q'}
	qg: [1]CG.Glyph
	if !setup_ok(t, mapped(&p, latin, q[:], qg[:])) {return}

	Case :: struct {
		name:  string,
		face:  CT.FontRef,
		glyph: u16,
		rgba:  [4]f32,
	}
	kanji := [1]CF.UniChar{0x6F22}
	alef := [1]CF.UniChar{0x05D0}
	smile := [2]CF.UniChar{0xD83D, 0xDE00}
	kf, kg, kfailed := fallback_glyph(&p, latin, "漢", kanji[:])
	if !setup_ok(t, kfailed) {return}
	defer give_back(&p, .Face, rawptr(kf))
	hf, hg, hfailed := fallback_glyph(&p, latin, "א", alef[:])
	if !setup_ok(t, hfailed) {return}
	defer give_back(&p, .Face, rawptr(hf))
	ef, eg, efailed := fallback_glyph(&p, latin, "😀", smile[:])
	if !setup_ok(t, efailed) {return}
	defer give_back(&p, .Face, rawptr(ef))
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
				want, left, top, w, h, wfailed := independent(&p, c.face, c.glyph, phase, scale, c.rgba)
				if !setup_ok(t, wfailed) {return}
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
	p: Ref_Probe
	face, failed := named_face(&p, "Helvetica", 16)
	if !setup_ok(t, failed) {return}
	defer give_back(&p, .Face, rawptr(face))
	units := [2]CF.UniChar{' ', 'A'}
	g: [2]CG.Glyph
	if !setup_ok(t, mapped(&p, face, units[:], g[:])) {return}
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
	not_a_font, not_failed := ref_string(&p, "no font")
	if !setup_ok(t, not_failed) {return}
	defer give_back(&p, .String, rawptr(not_a_font))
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
		huge, huge_failed := named_face(&p, "Helvetica", size)
		if !setup_ok(t, huge_failed) {return}
		defer give_back(&p, .Face, rawptr(huge))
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
	p: Ref_Probe
	face, failed := named_face(&p, "Helvetica", 16)
	if !setup_ok(t, failed) {return}
	defer give_back(&p, .Face, rawptr(face))
	units := [1]CF.UniChar{'A'}
	g: [1]CG.Glyph
	if !setup_ok(t, mapped(&p, face, units[:], g[:])) {return}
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

// One whole reference setup: the named face, its mapping, a fallback face and a draw. It owns
// and gives back everything it takes, and returns the step that stopped it.
@(private = "file")
reference_setup :: proc(p: ^Ref_Probe) -> Ref_Step {
	latin := named_face(p, "Helvetica", 23) or_return
	defer give_back(p, .Face, rawptr(latin))
	q := [1]CF.UniChar{'Q'}
	qg: [1]CG.Glyph
	if failed := mapped(p, latin, q[:], qg[:]); failed != .None {
		return failed
	}
	kanji := [1]CF.UniChar{0x6F22}
	face, glyph := fallback_glyph(p, latin, "漢", kanji[:]) or_return
	defer give_back(p, .Face, rawptr(face))
	_, _, _, _, _, failed := independent(p, face, glyph, {0.25, 0.75}, {2, 3}, {0.2, 0.4, 0.9, 1})
	return failed
}

@(test)
glyph_reference_setup_refusals_release_what_they_took :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	instances := [Ref_Step]int{.None = 0, .String = 2, .Face = 2, .Mapping = 2, .Pixels = 1, .Color_Space = 1, .Context = 1}
	for step in Ref_Step {
		if step == .None {continue}
		for nth in 0 ..< instances[step] {
			p := Ref_Probe{fail = step, skip = nth}
			failed := reference_setup(&p)
			testing.expectf(t, failed == step, "%v #%d: setup reported %v", step, nth, failed)
			for s in Ref_Step {
				testing.expectf(t, p.acquired[s] == p.released[s], "%v #%d: %v took %d and gave back %d", step, nth, s, p.acquired[s], p.released[s])
			}
		}
	}
	clean: Ref_Probe
	testing.expect_value(t, reference_setup(&clean), Ref_Step.None)
	want := [Ref_Step]int{.None = 0, .String = 2, .Face = 2, .Mapping = 0, .Pixels = 0, .Color_Space = 1, .Context = 1}
	testing.expect_value(t, clean.acquired, want)
	testing.expect_value(t, clean.released, want)
}
