#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Real Metal BGRA8Unorm readbacks at 1x and 2x. The store path (checked record preparation,
// padded contiguous upload, validated spans encoded as instanced draws) is compared with the
// immediate renderer's gpu.emit_quads for identical logical inputs with ZERO steps of difference
// in every channel. A separate analytic CPU painter checks coverage exactly and blending within
// one UNorm step. Every scene also verifies the exact native calls the store issued. Spans start at
// first = 0 and at nonzero multiples of 8 behind conspicuous sentinel padding and tail records, and
// an independent immediate draw sits between spans.

import "core:math"
import "core:testing"
import gpu "../gpu"

when HOOKS {
	// Both scales: pixels per logical point 1 and 2 over the same 64 x 48 point surface.
	rig_scaled :: proc(t: ^testing.T, g: ^Rig, scale: int) -> bool {
		return rig_up(t, g, 64 * scale, 48 * scale, scale)
	}

	store_image :: proc(t: ^testing.T, g: ^Rig, sc: ^Scene) -> []u8 {
		l: Layout
		defer layout_free(&l)
		if !build_layout(t, g, sc, &l) {
			return nil
		}
		return render_store(t, g, sc, &l)
	}

	@(test)
	parity_ordered_overlap :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			a := [?]gpu.Quad {
				quad(&g, 4, 4, 30, 20, {1, 0, 0, 0.5}),
				quad(&g, 20, 10, 30, 20, {0, 0, 1, 0.5}),
				quad(&g, 10.25, 6.5, 12.5, 40.25, {0, 1, 0, 0.75}),
			}
			b := [?]gpu.Quad{quad(&g, 2, 30, 50, 10.75, {1, 1, 0, 0.3}), quad(&g, 30.5, 2.5, 20, 40, {1, 0, 1, 0.6})}
			mid := [?]gpu.Quad{quad(&g, 0, 20, 64, 3.5, {1, 1, 1, 0.5})}
			forward := [?][]gpu.Quad{a[:], b[:]}
			reverse := [?][]gpu.Quad{b[:], a[:]}
			// A translucent clear (alpha 0.5) underneath translucent paint.
			sc := Scene{clear = {0.1, 0.2, 0.3, 0.5}, spans = forward[:], mid = mid[:]}
			if !run_scene(t, &g, "ordered forward", &sc) {
				return
			}
			img_f := store_image(t, &g, &sc)
			defer delete(img_f)
			rv := Scene{clear = sc.clear, spans = reverse[:], mid = mid[:]}
			if !run_scene(t, &g, "ordered reverse", &rv) {
				return
			}
			img_r := store_image(t, &g, &rv)
			defer delete(img_r)
			// The overlap is order sensitive, so equality with the reference is not vacuous.
			differs := false
			for i in 0 ..< min(len(img_f), len(img_r)) {
				differs ||= img_f[i] != img_r[i]
			}
			testing.expectf(t, differs, "scale %d: reversing the span order changed nothing", scale)
		}
	}

	@(test)
	parity_fractional_ties_and_clips :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			clipped := gpu.Quad{bounds = {5.25, 5.25, 40, 30}, clip = {8.5, 7.75, 20.25, 15.5}, rgba = {0, 1, 1, 1}}
			a := [?]gpu.Quad{quad(&g, 10.5, 10.5, 20, 20, {1, 0, 0, 1}), clipped}
			b := [?]gpu.Quad {
				quad(&g, -5, -5, 20, 20, {0, 0, 1, 0.5}), // clamps at the top left
				quad(&g, 50, 40, 30, 30, {1, 1, 0, 0.5}), // clamps at the bottom right
				quad(&g, 0.5, 0.5, 63, 47, {0, 0, 0, 0.25}), // half-pixel ties on all sides at 1x
			}
			spans := [?][]gpu.Quad{a[:], b[:]}
			sc := Scene{clear = {0, 0, 0, 1}, spans = spans[:]}
			run_scene(t, &g, "fractional", &sc)
		}
	}

	@(test)
	parity_misses_consume_nothing :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			nan := math.nan_f32()
			dead := [?]gpu.Quad {
				quad(&g, 4, 4, 10, 10, {1, 0, 0, 0}), // transparent
				quad(&g, 4, 4, 10, 10, {nan, 0, 0, 1}), // invalid color
				{bounds = {4, 4, 10, 10}, clip = {100, 100, 5, 5}, rgba = {1, 0, 0, 1}}, // outside its clip
				quad(&g, 4, 4, 0, 10, {1, 0, 0, 1}), // empty bounds
			}
			mixed := [?]gpu.Quad {
				quad(&g, 2, 2, 12, 12, {1, 0, 0, 0.5}),
				quad(&g, 4, 4, 10, 10, {0, 0, 0, 0}),
				quad(&g, 8, 8, 12, 12, {0, 1, 0, 0.5}),
				quad(&g, 4, 4, 10, 10, {nan, 0, 0, 1}),
				quad(&g, 14, 2, 12, 12, {0, 0, 1, 0.5}),
			}
			last := [?]gpu.Quad{quad(&g, 30, 20, 20, 20, {1, 1, 1, 0.75})}
			spans := [?][]gpu.Quad{dead[:], mixed[:], dead[:], last[:]}
			mid := [?]gpu.Quad{quad(&g, 0, 0, 64, 2, {1, 0, 1, 0.5})}
			sc := Scene{clear = {0.2, 0.2, 0.2, 1}, spans = spans[:], mid = mid[:]}
			l: Layout
			defer layout_free(&l)
			if !build_layout(t, &g, &sc, &l) {
				return
			}
			// Empty spans get no padding and no draw; padding precedes every later run.
			testing.expect_value(t, len(l.spans), 2)
			if len(l.spans) == 2 {
				testing.expect_value(t, l.spans[0], [2]int{0, 3})
				testing.expect_value(t, l.spans[1], [2]int{8, 1})
				testing.expect_value(t, l.origin[0], 1)
				testing.expect_value(t, l.origin[1], 3)
				testing.expect_value(t, len(l.records), 8 + 1 + 5)
			}
			run_scene(t, &g, "misses", &sc)
		}
	}

	@(test)
	parity_contiguous_counts_across_batch_boundary :: proc(t: ^testing.T) {
		counts := [?]int{1, 127, 128, 129, 255, 256, 257}
		for scale in 1 ..= 2 {
			for n in counts {
				g: Rig
				defer rig_down(t, &g)
				if !rig_scaled(t, &g, scale) {
					return
				}
				lead := [?]gpu.Quad {
					quad(&g, 1, 1, 6, 6, {1, 0, 0, 0.5}),
					quad(&g, 3, 3, 6, 6, {0, 1, 0, 0.5}),
					quad(&g, 5, 5, 6, 6, {0, 0, 1, 0.5}),
				}
				many := make([]gpu.Quad, n)
				defer delete(many)
				for k in 0 ..< n {
					c := [3][4]f32{{1, 0.25, 0, 0.5}, {0, 1, 0.5, 0.5}, {0.25, 0, 1, 0.5}}
					many[k] = quad(&g, f64(k % 20) * 2.5, f64((k / 20) % 12) * 3.25, 7.5, 6.25, c[k % 3])
				}
				spans := [?][]gpu.Quad{lead[:], many}
				sc := Scene{clear = {0, 0, 0, 0.5}, spans = spans[:]}
				l: Layout
				defer layout_free(&l)
				if !build_layout(t, &g, &sc, &l) {
					return
				}
				// One span draw covers the whole run, however it crosses 127 records.
				testing.expect_value(t, len(l.spans), 2)
				if len(l.spans) == 2 {
					testing.expect_value(t, l.spans[1], [2]int{8, n})
				}
				run_scene(t, &g, "counts", &sc)
			}
		}
	}

	// ---- analytic CPU painter ------------------------------------------------------------------------

	quantize :: proc(v: f64) -> f64 {
		return math.round(v * 255) / 255
	}

	// The model: a pixel is covered when its center lies in the half-open logical box scaled to the
	// target. All fixture coordinates are dyadic, so the products below are exact.
	covers :: proc(g: ^Rig, q: gpu.Quad, x, y: int) -> bool {
		sx, sy := f64(g.tw) / g.lw, f64(g.th) / g.lh
		left := max(q.bounds.x, q.clip.x, 0)
		top := max(q.bounds.y, q.clip.y, 0)
		right := min(q.bounds.x + q.bounds.width, q.clip.x + q.clip.width, g.lw)
		bottom := min(q.bounds.y + q.bounds.height, q.clip.y + q.clip.height, g.lh)
		cx, cy := f64(x) + 0.5, f64(y) + 0.5
		return cx >= left * sx && cx < right * sx && cy >= top * sy && cy < bottom * sy
	}

	// Source-over with straight alpha and source alpha one for the alpha channel, quantized to
	// UNorm after every draw like the 8-bit target.
	paint_all :: proc(g: ^Rig, px: [][4]f64, covered: []bool, quads: []gpu.Quad) {
		for q in quads {
			if !(q.rgba[3] > 0) {
				continue
			}
			a := f64(q.rgba[3])
			for y in 0 ..< g.th {
				for x in 0 ..< g.tw {
					if !covers(g, q, x, y) {
						continue
					}
					d := &px[y * g.tw + x]
					for c in 0 ..< 3 {
						d[c] = quantize(f64(q.rgba[c]) * a + d[c] * (1 - a))
					}
					d[3] = quantize(a + d[3] * (1 - a))
					covered[y * g.tw + x] = true
				}
			}
		}
	}

	// Paint every quad of the scene in order and report the BGRA bytes and the covered mask.
	analytic :: proc(g: ^Rig, sc: ^Scene) -> (img: []u8, covered: []bool) {
		w, h := g.tw, g.th
		px := make([][4]f64, w * h)
		defer delete(px)
		covered = make([]bool, w * h)
		for &p in px {
			p = {quantize(sc.clear[0]), quantize(sc.clear[1]), quantize(sc.clear[2]), quantize(sc.clear[3])}
		}
		for sp, i in sc.spans {
			paint_all(g, px, covered, sp)
			if i + 1 < len(sc.spans) {
				paint_all(g, px, covered, sc.mid)
			}
		}
		img = make([]u8, 4 * w * h)
		for p, i in px {
			img[4 * i + 0] = u8(math.round(p[2] * 255))
			img[4 * i + 1] = u8(math.round(p[1] * 255))
			img[4 * i + 2] = u8(math.round(p[0] * 255))
			img[4 * i + 3] = u8(math.round(p[3] * 255))
		}
		return
	}

	// tol 0 for opaque scenes, 1 for blended ones (CPU blend rounding only). Uncovered pixels are
	// always exact.
	check_analytic :: proc(t: ^testing.T, g: ^Rig, name: string, sc: ^Scene, tol: int) {
		want, covered := analytic(g, sc)
		defer delete(want)
		defer delete(covered)
		got := store_image(t, g, sc)
		defer delete(got)
		if got == nil {
			return
		}
		for i in 0 ..< g.tw * g.th {
			for c in 0 ..< 4 {
				d := abs(int(want[4 * i + c]) - int(got[4 * i + c]))
				limit := tol if covered[i] else 0
				if d > limit {
					testing.expectf(t, false, "%s: pixel (%d,%d) channel %d: analytic %d store %d (covered %v)", name, i % g.tw, i / g.tw, c, want[4 * i + c], got[4 * i + c], covered[i])
					return
				}
			}
		}
	}

	@(test)
	analytic_opaque_exact_with_y_orientation :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			a := [?]gpu.Quad {
				quad(&g, 0, 0, 10, 6, {1, 0, 0, 1}), // top left
				quad(&g, 54, 42, 10, 6, {0, 0, 1, 1}), // bottom right
				quad(&g, 10.5, 10.5, 20.25, 12.75, {0, 1, 0, 1}),
				{bounds = {5.25, 5.25, 40, 30}, clip = {20.5, 20.75, 20.25, 15.5}, rgba = {1, 1, 0, 1}},
			}
			b := [?]gpu.Quad{quad(&g, 30.5, 2.5, 20, 10.25, {0.5, 0.5, 0.5, 1}), quad(&g, 40, 8, 30, 12, {1, 1, 1, 1})}
			spans := [?][]gpu.Quad{a[:], b[:]}
			sc := Scene{clear = {0, 0, 0, 1}, spans = spans[:]}
			check_analytic(t, &g, "opaque", &sc, 0)
			img := store_image(t, &g, &sc)
			defer delete(img)
			if img != nil {
				// Y points down: red is in the top-left corner and blue in the bottom-right one.
				testing.expect_value(t, at(img, g.tw, 0, 0), [4]u8{0, 0, 255, 255})
				testing.expect_value(t, at(img, g.tw, g.tw - 1, g.th - 1), [4]u8{255, 0, 0, 255})
				testing.expect_value(t, at(img, g.tw, g.tw - 1, 0), [4]u8{0, 0, 0, 255}) // untouched clear
			}
		}
	}

	@(test)
	analytic_translucent_over_translucent_clear :: proc(t: ^testing.T) {
		for scale in 1 ..= 2 {
			g: Rig
			defer rig_down(t, &g)
			if !rig_scaled(t, &g, scale) {
				return
			}
			a := [?]gpu.Quad {
				quad(&g, 4, 4, 30, 20, {1, 0, 0, 0.5}),
				quad(&g, 20, 10, 30, 20, {0, 0, 1, 0.5}),
				quad(&g, 10.25, 6.5, 12.5, 40.25, {0, 1, 0, 0.75}),
			}
			b := [?]gpu.Quad{quad(&g, 2, 30, 50, 10.75, {1, 1, 0, 0.3})}
			mid := [?]gpu.Quad{quad(&g, 0, 20, 64, 3.5, {1, 1, 1, 0.5})}
			spans := [?][]gpu.Quad{a[:], b[:]}
			sc := Scene{clear = {0.1, 0.2, 0.3, 0.5}, spans = spans[:], mid = mid[:]}
			check_analytic(t, &g, "translucent", &sc, 1)
		}
	}
}
