#+build darwin
#+test
package gekko_text

// Pixel-level checks for rasterize_emphasized: ink angle, weight, unchanged neighbors,
// overhang against an independently drawn oversized canvas, alpha, and real offscreen Metal
// readbacks at 1x and 2x. Expectations are derived from the design parameters (shear 0.20,
// bold displacement min(1, size/24) points) and from independent plain renderings, never from
// the bitmap under test.

import "core:fmt"
import "core:math"
import "core:testing"
import metal "../metal"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private = "file")
RED :: [4]f32{1, 0, 0, 1}

// Design parameters restated independently of the production constants so that a mutated
// production value is caught instead of silently redefining the expectation.
@(private = "file")
DESIGN_SHEAR :: 0.20

@(private = "file")
design_bold :: proc(size: f64) -> f64 {
	return min(1.0, size / 24.0)
}

// Keep an independent CPU reference when testing ownership transfer to Sprite.
@(private = "file")
ink_snapshot :: proc(src: ^Bitmap) -> Bitmap {
	dst := src^
	dst.pixels = make([]byte, len(src.pixels))
	copy(dst.pixels, src.pixels)
	return dst
}

@(test)
emphasis_gpu_negative_bearing :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	pen := [2]f64{32.25, 45.75}
	for factor in ([?]int{1, 2}) {
		w, h := int(LW) * factor, int(LH) * factor
		scale, ok := scale_for_target(LW, LH, w, h)
		if !testing.expect(t, ok) {continue}
		line: Line
		if !et_line(t, &line, "jT", 40) {continue}
		runs := [?]Emphasis_Run{
			{0, 1, {1, 0, 0, 0.5}, {.Oblique}},
			{1, 2, {0, 0, 1, 0.75}, {.Bold, .Oblique}},
		}
		source: Bitmap
		err := rasterize_emphasized(&source, &line, RED, runs[:], scale)
		line_destroy(&line)
		if !testing.expectf(t, err == .None, "negative bearing raster %v", err) {continue}
		bm := ink_snapshot(&source)
		defer delete(bm.pixels)
		sprite: Sprite
		upload_err := upload(&sprite, &g.painter, &source)
		bitmap_destroy(&source)
		if !testing.expectf(t, upload_err == .None, "negative bearing upload %v", upload_err) {continue}
		defer sprite_destroy(&sprite)
		// Cut just to the left of the pen, leaving the overhang on one side.
		cut := int(math.floor(pen.x * scale.x + 0.5))
		clips := [?]metal.Rect{
			FULL_CLIP,
			{0, 0, (f64(cut) - 0.25) / scale.x, LH},
			{(f64(cut) + 0.25) / scale.x, 0, LW, LH},
		}
		clears := [?]MTL.ClearColor{{0, 0, 0, 0}, {0.25, 0.5, 0.75, 1}}
		for clip, i in clips {
			for clear, j in clears {
				d := Draw{sprite = &sprite, baseline = pen, clip = clip}
				img, rendered := render_one(t, &g, w, h, clear, d)
				if !rendered {continue}
				defer image_destroy(&img)
				draws := [1]Draw{d}
				bitmaps := [1]^Bitmap{&bm}
				model := cpu_model(clear, LW, LH, w, h, draws[:], bitmaps[:])
				defer delete(model)
				expect_matches_model(t, fmt.tprintf("bearing x%d clip %d clear %d", factor, i, j), img, model, 2)
				if j != 0 {continue}
				left, right := 0, 0
				for y in 0 ..< h {
					for x in 0 ..< w {
						off := 4 * (y*w + x)
						if img.pixels[off+3] == 0 {continue}
						if x < cut {left += 1} else {right += 1}
					}
				}
				testing.expectf(t, (left > 0) == (i != 2) && (right > 0) == (i != 1),
					"x%d clip %d overhang=%d body=%d", factor, i, left, right)
			}
		}
	}
}

// Exercise clipped emphasized ink after releasing its source bitmap.
@(test)
emphasis_gpu_clipped_after_bitmap_destroy :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	pen := [2]f64{20.25, 52.5}
	for factor in ([?]int{1, 2}) {
		w, h := int(LW) * factor, int(LH) * factor
		scale, ok := scale_for_target(LW, LH, w, h)
		if !testing.expect(t, ok) {continue}
		line: Line
		if !et_line(t, &line, STEMS, STEM_SIZE) {continue}
		runs := stem_runs()
		bm: Bitmap
		err := rasterize_emphasized(&bm, &line, RED, runs[:], scale)
		line_destroy(&line)
		if !testing.expectf(t, err == .None, "rasterize %v", err) {continue}
		x0, y0, x1, y1 := bm.width, bm.height, 0, 0
		ink := false
		for y in 0 ..< bm.height {
			for x in 0 ..< bm.width {
				if bm.pixels[y * bm.stride + 4 * x + 3] != 0 {
					ink = true
					x0, y0 = min(x0, x), min(y0, y)
					x1, y1 = max(x1, x), max(y1, y)
				}
			}
		}
		if !testing.expect(t, ink, "emphasized ink exists") {bitmap_destroy(&bm); continue}
		snapshot := ink_snapshot(&bm)
		defer delete(snapshot.pixels)
		sp: Sprite
		uerr := upload(&sp, &g.painter, &bm)
		bitmap_destroy(&bm)
		if !testing.expectf(t, uerr == .None, "upload %v", uerr) {continue}
		defer sprite_destroy(&sp)
		ox := int(math.floor(pen.x * scale.x + 0.5)) + snapshot.left
		oy := int(math.floor(pen.y * scale.y + 0.5)) + snapshot.top
		sx := (ox + (x0 + x1) / 2) / factor * factor
		sy := (oy + (y0 + y1) / 2) / factor * factor
		left, right, above, below := 0, 0, 0, 0
		for y in 0 ..< snapshot.height {
			for x in 0 ..< snapshot.width {
				if snapshot.pixels[y * snapshot.stride + 4 * x + 3] == 0 {continue}
				if ox + x < sx {left += 1} else {right += 1}
				if oy + y < sy {above += 1} else {below += 1}
			}
		}
		testing.expectf(t, left > 0 && right > 0 && above > 0 && below > 0,
			"x%d clipping must retain and exclude ink: %d %d %d %d", factor, left, right, above, below)
		clips := [?]metal.Rect {
			{f64(sx) / f64(factor), 0, LW, LH},
			{0, 0, f64(sx) / f64(factor), LH},
			{0, f64(sy) / f64(factor), LW, LH},
			{0, 0, LW, f64(sy) / f64(factor)},
		}
		clear := MTL.ClearColor{0.2, 0.4, 0.6, 1}
		for clip, i in clips {
			d := Draw{sprite = &sp, baseline = pen, clip = clip}
			img, rendered := render_one(t, &g, w, h, clear, d)
			if !rendered {continue}
			defer image_destroy(&img)
			draws := [1]Draw{d}
			bitmaps := [1]^Bitmap{&snapshot}
			model := cpu_model(clear, LW, LH, w, h, draws[:], bitmaps[:])
			defer delete(model)
			expect_matches_model(t, fmt.tprintf("clipped x%d case %d", factor, i), img, model, 2)
		}
	}
}

// Five stems at bytes 0, 2, 4, 6, 8.
@(private = "file")
STEMS :: "I I I I I"
@(private = "file")
STEM_BYTE :: [5]int{0, 2, 4, 6, 8}
@(private = "file")
STEM_SIZE :: 48.0

// Alpha at an absolute pen-relative pixel (x right, y down); zero outside the bitmap.
@(private = "file")
ink_px :: proc(bm: ^Bitmap, ax, ay: int) -> [4]u8 {
	x, y := ax - bm.left, ay - bm.top
	if x < 0 || y < 0 || x >= bm.width || y >= bm.height {
		return {}
	}
	o := y * bm.stride + 4 * x
	return {bm.pixels[o], bm.pixels[o + 1], bm.pixels[o + 2], bm.pixels[o + 3]}
}

// Absolute column ranges (inclusive) of ink separated by at least three empty columns.
@(private = "file")
ink_clusters :: proc(bm: ^Bitmap) -> [dynamic][2]int {
	out := make([dynamic][2]int)
	start, gap := -1, 0
	for x in 0 ..< bm.width {
		has := false
		for y in 0 ..< bm.height {
			if bm.pixels[y * bm.stride + 4 * x + 3] > 0 {
				has = true
				break
			}
		}
		if has {
			if start < 0 {
				start = x
			}
			gap = 0
		} else if start >= 0 {
			gap += 1
			if gap == 3 {
				append(&out, [2]int{start + bm.left, x - 2 + bm.left})
				start = -1
				gap = 0
			}
		}
	}
	if start >= 0 {
		append(&out, [2]int{start + bm.left, bm.width - 1 - gap + bm.left})
	}
	return out
}

@(private = "file")
ink_rows :: proc(bm: ^Bitmap, ax0, ax1: int) -> (y0, y1: int, ok: bool) {
	y0, y1 = max(int), min(int)
	for ay in bm.top ..< bm.top + bm.height {
		for ax in ax0 ..= ax1 {
			if ink_px(bm, ax, ay)[3] > 0 {
				y0 = min(y0, ay)
				y1 = max(y1, ay)
				ok = true
				break
			}
		}
	}
	return
}

// Alpha-weighted x centroid and summed coverage (alpha / 255) of a window.
@(private = "file")
ink_window :: proc(bm: ^Bitmap, ax0, ax1, ay0, ay1: int) -> (cx, coverage: f64) {
	sum, wx := 0.0, 0.0
	for ay in ay0 ..< ay1 {
		for ax in ax0 ..= ax1 {
			a := f64(ink_px(bm, ax, ay)[3])
			sum += a
			wx += a * f64(ax)
		}
	}
	if sum > 0 {
		cx = wx / sum
	}
	return cx, sum / 255
}

// Horizontal band owned by cluster `i`: halfway to the neighbors on both sides.
@(private = "file")
stem_band :: proc(cl: [][2]int, i: int) -> (lo, hi: int) {
	lo = cl[i].x - 12
	hi = cl[i].y + 12
	if i > 0 {
		lo = (cl[i - 1].y + cl[i].x) / 2 + 1
	}
	if i + 1 < len(cl) {
		hi = (cl[i].y + cl[i + 1].x) / 2
	}
	return
}

// Measured top-minus-bottom centroid shift of stem `i` of `em` relative to `up`, and the
// shift predicted by the design shear for the measured row separation.
@(private = "file")
stem_slant :: proc(em, up: ^Bitmap, cl: [][2]int, i: int, scale: [2]f64) -> (measured, predicted: f64, ok: bool) {
	lo, hi := stem_band(cl, i)
	ry0, ry1 := ink_rows(up, cl[i].x, cl[i].y) or_return
	rows := ry1 - ry0 + 1
	q := rows / 4
	if q < 1 {
		return 0, 0, false
	}
	top_e, _ := ink_window(em, lo, hi, ry0, ry0 + q)
	bot_e, _ := ink_window(em, lo, hi, ry1 - q + 1, ry1 + 1)
	top_u, _ := ink_window(up, lo, hi, ry0, ry0 + q)
	bot_u, _ := ink_window(up, lo, hi, ry1 - q + 1, ry1 + 1)
	measured = (top_e - bot_e) - (top_u - bot_u)
	sep := (f64(ry1) - f64(q - 1) / 2) - (f64(ry0) + f64(q - 1) / 2)
	predicted = DESIGN_SHEAR * sep * scale.x / scale.y
	return measured, predicted, true
}

// Added coverage of stem `i` and the coverage range expected from one extra strike displaced
// right by the design offset: d * sx device pixels per ink row (Core Graphics quantizes
// fractional horizontal glyph positions to integer pixel columns, so a non-integer d * sx
// can snap up to ceil(d * sx) columns).
@(private = "file")
stem_weight :: proc(em, up: ^Bitmap, cl: [][2]int, i: int, scale: [2]f64, size: f64) -> (added, expected, hi_expected: f64, ok: bool) {
	lo, hi := stem_band(cl, i)
	ry0, ry1 := ink_rows(up, cl[i].x, cl[i].y) or_return
	_, cov_e := ink_window(em, lo, hi, ry0 - 2, ry1 + 3)
	_, cov_u := ink_window(up, lo, hi, ry0 - 2, ry1 + 3)
	added = cov_e - cov_u
	rows := f64(ry1 - ry0 + 1)
	dx := design_bold(size) * scale.x
	expected = dx * rows
	hi_expected = math.ceil(dx) * rows
	return added, expected, hi_expected, true
}

@(private = "file")
stem_runs :: proc() -> [2]Emphasis_Run {
	sb := STEM_BYTE
	return {{sb[1], sb[1] + 1, RED, {.Oblique}}, {sb[3], sb[3] + 1, RED, {.Oblique, .Bold}}}
}

@(private = "file")
Stems :: struct {
	line:  Line,
	plain: Bitmap,
	em:    Bitmap,
	cl:    [dynamic][2]int,
	scale: [2]f64,
}

@(private = "file")
stems_init :: proc(t: ^testing.T, s: ^Stems, scale: [2]f64, runs: []Emphasis_Run) -> bool {
	s.scale = scale
	if !et_line(t, &s.line, STEMS, STEM_SIZE) {
		return false
	}
	if err := rasterize(&s.plain, &s.line, RED, scale); !testing.expectf(t, err == .None, "plain: %v", err) {
		line_destroy(&s.line)
		return false
	}
	if err := rasterize_emphasized(&s.em, &s.line, RED, runs, scale); !testing.expectf(t, err == .None, "emphasized: %v", err) {
		bitmap_destroy(&s.plain)
		line_destroy(&s.line)
		return false
	}
	s.cl = ink_clusters(&s.plain)
	if !testing.expectf(t, len(s.cl) == 5, "expected five stems, found %d", len(s.cl)) {
		stems_destroy(s)
		return false
	}
	return true
}

@(private = "file")
stems_destroy :: proc(s: ^Stems) {
	delete(s.cl)
	bitmap_destroy(&s.em)
	bitmap_destroy(&s.plain)
	line_destroy(&s.line)
}

@(private = "file")
TEST_SCALES :: [3][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}

// ---------------------------------------------------------------------------------
// Angle, weight and neighbors

@(test)
emphasis_ink_slant :: proc(t: ^testing.T) {
	for scale in TEST_SCALES {
		runs := stem_runs()
		s: Stems
		if !stems_init(t, &s, scale, runs[:]) {continue}
		defer stems_destroy(&s)
		for i in ([?]int{1, 3}) {
			measured, predicted, ok := stem_slant(&s.em, &s.plain, s.cl[:], i, scale)
			testing.expectf(t, ok, "stem %d rows", i)
			testing.expectf(t, predicted > 4, "scale %v stem %d: predicted slant %.2f too small to test", scale, i, predicted)
			testing.expectf(
				t,
				abs(measured - predicted) <= 2,
				"slant centroid: scale %v stem %d measured %.2f predicted %.2f",
				scale,
				i,
				measured,
				predicted,
			)
		}
		// Upright stems keep zero slant.
		for i in ([?]int{0, 2, 4}) {
			measured, _, ok := stem_slant(&s.em, &s.plain, s.cl[:], i, scale)
			testing.expectf(t, ok && abs(measured) <= 0.25, "slant centroid: upright stem %d moved by %.2f", i, measured)
		}
	}
}

@(test)
emphasis_ink_weight :: proc(t: ^testing.T) {
	for scale in TEST_SCALES {
		runs := stem_runs()
		s: Stems
		if !stems_init(t, &s, scale, runs[:]) {continue}
		defer stems_destroy(&s)
		added, expected, hi_expected, ok := stem_weight(&s.em, &s.plain, s.cl[:], 3, scale, STEM_SIZE)
		testing.expect(t, ok)
		testing.expectf(
			t,
			expected > 8 && added >= 0.75 * expected && added <= 1.25 * hi_expected,
			"weight coverage: scale %v bold stem added %.2f expected %.2f..%.2f",
			scale,
			added,
			expected,
			hi_expected,
		)
		// Oblique alone does not add weight (area is conserved by a shear).
		added1, _, _, ok1 := stem_weight(&s.em, &s.plain, s.cl[:], 1, scale, STEM_SIZE)
		_, cov_up := ink_window(&s.plain, s.cl[1].x - 12, s.cl[1].y + 12, s.plain.top, s.plain.top + s.plain.height)
		testing.expectf(t, ok1 && abs(added1) <= 0.06 * cov_up, "weight coverage: oblique stem changed by %.2f of %.2f", added1, cov_up)
		// Opaque width of the bold stem increases on the middle row.
		ry0, ry1, _ := ink_rows(&s.plain, s.cl[3].x, s.cl[3].y)
		mid := (ry0 + ry1) / 2
		lo, hi := stem_band(s.cl[:], 3)
		w_up, w_em := 0, 0
		for ax in lo ..= hi {
			if ink_px(&s.plain, ax, mid)[3] >= 128 {w_up += 1}
		}
		// The bold-and-oblique stem is sheared; compare the unsheared bold-only rendering.
		bold_only := [1]Emphasis_Run{{STEM_BYTE[3], STEM_BYTE[3] + 1, RED, {.Bold}}}
		bm: Bitmap
		defer bitmap_destroy(&bm)
		testing.expect_value(t, rasterize_emphasized(&bm, &s.line, RED, bold_only[:], scale), Error.None)
		for ax in lo ..= hi {
			if ink_px(&bm, ax, mid)[3] >= 128 {w_em += 1}
		}
		testing.expectf(t, w_em > w_up, "weight coverage: opaque width %d not above upright %d", w_em, w_up)
	}
}

@(test)
emphasis_neighbor_unchanged :: proc(t: ^testing.T) {
	for scale in TEST_SCALES {
		runs := stem_runs()
		s: Stems
		if !stems_init(t, &s, scale, runs[:]) {continue}
		defer stems_destroy(&s)
		y_lo := min(s.plain.top, s.em.top)
		y_hi := max(s.plain.top + s.plain.height, s.em.top + s.em.height)
		for i in ([?]int{0, 2, 4}) {
			diff := 0
			for ay in y_lo ..< y_hi {
				for ax in s.cl[i].x - 1 ..= s.cl[i].y + 1 {
					if ink_px(&s.em, ax, ay) != ink_px(&s.plain, ax, ay) {
						diff += 1
					}
				}
			}
			testing.expectf(t, diff == 0, "neighbor pixels: scale %v upright stem %d has %d changed pixels", scale, i, diff)
		}
		// Styled stems really differ from their upright rendering.
		for i in ([?]int{1, 3}) {
			diff := 0
			for ay in y_lo ..< y_hi {
				for ax in s.cl[i].x - 4 ..= s.cl[i].y + 12 {
					if ink_px(&s.em, ax, ay) != ink_px(&s.plain, ax, ay) {
						diff += 1
					}
				}
			}
			testing.expectf(t, diff > 0, "neighbor pixels: styled stem %d identical to upright", i)
		}
		testing.expect(t, et_premultiplied(&s.em), "premultiplied")
		// Advances and shaping are those of the plain line: clusters stay put.
		em_clusters := ink_clusters(&s.em)
		defer delete(em_clusters)
		testing.expectf(t, len(em_clusters) == 5, "emphasized stems: %d clusters", len(em_clusters))
	}
}

// ---------------------------------------------------------------------------------
// Overhang against an independent oversized canvas

// Ink box (pen-relative, inclusive) of the original line drawn with `CT.LineDraw` once per
// offset under shear `k`, on a canvas much larger than any overhang.
@(private = "file")
reference_box :: proc(line: ^Line, scale: [2]f64, k: f64, offsets: []f64, snapshot: ^Bitmap = nil) -> (x0, y0, x1, y1: int, ok: bool) {
	margin := 200
	m := line.metrics
	w := int(m.advance * scale.x) + 2 * margin
	h := int((m.ascent + m.descent) * scale.y) + 2 * margin
	pixels := make([]byte, w * h * 4)
	defer delete(pixels)
	space := CG.ColorSpaceCreateDeviceRGB()
	if space == nil {
		return
	}
	defer CG.ColorSpaceRelease(space)
	ctx := CG.BitmapContextCreate(raw_data(pixels), uint(w), uint(h), 8, uint(w * 4), space, bitmap_info())
	if ctx == nil {
		return
	}
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	CG.ContextSetAllowsFontSmoothing(ctx, false)
	CG.ContextSetShouldSmoothFonts(ctx, false)
	CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
	CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	base := int(m.descent * scale.y) + margin // baseline height above the bottom
	CG.ContextTranslateCTM(ctx, CG.Float(margin), CG.Float(base))
	CG.ContextScaleCTM(ctx, CG.Float(scale.x), CG.Float(scale.y))
	CG.ContextSetRGBFillColor(ctx, 1, 0, 0, 1)
	for off in offsets {
		CG.ContextSaveGState(ctx)
		CG.ContextConcatCTM(ctx, CG.AffineTransform{1, 0, CG.Float(k), 1, CG.Float(off), 0})
		CG.ContextSetTextMatrix(ctx, CG.AffineTransform{1, 0, 0, 1, 0, 0})
		CG.ContextSetTextPosition(ctx, 0, 0)
		CT.LineDraw(line.ct_line, ctx)
		CG.ContextRestoreGState(ctx)
	}
	CG.ContextFlush(ctx)
	CG.ContextRelease(ctx)
	x0, y0, x1, y1 = max(int), max(int), min(int), min(int)
	pen_row := h - base
	if snapshot != nil {
		view := Bitmap{pixels = pixels, width = w, height = h, stride = 4*w, left = -margin, top = -pen_row}
		snapshot^ = ink_snapshot(&view)
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			if pixels[(y * w + x) * 4 + 3] > 0 {
				x0 = min(x0, x - margin)
				x1 = max(x1, x - margin)
				y0 = min(y0, y - pen_row)
				y1 = max(y1, y - pen_row)
				ok = true
			}
		}
	}
	return
}

@(test)
emphasis_overhang_matches_reference :: proc(t: ^testing.T) {
	texts := [?]string{"jgy", "Hello jgy fl", "Typography Qy", "日本語 jp"}
	for text in texts {
		line: Line
		if !et_line(t, &line, text, 30) {continue}
		defer line_destroy(&line)
		d := design_bold(line.size)
		cases := [?]struct {
			flags:   Emphasis_Flags,
			k:       f64,
			offsets: []f64,
		}{{{.Oblique}, DESIGN_SHEAR, {0}}, {{.Bold}, 0, {0, d}}, {{.Oblique, .Bold}, DESIGN_SHEAR, {0, d}}}
		for scale in TEST_SCALES {
			plain: Bitmap
			defer bitmap_destroy(&plain)
			testing.expect_value(t, rasterize(&plain, &line, RED, scale), Error.None)
			for c in cases {
				bm: Bitmap
				defer bitmap_destroy(&bm)
				runs := [1]Emphasis_Run{{0, len(line.text), RED, c.flags}}
				if !testing.expect_value(t, rasterize_emphasized(&bm, &line, RED, runs[:], scale), Error.None) {continue}
				rx0, ry0, rx1, ry1, rok := reference_box(&line, scale, c.k, c.offsets)
				testing.expect(t, rok, "reference has ink")
				// Actual ink box of the bitmap.
				bx0, by0, bx1, by1 := max(int), max(int), min(int), min(int)
				for y in 0 ..< bm.height {
					for x in 0 ..< bm.width {
						if bm.pixels[y * bm.stride + 4 * x + 3] > 0 {
							bx0 = min(bx0, x + bm.left)
							bx1 = max(bx1, x + bm.left)
							by0 = min(by0, y + bm.top)
							by1 = max(by1, y + bm.top)
						}
					}
				}
				testing.expectf(
					t,
					abs(bx0 - rx0) <= 1 && abs(bx1 - rx1) <= 1 && abs(by0 - ry0) <= 1 && abs(by1 - ry1) <= 1,
					"%q flags %v scale %v: ink box (%d,%d)-(%d,%d) vs reference (%d,%d)-(%d,%d)",
					text,
					c.flags,
					scale,
					bx0,
					by0,
					bx1,
					by1,
					rx0,
					ry0,
					rx1,
					ry1,
				)
				// Clear outer padding on every side: nothing is clipped.
				edge := 0
				for x in 0 ..< bm.width {
					edge += int(bm.pixels[x * 4 + 3]) + int(bm.pixels[(bm.height - 1) * bm.stride + x * 4 + 3])
				}
				for y in 0 ..< bm.height {
					edge += int(bm.pixels[y * bm.stride + 3]) + int(bm.pixels[y * bm.stride + (bm.width - 1) * 4 + 3])
				}
				testing.expectf(t, edge == 0, "%q flags %v scale %v: ink touches the bitmap edge", text, c.flags, scale)
				// Box grows only outward, horizontally.
				testing.expect(t, bm.left <= plain.left && bm.left + bm.width >= plain.left + plain.width, "padding is outward")
			}
		}
	}
}

// ---------------------------------------------------------------------------------
// Alpha

@(private = "file")
max_alpha :: proc(bm: ^Bitmap, ax0, ax1: int) -> int {
	best := 0
	for ay in bm.top ..< bm.top + bm.height {
		for ax in ax0 ..= ax1 {
			best = max(best, int(ink_px(bm, ax, ay)[3]))
		}
	}
	return best
}

@(test)
emphasis_alpha_rules :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "I I I", 48) {return}
	defer line_destroy(&line)
	plain: Bitmap
	defer bitmap_destroy(&plain)
	testing.expect_value(t, rasterize(&plain, &line, RED, {2, 2}), Error.None)
	cl := ink_clusters(&plain)
	defer delete(cl)
	if !testing.expect_value(t, len(cl), 3) {return}
	lo, hi := stem_band(cl[:], 1)

	// Common half alpha: one rounded multiplier, so a solid bold stem is not doubled.
	half := [4]f32{1, 0, 0, 0.5}
	runs := []Emphasis_Run{{2, 3, half, {.Bold}}}
	bm: Bitmap
	defer bitmap_destroy(&bm)
	testing.expect_value(t, rasterize_emphasized(&bm, &line, half, runs, {2, 2}), Error.None)
	a := max_alpha(&bm, lo, hi)
	testing.expectf(t, a >= 126 && a <= 130, "common half alpha: solid bold stem alpha %d", a)
	testing.expect(t, et_premultiplied(&bm), "common alpha premultiplied")

	// Varying alpha: bold strikes compose to the requested opacity on a solid stem.
	var_bm: Bitmap
	defer bitmap_destroy(&var_bm)
	vruns := []Emphasis_Run{{2, 3, half, {.Bold}}}
	testing.expect_value(t, rasterize_emphasized(&var_bm, &line, {0, 0, 1, 1}, vruns, {2, 2}), Error.None)
	mid := max_alpha(&var_bm, lo, hi)
	outer := max_alpha(&var_bm, cl[0].x - 1, cl[0].y + 1)
	testing.expectf(t, mid >= 124 && mid <= 131, "varying alpha: bold stem alpha %d (want 128 +- 4)", mid)
	testing.expectf(t, outer == 255, "varying alpha: opaque neighbor alpha %d", outer)
	testing.expect(t, et_premultiplied(&var_bm), "varying alpha premultiplied")
	// Premultiplied channel check on the half-opacity red stem: R == A, G == B == 0.
	ry0, ry1, _ := ink_rows(&plain, cl[1].x, cl[1].y)
	p := ink_px(&var_bm, (cl[1].x + cl[1].y) / 2, (ry0 + ry1) / 2)
	testing.expectf(t, abs(int(p[2]) - int(p[3])) <= 1 && p[1] == 0 && p[0] == 0, "premultiplied red: %v", p)

	// Zero default with one visible record: only that stem has ink.
	only := []Emphasis_Run{{2, 3, RED, {.Oblique}}}
	hidden: Bitmap
	defer bitmap_destroy(&hidden)
	testing.expect_value(t, rasterize_emphasized(&hidden, &line, {0, 0, 0, 0}, only, {2, 2}), Error.None)
	hc := ink_clusters(&hidden)
	defer delete(hc)
	testing.expectf(t, len(hc) == 1, "transparent default: %d clusters", len(hc))

	// A transparent override suppresses its own ink and equals the color-only rendering.
	clear_run := []Emphasis_Run{{2, 3, {0, 0, 0, 0}, {.Oblique, .Bold}}}
	sup, ref: Bitmap
	defer bitmap_destroy(&sup)
	defer bitmap_destroy(&ref)
	testing.expect_value(t, rasterize_emphasized(&sup, &line, RED, clear_run, {2, 2}), Error.None)
	testing.expect_value(t, rasterize_styled(&ref, &line, RED, []Color_Run{{2, 3, {0, 0, 0, 0}}}, {2, 2}), Error.None)
	testing.expect(t, et_same(&sup, &ref), "transparent override equals rasterize_styled")

	// Intrinsic multicolor glyphs keep their colors under bold.
	emoji: Line
	if et_line(t, &emoji, "😀", 48) {
		defer line_destroy(&emoji)
		for flags in ([?]Emphasis_Flags{{.Bold}, {.Oblique}, {.Bold, .Oblique}}) {
			tint := RED
			if .Oblique in flags {tint[3] = 0.5}
			eb: Bitmap
			defer bitmap_destroy(&eb)
			runs_e := []Emphasis_Run{{0, len(emoji.text), tint, flags}}
			testing.expect_value(t, rasterize_emphasized(&eb, &emoji, tint, runs_e, {1, 1}), Error.None)
			testing.expect(t, et_premultiplied(&eb), "emoji premultiplied")
			colored := false
			for y in 0 ..< eb.height {
				for x in 0 ..< eb.width {
					o := y * eb.stride + 4 * x
					if eb.pixels[o + 1] > 0 && eb.pixels[o] != eb.pixels[o + 2] {
						colored = true
					}
				}
			}
			testing.expect(t, colored, "emoji keeps native colors")
			peak := max_alpha(&eb, eb.left, eb.left + eb.width - 1)
			testing.expect(t, abs(int(peak) - int(tint[3]*255 + 0.5)) <= 2, "emoji opacity")
		}
	}
}

// ---------------------------------------------------------------------------------
// Real offscreen Metal readback

@(private = "file")
render_one :: proc(t: ^testing.T, g: ^Gpu, w, h: int, clear: MTL.ClearColor, d: Draw) -> (img: Image, ok: bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return
	}
	defer tex->release()
	stride := align_up_test(4 * w, 256)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer") {
		return
	}
	defer buffer->release()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	enc_ok, enc_err := metal.encode_quads(&g.renderer, cmd, rpd, LW, LH, nil, clear)
	if !testing.expectf(t, enc_ok, "encode_quads: %s", enc_err) {
		return
	}
	draws := [1]Draw{d}
	if err := encode(&g.painter, cmd, tex, {LW, LH}, draws[:]); !testing.expectf(t, err == .None, "encode: %v", err) {
		return
	}
	return blit_and_read(t, cmd, tex, buffer, w, h, stride)
}

@(test)
emphasis_gpu_readback :: proc(t: ^testing.T) {
	emphasis_stem_readback(t, {.Bold})
	emphasis_stem_readback(t, {.Bold, .Oblique})
}

@(private = "file")
emphasis_stem_readback :: proc(t: ^testing.T, weight: Emphasis_Flags) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)
	pen := [2]f64{20.25, 52.5}
	for factor in ([?]int{1, 2}) {
		w, h := int(LW) * factor, int(LH) * factor
		scale, sok := scale_for_target(LW, LH, w, h)
		testing.expect(t, sok)
		line: Line
		if !et_line(t, &line, STEMS, STEM_SIZE) {continue}
		runs := stem_runs()
		runs[1].flags = weight
		plain, em: Bitmap
		perr := rasterize(&plain, &line, RED, scale)
		eerr := rasterize_emphasized(&em, &line, RED, runs[:], scale)
		line_destroy(&line) // the bitmaps are independent of the line
		if !testing.expectf(t, perr == .None && eerr == .None, "rasterize %v %v", perr, eerr) {
			bitmap_destroy(&plain)
			bitmap_destroy(&em)
			continue
		}
		defer bitmap_destroy(&plain)
		defer bitmap_destroy(&em)
		sp_plain, sp_em: Sprite
		if err := upload(&sp_plain, &g.painter, &plain); !testing.expectf(t, err == .None, "upload plain %v", err) {continue}
		defer sprite_destroy(&sp_plain)
		if err := upload(&sp_em, &g.painter, &em); !testing.expectf(t, err == .None, "upload emphasized %v", err) {continue}
		defer sprite_destroy(&sp_em)
		ref_p, ref_e := ink_snapshot(&plain), ink_snapshot(&em)
		defer delete(ref_p.pixels)
		defer delete(ref_e.pixels)
		bitmap_destroy(&plain)
		bitmap_destroy(&em)


		ox := int(math.floor(pen.x * scale.x + 0.5))
		oy := int(math.floor(pen.y * scale.y + 0.5))
		clears := [?]MTL.ClearColor{{0, 0, 0, 0}, {0.2, 0.4, 0.6, 1}}
		for clear, ci in clears {
			img_p, ok_p := render_one(t, &g, w, h, clear, Draw{sprite = &sp_plain, baseline = pen, clip = FULL_CLIP})
			if !ok_p {continue}
			defer image_destroy(&img_p)
			img_e, ok_e := render_one(t, &g, w, h, clear, Draw{sprite = &sp_em, baseline = pen, clip = FULL_CLIP})
			if !ok_e {continue}
			defer image_destroy(&img_e)
			// Every channel against independently placed premultiplied source-over.
			bms_p := [1]^Bitmap{&ref_p}
			bms_e := [1]^Bitmap{&ref_e}
			dp := [1]Draw{{sprite = &sp_plain, baseline = pen, clip = FULL_CLIP}}
			de := [1]Draw{{sprite = &sp_em, baseline = pen, clip = FULL_CLIP}}
			mp := cpu_model(clear, LW, LH, w, h, dp[:], bms_p[:])
			defer delete(mp)
			me := cpu_model(clear, LW, LH, w, h, de[:], bms_e[:])
			defer delete(me)
			expect_matches_model(t, fmt.tprintf("plain x%d", factor), img_p, mp, 2)
			expect_matches_model(t, fmt.tprintf("emphasized x%d", factor), img_e, me, 2)
			if ci != 0 {continue}

			// On the transparent clear the readback alpha is the bitmap alpha: repeat the
			// angle, weight, neighbor and padding checks on the actual GPU output.
			vp := Bitmap{pixels = img_p.pixels, stride = w * 4, width = w, height = h, left = -ox, top = -oy}
			ve := Bitmap{pixels = img_e.pixels, stride = w * 4, width = w, height = h, left = -ox, top = -oy}
			cl := ink_clusters(&vp)
			defer delete(cl)
			if !testing.expectf(t, len(cl) == 5, "x%d readback stems: %d", factor, len(cl)) {continue}
			for i in ([?]int{1, 3}) {
				measured, predicted, ok := stem_slant(&ve, &vp, cl[:], i, scale)
				if i == 3 && .Oblique not_in weight {
					testing.expectf(t, ok && abs(measured) <= 0.25, "gpu x%d bold-only stem slanted by %.2f", factor, measured)
					continue
				}
				testing.expectf(t, ok && predicted > 4 && abs(measured - predicted) <= 2.5, "gpu x%d slant centroid stem %d: %.2f vs %.2f", factor, i, measured, predicted)
			}
			added, expected, hi_expected, wok := stem_weight(&ve, &vp, cl[:], 3, scale, STEM_SIZE)
			testing.expectf(t, wok && added >= 0.7 * expected && added <= 1.3 * hi_expected, "gpu x%d weight coverage %.2f vs %.2f..%.2f", factor, added, expected, hi_expected)
			for i in ([?]int{0, 2, 4}) {
				diff := 0
				for ay in -oy ..< h - oy {
					for ax in cl[i].x - 1 ..= cl[i].y + 1 {
						a, b := ink_px(&ve, ax, ay), ink_px(&vp, ax, ay)
						for c in 0 ..< 4 {
							if abs(int(a[c]) - int(b[c])) > 2 {
								diff += 1
								break
							}
						}
					}
				}
				testing.expectf(t, diff == 0, "gpu x%d neighbor pixels: upright stem %d has %d changed pixels", factor, i, diff)
			}
			// The emphasized sprite is padded, not trimmed: its box is no smaller than plain.
			testing.expect(t, ref_e.width >= ref_p.width && ref_e.left <= ref_p.left, "padded sprite box")
		}
	}
}

// Two well-separated stems keep the masks independent of the span walker.
// Compare every BGRA byte, including edges reached by only one strike.
@(test)
emphasis_alpha_masks :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "I     I", 48) {return}
	defer line_destroy(&line)
	for scale in ([?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}) {
		for slanted in ([?]bool{false, true}) {
			flags := Emphasis_Flags{.Bold}
			if slanted {flags += {.Oblique}}
			k := DESIGN_SHEAR if slanted else 0.0
			masks: [2]Bitmap
			defer delete(masks[0].pixels)
			defer delete(masks[1].pixels)
			for off, i in ([2]f64{0, design_bold(48)}) {
				_, _, _, _, ok := reference_box(&line, scale, k, []f64{off}, &masks[i])
				if !testing.expect(t, ok, "independent strike missing") {return}
			}
			for common in ([?]bool{true, false}) {
				left := [4]f32{1, 0, 0, 0.5}
				right := [4]f32{0, 0, 1, 0.5 if common else 0.75}
				bm: Bitmap
				defer bitmap_destroy(&bm)
				runs := []Emphasis_Run{{0, 1, left, flags}, {6, 7, right, flags}}
				if !testing.expect_value(t, rasterize_emphasized(&bm, &line, left, runs, scale), Error.None) {continue}
				split := int(line.metrics.advance * scale.x / 2)
				overlap, fringe: [2]int
				worst := 0
				for y in bm.top ..< bm.top + bm.height {
					for x in bm.left ..< bm.left + bm.width {
						u := f64(ink_px(&masks[0], x, y)[3]) / 255
						v := f64(ink_px(&masks[1], x, y)[3]) / 255
						side := int(x >= split)
						if u == 1 && v == 1 {overlap[side] += 1}
						if (u == 0) != (v == 0) {fringe[side] += 1}
						a := f64(left[3] if side == 0 else right[3])
						p := 1 - math.sqrt(1 - a)
						cov := a * (1 - (1-u)*(1-v)) if common else 1 - (1-p*u)*(1-p*v)
						expected := int(math.round(255 * cov))
						for byte_value, c in ink_px(&bm, x, y) {
							want := expected if c == 3 || c == 2 - 2*side else 0
							worst = max(worst, abs(int(byte_value) - want))
						}
					}
				}
				for side in 0 ..< 2 {
					testing.expect(t, overlap[side] > 0 && fringe[side] > 0, "missing overlap or fringe")
				}
				testing.expectf(t, worst <= 2, "%v shear %v common %v: largest channel error %d", scale, k, common, worst)
			}
		}
	}
}

@(test)
emphasis_ink_edges :: proc(t: ^testing.T) {
	for scale in TEST_SCALES {
		s: Stems
		sb := STEM_BYTE
		runs := []Emphasis_Run{{sb[0], sb[0]+1, RED, {.Bold}}, {sb[4], sb[4]+1, RED, {.Oblique}}}
		if !stems_init(t, &s, scale, runs) {continue}
		defer stems_destroy(&s)
		slope, _, valid := stem_slant(&s.em, &s.plain, s.cl[:], 0, scale)
		testing.expect(t, valid && abs(slope) <= 0.25, "bold-only first stem stays vertical")
		added, expected, upper, ok := stem_weight(&s.em, &s.plain, s.cl[:], 0, scale, STEM_SIZE)
		testing.expect(t, ok && added >= 0.7*expected && added <= 1.3*upper, "bold-only weight")
		measured, predicted, visible := stem_slant(&s.em, &s.plain, s.cl[:], 4, scale)
		testing.expect(t, visible && predicted > 4 && abs(measured-predicted) <= 2, "last stem slants")
		diff := 0
		for y in s.plain.top ..< s.plain.top+s.plain.height {
			for x in s.cl[1].x-1 ..= s.cl[1].y+1 {
				if ink_px(&s.em, x, y) != ink_px(&s.plain, x, y) {diff += 1}
			}
		}
		testing.expect_value(t, diff, 0)
	}
}

@(test)
emphasis_transparent_neighbor :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "TI", 64) {return}
	defer line_destroy(&line)
	if !testing.expect_value(t, len(line.stops), 3) {return}
	for scale in TEST_SCALES {
		ref, got: Bitmap
		defer bitmap_destroy(&ref)
		defer bitmap_destroy(&got)
		runs := []Emphasis_Run{{0, 1, RED, {.Oblique, .Bold}}, {1, 2, {}, {.Bold}}}
		testing.expect_value(t, rasterize_emphasized(&ref, &line, {}, runs[:1], scale), Error.None)
		testing.expect_value(t, rasterize_emphasized(&got, &line, RED, runs, scale), Error.None)
		testing.expect(t, et_same(&ref, &got), "transparent override must not erase neighboring ink")
		boundary := int(math.ceil(line.stops[1].primary * scale.x))
		testing.expect(t, max_alpha(&got, boundary, got.left+got.width-1) > 0, "ink crosses caret")
	}
}
