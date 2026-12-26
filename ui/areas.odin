package ui

// Half-open rectangle and segment arithmetic for any float struct shaped {x0, y0, x1, y1},
// {left, top, width, height}, {x, y, width, height} or {x, y, w, h}. A rectangle holds its
// left and top edge and not its right and bottom edge. Zero or negative extent, or a NaN
// edge, is empty: it holds nothing, meets nothing and outputs nothing. Infinite edges are
// allowed and an extent that overflows counts as infinite. Calculations use f64; the far
// edge is summed first in the rectangle's own type, so f32 edges agree with what is drawn.
// Results are exact where the rectangle's own type can represent them. A computed edge that it
// cannot represent is rounded: {x0, y0, x1, y1} edges to the nearest value, and results with
// an extent can also move the far edge by one rounding step; they are exact on a dyadic grid
// such as half points while the magnitudes stay within the type's precision.

import "base:intrinsics"

// left, top, right, bottom
@(private)
Edges :: [4]f64

@(private)
edges_of :: proc "contextless" (r: $R) -> Edges {
	when intrinsics.type_has_field(R, "x0") {
		#assert(intrinsics.type_is_float(type_of(r.x0)))
		return {f64(r.x0), f64(r.y0), f64(r.x1), f64(r.y1)}
	} else when intrinsics.type_has_field(R, "left") {
		#assert(intrinsics.type_is_float(type_of(r.left)))
		return {f64(r.left), f64(r.top), f64(r.left + r.width), f64(r.top + r.height)}
	} else when intrinsics.type_has_field(R, "width") {
		#assert(intrinsics.type_is_float(type_of(r.x)))
		return {f64(r.x), f64(r.y), f64(r.x + r.width), f64(r.y + r.height)}
	} else {
		#assert(intrinsics.type_is_float(type_of(r.x)))
		return {f64(r.x), f64(r.y), f64(r.x + r.w), f64(r.y + r.h)}
	}
}

@(private)
area_of :: proc "contextless" ($R: typeid, e: Edges) -> (r: R) {
	when intrinsics.type_has_field(R, "x0") {
		T :: type_of(r.x0)
		r.x0, r.y0, r.x1, r.y1 = T(e[0]), T(e[1]), T(e[2]), T(e[3])
	} else when intrinsics.type_has_field(R, "left") {
		T :: type_of(r.left)
		r.left, r.top, r.width, r.height = T(e[0]), T(e[1]), T(e[2]) - T(e[0]), T(e[3]) - T(e[1])
	} else when intrinsics.type_has_field(R, "width") {
		T :: type_of(r.x)
		r.x, r.y, r.width, r.height = T(e[0]), T(e[1]), T(e[2]) - T(e[0]), T(e[3]) - T(e[1])
	} else {
		T :: type_of(r.x)
		r.x, r.y, r.w, r.h = T(e[0]), T(e[1]), T(e[2]) - T(e[0]), T(e[3]) - T(e[1])
	}
	return
}

@(private)
edges_some :: proc "contextless" (e: Edges) -> bool {return e[0] < e[2] && e[1] < e[3]} // false for NaN

@(private)
edges_meet :: proc "contextless" (a, b: Edges) -> (e: Edges, ok: bool) {
	if !edges_some(a) || !edges_some(b) {return}
	e = {max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3])}
	if !edges_some(e) {return {}, false}
	return e, true
}

@(private)
edges_outside :: proc "contextless" (c, hole: Edges) -> (out: [4]Edges, n: int) {
	if !edges_some(c) {return}
	h, hit := edges_meet(c, hole)
	if !hit {
		out[0] = c
		return out, 1
	}
	for part in ([4]Edges{{c[0], c[1], c[2], h[1]}, {c[0], h[3], c[2], c[3]}, {c[0], h[1], h[0], h[3]}, {h[2], h[1], c[2], h[3]}}) {
		if edges_some(part) {
			out[n] = part
			n += 1
		}
	}
	return
}

// True when the rectangle holds no point.
area_empty :: proc "contextless" (r: $R) -> bool {return !edges_some(edges_of(r))}

// Half-open hit test; a NaN point is never inside. Unlike rect_contains, an infinite edge
// is allowed here.
area_contains :: proc "contextless" (r: $R, x: $X, y: $Y) -> bool {
	e, px, py := edges_of(r), f64(x), f64(y)
	return px >= e[0] && px < e[2] && py >= e[1] && py < e[3]
}

// The shared area. A failed result is the zero value with ok = false.
area_intersect :: proc "contextless" (a, b: $R) -> (r: R, ok: bool) {
	e := edges_meet(edges_of(a), edges_of(b)) or_return
	return area_of(R, e), true
}

// Moves every edge inward by d; negative d grows. An empty input stays empty. A frame of
// width w is area_outside(r, area_inset(r, w)); if the inset fails the frame fills r. A success
// is never empty: a result that collapses when converted to r's own type fails as zero.
area_inset :: proc "contextless" (r: $R, d: f64) -> (out: R, ok: bool) {
	e := edges_of(r)
	if !edges_some(e) {return}
	e = {e[0] + d, e[1] + d, e[2] - d, e[3] - d}
	if !edges_some(e) {return}
	converted := area_of(R, e)
	if area_empty(converted) {return}
	return converted, true
}

// r without hole, as disjoint pieces: above, below, left, right. Empty pieces are left out.
// No overlap returns r itself; an empty r returns 0.
area_outside :: proc "contextless" (r, hole: $R) -> (out: [4]R, n: int) {
	parts: [4]Edges
	parts, n = edges_outside(edges_of(r), edges_of(hole))
	for p, i in parts[:n] {out[i] = area_of(R, p)}
	return
}

// r without every hole, applying holes in order. If out is too small: n = 0, ok = false, and
// out may be partly written. Each hole splits a piece into at most 4, so two holes need at most
// 16 entries (9 occur); a smaller buffer can fail. Recursion depth is len(holes).
area_outside_all :: proc "contextless" (r: $R, holes: []R, out: []R) -> (n: int, ok: bool) {
	put :: proc "contextless" (c: Edges, holes, out: []R, n: ^int) -> bool {
		if len(holes) == 0 {
			if !edges_some(c) {return true}
			if n^ == len(out) {return false}
			out[n^] = area_of(R, c)
			n^ += 1
			return true
		}
		parts, count := edges_outside(c, edges_of(holes[0]))
		for p in parts[:count] {
			if !put(p, holes[1:], out, n) {return false}
		}
		return true
	}
	if !put(edges_of(r), holes, out, &n) {return 0, false}
	return n, true
}

// The parameters t0 <= t1 in 0..1 of the part of segment a-b inside r. Uses the closed box,
// so a segment along the right edge survives. A non-finite delta fails.
area_clip_segment :: proc "contextless" (a, b: [2]f64, r: $R) -> (t0, t1: f64, ok: bool) {
	e := edges_of(r)
	d := b - a
	if !edges_some(e) || !(abs(d.x) <= max(f64) && abs(d.y) <= max(f64)) {return}
	t1 = 1
	for i in 0 ..< 2 {
		if d[i] == 0 {
			if !(a[i] >= e[i] && a[i] <= e[i + 2]) {return 0, 0, false}
			continue
		}
		u, v := (e[i] - a[i]) / d[i], (e[i + 2] - a[i]) / d[i]
		t0, t1 = max(t0, min(u, v)), min(t1, max(u, v))
	}
	if t0 > t1 {return 0, 0, false}
	return t0, t1, true
}
