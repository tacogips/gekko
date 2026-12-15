#+test
#+build darwin
package gekko_paths

// Test-only f64 reference for paths. It works from the ORIGINAL commands only: it shares no
// code with prepared edges, bands, stroke polygons or the production flattener. Curves are
// sampled uniformly with Bernstein polynomials, fills use signed LEFT-ray crossings with
// ties complementary to the shader's right-ray rule, strokes use analytic segment, join and
// cap predicates, and dashes use cumulative arc length intervals.

import "core:math"
import metal "../metal"

ORACLE_FILL_STEPS :: 1024
ORACLE_STROKE_STEPS :: 256

Opoly :: struct {
	pts:    [dynamic]Point,
	smooth: [dynamic]bool,
	closed: bool,
}

Ostroke :: struct {
	pts:    [dynamic]Point,
	smooth: [dynamic]bool,
	closed: bool,
}

@(private = "file")
new_poly :: proc() -> Opoly {
	return Opoly{pts = make([dynamic]Point, context.temp_allocator), smooth = make([dynamic]bool, context.temp_allocator)}
}

@(private = "file")
op_add :: proc(poly: ^Opoly, p: Point, smooth: bool) {
	n := len(poly.pts)
	if n > 0 {
		l := poly.pts[n - 1]
		if abs(l.x - p.x) < 1e-9 && abs(l.y - p.y) < 1e-9 {return}
	}
	append(&poly.pts, p)
	append(&poly.smooth, smooth)
}

// All temporary storage comes from context.temp_allocator.
oracle_flatten :: proc(cmds: []Command, steps: int) -> [dynamic]Opoly {
	out := make([dynamic]Opoly, context.temp_allocator)
	cur, start: Point
	active := false
	for c in cmds {
		switch c.verb {
		case .Move:
			append(&out, new_poly())
			op_add(&out[len(out) - 1], c.p[0], false)
			cur = c.p[0]
			start = cur
			active = true
		case .Line, .Quadratic, .Cubic:
			if !active {
				append(&out, new_poly())
				op_add(&out[len(out) - 1], cur, false)
				active = true
			}
			poly := &out[len(out) - 1]
			#partial switch c.verb {
			case .Line:
				op_add(poly, c.p[0], false)
				cur = c.p[0]
			case .Quadratic:
				for k in 1 ..= steps {
					t := f64(k) / f64(steps)
					u := 1 - t
					pt := cur * (u * u) + c.p[0] * (2 * u * t) + c.p[1] * (t * t)
					op_add(poly, pt, k < steps)
				}
				cur = c.p[1]
			case .Cubic:
				for k in 1 ..= steps {
					t := f64(k) / f64(steps)
					u := 1 - t
					pt := cur * (u * u * u) + c.p[0] * (3 * u * u * t) + c.p[1] * (3 * u * t * t) + c.p[2] * (t * t * t)
					op_add(poly, pt, k < steps)
				}
				cur = c.p[2]
			}
		case .Close:
			if active {
				poly := &out[len(out) - 1]
				poly.closed = true
				n := len(poly.pts)
				if n > 1 {
					f, l := poly.pts[0], poly.pts[n - 1]
					if abs(f.x - l.x) < 1e-9 && abs(f.y - l.y) < 1e-9 {
						pop(&poly.pts)
						pop(&poly.smooth)
					}
				}
				active = false
			}
			cur = start
		}
	}
	return out
}

@(private = "file")
vlen :: proc(a: Point) -> f64 {
	return math.sqrt(a.x * a.x + a.y * a.y)
}

@(private = "file")
dot2 :: proc(a, b: Point) -> f64 {
	return a.x * b.x + a.y * b.y
}

@(private = "file")
cross2 :: proc(a, b: Point) -> f64 {
	return a.x * b.y - a.y * b.x
}

@(private = "file")
lerp2 :: proc(a, b: Point, t: f64) -> Point {
	return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t}
}

@(private = "file")
seg_hit :: proc(a, b: Point, r: f64, q: Point) -> bool {
	d := b - a
	l := vlen(d)
	if !(l > 0) {return false}
	d = d * (1 / l)
	w := q - a
	t := dot2(w, d)
	return t >= 0 && t <= l && abs(cross2(d, w)) <= r
}

@(private = "file")
disc_hit :: proc(c: Point, r: f64, q: Point) -> bool {
	d := q - c
	return d.x * d.x + d.y * d.y <= r * r
}

@(private = "file")
convex_hit :: proc(poly: []Point, q: Point) -> bool {
	pos, neg := false, false
	n := len(poly)
	for i in 0 ..< n {
		a, b := poly[i], poly[(i + 1) % n]
		c := cross2(b - a, q - a)
		if c > 0 {pos = true}
		if c < 0 {neg = true}
	}
	return !(pos && neg)
}

@(private = "file")
join_hit :: proc(v, prev, next: Point, smooth: bool, r: f64, join: Join_Style, limit: f64, q: Point) -> bool {
	du, dw := v - prev, next - v
	lu, lw := vlen(du), vlen(dw)
	if !(lu > 0) || !(lw > 0) {return false}
	u, w := du * (1 / lu), dw * (1 / lw)
	cr, dt := cross2(u, w), dot2(u, w)
	eff := join
	if smooth && dt >= 0 {eff = .Round}
	if abs(cr) < 1e-12 {
		if dt > 0 {return false}
		return eff == .Round && disc_hit(v, r, q)
	}
	sgn := -1.0 if cr > 0 else 1.0
	o_in := Point{-u.y, u.x} * (sgn * r)
	o_out := Point{-w.y, w.x} * (sgn * r)
	switch eff {
	case .Round:
		// Only the exterior sector lies beyond both incident segment ends.
		// A full disc would extend short dashed segments past their butt caps.
		return dot2(q - v, u) >= 0 && dot2(q - v, w) <= 0 && disc_hit(v, r, q)
	case .Bevel:
		return convex_hit([]Point{v, v + o_in, v + o_out}, q)
	case .Miter:
		turn := math.atan2(abs(cr), dt)
		ratio := 1 / math.cos(turn * 0.5)
		if ratio <= limit {
			bis := o_in + o_out
			bl := vlen(bis)
			tip := v + bis * (r * ratio / bl)
			return convex_hit([]Point{v, v + o_in, tip, v + o_out}, q)
		}
		return convex_hit([]Point{v, v + o_in, v + o_out}, q)
	}
	return false
}

@(private = "file")
cap_hit :: proc(p, d: Point, r: f64, style: Cap_Style, q: Point) -> bool {
	switch style {
	case .Butt:
		return false
	case .Square:
		l := Point{-d.y, d.x} * r
		return convex_hit([]Point{p - l, p + l, p + l + d * r, p - l + d * r}, q)
	case .Round:
		return disc_hit(p, r, q) && dot2(q - p, d) >= 0
	}
	return false
}

@(private = "file")
stroke_hit :: proc(strokes: []Ostroke, st: Stroke_Style, q: Point) -> bool {
	r := st.width * 0.5
	for s in strokes {
		n := len(s.pts)
		if n < 2 {continue}
		m := n if s.closed else n - 1
		for j in 0 ..< m {
			if seg_hit(s.pts[j], s.pts[(j + 1) % n], r, q) {return true}
		}
		k0, k1 := 0, n
		if !s.closed {
			k0, k1 = 1, n - 1
		}
		for k in k0 ..< k1 {
			prev := s.pts[(k - 1 + n) % n]
			next := s.pts[(k + 1) % n]
			if join_hit(s.pts[k], prev, next, s.smooth[k], r, st.join, st.miter_limit, q) {return true}
		}
		if !s.closed {
			d0 := s.pts[0] - s.pts[1]
			l0 := vlen(d0)
			if l0 > 0 && cap_hit(s.pts[0], d0 * (1 / l0), r, st.cap, q) {return true}
			d1 := s.pts[n - 1] - s.pts[n - 2]
			l1 := vlen(d1)
			if l1 > 0 && cap_hit(s.pts[n - 1], d1 * (1 / l1), r, st.cap, q) {return true}
		}
	}
	return false
}

// Cumulative arc length dashing of one polyline. Intervals come from a cycle walk starting
// at -phase; points inside an interval are interpolated from the cumulative table.
@(private = "file")
oracle_dash :: proc(poly: Opoly, dash: []f64, phase: f64) -> [dynamic]Ostroke {
	out := make([dynamic]Ostroke, context.temp_allocator)
	n := len(poly.pts)
	if n < 2 {return out}
	m := n if poly.closed else n - 1
	cum := make([]f64, m + 1, context.temp_allocator)
	for j in 0 ..< m {
		cum[j + 1] = cum[j] + vlen(poly.pts[(j + 1) % n] - poly.pts[j])
	}
	total := cum[m]
	pe := make([dynamic]f64, context.temp_allocator)
	for d in dash {append(&pe, d)}
	if len(dash) % 2 == 1 {
		for d in dash {append(&pe, d)}
	}
	cycle := 0.0
	for d in pe {cycle += d}
	ph := math.mod(phase, cycle)
	if ph < 0 {ph += cycle}

	Interval :: struct {
		a, b: f64,
	}
	ivs := make([dynamic]Interval, context.temp_allocator)
	cs := -ph
	for cs < total {
		for L, k in pe {
			a, b := max(cs, 0), min(cs + L, total)
			if k % 2 == 0 && a < b {append(&ivs, Interval{a, b})}
			cs += L
		}
	}

	point_at :: proc(poly: Opoly, cum: []f64, m, n: int, s: f64) -> Point {
		j := 0
		for j + 1 < m && cum[j + 1] <= s {j += 1}
		l := cum[j + 1] - cum[j]
		t := 0.0 if !(l > 0) else (s - cum[j]) / l
		return lerp2(poly.pts[j], poly.pts[(j + 1) % n], clamp(t, 0, 1))
	}
	build :: proc(poly: Opoly, cum: []f64, m, n: int, iv: Interval) -> Ostroke {
		s := Ostroke {
			pts    = make([dynamic]Point, context.temp_allocator),
			smooth = make([dynamic]bool, context.temp_allocator),
		}
		add :: proc(target: ^Ostroke, p: Point, sm: bool) {
			if len(target.pts) > 0 {
				l := target.pts[len(target.pts) - 1]
				if abs(l.x - p.x) < 1e-9 && abs(l.y - p.y) < 1e-9 {return}
			}
			append(&target.pts, p)
			append(&target.smooth, sm)
		}
		add(&s, point_at(poly, cum, m, n, iv.a), false)
		for k in 1 ..< m {
			if cum[k] > iv.a && cum[k] < iv.b {
				add(&s, poly.pts[k % n], poly.smooth[k % n])
			}
		}
		add(&s, point_at(poly, cum, m, n, iv.b), false)
		return s
	}

	if len(ivs) == 0 {return out}
	if poly.closed && ivs[0].a <= 1e-12 && ivs[len(ivs) - 1].b >= total - 1e-12 {
		if len(ivs) == 1 {
			full := Ostroke {
				pts    = make([dynamic]Point, context.temp_allocator),
				smooth = make([dynamic]bool, context.temp_allocator),
				closed = true,
			}
			for p, i in poly.pts {
				append(&full.pts, p)
				append(&full.smooth, poly.smooth[i])
			}
			append(&out, full)
			return out
		}
		first := build(poly, cum, m, n, ivs[0])
		last := build(poly, cum, m, n, ivs[len(ivs) - 1])
		for i in 1 ..< len(first.pts) {
			append(&last.pts, first.pts[i])
			append(&last.smooth, first.smooth[i])
		}
		for i in 1 ..< len(ivs) - 1 {
			append(&out, build(poly, cum, m, n, ivs[i]))
		}
		append(&out, last)
		return out
	}
	for iv in ivs {
		append(&out, build(poly, cum, m, n, iv))
	}
	return out
}

// Coverage count 0..16 of every target pixel for one paint. Temp-allocated.
oracle_coverage :: proc(cmds: []Command, style: Style, target: Target, clip: metal.Rect) -> []u8 {
	w, h := target.pixels.x, target.pixels.y
	cov := make([]u8, w * h, context.temp_allocator)
	sx_scale := f64(w) / target.logical.x
	sy_scale := f64(h) / target.logical.y
	cx0 := clamp(clip.x * sx_scale, 0, f64(w))
	cy0 := clamp(clip.y * sy_scale, 0, f64(h))
	cx1 := clamp((clip.x + clip.width) * sx_scale, 0, f64(w))
	cy1 := clamp((clip.y + clip.height) * sy_scale, 0, f64(h))
	if !(cx0 < cx1) || !(cy0 < cy1) {return cov}

	fill: bool
	rule: Fill_Rule
	stroke: Stroke_Style
	polys: [dynamic]Opoly
	strokes := make([dynamic]Ostroke, context.temp_allocator)
	switch s in style {
	case Fill_Style:
		fill = true
		rule = s.rule
		polys = oracle_flatten(cmds, ORACLE_FILL_STEPS)
		for &p in polys {
			for &pt in p.pts {
				pt = {pt.x * sx_scale, pt.y * sy_scale}
			}
		}
	case Stroke_Style:
		stroke = s
		polys = oracle_flatten(cmds, ORACLE_STROKE_STEPS)
		if s.width > 0 {
			for p in polys {
				if len(s.dash) > 0 {
					for d in oracle_dash(p, s.dash, s.phase) {append(&strokes, d)}
				} else {
					append(&strokes, Ostroke{pts = p.pts, smooth = p.smooth, closed = p.closed})
				}
			}
		}
	}

	for y in 0 ..< h {
		for x in 0 ..< w {
			count := 0
			for j in 0 ..< 4 {
				sy := f64(y) + f64(2 * j + 1) / 8
				for i in 0 ..< 4 {
					sx := f64(x) + f64(2 * i + 1) / 8
					if !(sx >= cx0 && sx < cx1 && sy >= cy0 && sy < cy1) {continue}
					hit: bool
					if fill {
						cnt, signed := 0, 0
						for p in polys {
							n := len(p.pts)
							if n < 3 {continue}
							for e in 0 ..< n {
								a, b := p.pts[e], p.pts[(e + 1) % n]
								dir := 1
								if a.y > b.y {
									a, b = b, a
									dir = -1
								}
								if a.y == b.y || !(sy >= a.y && sy < b.y) {continue}
								right := (sx - a.x) * (b.y - a.y) < (sy - a.y) * (b.x - a.x)
								if !right {
									cnt += 1
									signed += dir
								}
							}
						}
						hit = (cnt % 2 == 1) if rule == .Even_Odd else (signed != 0)
					} else {
						hit = stroke_hit(strokes[:], stroke, {sx / sx_scale, sy / sy_scale})
					}
					if hit {count += 1}
				}
			}
			cov[y * w + x] = u8(count)
		}
	}
	return cov
}

// Source-over of one paint with UNorm rounding per paint, on RGBA bytes.
oracle_compose :: proc(img: []u8, cov: []u8, color: [4]f32) {
	for i in 0 ..< len(cov) {
		if cov[i] == 0 {continue}
		a := f64(color[3]) * f64(cov[i]) / 16
		for c in 0 ..< 3 {
			d := f64(img[4 * i + c]) / 255
			v := f64(color[c]) * a + d * (1 - a)
			img[4 * i + c] = u8(clamp(math.round(255 * v), 0, 255))
		}
		d := f64(img[4 * i + 3]) / 255
		img[4 * i + 3] = u8(clamp(math.round(255 * (a + d * (1 - a))), 0, 255))
	}
}


// True for pixels whose 3x3 neighborhood has a partially covered pixel in any layer.
oracle_boundary_mask :: proc(covs: [][]u8, w, h: int) -> []bool {
	mask := make([]bool, w * h, context.temp_allocator)
	for cov in covs {
		for y in 0 ..< h {
			for x in 0 ..< w {
				c := cov[y * w + x]
				if c == 0 || c == 16 {continue}
				for dy in -1 ..= 1 {
					for dx in -1 ..= 1 {
						nx, ny := x + dx, y + dy
						if nx >= 0 && ny >= 0 && nx < w && ny < h {mask[ny * w + nx] = true}
					}
				}
			}
		}
	}
	return mask
}
