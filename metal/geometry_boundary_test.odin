#+test
package gekko_metal

// Boundary and differential tests for the CPU coverage rules (design.md invariants 1-3).
// Differential means: each test compares quad_pixel_box against an independent model
// (tiling count, clip/bounds symmetry, pre-intersected equivalence, center membership).
// All coordinates are dyadic so the independent model is exact in f64.

import "core:math"
import "core:testing"

@(private = "file")
x_full :: Rect{-1e6, -1e6, 2e6, 2e6}

@(private = "file")
x_quad :: proc(b: Rect, clip := x_full, a: f32 = 1) -> Quad {
	return Quad{bounds = b, clip = clip, rgba = {1, 0, 0, a}}
}

@(test)
boundary_edge_to_pixel :: proc(t: ^testing.T) {
	testing.expect_value(t, edge_to_pixel(0, 8, 16), 0)
	testing.expect_value(t, edge_to_pixel(8, 8, 16), 16)
	testing.expect_value(t, edge_to_pixel(0.25, 8, 16), 0) // center of pixel 0 exactly on edge: included
	testing.expect_value(t, edge_to_pixel(0.5, 8, 16), 1)
	testing.expect_value(t, edge_to_pixel(-5, 8, 16), 0)
	testing.expect_value(t, edge_to_pixel(100, 8, 16), 16)
	testing.expect_value(t, edge_to_pixel(7.9999, 8, 16), 16)
	testing.expect_value(t, edge_to_pixel(math.nan_f64(), 8, 16), 0)
}

@(test)
boundary_full_and_oversized :: proc(t: ^testing.T) {
	b, ok := quad_pixel_box(x_quad({0, 0, 8, 6}), 8, 6, 16, 12)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{0, 0, 16, 12})

	// Huge but finite far edges clip to the viewport.
	b, ok = quad_pixel_box(x_quad({-1e300, -1e300, 2e300, 2e300}), 8, 6, 16, 12)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{0, 0, 16, 12})

	// Far edge just past the viewport never exceeds the pixel extent.
	b, ok = quad_pixel_box(x_quad({7.75, 0, 10, 1}), 8, 6, 16, 12)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{15, 0, 16, 2})
	// At 2x the last pixel center is 7.75. Further right no center is covered.
	_, ok = quad_pixel_box(x_quad({7.875, 0, 10, 1}), 8, 6, 16, 12)
	testing.expect(t, !ok, "subpixel sliver misses the final center")

	// Entirely outside the viewport on each side.
	_, ok = quad_pixel_box(x_quad({8, 0, 2, 2}), 8, 6, 16, 12)
	testing.expect(t, !ok, "right of viewport")
	_, ok = quad_pixel_box(x_quad({-3, 0, 3, 2}), 8, 6, 16, 12)
	testing.expect(t, !ok, "left of viewport, touching")
	_, ok = quad_pixel_box(x_quad({0, 6, 2, 2}), 8, 6, 16, 12)
	testing.expect(t, !ok, "below viewport")
	_, ok = quad_pixel_box(x_quad({0, -3, 2, 3}), 8, 6, 16, 12)
	testing.expect(t, !ok, "above viewport, touching")
}

@(test)
boundary_subpixel_and_one_pixel :: proc(t: ^testing.T) {
	// A sliver containing no pixel center draws nothing.
	_, ok := quad_pixel_box(x_quad({0.1, 0.1, 0.1, 0.1}), 8, 6, 8, 6)
	testing.expect(t, !ok, "sliver without a pixel center")

	// A sliver containing exactly one center draws exactly one pixel.
	b: Pixel_Box
	b, ok = quad_pixel_box(x_quad({0.4, 0.4, 0.2, 0.2}), 8, 6, 8, 6)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{0, 0, 1, 1})

	// 1x1 target with a smaller logical extent.
	b, ok = quad_pixel_box(x_quad({0, 0, 0.5, 0.5}), 0.5, 0.5, 1, 1)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{0, 0, 1, 1})

	// Subnormal extent is positive and finite but covers no center.
	_, ok = quad_pixel_box(x_quad({1, 1, 5e-324, 5e-324}), 8, 6, 16, 12)
	testing.expect(t, !ok, "subnormal quad")
}

@(test)
boundary_color_and_extent_validation :: proc(t: ^testing.T) {
	q := x_quad({0, 0, 2, 2})
	q.rgba = {0, 0, 0, 1}
	_, ok := quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, ok, "all-zero color with alpha 1 is valid")
	q.rgba = {1, 1, 1, 1}
	_, ok = quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, ok, "channel exactly 1 is valid")
	q.rgba = {0, 0, 0, 1e-30}
	_, ok = quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, ok, "tiny positive alpha is not a no-op")
	q.rgba = {-0.001, 0, 0, 1}
	_, ok = quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, !ok, "negative channel")
	q.rgba = {0, 0, 0, 1.0000001}
	_, ok = quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, !ok, "alpha above 1")
	q.rgba = {math.inf_f32(1), 0, 0, 1}
	_, ok = quad_pixel_box(q, 8, 6, 16, 12)
	testing.expect(t, !ok, "infinite channel")

	nan := math.nan_f64()
	inf := math.inf_f64(1)
	good := x_quad({0, 0, 2, 2})
	_, ok = quad_pixel_box(good, nan, 6, 16, 12)
	testing.expect(t, !ok, "NaN logical width")
	_, ok = quad_pixel_box(good, 8, inf, 16, 12)
	testing.expect(t, !ok, "infinite logical height")
	_, ok = quad_pixel_box(good, 8, -6, 16, 12)
	testing.expect(t, !ok, "negative logical height")
	_, ok = quad_pixel_box(good, 8, 6, -16, 12)
	testing.expect(t, !ok, "negative pixel width")
	_, ok = quad_pixel_box(good, 8, 6, 16, 0)
	testing.expect(t, !ok, "zero pixel height")

	// Clip with a nonfinite component invalidates the quad even if bounds are fine.
	_, ok = quad_pixel_box(x_quad({0, 0, 2, 2}, Rect{nan, 0, 8, 6}), 8, 6, 16, 12)
	testing.expect(t, !ok, "NaN clip")
	_, ok = quad_pixel_box(x_quad({0, 0, 2, 2}, Rect{0, 0, 8, -6}), 8, 6, 16, 12)
	testing.expect(t, !ok, "negative clip height")
}

// Differential: a partition of the viewport into cells covers every pixel exactly once,
// for integer and fractional scale ratios. Shared edges are bit-identical (dyadic).
@(test)
differential_tiling_covers_each_pixel_once :: proc(t: ^testing.T) {
	lw, lh := 8.0, 6.0
	xs := [?]f64{0, 1.5, 3, 3.25, 8}
	ys := [?]f64{0, 2.5, 6}
	sizes := [?][2]int{{16, 12}, {8, 6}, {11, 7}, {13, 5}, {1, 1}, {24, 18}, {3, 100}}
	for s in sizes {
		w, h := s[0], s[1]
		count := make([]int, w * h)
		defer delete(count)
		for i in 0 ..< len(xs) - 1 {
			for j in 0 ..< len(ys) - 1 {
				q := x_quad({xs[i], ys[j], xs[i + 1] - xs[i], ys[j + 1] - ys[j]})
				box, ok := quad_pixel_box(q, lw, lh, w, h)
				if !ok {continue}
				testing.expect(t, 0 <= box.left && box.left < box.right && box.right <= w, "x range")
				testing.expect(t, 0 <= box.top && box.top < box.bottom && box.bottom <= h, "y range")
				for y in box.top ..< box.bottom {
					for x in box.left ..< box.right {
						count[y * w + x] += 1
					}
				}
			}
		}
		for c, i in count {
			if c != 1 {
				testing.expectf(t, false, "size %v pixel (%d,%d) covered %d times", s, i % w, i / w, c)
				break
			}
		}
	}
}

// Differential: clip and bounds are interchangeable, and pre-intersecting them is
// equivalent to passing the full viewport as the clip.
@(test)
differential_clip_symmetry_and_preintersection :: proc(t: ^testing.T) {
	lw, lh := 8.0, 6.0
	sizes := [?][2]int{{16, 12}, {11, 7}}
	for s in sizes {
		for ax := -1.0; ax <= 3.0; ax += 0.75 {
			for bx := 0.0; bx <= 5.0; bx += 1.25 {
				a := Rect{ax, 0.5, 3.5, 4.25}
				c := Rect{bx, -0.25, 2.5, 3.75}
				b1, ok1 := quad_pixel_box(x_quad(a, c), lw, lh, s[0], s[1])
				b2, ok2 := quad_pixel_box(x_quad(c, a), lw, lh, s[0], s[1])
				testing.expectf(t, ok1 == ok2 && b1 == b2, "swap a=%v c=%v: %v/%v vs %v/%v", a, c, b1, ok1, b2, ok2)

				l := max(a.x, c.x)
				tp := max(a.y, c.y)
				r := min(a.x + a.width, c.x + c.width)
				bt := min(a.y + a.height, c.y + c.height)
				box3: Pixel_Box
				ok3 := false
				if r > l && bt > tp {
					box3, ok3 = quad_pixel_box(x_quad({l, tp, r - l, bt - tp}), lw, lh, s[0], s[1])
				}
				testing.expectf(t, ok1 == ok3 && (!ok1 || b1 == box3), "preintersect a=%v c=%v", a, c)
			}
		}
	}
}

// Differential: translating a quad by whole logical units that map to whole pixels
// translates the box by the same pixel count (no scale-dependent drift).
@(test)
differential_translation_invariance :: proc(t: ^testing.T) {
	base, ok := quad_pixel_box(x_quad({1.25, 0.75, 2.5, 1.5}), 8, 6, 16, 12)
	testing.expect(t, ok)
	moved, ok2 := quad_pixel_box(x_quad({3.25, 2.75, 2.5, 1.5}), 8, 6, 16, 12)
	testing.expect(t, ok2)
	testing.expect_value(t, moved, Pixel_Box{base.left + 4, base.top + 4, base.right + 4, base.bottom + 4})
}

@(test)
boundary_ndc_monotonic_and_bounded :: proc(t: ^testing.T) {
	for n in ([?]int{1, 2, 7, 13, 16, 255, 1000}) {
		testing.expect_value(t, ndc_x(0, n), f32(-1))
		testing.expect_value(t, ndc_x(n, n), f32(1))
		testing.expect_value(t, ndc_y(0, n), f32(1))
		testing.expect_value(t, ndc_y(n, n), f32(-1))
		for p in 1 ..= n {
			testing.expect(t, ndc_x(p, n) > ndc_x(p - 1, n), "ndc_x increasing")
			testing.expect(t, ndc_y(p, n) < ndc_y(p - 1, n), "ndc_y decreasing")
		}
	}
	testing.expect_value(t, ndc_x(8, 16), f32(0))
	testing.expect_value(t, ndc_y(6, 12), f32(0))
}
