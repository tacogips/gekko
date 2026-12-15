#+build darwin
#+test
package gekko_scene_paint

// Batch boundaries with real composed pixels. The metal quad batch and the text sprite
// batch both hold 127 entries, so 127, 128 and 129 entries put the last element at the end
// of a full batch, at the head of the overflow batch and one past it. Every fill and every
// label is verified individually in capture and in a borrowed-frame draw, and the two sinks
// must agree byte for byte.

import "core:testing"
import metal "../metal"
import ui "../ui"

BATCH_COUNTS :: [3]int{127, 128, 129}

#assert(metal.QUAD_BATCH_CAPACITY == 127)
// text.SPRITE_BATCH_CAP is private to the text package; its 127-entry value is pinned there
// by an assertion on the 4064-byte constant buffer, so this mirror only names the boundary.
SPRITE_BATCH :: 127

// Fill i is a 1 x 1 opaque cell inside a 2 x 2 grid slot, so no two fills overlap and each
// has a distinct color.
batch_fill_color :: proc(i: int) -> ui.Color {
	return ui.Color{f32(i % 16) / 15, f32(i / 16) / 15, 0.5, 1}
}

batch_fill_origin :: proc(i: int) -> (x, y: int) {
	return (i % 20) * 2, (i / 20) * 2
}

batch_byte :: proc(c: f32) -> int {
	return int(c * 255 + 0.5)
}

batch_near :: proc(got, want: [4]int) -> bool {
	for k in 0 ..< 4 {
		d := got[k] - want[k]
		if d < -1 || d > 1 {
			return false
		}
	}
	return true
}

@(test)
batch_boundary_quads :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	for n in BATCH_COUNTS {
		fills := make([]Fill, n)
		defer delete(fills)
		for i in 0 ..< n {
			x, y := batch_fill_origin(i)
			fills[i] = Fill{{f32(x), f32(y), 1, 1}, batch_fill_color(i)}
		}
		w: ui.Window
		if !commit_fills(&w, {0, 0, 40, 16}, fills) {
			testing.expectf(t, false, "commit %d fills", n)
			return
		}
		defer scene_destroy(&w)
		s := mk_scene(&w, 1, nil, 1, 40, 16)

		cp: Painter
		if !init_ok(t, &cp, 256, 4) {return}
		defer destroy(&cp)
		px, ok := capture_ok(t, &cp, s)
		if !ok {return}
		defer release(&px)
		cap_img := image_of(px)

		dp: Painter
		if !init_ok(t, &dp, 256, 4) {return}
		defer destroy(&dp)
		drawn, derr := draw_once(t, &fx, &dp, s)
		if !testing.expect_value(t, derr, Error.None) {return}
		defer image_destroy(&drawn)
		testing.expectf(t, image_equal(cap_img, drawn), "%d quads: draw differs from capture", n)

		for i in 0 ..< n {
			x, y := batch_fill_origin(i)
			c := batch_fill_color(i)
			want := [4]int{batch_byte(c[0]), batch_byte(c[1]), batch_byte(c[2]), 255}
			for img, which in ([2]Image{cap_img, drawn}) {
				if !batch_near(pixel_at(img, x, y), want) {
					testing.expectf(t, false, "%d quads: fill %d sink %d got %v want %v", n, i, which, pixel_at(img, x, y), want)
					return
				}
				// The slot's remaining pixels keep the clear color.
				if pixel_at(img, x + 1, y + 1) != ([4]int{0, 0, 0, 255}) {
					testing.expectf(t, false, "%d quads: slot of fill %d not clear: %v", n, i, pixel_at(img, x + 1, y + 1))
					return
				}
			}
		}
	}
}

@(test)
batch_boundary_labels :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	fx: Fixture
	if !fixture_init(t, &fx) {return}
	defer fixture_destroy(&fx)
	COLS :: 16
	CELL :: 12
	glyphs := [10]string{"A", "B", "C", "D", "E", "F", "G", "H", "J", "K"}
	for n in BATCH_COUNTS {
		labels := make([]Label, n)
		defer delete(labels)
		for i in 0 ..< n {
			cx, cy := f64(i % COLS * CELL), f64(i / COLS * CELL)
			// Unique (text, tint) keys: ten glyphs by thirteen tints.
			labels[i] = Label {
				text     = glyphs[i % 10],
				size_pt  = 9,
				tint     = {1, 0.5 + f32(i / 10) * 0.03, 1, 1},
				baseline = {cx + 2, cy + 9},
				clip     = {f32(cx), f32(cy), CELL, CELL},
			}
		}
		lw, lh := f64(COLS * CELL), f64((n + COLS - 1) / COLS * CELL)
		w: ui.Window
		fills := [1]Fill{{{0, 0, f32(lw), f32(lh)}, {0.1, 0.1, 0.3, 1}}}
		if !commit_fills(&w, {0, 0, f32(lw), f32(lh)}, fills[:]) {
			testing.expectf(t, false, "commit scene for %d labels", n)
			return
		}
		defer scene_destroy(&w)
		on := mk_scene(&w, 1, labels, 1, lw, lh)
		off := mk_scene(&w, 1, nil, 1, lw, lh)

		cp: Painter
		if !init_ok(t, &cp, 4, 256) {return}
		defer destroy(&cp)
		off_px, ok := capture_ok(t, &cp, off)
		if !ok {return}
		defer release(&off_px)
		on_px: Pixels
		on_px, ok = capture_ok(t, &cp, mk_scene(&w, 2, labels, 1, lw, lh))
		if !ok {return}
		defer release(&on_px)
		off_img, on_img := image_of(off_px), image_of(on_px)

		dp: Painter
		if !init_ok(t, &dp, 4, 256) {return}
		defer destroy(&dp)
		drawn, derr := draw_once(t, &fx, &dp, on)
		if !testing.expect_value(t, derr, Error.None) {return}
		defer image_destroy(&drawn)
		testing.expectf(t, image_equal(on_img, drawn), "%d labels: draw differs from capture", n)

		total := diff_inside(off_img, on_img, 0, 0, on_img.w, on_img.h)
		sum := 0
		for i in 0 ..< n {
			x0, y0 := i % COLS * CELL, i / COLS * CELL
			ink := diff_inside(off_img, on_img, x0, y0, x0 + CELL, y0 + CELL)
			if !testing.expectf(t, ink > 0, "%d labels: label %d has no ink (batch %d)", n, i, i / SPRITE_BATCH) {
				return
			}
			sum += ink
		}
		// Ink only inside the clips: the per-clip counts account for every changed pixel.
		testing.expect_value(t, sum, total)
	}
}
