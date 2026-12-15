#+build darwin
#+test
package gekko_scene_paint

// Hit testing is ui's business and painting never changes it. These tests probe
// ui.window_pick at exact edges before and after real captures, and show with captured pixels
// that inclusive hit edges differ from half-open pixel coverage.

import "core:testing"
import ui "../ui"

Hit_Case :: struct {
	name: string,
	p:    ui.Point,
	kind: ui.Pick_Kind,
	id:   ui.ID,
}

hit_build :: proc(t: ^testing.T, w: ^ui.Window) -> bool {
	vp := ui.Rect{0, 0, 64, 64}
	if !testing.expect_value(t, ui.begin_frame(w, vp), ui.Frame_Error.None) {return false}
	ok := true
	ok = ok && ui.add_decoration(w, ui.Rect{0, 0, 5, 5}, .Ordinary, ui.Color{0.5, 0.5, 0.5, 1}) == .None
	ok = ok && ui.add_target(w, 1, ui.Rect{10, 10, 20, 10}, .Ordinary, false, ui.Color{1, 0, 0, 1}) == .None
	ok = ok && ui.add_target(w, 2, ui.Rect{40, 10, 10, 10}, .Overlay, false, ui.Color{0, 0, 1, 1}) == .None
	ok = ok && ui.add_blocker(w, ui.Rect{10, 25, 10, 5}, .Ordinary, ui.Color{0, 1, 0, 1}) == .None
	ok = ok && ui.push_clip(w, ui.Rect{0, 40, 15, 20}) == .None
	ok = ok && ui.add_target(w, 3, ui.Rect{10, 42, 20, 10}, .Ordinary, false, ui.Color{1, 1, 0, 1}) == .None
	ok = ok && ui.pop_clip(w) == .None
	if !testing.expect(t, ok, "building the hit scene failed") {
		ui.abort_frame(w)
		return false
	}
	_, err := ui.commit_frame(w)
	return testing.expect_value(t, err, ui.Frame_Error.None)
}

hit_cases :: proc() -> [24]Hit_Case {
	return [24]Hit_Case {
		// Ordinary target: left/top inclusive, right/bottom exclusive.
		{"ordinary left-top", {10, 10}, .Target, 1},
		{"ordinary inside corner", {29.5, 19.5}, .Target, 1},
		{"ordinary right edge", {30, 10}, .Miss, 0},
		{"ordinary bottom edge", {10, 20}, .Miss, 0},
		{"ordinary left of left", {9.5, 10}, .Miss, 0},
		{"ordinary above top", {10, 9.5}, .Miss, 0},
		// Overlay target: all four edges inclusive.
		{"overlay left-top", {40, 10}, .Target, 2},
		{"overlay right edge", {50, 10}, .Target, 2},
		{"overlay bottom edge", {40, 20}, .Target, 2},
		{"overlay right-bottom", {50, 20}, .Target, 2},
		{"overlay past right", {50.5, 10}, .Miss, 0},
		{"overlay left of left", {39.5, 10}, .Miss, 0},
		// Blocker (Ordinary): occludes with id 0.
		{"blocker left-top", {10, 25}, .Blocker, 0},
		{"blocker inside", {19.5, 29.5}, .Blocker, 0},
		{"blocker right edge", {20, 25}, .Miss, 0},
		{"blocker bottom edge", {10, 30}, .Miss, 0},
		// Decoration is never picked.
		{"decoration", {2, 2}, .Miss, 0},
		// Target clipped by [0,15) x [40,60): the clip edge is exclusive too.
		{"clipped left-top", {10, 42}, .Target, 3},
		{"clipped inside", {14.5, 51.5}, .Target, 3},
		{"clipped at clip right", {15, 45}, .Miss, 0},
		{"clipped past rect bottom", {12, 52}, .Miss, 0},
		{"clipped far", {25, 45}, .Miss, 0},
		{"outside everything", {60, 60}, .Miss, 0},
		{"nonfinite-free origin", {0, 0}, .Miss, 0},
	}
}

hit_probe :: proc(t: ^testing.T, w: ^ui.Window, when_: string) -> (picks: [24]ui.Pick, ok: bool) {
	ok = true
	cases := hit_cases()
	for c, i in cases {
		p := ui.window_pick(w, c.p)
		picks[i] = p
		if p.kind != c.kind || p.id != c.id {
			testing.expectf(t, false, "%s: %s at %v picked %v id %v, want %v id %v", when_, c.name, c.p, p.kind, p.id, c.kind, c.id)
			ok = false
		}
	}
	return
}

@(test)
hit_edges_before_after_paint :: proc(t: ^testing.T) {
	e: C2_Env
	ui.window_init(&e.win)
	defer ui.window_close(&e.win)
	if !hit_build(t, &e.win) {return}
	if !testing.expect_value(t, init(&e.p, Config{max_quads = 16, max_labels = 2}), Error.None) {return}
	defer destroy(&e.p)

	before, ok := hit_probe(t, &e.win, "before paint")
	if !ok {return}

	// A label whose clip covers targets must not influence picking.
	lab := [1]Label{Label{text = "Hit", size_pt = 12, tint = {1, 1, 1, 1}, baseline = {12, 18}, clip = ui.Rect{0, 0, 64, 64}}}
	img, got := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 64, 1, ui.Color{0, 0, 0, 1}, lab[:]))
	if !got {return}
	defer image_destroy(&img)
	after, ok2 := hit_probe(t, &e.win, "after capture")
	if !ok2 {return}
	testing.expect(t, before == after, "painting changed the pick results")

	// And again after a second, unlabeled paint at another scale.
	img2, got2 := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 64, 64, 2, ui.Color{0, 0, 0, 1}, nil))
	if !got2 {return}
	defer image_destroy(&img2)
	after2, ok3 := hit_probe(t, &e.win, "after second capture")
	if ok3 {
		testing.expect(t, before == after2, "a second paint changed the pick results")
	}
	// The painted commands are the picked commands: the clipped target is clipped in pixels too.
	// Its rect spans x 10..30 but the clip ends at x = 15, so pixel 14 is yellow and 15 is not.
	testing.expectf(t, c2_near(pixel_at(img, 14, 47), {255, 255, 0, 255}), "clipped target pixel inside the clip: %v", pixel_at(img, 14, 47))
	testing.expectf(t, c2_near(pixel_at(img, 15, 47), {0, 0, 0, 255}), "clipped target pixel at the clip edge: %v", pixel_at(img, 15, 47))
}

@(test)
hit_vs_pixel_coverage :: proc(t: ^testing.T) {
	// Ordinary 4..12 and Overlay 20..28 squares at y 4..12, on a black 32x32 scene.
	vp := ui.Rect{0, 0, 32, 32}
	e: C2_Env
	ui.window_init(&e.win)
	defer ui.window_close(&e.win)
	if !testing.expect_value(t, ui.begin_frame(&e.win, vp), ui.Frame_Error.None) {return}
	red := ui.Color{1, 0, 0, 1}
	a1 := ui.add_target(&e.win, 1, ui.Rect{4, 4, 8, 8}, .Ordinary, false, red)
	a2 := ui.add_target(&e.win, 2, ui.Rect{20, 4, 8, 8}, .Overlay, false, red)
	if !testing.expect(t, a1 == .None && a2 == .None, "building the coverage scene failed") {
		ui.abort_frame(&e.win)
		return
	}
	if _, err := ui.commit_frame(&e.win); !testing.expect_value(t, err, ui.Frame_Error.None) {return}
	if !testing.expect_value(t, init(&e.p, Config{max_quads = 8, max_labels = 1}), Error.None) {return}
	defer destroy(&e.p)

	// Hit testing: inclusive edges.
	pick := proc(w: ^ui.Window, x, y: f32) -> ui.Pick {
		return ui.window_pick(w, ui.Point{x, y})
	}
	testing.expect_value(t, pick(&e.win, 4, 8).id, ui.ID(1)) // Ordinary left edge hits
	testing.expect_value(t, pick(&e.win, 12, 8).kind, ui.Pick_Kind.Miss) // Ordinary right edge misses
	testing.expect_value(t, pick(&e.win, 8, 12).kind, ui.Pick_Kind.Miss) // Ordinary bottom edge misses
	testing.expect_value(t, pick(&e.win, 28, 8).id, ui.ID(2)) // Overlay right edge hits
	testing.expect_value(t, pick(&e.win, 24, 12).id, ui.ID(2)) // Overlay bottom edge hits

	for scale in ([?]f64{1, 2}) {
		s := int(scale)
		w, h := 32 * s, 32 * s
		black := ui.Color{0, 0, 0, 1}
		bare := Image{}
		// The clear-only reference needs an empty scene.
		ee: C2_Env
		if !c2_env_init(t, &ee, vp, nil) {return}
		bare_img, okb := c2_cap(t, &ee, c2_scene(&ee, c2_next(&ee), 32, 32, scale, black, nil))
		c2_env_destroy(&ee)
		if !okb {return}
		bare = bare_img
		defer image_destroy(&bare)

		img, ok := c2_cap(t, &e, c2_scene(&e, c2_next(&e), 32, 32, scale, black, nil))
		if !ok {return}
		defer image_destroy(&img)
		red_px := [4]int{255, 0, 0, 255}
		black_px := [4]int{0, 0, 0, 255}
		// Ordinary square: pixels [4,12) x [4,12) in logical points.
		testing.expect_value(t, pixel_at(img, 4 * s, 8 * s), red_px) // left edge pixel covered
		testing.expect_value(t, pixel_at(img, 4 * s - 1, 8 * s), black_px)
		testing.expect_value(t, pixel_at(img, 12 * s - 1, 8 * s), red_px)
		testing.expect_value(t, pixel_at(img, 12 * s, 8 * s), black_px) // hit: miss, pixel: uncovered
		testing.expect_value(t, pixel_at(img, 8 * s, 12 * s - 1), red_px)
		testing.expect_value(t, pixel_at(img, 8 * s, 12 * s), black_px)
		// Overlay square hits at its right and bottom edges, yet those pixels stay uncovered.
		testing.expect_value(t, pixel_at(img, 28 * s - 1, 8 * s), red_px)
		testing.expect_value(t, pixel_at(img, 28 * s, 8 * s), black_px) // hit: inclusive, pixel: uncovered
		testing.expect_value(t, pixel_at(img, 24 * s, 12 * s), black_px)

		m1 := c2_mask(ui.Rect{4, 4, 8, 8}, scale, w, h)
		m2 := c2_mask(ui.Rect{20, 4, 8, 8}, scale, w, h)
		d := c2_diff(bare, img, {m1, m2})
		testing.expectf(t, d.out_mask == 0, "%d pixels differ outside the half-open masks", d.out_mask)
		testing.expectf(t, d.in_mask == d.mask_pixels, "%d of %d mask pixels carry the fill", d.in_mask, d.mask_pixels)
		samples := [?]C2_Sample{{12 * s - 1, 8 * s}, {12 * s, 8 * s}, {28 * s - 1, 8 * s}, {28 * s, 8 * s}}
		c2_evidence(t, "hit_vs_pixel_coverage", scale == 1 ? "1x" : "2x", scale, "clear_only", bare, "targets", img, {m1, m2}, samples[:], "inclusive Overlay hit edge at x=28 is an uncovered pixel; Ordinary edge at x=12 neither hits nor paints")
	}
}
