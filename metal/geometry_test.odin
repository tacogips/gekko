#+test
package gekko_metal

import "core:math"
import "core:testing"

@(private = "file")
full :: Rect{0, 0, 1000, 1000}

@(private = "file")
quad :: proc(b: Rect, clip := full, a: f32 = 1) -> Quad {
	return Quad{bounds = b, clip = clip, rgba = {1, 0, 0, a}}
}

@(test)
geometry_empty_and_disjoint :: proc(t: ^testing.T) {
	_, ok := quad_pixel_box(quad({0, 0, 4, 4}, Rect{}), 8, 6, 16, 12)
	testing.expect(t, !ok, "zero clip is empty")
	_, ok = quad_pixel_box(quad({0, 0, 2, 2}, Rect{4, 4, 2, 2}), 8, 6, 16, 12)
	testing.expect(t, !ok, "disjoint clip is empty")
	_, ok = quad_pixel_box(quad({0, 0, 2, 2}, full, 0), 8, 6, 16, 12)
	testing.expect(t, !ok, "alpha zero is a no-op")
}

@(test)
geometry_touching_edges :: proc(t: ^testing.T) {
	a, ok1 := quad_pixel_box(quad({0, 0, 3, 6}), 8, 6, 16, 12)
	b, ok2 := quad_pixel_box(quad({3, 0, 3, 6}), 8, 6, 16, 12)
	testing.expect(t, ok1 && ok2)
	testing.expect_value(t, a.right, b.left)
	_, ok := quad_pixel_box(quad({0, 0, 2, 2}, Rect{2, 0, 2, 2}), 8, 6, 16, 12)
	testing.expect(t, !ok, "touching clip edge is empty")
}

@(test)
geometry_negative_and_invalid :: proc(t: ^testing.T) {
	b, ok := quad_pixel_box(quad({-2, -2, 4, 4}), 8, 6, 16, 12)
	testing.expect(t, ok)
	testing.expect_value(t, b, Pixel_Box{0, 0, 4, 4})

	nan := math.nan_f64()
	inf := math.inf_f64(1)
	_, ok = quad_pixel_box(quad({nan, 0, 1, 1}), 8, 6, 16, 12)
	testing.expect(t, !ok, "NaN origin")
	_, ok = quad_pixel_box(quad({0, 0, inf, 1}), 8, 6, 16, 12)
	testing.expect(t, !ok, "infinite width")
	_, ok = quad_pixel_box(quad({1e308, 0, 1e308, 1}), 8, 6, 16, 12)
	testing.expect(t, !ok, "overflowing far edge")
	_, ok = quad_pixel_box(quad({0, 0, -1, 1}), 8, 6, 16, 12)
	testing.expect(t, !ok, "negative width")
	bad := quad({0, 0, 2, 2})
	bad.rgba[1] = 1.5
	_, ok = quad_pixel_box(bad, 8, 6, 16, 12)
	testing.expect(t, !ok, "color out of range")
	bad.rgba = {0, 0, 0, nan_f32()}
	_, ok = quad_pixel_box(bad, 8, 6, 16, 12)
	testing.expect(t, !ok, "NaN color")
	_, ok = quad_pixel_box(quad({0, 0, 2, 2}), 0, 6, 16, 12)
	testing.expect(t, !ok, "collapsed view")
	_, ok = quad_pixel_box(quad({0, 0, 2, 2}), 8, 6, 0, 12)
	testing.expect(t, !ok, "zero pixel width")
}

@(private = "file")
nan_f32 :: proc() -> f32 {
	return f32(math.nan_f64())
}

// Fractional center ties: with 1 point = 2 px, edge 0.25 pt = 0.5 px puts the pixel-0
// center exactly on the edge; half-open intervals include that pixel.
@(test)
geometry_center_ties :: proc(t: ^testing.T) {
	b, ok := quad_pixel_box(quad({0.25, 0.25, 0.5, 0.5}), 8, 6, 16, 12)
	testing.expect(t, ok)
	// x in [0.5, 1.5) px: centers 0.5 (inside) and 1.5 (outside) -> pixel 0 only.
	testing.expect_value(t, b, Pixel_Box{0, 0, 1, 1})
}

// Independent X/Y scales against direct pixel-center membership on a small grid.
@(test)
geometry_matches_center_membership :: proc(t: ^testing.T) {
	lw, lh := 8.0, 6.0
	scales := [?][2]int{{16, 12}, {8, 6}, {11, 7}, {24, 6}}
	for s in scales {
		w, h := s[0], s[1]
		for x0 := -1.0; x0 <= 4.0; x0 += 0.375 {
			for y0 := -1.0; y0 <= 3.0; y0 += 0.5 {
				q := quad({x0, y0, 2.625, 1.75})
				box, ok := quad_pixel_box(q, lw, lh, w, h)
				for py in 0 ..< h {
					for px in 0 ..< w {
						cx := (f64(px) + 0.5) * lw / f64(w)
						cy := (f64(py) + 0.5) * lh / f64(h)
						inside :=
							cx >= max(x0, 0) &&
							cx < min(x0 + 2.625, lw) &&
							cy >= max(y0, 0) &&
							cy < min(y0 + 1.75, lh)
						got :=
							ok &&
							px >= box.left &&
							px < box.right &&
							py >= box.top &&
							py < box.bottom
						if inside != got {
							testing.expectf(
								t,
								false,
								"scale %v x0=%v y0=%v pixel (%d,%d) inside=%v got=%v",
								s,
								x0,
								y0,
								px,
								py,
								inside,
								got,
							)
							return
						}
					}
				}
				if ok {
					testing.expect(
						t,
						0 <= box.left && box.left < box.right && box.right <= w,
						"x box in range",
					)
					testing.expect(
						t,
						0 <= box.top && box.top < box.bottom && box.bottom <= h,
						"y box in range",
					)
				}
			}
		}
	}
}

@(test)
geometry_ndc :: proc(t: ^testing.T) {
	testing.expect_value(t, ndc_x(0, 16), f32(-1))
	testing.expect_value(t, ndc_x(16, 16), f32(1))
	testing.expect_value(t, ndc_y(0, 12), f32(1))
	testing.expect_value(t, ndc_y(12, 12), f32(-1))
}
