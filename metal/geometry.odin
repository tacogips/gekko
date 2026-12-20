package gekko_metal

// Pure CPU geometry for the colored quad pass. No Metal types appear here, so the
// coverage rules can be tested without a GPU. See design.md "Coverage and ordering
// invariants" and Geometry.lean for the proved interval facts.

import "core:math"

// Logical points, origin at the view's top left, positive Y down.
Rect :: struct {
	x, y, width, height: f64,
}

// One solid fill. `clip` is the effective (already intersected) content mask.
// `rgba` is straight (non-premultiplied) and normalized to [0,1].
Quad :: struct {
	bounds, clip: Rect,
	rgba:         [4]f32,
}

// Half-open pixel box: left <= x < right, top <= y < bottom.
Pixel_Box :: struct {
	left, top, right, bottom: int,
}

@(private)
finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// True when every component and both far edges are finite and the extent is positive.
rect_valid :: proc(r: Rect) -> bool {
	if !finite(r.x) || !finite(r.y) || !finite(r.width) || !finite(r.height) {
		return false
	}
	if !finite(r.x + r.width) || !finite(r.y + r.height) {
		return false
	}
	return r.width > 0 && r.height > 0
}

color_valid :: proc(c: [4]f32) -> bool {
	for v in c {
		// Written so NaN fails.
		if !(v >= 0 && v <= 1) {
			return false
		}
	}
	return true
}

// Maps a logical edge to the first pixel whose center is not left of it:
// clamp(ceil((e / L) * N - 0.5), 0, N).
edge_to_pixel :: proc(e, length: f64, pixels: int) -> int {
	n := f64(pixels)
	v := math.ceil((e / length) * n - 0.5)
	if !(v > 0) { 	// also catches NaN
		return 0
	}
	if v > n {
		return pixels
	}
	return int(v)
}

// Returns the pixel box covered by `q`, or ok=false when the quad draws nothing.
// `lw`/`lh` are the logical extent, `w`/`h` the attachment's actual pixel extent.
quad_pixel_box :: proc(q: Quad, lw, lh: f64, w, h: int) -> (box: Pixel_Box, ok: bool) {
	if !finite(lw) || !finite(lh) || !(lw > 0) || !(lh > 0) || w <= 0 || h <= 0 {
		return {}, false
	}
	if !rect_valid(q.bounds) || !rect_valid(q.clip) || !color_valid(q.rgba) {
		return {}, false
	}
	if q.rgba[3] == 0 {
		return {}, false
	}

	left := max(q.bounds.x, q.clip.x, 0)
	top := max(q.bounds.y, q.clip.y, 0)
	right := min(q.bounds.x + q.bounds.width, q.clip.x + q.clip.width, lw)
	bottom := min(q.bounds.y + q.bounds.height, q.clip.y + q.clip.height, lh)
	if left >= right || top >= bottom {
		return {}, false
	}

	box = Pixel_Box {
		left   = edge_to_pixel(left, lw, w),
		top    = edge_to_pixel(top, lh, h),
		right  = edge_to_pixel(right, lw, w),
		bottom = edge_to_pixel(bottom, lh, h),
	}
	if box.left >= box.right || box.top >= box.bottom {
		return {}, false
	}
	return box, true
}

// Pixel edge to normalized device coordinates (Y flipped).
ndc_x :: proc(p, w: int) -> f32 {
	return 2 * f32(p) / f32(w) - 1
}

ndc_y :: proc(p, h: int) -> f32 {
	return 1 - 2 * f32(p) / f32(h)
}

// CPU-side ordered triangle record, in normalized device coordinates.
Triangle :: struct {
	vertices: [3][2]f32,
	rgba: [4]f32,
	scissor: Pixel_Box,
	quad_count: int,
}
