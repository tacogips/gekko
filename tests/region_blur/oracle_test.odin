#+build darwin
#+test
package region_blur_tests

// Independent CPU oracle. It shares no code with region_blur: full-resolution
// separable Gaussian to 6 sigma with clamped indices, no downsampling and no
// 3 sigma cutoff, coverage by 16 x 16 point sampling of the true rounded shape,
// then tint and replacement in f64. Pixels are BGRA8 premultiplied bytes.

import "core:math"

// One region in device pixels, restated here so the oracle owns its inputs.
Shape :: struct {
	bx, by, bw, bh: f64,
	cx, cy, cw, ch: f64, // clip
	corner:         f64,
	sigma:          f64,
	tint:           [4]f64, // straight RGBA
	opacity:        f64,
}

Coverage_Class :: enum {
	Outside, // not covered at all
	Full,
	Straight_Partial, // partial along a straight edge
	Corner_Partial, // the corner band, where coverage is approximate
}

Expected_Image :: struct {
	value: [][4]f64, // unrounded levels, BGRA order
	class: []Coverage_Class,
}

// Full-resolution axis matrix: m[i * n + j] is the weight of source index j in
// output i, with indices outside 0 ..< n folded onto the nearest edge.
@(private = "file")
axis_matrix :: proc(n: int, sigma: f64) -> []f64 {
	m := make([]f64, n * n)
	if sigma <= 0 {
		for i in 0 ..< n {m[i * n + i] = 1}
		return m
	}
	reach := int(math.ceil(6 * sigma))
	total := f64(0)
	for k in -reach ..= reach {
		total += math.exp(-f64(k) * f64(k) / (2 * sigma * sigma))
	}
	for i in 0 ..< n {
		for k in -reach ..= reach {
			j := clamp(i + k, 0, n - 1)
			m[i * n + j] += math.exp(-f64(k) * f64(k) / (2 * sigma * sigma)) / total
		}
	}
	return m
}

@(private = "file")
blur_image :: proc(src: []u8, w, h: int, sigma: f64) -> [][4]f64 {
	across := axis_matrix(w, sigma)
	down := axis_matrix(h, sigma)
	defer delete(across)
	defer delete(down)
	mid := make([][4]f64, w * h)
	defer delete(mid)
	for y in 0 ..< h {
		for x in 0 ..< w {
			acc: [4]f64
			for j in 0 ..< w {
				weight := across[x * w + j]
				if weight == 0 {continue}
				p := (y * w + j) * 4
				for c in 0 ..< 4 {acc[c] += weight * f64(src[p + c])}
			}
			mid[y * w + x] = acc
		}
	}
	out := make([][4]f64, w * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			acc: [4]f64
			for j in 0 ..< h {
				weight := down[y * h + j]
				if weight == 0 {continue}
				for c in 0 ..< 4 {acc[c] += weight * mid[j * w + x][c]}
			}
			out[y * w + x] = acc
		}
	}
	return out
}

@(private = "file")
inside_shape :: proc(s: Shape, w, h: int, x, y: f64) -> bool {
	if x < max(s.bx, s.cx, 0) || x >= min(s.bx + s.bw, s.cx + s.cw, f64(w)) {return false}
	if y < max(s.by, s.cy, 0) || y >= min(s.by + s.bh, s.cy + s.ch, f64(h)) {return false}
	r := min(s.corner, s.bw / 2, s.bh / 2)
	if r <= 0 {return true}
	dx := max(s.bx + r - x, x - (s.bx + s.bw - r), 0)
	dy := max(s.by + r - y, y - (s.by + s.bh - r), 0)
	return dx * dx + dy * dy <= r * r
}

// True when the pixel square touches a corner box and lies within one pixel of the arc.
@(private = "file")
corner_band :: proc(s: Shape, x, y: int) -> bool {
	r := min(s.corner, s.bw / 2, s.bh / 2)
	if r <= 0 {return false}
	px, py := f64(x) + 0.5, f64(y) + 0.5
	dx := max(s.bx + r - px, px - (s.bx + s.bw - r), 0)
	dy := max(s.by + r - py, py - (s.by + s.bh - r), 0)
	if dx == 0 || dy == 0 {return false}
	return math.abs(math.sqrt(dx * dx + dy * dy) - r) <= 1
}

@(private = "file")
coverage_of :: proc(s: Shape, w, h, x, y: int) -> f64 {
	hits := 0
	for j in 0 ..< 16 {
		for i in 0 ..< 16 {
			sx := f64(x) + (f64(i) + 0.5) / 16
			sy := f64(y) + (f64(j) + 0.5) / 16
			if inside_shape(s, w, h, sx, sy) {hits += 1}
		}
	}
	return f64(hits) / 256
}

// Regions apply in order over dst, all sampling the same unblurred src.
oracle_compose :: proc(src, dst: []u8, w, h: int, shapes: []Shape) -> (e: Expected_Image) {
	e.value = make([][4]f64, w * h)
	e.class = make([]Coverage_Class, w * h)
	for i in 0 ..< w * h {
		for c in 0 ..< 4 {e.value[i][c] = f64(dst[i * 4 + c])}
	}
	for s in shapes {
		blurred := blur_image(src, w, h, s.sigma)
		defer delete(blurred)
		a := s.tint[3]
		// Premultiplied tint in BGRA order, in levels.
		tint := [4]f64{s.tint[2] * a * 255, s.tint[1] * a * 255, s.tint[0] * a * 255, a * 255}
		for y in 0 ..< h {
			for x in 0 ..< w {
				i := y * w + x
				cov := coverage_of(s, w, h, x, y)
				class := Coverage_Class.Outside
				if s.opacity > 0 && corner_band(s, x, y) {
					class = .Corner_Partial
				} else if cov == 1 {
					class = .Full
				} else if cov > 0 {
					class = .Straight_Partial
				}
				if s.opacity == 0 {class = .Outside}
				if class > e.class[i] {e.class[i] = class}
				m := cov * s.opacity
				for c in 0 ..< 4 {
					colored := tint[c] + (1 - a) * blurred[i][c]
					e.value[i][c] = m * colored + (1 - m) * e.value[i][c]
				}
			}
		}
	}
	return
}

oracle_free :: proc(e: ^Expected_Image) {
	delete(e.value)
	delete(e.class)
	e^ = {}
}

// Largest absolute difference per class, and where the worst excess over the
// per-class tolerance occurs.
Comparison :: struct {
	worst:  [Coverage_Class]f64,
	over:   int,
	x, y:   int,
	got:    [4]u8,
	want:   [4]f64,
}

oracle_compare :: proc(e: Expected_Image, got: []u8, w, h: int, tolerance: [Coverage_Class]f64) -> (c: Comparison) {
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := y * w + x
			class := e.class[i]
			err := f64(0)
			for k in 0 ..< 4 {
				err = max(err, math.abs(e.value[i][k] - f64(got[i * 4 + k])))
			}
			c.worst[class] = max(c.worst[class], err)
			// A tiny slack absorbs f64 rounding in the expected value only.
			if err > tolerance[class] + 1e-9 {
				if c.over == 0 {
					c.x, c.y = x, y
					c.got = {got[i * 4], got[i * 4 + 1], got[i * 4 + 2], got[i * 4 + 3]}
					c.want = e.value[i]
				}
				c.over += 1
			}
		}
	}
	return
}
