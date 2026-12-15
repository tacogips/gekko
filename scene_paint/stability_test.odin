#+build darwin
#+test
package gekko_scene_paint

// Repeatability and input sensitivity of real captured pixels: every input that should move
// pixels does, every input that should not (generation) does not, and each change recovers
// the original bytes exactly. See c2_support_test.odin for the evidence files.

import "core:testing"
import ui "../ui"

st_label :: proc() -> Label {
	return Label{text = "Gekko", size_pt = 14, tint = PX_TINT_A, baseline = {6, 16}, clip = PX_WIDE}
}

st_uniform :: proc(t: ^testing.T, what: string, img: Image, want: [4]int) {
	bad := 0
	for y in 0 ..< img.h {
		for x in 0 ..< img.w {
			if !c2_near(pixel_at(img, x, y), want) {
				bad += 1
			}
		}
	}
	testing.expectf(t, bad == 0, "%s: %d pixels differ from %v", what, bad, want)
}

@(test)
stability_repeat_100 :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	lab := [2]Label{px_label_a(PX_CLIP_A), px_label_b(PX_CLIP_B)}
	first, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, lab[:]))
	if !ok {return}
	defer image_destroy(&first)
	last: Image
	defer image_destroy(&last)
	mismatches := 0
	for i in 0 ..< 100 {
		// Alternate between an equal and an advancing generation: both repaint identically.
		gen := e.gen if i % 2 == 0 else c2_next(&e)
		img, got := c2_cap(t, &e, c2_scene(&e, gen, 64, 32, 2, PX_CLEAR, lab[:]))
		if !got {return}
		if !c2_equal(first, img) {
			mismatches += 1
		}
		image_destroy(&last)
		last = img
	}
	testing.expectf(t, mismatches == 0, "%d of 100 redraws differ from the first", mismatches)
	// A second painter over the same committed scene renders the same bytes.
	e2: C2_Env
	if c2_env_init(t, &e2, PX_VP, PX_FILLS[:]) {
		defer c2_env_destroy(&e2)
		other, got := c2_cap(t, &e2, c2_scene(&e2, c2_next(&e2), 64, 32, 2, PX_CLEAR, lab[:]))
		if got {
			defer image_destroy(&other)
			testing.expect(t, c2_equal(first, other), "a fresh painter renders different bytes")
		}
	}
	ma := c2_mask(PX_CLIP_A, 2, first.w, first.h)
	c2_evidence(t, "stability_repeat_100", "2x", 2, "first", first, "last", last, {ma}, nil, "first and 101st capture of the same scene")
}

@(test)
stability_independent_inputs :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	base_label := st_label()
	one := [1]Label{base_label}
	base, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, one[:]))
	if !ok {return}
	defer image_destroy(&base)
	off, ok_off := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, nil))
	if !ok_off {return}
	defer image_destroy(&off)
	testing.expect(t, !c2_equal(base, off), "the base label draws nothing")

	Variant :: struct {
		name: string,
		l:    Label,
	}
	v_text, v_family, v_size, v_tint, v_base, v_clip := base_label, base_label, base_label, base_label, base_label, base_label
	v_text.text = "Gexxo" // same length, bytes changed in place
	v_family.family = "Menlo"
	v_size.size_pt = 17
	v_tint.tint = {0.2, 0.4, 1, 1}
	v_base.baseline = {6.5, 16} // snaps to the next pixel
	v_clip.clip = PX_CLIP_A
	variants := [6]Variant{
		{"text", v_text},
		{"family", v_family},
		{"size", v_size},
		{"tint", v_tint},
		{"baseline", v_base},
		{"clip", v_clip},
	}
	for v in variants {
		lv := [1]Label{v.l}
		img, got := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, lv[:]))
		if !got {return}
		testing.expectf(t, !c2_equal(base, img), "changing %s did not change the pixels", v.name)
		c2_evidence(t, "stability_independent_inputs", v.name, 1, "base", base, "changed", img, {c2_mask(PX_WIDE, 1, base.w, base.h)}, nil, "one label input changed")
		image_destroy(&img)
		back, got_back := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, one[:]))
		if !got_back {return}
		testing.expectf(t, c2_equal(base, back), "restoring %s did not recover the base bytes", v.name)
		image_destroy(&back)
	}

	// Generation alone moves nothing.
	g, got_g := c2_cap(t, &e, c2_scene(&e, e.gen + 100, 64, 32, 1, PX_CLEAR, one[:]))
	if got_g {
		e.gen += 100
		testing.expect(t, c2_equal(base, g), "a higher generation changed the pixels")
		image_destroy(&g)
	}
	// Scale changes the extent and the raster, then recovers.
	s2, got_s := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 2, PX_CLEAR, one[:]))
	if got_s {
		testing.expect_value(t, s2.w, 128)
		testing.expect_value(t, s2.h, 64)
		image_destroy(&s2)
	}
	back1, got_b1 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, one[:]))
	if got_b1 {
		testing.expect(t, c2_equal(base, back1), "returning to scale 1 did not recover the base bytes")
		image_destroy(&back1)
	}
}

@(test)
stability_resize_roundtrip :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	lab := [2]Label{px_label_a(PX_CLIP_A), px_label_b(PX_CLIP_B)}
	gen := c2_next(&e)
	small, ok := c2_cap_raw(t, &e, c2_scene(&e, gen, 64, 32, 1, PX_CLEAR, lab[:]))
	if !ok {return}
	defer release(&small)
	small_copy := c2_clone(small)
	defer image_destroy(&small_copy)

	large, ok_l := c2_cap_raw(t, &e, c2_scene(&e, gen, 128, 64, 1, PX_CLEAR, lab[:]))
	if !ok_l {return}
	defer release(&large)
	retina, ok_r := c2_cap_raw(t, &e, c2_scene(&e, gen, 64, 32, 2, PX_CLEAR, lab[:]))
	if !ok_r {return}
	defer release(&retina)
	small2, ok_s2 := c2_cap_raw(t, &e, c2_scene(&e, gen, 64, 32, 1, PX_CLEAR, lab[:]))
	if !ok_s2 {return}
	defer release(&small2)

	testing.expect_value(t, large.width, 128)
	testing.expect_value(t, large.height, 64)
	testing.expect_value(t, retina.width, 128)
	testing.expect_value(t, retina.height, 64)
	testing.expect_value(t, small2.width, 64)

	// Old outputs stay readable and unchanged after later captures resized the target.
	held := Image{data = small.data, w = small.width, h = small.height}
	again := Image{data = small2.data, w = small2.width, h = small2.height}
	testing.expect(t, c2_equal(small_copy, held), "an earlier output changed after later captures")
	testing.expect(t, c2_equal(small_copy, again), "small after large did not recover the original bytes")

	// The fixed ui content is cropped, not rescaled: the large image's top-left 64x32 equals small.
	big := Image{data = large.data, w = large.width, h = large.height}
	diff := 0
	for y in 0 ..< 32 {
		for x in 0 ..< 64 {
			if pixel_at(big, x, y) != pixel_at(held, x, y) {
				diff += 1
			}
		}
	}
	testing.expectf(t, diff == 0, "%d pixels of the large target differ from the small one in the shared corner", diff)
	x, y := 100, 50
	clr := px_bytes(px_premul(PX_CLEAR))
	testing.expectf(t, c2_near(pixel_at(big, x, y), clr), "large target outside the scene is %v, want clear %v", pixel_at(big, x, y), clr)
	samples := [?]C2_Sample{{0, 0}, {63, 31}, {100, 50}}
	c2_evidence(t, "stability_resize_roundtrip", "small-vs-after-large", 1, "small", held, "small_again", again, {c2_mask(PX_WIDE, 1, 64, 32)}, samples[:], "small / large / retina / small with the earlier output held")
}

@(test)
stability_degenerate_inputs :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	off, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, nil))
	if !ok {return}
	defer image_destroy(&off)
	empty_slice := [0]Label{}
	empty_img, ok_e := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, empty_slice[:]))
	if ok_e {
		testing.expect(t, c2_equal(off, empty_img), "an empty label list differs from nil")
		image_destroy(&empty_img)
	}

	Case :: struct {
		name: string,
		l:    Label,
	}
	base := st_label()
	zero_clip, empty_text, no_alpha, off_clip, off_pen, thin_clip := base, base, base, base, base, base
	zero_clip.clip = ui.Rect{10, 4, 0, 14} // zero width
	empty_text.text = ""
	no_alpha.tint = {1, 1, 1, 0}
	off_clip.clip = ui.Rect{200, 200, 10, 10}
	off_pen.baseline = {1000, 1000}
	off_pen.clip = ui.Rect{900, 900, 50, 50}
	thin_clip.clip = ui.Rect{10.25, 4, 0.25, 14} // fractional and narrower than a pixel center gap
	cases := [6]Case{
		{"zero-width clip", zero_clip},
		{"empty text", empty_text},
		{"zero alpha", no_alpha},
		{"clip outside the target", off_clip},
		{"offscreen label", off_pen},
		{"sliver clip between pixel centers", thin_clip},
	}
	for c in cases {
		lc := [1]Label{c.l}
		img, got := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, lc[:]))
		if !got {return}
		testing.expectf(t, c2_equal(off, img), "%s: pixels differ from the labels-off image", c.name)
		image_destroy(&img)
	}

	// Clear only: no fills, no labels.
	ec: C2_Env
	if c2_env_init(t, &ec, PX_VP, nil) {
		defer c2_env_destroy(&ec)
		img, got := c2_cap(t, &ec, c2_scene(&ec, c2_next(&ec), 64, 32, 2, PX_CLEAR, nil))
		if got {
			defer image_destroy(&img)
			st_uniform(t, "clear only", img, px_bytes(px_premul(PX_CLEAR)))
		}
	}
	// An empty commit clears too: no cached fills survive.
	if c2_commit(t, &e.win, PX_VP, nil) {
		img, got := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 32, 1, PX_CLEAR, nil))
		if got {
			defer image_destroy(&img)
			st_uniform(t, "empty commit", img, px_bytes(px_premul(PX_CLEAR)))
			testing.expect(t, !c2_equal(off, img), "the empty commit still shows the earlier fills")
		}
	}
}

@(test)
stability_staged_vs_committed :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	lab := [1]Label{px_label_a(PX_CLIP_A)}
	shot := proc(t: ^testing.T, e: ^C2_Env, labels: []Label) -> (Image, bool) {
		return c2_cap(t, e, c2_scene(e, c2_next(e), 64, 32, 1, PX_CLEAR, labels))
	}
	c0, ok := shot(t, &e, lab[:])
	if !ok {return}
	defer image_destroy(&c0)

	green := ui.Color{0, 1, 0, 1}
	if !testing.expect_value(t, ui.begin_frame(&e.win, PX_VP), ui.Frame_Error.None) {return}
	if !testing.expect_value(t, ui.add_decoration(&e.win, ui.Rect{0, 0, 64, 32}, .Ordinary, green), ui.Frame_Error.None) {
		ui.abort_frame(&e.win)
		return
	}
	staged, ok1 := shot(t, &e, lab[:])
	if !ok1 {
		ui.abort_frame(&e.win)
		return
	}
	defer image_destroy(&staged)
	testing.expect(t, c2_equal(c0, staged), "staged but uncommitted fills appeared in the pixels")

	_, cerr := ui.commit_frame(&e.win)
	if !testing.expect_value(t, cerr, ui.Frame_Error.None) {return}
	c1, ok2 := shot(t, &e, lab[:])
	if !ok2 {return}
	defer image_destroy(&c1)
	testing.expect(t, !c2_equal(c0, c1), "the committed frame did not change the pixels")
	testing.expectf(t, c2_near(pixel_at(c1, 63, 31), {0, 255, 0, 255}), "committed green fill: %v", pixel_at(c1, 63, 31))
	c2_evidence(t, "stability_staged_vs_committed", "commit", 1, "before", c0, "after", c1, {c2_mask(PX_WIDE, 1, 64, 32)}, nil, "pixels before and after the commit; none changed while staged")

	// A second staged frame that is aborted never appears.
	if !testing.expect_value(t, ui.begin_frame(&e.win, PX_VP), ui.Frame_Error.None) {return}
	ui.add_decoration(&e.win, ui.Rect{0, 0, 64, 32}, .Ordinary, ui.Color{1, 0, 0, 1})
	ui.abort_frame(&e.win)
	c3, ok3 := shot(t, &e, lab[:])
	if ok3 {
		defer image_destroy(&c3)
		testing.expect(t, c2_equal(c1, c3), "an aborted frame changed the committed pixels")
	}
}

@(test)
stability_stale_generation :: proc(t: ^testing.T) {
	e: C2_Env
	if !c2_env_init(t, &e, PX_VP, PX_FILLS[:]) {return}
	defer c2_env_destroy(&e)
	lab := [2]Label{px_label_a(PX_CLIP_A), px_label_b(PX_CLIP_B)}
	first, ok := c2_cap(t, &e, c2_scene(&e, 5, 64, 32, 1, PX_CLEAR, lab[:]))
	if !ok {return}
	defer image_destroy(&first)

	// Lower generation: rejected, nothing published, zero Pixels.
	other := [1]Label{px_label_b(PX_WIDE)}
	px, err := capture(&e.p, c2_scene(&e, 3, 64, 32, 1, PX_CLEAR, other[:]))
	testing.expect_value(t, err, Error.Stale)
	testing.expect(t, px.data == nil && px.width == 0 && px.format == .Invalid, "a stale capture returned pixels")
	release(&px)
	px, err = capture(&e.p, c2_scene(&e, 0, 64, 32, 1, PX_CLEAR, lab[:]))
	testing.expect_value(t, err, Error.Bad_Input)
	release(&px)

	// The previous image is reproducible at the published generation and above.
	for gen in ([?]u64{5, 6, 1000}) {
		img, got := c2_cap(t, &e, c2_scene(&e, gen, 64, 32, 1, PX_CLEAR, lab[:]))
		if !got {return}
		testing.expectf(t, c2_equal(first, img), "generation %d does not reproduce the first image", gen)
		image_destroy(&img)
	}
	px, err = capture(&e.p, c2_scene(&e, 999, 64, 32, 1, PX_CLEAR, lab[:]))
	testing.expect_value(t, err, Error.Stale)
	release(&px)
}
