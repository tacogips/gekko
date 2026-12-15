#+build darwin
#+test
package gekko_scene_paint

// Real composed-pixel evidence. Every image is read back from a completed GPU capture (or a
// fixture frame drawn through the same compositor). Masks are computed here from the clip
// edges and pixel centers, independently of production. See c2_support_test.odin for the
// evidence files.

import "core:fmt"
import "core:testing"
import ui "../ui"

PX_VP :: ui.Rect{0, 0, 64, 32}
PX_FILLS := [2]C2_Fill{
	{{4, 4, 40, 20}, {0.9, 0.2, 0.2, 0.6}},
	{{20, 10, 40, 18}, {0.2, 0.9, 0.3, 0.5}},
}
PX_CLEAR :: ui.Color{0.1, 0.1, 0.2, 1}
PX_WIDE :: ui.Rect{0, 0, 64, 32}
// x in [6.25, 26.75), y in [4, 18): cuts through the glyphs of "Gekko".
PX_CLIP_A :: ui.Rect{6.25, 4, 20.5, 14}
// x in [34.5, 54.5), y in [14.25, 28.75): cuts the second kanji.
PX_CLIP_B :: ui.Rect{34.5, 14.25, 20, 14.5}
PX_TINT_A :: ui.Color{1, 0.9, 0.1, 1}
PX_TINT_B :: ui.Color{0.1, 0.9, 1, 1}

px_label_a :: proc(clip: ui.Rect) -> Label {
	return Label{text = "Gekko", size_pt = 14, tint = PX_TINT_A, baseline = {6, 16}, clip = clip}
}

px_label_b :: proc(clip: ui.Rect) -> Label {
	return Label{text = "東京", size_pt = 14, tint = PX_TINT_B, baseline = {34, 26}, clip = clip}
}

// Straight source-over onto a premultiplied destination.
px_over :: proc(dst: [4]f64, src: ui.Color) -> [4]f64 {
	a := f64(src[3])
	return {
		f64(src[0]) * a + dst[0] * (1 - a),
		f64(src[1]) * a + dst[1] * (1 - a),
		f64(src[2]) * a + dst[2] * (1 - a),
		a + dst[3] * (1 - a),
	}
}

px_premul :: proc(c: ui.Color) -> [4]f64 {
	a := f64(c[3])
	return {f64(c[0]) * a, f64(c[1]) * a, f64(c[2]) * a, a}
}

// Expected RGBA bytes of a premultiplied float color.
px_bytes :: proc(c: [4]f64) -> [4]int {
	return {c2_byte(c[0]), c2_byte(c[1]), c2_byte(c[2]), c2_byte(c[3])}
}

// The pixel in the mask where `on` moved furthest from `off`.
px_peak :: proc(off, on: Image, m: C2_Mask) -> (px, py: int, found: bool) {
	best := 0
	for y in 0 ..< off.h {
		for x in 0 ..< off.w {
			if !c2_in_mask(m, x, y) {
				continue
			}
			a, b := pixel_at(off, x, y), pixel_at(on, x, y)
			d := abs(a[0] - b[0]) + abs(a[1] - b[1]) + abs(a[2] - b[2])
			if d > best {
				best = d
				px, py, found = x, y, true
			}
		}
	}
	return
}

// Premultiplied text over a background is bg + coverage * (tint - bg) per channel. The
// strongest channel gives the coverage, the others must follow within a few bytes.
px_tint_dominance :: proc(t: ^testing.T, what: string, bg, on: [4]int, tint: ui.Color) {
	target := [3]int{c2_byte(f64(tint[0])), c2_byte(f64(tint[1])), c2_byte(f64(tint[2]))}
	k, kd := 0, 0
	for c in 0 ..< 3 {
		if d := abs(target[c] - bg[c]); d > kd {
			k, kd = c, d
		}
	}
	if !testing.expectf(t, kd > 40, "%s: tint is too close to the background", what) {
		return
	}
	cov := f64(on[k] - bg[k]) / f64(target[k] - bg[k])
	testing.expectf(t, cov > 0.2 && cov < 1.02, "%s: coverage %v at the peak pixel (bg %v on %v)", what, cov, bg, on)
	for c in 0 ..< 3 {
		want := f64(bg[c]) + cov * f64(target[c] - bg[c])
		testing.expectf(t, abs(want - f64(on[c])) <= 3.5, "%s: channel %d is %d, tint blend predicts %v (bg %v tint %v)", what, c, on[c], want, bg, target)
	}
	testing.expectf(t, on[3] == 255, "%s: alpha %d over an opaque clear", what, on[3])
}

px_pairs :: proc(t: ^testing.T, scale: f64, tag: string) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	w, h := int(64 * scale), int(32 * scale)

	la := [1]Label{px_label_a(PX_CLIP_A)}
	lb := [1]Label{px_label_b(PX_CLIP_B)}
	lab := [2]Label{px_label_a(PX_CLIP_A), px_label_b(PX_CLIP_B)}
	wide := [1]Label{px_label_a(PX_WIDE)}

	off, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, nil))
	if !ok {return}
	defer image_destroy(&off)
	if !testing.expect_value(t, off.w, w) || !testing.expect_value(t, off.h, h) {return}
	a_only, ok_a := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, la[:]))
	if !ok_a {return}
	defer image_destroy(&a_only)
	b_only, ok_b := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, lb[:]))
	if !ok_b {return}
	defer image_destroy(&b_only)
	both, ok_ab := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, lab[:]))
	if !ok_ab {return}
	defer image_destroy(&both)
	wide_a, ok_w := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, wide[:]))
	if !ok_w {return}
	defer image_destroy(&wide_a)

	ma := c2_mask(PX_CLIP_A, scale, w, h)
	mb := c2_mask(PX_CLIP_B, scale, w, h)

	// Label A alone: only its mask changes, and it does change.
	d := c2_diff(off, a_only, {ma})
	testing.expectf(t, d.out_mask == 0, "[%s] label A changed %d pixels outside its mask", tag, d.out_mask)
	testing.expectf(t, d.in_mask > 0, "[%s] label A left its mask untouched", tag)
	// Label B alone.
	d = c2_diff(off, b_only, {mb})
	testing.expectf(t, d.out_mask == 0, "[%s] label B changed %d pixels outside its mask", tag, d.out_mask)
	testing.expectf(t, d.in_mask > 0, "[%s] label B left its mask untouched", tag)
	// Both on: every channel outside the union is exactly the labels-off image.
	d = c2_diff(off, both, {ma, mb})
	testing.expectf(t, d.out_mask == 0, "[%s] both labels changed %d pixels outside the masks", tag, d.out_mask)
	testing.expectf(t, c2_diff_in(off, both, ma) > 0, "[%s] no change inside mask A with both labels", tag)
	testing.expectf(t, c2_diff_in(off, both, mb) > 0, "[%s] no change inside mask B with both labels", tag)
	// Pairing is independent: the second label does not disturb the first.
	d = c2_diff(a_only, both, {mb})
	testing.expectf(t, d.out_mask == 0, "[%s] adding label B changed %d pixels outside mask B", tag, d.out_mask)
	d = c2_diff(b_only, both, {ma})
	testing.expectf(t, d.out_mask == 0, "[%s] adding label A changed %d pixels outside mask A", tag, d.out_mask)

	// A wider control shows ink the narrow clip removed, and agrees with it inside the mask.
	dw := c2_diff(off, wide_a, {ma})
	testing.expectf(t, dw.out_mask > 0, "[%s] the wide control shows no clipped-away ink", tag)
	testing.expectf(t, c2_diff_in(wide_a, a_only, ma) == 0, "[%s] clipping altered pixels inside the clip", tag)
	dn := c2_diff(wide_a, a_only, {ma})
	testing.expectf(t, dn.out_mask > 0, "[%s] narrow and wide clips look the same", tag)

	// Opaque clear: every pixel of the composite is opaque.
	for i := 3; i < len(both.data); i += 4 {
		if both.data[i] != 255 {
			testing.expectf(t, false, "[%s] alpha %d at byte %d over an opaque clear", tag, both.data[i], i)
			break
		}
	}

	// Tint dominance and alpha at the strongest ink pixel of each label.
	if ax, ay, found := px_peak(off, both, ma); testing.expect(t, found, "no peak ink in mask A") {
		px_tint_dominance(t, "label A", pixel_at(off, ax, ay), pixel_at(both, ax, ay), PX_TINT_A)
	}
	if bx, by, found := px_peak(off, both, mb); testing.expect(t, found, "no peak ink in mask B") {
		px_tint_dominance(t, "label B", pixel_at(off, bx, by), pixel_at(both, bx, by), PX_TINT_B)
	}

	samples := [?]C2_Sample{{0, 0}, {w - 1, h - 1}, {int(8 * scale), int(6 * scale)}, {int(30 * scale), int(15 * scale)}}
	c2_evidence(t, "pixels_labels_pairs", tag, scale, "off", off, "both", both, {ma, mb}, samples[:], "labels off vs both labels; outside the center masks every channel is identical")
	c2_evidence(t, "pixels_labels_pairs", fmt.tprintf("%s-a", tag), scale, "off", off, "a_only", a_only, {ma}, samples[:], "label A alone")
	c2_evidence(t, "pixels_labels_pairs", fmt.tprintf("%s-b", tag), scale, "off", off, "b_only", b_only, {mb}, samples[:], "label B alone")
	c2_evidence(t, "pixels_labels_pairs", fmt.tprintf("%s-wide", tag), scale, "narrow", a_only, "wide", wide_a, {ma}, samples[:], "narrow clip vs wide control: equal inside mask A, ink outside")
}

@(test)
pixels_labels_pairs_1x :: proc(t: ^testing.T) {
	px_pairs(t, 1, "1x")
}

@(test)
pixels_labels_pairs_2x :: proc(t: ^testing.T) {
	px_pairs(t, 2, "2x")
}

// Fills first, labels in slice order: reversing two overlapping labels changes only pixels
// where both have ink.
@(test)
pixels_label_order :: proc(t: ^testing.T) {
	vp := ui.Rect{0, 0, 96, 40}
	e: C2_Env
	if !c2_env_init(t, &e, vp, nil) {return}
	defer c2_env_destroy(&e)
	clear := ui.Color{0, 0, 0, 1}
	wide := ui.Rect{0, 0, 96, 40}
	p := Label{text = "MMMMM", size_pt = 22, tint = {1, 0.1, 0.1, 1}, baseline = {4, 30}, clip = wide}
	q := Label{text = "東京日本", size_pt = 22, tint = {0.1, 1, 0.1, 1}, baseline = {4, 30}, clip = wide}
	scene := proc(e: ^C2_Env, labels: []Label, clear: ui.Color) -> Scene {
		return c2_scene(e, c2_next(e), 96, 40, 1, clear, labels)
	}
	none, ok0 := c2_cap(t, &e, scene(&e, nil, clear))
	if !ok0 {return}
	defer image_destroy(&none)
	lp := [1]Label{p}
	lq := [1]Label{q}
	pi, ok1 := c2_cap(t, &e, scene(&e, lp[:], clear))
	if !ok1 {return}
	defer image_destroy(&pi)
	qi, ok2 := c2_cap(t, &e, scene(&e, lq[:], clear))
	if !ok2 {return}
	defer image_destroy(&qi)
	pq := [2]Label{p, q}
	qp := [2]Label{q, p}
	a, ok3 := c2_cap(t, &e, scene(&e, pq[:], clear))
	if !ok3 {return}
	defer image_destroy(&a)
	b, ok4 := c2_cap(t, &e, scene(&e, qp[:], clear))
	if !ok4 {return}
	defer image_destroy(&b)

	overlap, differ, outside := 0, 0, 0
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			both_ink := c2_px_differs(none, pi, x, y) && c2_px_differs(none, qi, x, y)
			if both_ink {
				overlap += 1
			}
			if c2_px_differs(a, b, x, y) {
				differ += 1
				if !both_ink {
					outside += 1
				}
			}
		}
	}
	testing.expect(t, overlap > 0, "the two labels have no overlapping ink; the fixture proves nothing")
	testing.expectf(t, differ > 0, "reversing label order changed nothing (%d overlap pixels)", overlap)
	testing.expectf(t, outside == 0, "%d pixels changed with label order outside the ink overlap", outside)
	// Absolute order: the later label is drawn on top. A swap of draw order is symmetric for the
	// pairwise comparison above, so only an absolute check detects it. Where the later label's solo
	// pixel is fully covered (a saturated channel: both tints peak at 1.0) and the earlier label also
	// has ink, source-over leaves exactly the later label's solo pixel. Fully covered pixels do not
	// depend on blended edge coverage, so this is exact rather than a majority vote.
	opaque := proc(img: Image, x, y: int) -> bool {
		px := pixel_at(img, x, y)
		return px[3] == 255 && max(px[0], px[1], px[2]) >= 253
	}
	checked, violated := 0, 0
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			if !(c2_px_differs(none, pi, x, y) && c2_px_differs(none, qi, x, y)) {continue}
			if opaque(qi, x, y) {
				checked += 1
				if !c2_near(pixel_at(a, x, y), pixel_at(qi, x, y), 3) {violated += 1}
			}
			if opaque(pi, x, y) {
				checked += 1
				if !c2_near(pixel_at(b, x, y), pixel_at(pi, x, y), 3) {violated += 1}
			}
		}
	}
	testing.expect(t, checked > 0, "no fully covered pixel overlaps the other label; the order check proves nothing")
	testing.expectf(t, violated == 0, "%d of %d fully covered overlap pixels are not the later label's pixel", violated, checked)
	ma := c2_mask(wide, 1, a.w, a.h)
	c2_evidence(t, "pixels_label_order", "pq-vs-qp", 1, "p_then_q", a, "q_then_p", b, {ma}, nil, "labels reversed; differences confined to ink overlap")
}

@(test)
pixels_clear_and_fills :: proc(t: ^testing.T) {
	for scale in ([?]f64{1, 2}) {
		e: C2_Env
		if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
		w, h := int(64 * scale), int(32 * scale)
		img, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, scale, PX_CLEAR, nil))
		if !ok {
			c2_env_destroy(&e)
			return
		}
		clr := px_premul(PX_CLEAR)
		f1 := px_over(clr, PX_FILLS[0].c)
		f2 := px_over(clr, PX_FILLS[1].c)
		f12 := px_over(f1, PX_FILLS[1].c)
		at :: proc(scale: f64, lx, ly: f64) -> (int, int) {
			return int(lx * scale), int(ly * scale)
		}
		x, y := at(scale, 63, 31)
		testing.expectf(t, c2_near(pixel_at(img, x, y), px_bytes(clr)), "clear sample at %d,%d: %v want %v", x, y, pixel_at(img, x, y), px_bytes(clr))
		x, y = at(scale, 8, 6)
		testing.expectf(t, c2_near(pixel_at(img, x, y), px_bytes(f1)), "fill 1 sample: %v want %v", pixel_at(img, x, y), px_bytes(f1))
		x, y = at(scale, 50, 26)
		testing.expectf(t, c2_near(pixel_at(img, x, y), px_bytes(f2)), "fill 2 sample: %v want %v", pixel_at(img, x, y), px_bytes(f2))
		x, y = at(scale, 30, 15)
		testing.expectf(t, c2_near(pixel_at(img, x, y), px_bytes(f12), 2), "overlap sample: %v want %v", pixel_at(img, x, y), px_bytes(f12))

		// Reversing the two translucent fills changes exactly the overlap rectangle.
		rev := [2]C2_Fill{PX_FILLS[1], PX_FILLS[0]}
		e2: C2_Env
		if c2_env_init(t, &e2, PX_VP, rev[:]) {
			img2, ok2 := c2_cap(t, &e2, c2_scene(&e2, c2_next(&e2), 64, 32, scale, PX_CLEAR, nil))
			if ok2 {
				overlap := c2_mask(ui.Rect{20, 10, 24, 14}, scale, w, h)
				d := c2_diff(img, img2, {overlap})
				testing.expectf(t, d.out_mask == 0, "fill order changed %d pixels outside the overlap", d.out_mask)
				testing.expect(t, d.in_mask > 0, "fill order did not change the overlap")
				r12 := px_over(px_over(clr, PX_FILLS[1].c), PX_FILLS[0].c)
				x, y = at(scale, 30, 15)
				testing.expectf(t, c2_near(pixel_at(img2, x, y), px_bytes(r12), 2), "reversed overlap sample: %v want %v", pixel_at(img2, x, y), px_bytes(r12))
				samples := [?]C2_Sample{{x, y}}
				c2_evidence(t, "pixels_clear_and_fills", scale == 1 ? "1x-fill-order" : "2x-fill-order", scale, "f1_f2", img, "f2_f1", img2, {overlap}, samples[:], "fill order reversed")
				image_destroy(&img2)
			}
			c2_env_destroy(&e2)
		}
		image_destroy(&img)
		c2_env_destroy(&e)
	}

	// Row orientation, dimensions, stride and format: a red patch at the top-left corner.
	patch := [1]C2_Fill{{{0, 0, 8, 4}, {1, 0, 0, 1}}}
	e: C2_Env
	if !c2_env_init(t, &e, ui.Rect{0, 0, 32, 16}, patch[:]) {return}
	defer c2_env_destroy(&e)
	px, ok := c2_cap_raw(t, &e, c2_scene(&e, c2_next(&e), 32, 16, 1, ui.Color{0, 0, 1, 1}, nil))
	if !ok {return}
	defer release(&px)
	testing.expect_value(t, px.width, 32)
	testing.expect_value(t, px.height, 16)
	testing.expect_value(t, px.stride, 128)
	testing.expect_value(t, px.format, Format.BGRA8_Unorm)
	img := Image{data = px.data, w = px.width, h = px.height}
	testing.expect_value(t, pixel_at(img, 0, 0), [4]int{255, 0, 0, 255})
	testing.expect_value(t, pixel_at(img, 7, 3), [4]int{255, 0, 0, 255})
	testing.expect_value(t, pixel_at(img, 8, 3), [4]int{0, 0, 255, 255})
	testing.expect_value(t, pixel_at(img, 7, 4), [4]int{0, 0, 255, 255})
	testing.expect_value(t, pixel_at(img, 0, 15), [4]int{0, 0, 255, 255})
	// Raw BGRA byte order of pixel (0, 0): B, G, R, A.
	testing.expect_value(t, [4]byte{px.data[0], px.data[1], px.data[2], px.data[3]}, [4]byte{0, 0, 255, 255})

	// A transparent clear stays premultiplied: half-red over nothing is (128, 0, 0, 128).
	half := [1]C2_Fill{{{0, 0, 32, 16}, {1, 0, 0, 0.5}}}
	et: C2_Env
	if c2_env_init(t, &et, ui.Rect{0, 0, 32, 16}, half[:]) {
		defer c2_env_destroy(&et)
		ti, okt := c2_cap(t, &et, c2_scene(&et, c2_next(&et), 32, 16, 1, ui.Color{0, 0, 0, 0}, nil))
		if okt {
			defer image_destroy(&ti)
			testing.expectf(t, c2_near(pixel_at(ti, 5, 5), {128, 0, 0, 128}), "premultiplied half red: %v", pixel_at(ti, 5, 5))
		}
		bare := [0]C2_Fill{}
		eb: C2_Env
		if c2_env_init(t, &eb, ui.Rect{0, 0, 32, 16}, bare[:]) {
			defer c2_env_destroy(&eb)
			bi, okb := c2_cap(t, &eb, c2_scene(&eb, c2_next(&eb), 32, 16, 1, ui.Color{0, 0, 0, 0}, nil))
			if okb {
				defer image_destroy(&bi)
				for i in 0 ..< len(bi.data) {
					if bi.data[i] != 0 {
						testing.expectf(t, false, "a fully transparent clear left byte %d = %d", i, bi.data[i])
						break
					}
				}
			}
			// A translucent clear premultiplies once: (1, 1, 1, 0.5) is (128, 128, 128, 128).
			ci, okc := c2_cap(t, &eb, c2_scene(&eb, c2_next(&eb), 32, 16, 1, ui.Color{1, 1, 1, 0.5}, nil))
			if okc {
				defer image_destroy(&ci)
				testing.expectf(t, c2_near(pixel_at(ci, 3, 3), {128, 128, 128, 128}), "premultiplied translucent clear: %v", pixel_at(ci, 3, 3))
			}
		}
	}
}

// The same scene drawn into a borrowed fixture frame equals the capture bytes.
@(test)
pixels_draw_equals_capture :: proc(t: ^testing.T) {
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	for scale in ([?]f64{1, 2}) {
		e: C2_Env
		if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
		defer c2_env_destroy(&e)
		w, h := int(64 * scale), int(32 * scale)
		lab := [2]Label{px_label_a(PX_CLIP_A), px_label_b(PX_CLIP_B)}
		cap_img, ok := c2_cap(t, &e, c2_scene(&e, 1, 64, 32, scale, PX_CLEAR, lab[:]))
		if !ok {return}
		defer image_destroy(&cap_img)

		dp: Painter
		if !testing.expect_value(t, init(&dp, Config{max_quads = 64, max_labels = 4}), Error.None) {return}
		defer destroy(&dp)
		ff, okf := fixture_frame(t, &fx, 64, 32, scale, w, h)
		if !okf {return}
		derr := draw(&dp, ff.frame, c2_scene(&e, 1, 64, 32, scale, PX_CLEAR, lab[:]))
		if !testing.expect_value(t, derr, Error.None) {
			fixture_drop(&ff)
			return
		}
		drawn, okd := fixture_finish(t, &fx, &ff)
		if !okd {return}
		defer image_destroy(&drawn)
		testing.expectf(t, c2_equal(cap_img, drawn), "draw into a fixture frame differs from capture at scale %v", scale)
		ma := c2_mask(PX_CLIP_A, scale, w, h)
		mb := c2_mask(PX_CLIP_B, scale, w, h)
		c2_evidence(t, "pixels_draw_equals_capture", scale == 1 ? "1x" : "2x", scale, "capture", cap_img, "draw", drawn, {ma, mb}, nil, "capture vs borrowed-frame draw of the same scene")
	}
}

// Japanese ink is real: distinct from the labels-off image, tint-following, confined to the
// clip, and absent for blank or fully transparent text.
@(test)
pixels_non_latin_ink :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	clip := ui.Rect{4.5, 2, 50.25, 28}
	mk := proc(text: string, a: f32, clip: ui.Rect) -> Label {
		return Label{text = text, size_pt = 16, tint = {1, 1, 1, a}, baseline = {6, 22}, clip = clip}
	}
	off, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, nil))
	if !ok {return}
	defer image_destroy(&off)
	ja := [1]Label{mk("日本語", 1, clip)}
	img, ok1 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, ja[:]))
	if !ok1 {return}
	defer image_destroy(&img)
	m := c2_mask(clip, 2, img.w, img.h)
	d := c2_diff(off, img, {m})
	testing.expectf(t, d.out_mask == 0, "Japanese ink leaked %d pixels outside its clip", d.out_mask)
	testing.expectf(t, d.in_mask >= 30, "only %d Japanese ink pixels", d.in_mask)
	if px, py, found := px_peak(off, img, m); testing.expect(t, found, "no Japanese peak") {
		px_tint_dominance(t, "japanese", pixel_at(off, px, py), pixel_at(img, px, py), ui.Color{1, 1, 1, 1})
	}
	blank := [1]Label{mk("   ", 1, clip)}
	bi, ok2 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, blank[:]))
	if ok2 {
		defer image_destroy(&bi)
		testing.expect(t, c2_equal(off, bi), "blank text added ink")
	}
	clear_alpha := [1]Label{mk("日本語", 0, clip)}
	zi, ok3 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, clear_alpha[:]))
	if ok3 {
		defer image_destroy(&zi)
		testing.expect(t, c2_equal(off, zi), "a zero-alpha tint added ink")
	}
	c2_evidence(t, "pixels_non_latin_ink", "2x", 2, "off", off, "japanese", img, {m}, nil, "Japanese label inside a fractional clip")
}

// Dyadic clip edges on both sides of a pixel center: the center is included at the lower
// edge (closed) and excluded at the upper edge (open). A widened clip would put ink in a
// pixel the mask excludes, which the exact comparison against the labels-off image rejects.
@(test)
pixels_clip_fractional_edges :: proc(t: ^testing.T) {
	vp := ui.Rect{0, 0, 40, 24}
	e: C2_Env
	if !c2_env_init(t, &e, vp, nil) {return}
	defer c2_env_destroy(&e)
	clear := ui.Color{0, 0, 0, 1}
	full := ui.Rect{0, 0, 40, 24}
	mk := proc(clip: ui.Rect) -> Label {
		return Label{text = "WWWW", size_pt = 20, tint = {1, 1, 1, 1}, baseline = {2, 20}, clip = clip}
	}
	off, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 40, 24, 1, clear, nil))
	if !ok {return}
	defer image_destroy(&off)
	wl := [1]Label{mk(full)}
	wide, ok1 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 40, 24, 1, clear, wl[:]))
	if !ok1 {return}
	defer image_destroy(&wide)

	// Edge columns and rows with real ink, so each case below is sensitive.
	best_col :: proc(off, wide: Image, lo, hi: int) -> int {
		best, bx := 0, lo
		for x in lo ..< hi {
			if n := c2_diff_col(off, wide, x); n > best {
				best, bx = n, x
			}
		}
		return bx
	}
	best_row :: proc(off, wide: Image, lo, hi: int) -> int {
		best, by := 0, lo
		for y in lo ..< hi {
			if n := c2_diff_row(off, wide, y); n > best {
				best, by = n, y
			}
		}
		return by
	}
	cl := best_col(off, wide, 6, 16)
	cr := best_col(off, wide, 16, 32)
	rt := best_row(off, wide, 4, 12)
	rb := best_row(off, wide, 12, 22)
	testing.expect(t, c2_diff_col(off, wide, cl) > 0 && c2_diff_col(off, wide, cr) > 0, "no ink in the chosen edge columns")
	testing.expect(t, c2_diff_row(off, wide, rt) > 0 && c2_diff_row(off, wide, rb) > 0, "no ink in the chosen edge rows")

	Case :: struct {
		name:           string,
		x0, y0, x1, y1: f64,
	}
	eps := 1.0 / 64
	cases := [12]Case {
		{"left-tie", f64(cl) + 0.5, 0, 40, 24},
		{"left-above", f64(cl) + 0.5 + eps, 0, 40, 24},
		{"left-below", f64(cl) + 0.5 - eps, 0, 40, 24},
		{"right-tie", 0, 0, f64(cr) + 0.5, 24},
		{"right-above", 0, 0, f64(cr) + 0.5 + eps, 24},
		{"right-below", 0, 0, f64(cr) + 0.5 - eps, 24},
		{"top-tie", 0, f64(rt) + 0.5, 40, 24},
		{"top-above", 0, f64(rt) + 0.5 + eps, 40, 24},
		{"top-below", 0, f64(rt) + 0.5 - eps, 40, 24},
		{"bottom-tie", 0, 0, 40, f64(rb) + 0.5},
		{"bottom-above", 0, 0, 40, f64(rb) + 0.5 + eps},
		{"bottom-below", 0, 0, 40, f64(rb) + 0.5 - eps},
	}
	for c in cases {
		clip := ui.Rect{f32(c.x0), f32(c.y0), f32(c.x1 - c.x0), f32(c.y1 - c.y0)}
		lc := [1]Label{mk(clip)}
		img, okc := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 40, 24, 1, clear, lc[:]))
		if !okc {return}
		m := c2_mask(clip, 1, 40, 24)
		bad_in, bad_out := 0, 0
		for y in 0 ..< 24 {
			for x in 0 ..< 40 {
				if c2_in_mask(m, x, y) {
					if c2_px_differs(img, wide, x, y) {
						bad_in += 1
					}
				} else if c2_px_differs(img, off, x, y) {
					bad_out += 1
				}
			}
		}
		testing.expectf(t, bad_in == 0, "%s: %d pixels inside the half-open mask differ from the unclipped label", c.name, bad_in)
		testing.expectf(t, bad_out == 0, "%s: %d pixels outside the mask carry ink (clip widened)", c.name, bad_out)
		c2_evidence(t, "pixels_clip_fractional_edges", c.name, 1, "clipped", img, "unclipped", wide, {m}, nil, "clip edge relative to a pixel center (tie, +1/64, -1/64)")
		image_destroy(&img)
	}
}
