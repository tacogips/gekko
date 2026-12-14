package ui

// Geometry for the Gekko scene layer.
//
// Logical view points: top-left origin, positive y down. No AppKit types, no
// allocation, no global state. See design.md "Geometry and paint".

import "core:math"

// Largest finite f32 (FLT_MAX). The internal stand-in for an overflowed +Inf
// maximum in closed comparisons.
F32_MAX: f32 : 0h7F7FFFFF

Point :: [2]f32

// Left, top, width, height in logical points.
Rect :: struct {
	left, top, width, height: f32,
}

// How a command tests containment, for BOTH its own rect and every clip
// boundary (including the viewport).
//   Ordinary  [min, max) on each axis (GPUI Bounds::contains)
//   Overlay   [min, max] on each axis (Bukko OverlayRect::contains_point)
Hit_Mode :: enum u8 {
	Ordinary,
	Overlay,
}

// Endpoint pair per axis. x1/y1 are the f32 sums left+width and top+height, so
// they may be +Inf when finite operands overflow. Equality is preserved: the
// mode is only chosen when a command tests a point.
Bounds :: struct {
	x0, y0, x1, y1: f32,
}

// Effective clip. `empty` is a distinct value for inverted intervals; it is
// never clamped to a zero-size region and stays empty until popped.
Clip :: struct {
	empty: bool,
	b:     Bounds,
}

EMPTY_CLIP :: Clip {
	empty = true,
}

finite :: proc "contextless" (x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

point_finite :: proc "contextless" (p: Point) -> bool {
	return finite(p.x) && finite(p.y)
}

// All components finite and extents nonnegative. Checked before any arithmetic.
rect_valid :: proc "contextless" (r: Rect) -> bool {
	if !finite(r.left) || !finite(r.top) || !finite(r.width) || !finite(r.height) {
		return false
	}
	return r.width >= 0 && r.height >= 0
}

// Endpoint pair of a valid rect (f32 sums, Bukko rounding). ok is false for an
// invalid rect.
rect_bounds :: proc "contextless" (r: Rect) -> (b: Bounds, ok: bool) {
	if !rect_valid(r) {
		return {}, false
	}
	return Bounds{r.left, r.top, r.left + r.width, r.top + r.height}, true
}

// A viewport needs representable endpoints and spans.
viewport_valid :: proc "contextless" (r: Rect) -> bool {
	b, ok := rect_bounds(r)
	if !ok || !finite(b.x1) || !finite(b.y1) {
		return false
	}
	return finite(b.x1 - b.x0) && finite(b.y1 - b.y0)
}

bounds_contains :: proc "contextless" (b: Bounds, p: Point, mode: Hit_Mode) -> bool {
	if !point_finite(p) {
		return false
	}
	switch mode {
	case .Ordinary:
		return p.x >= b.x0 && p.x < b.x1 && p.y >= b.y0 && p.y < b.y1
	case .Overlay:
		// An overflowed +Inf maximum is represented by FLT_MAX: every finite
		// coordinate at or above the minimum passes the upper test.
		return p.x >= b.x0 && p.x <= min(b.x1, F32_MAX) && p.y >= b.y0 && p.y <= min(b.y1, F32_MAX)
	}
	return false
}

// Ordinary half-open containment. Invalid rects and nonfinite points miss.
rect_contains :: proc "contextless" (r: Rect, p: Point) -> bool {
	b, ok := rect_bounds(r)
	return ok && bounds_contains(b, p, .Ordinary)
}

// Bukko overlay containment: all four edges inclusive.
overlay_contains :: proc "contextless" (r: Rect, p: Point) -> bool {
	b, ok := rect_bounds(r)
	return ok && bounds_contains(b, p, .Overlay)
}

clip_from_viewport :: proc "contextless" (r: Rect) -> (c: Clip, ok: bool) {
	if !viewport_valid(r) {
		return {}, false
	}
	b, _ := rect_bounds(r)
	return Clip{b = b}, true
}

// Componentwise max of minima and min of maxima. Inverted result is EMPTY_CLIP;
// touching endpoints stay a (zero-size) nonempty clip so closed commands can
// still hit them. r must be valid.
clip_intersect :: proc "contextless" (parent: Clip, r: Rect) -> Clip {
	if parent.empty || !(parent.b.x0 <= parent.b.x1 && parent.b.y0 <= parent.b.y1) {
		return EMPTY_CLIP
	}
	nb, ok := rect_bounds(r)
	if !ok {
		return EMPTY_CLIP
	}
	b := Bounds {
		x0 = max(parent.b.x0, nb.x0),
		y0 = max(parent.b.y0, nb.y0),
		x1 = min(parent.b.x1, nb.x1),
		y1 = min(parent.b.y1, nb.y1),
	}
	if b.x0 > b.x1 || b.y0 > b.y1 {
		return EMPTY_CLIP
	}
	return Clip{b = b}
}

clip_contains :: proc "contextless" (c: Clip, p: Point, mode: Hit_Mode) -> bool {
	return !c.empty && bounds_contains(c.b, p, mode)
}

// Rasterization bounds: the command rect clipped by its snapshot, as an exact
// rect (never expanded for inclusive input). ok is false when nothing has
// positive area to fill (zero-area fills draw nothing).
raster_bounds :: proc "contextless" (r: Rect, c: Clip) -> (out: Rect, ok: bool) {
	rb, valid := rect_bounds(r)
	// Validate before min/max, which can silently discard a NaN operand.
	if !valid || c.empty || !(c.b.x0 < c.b.x1 && c.b.y0 < c.b.y1) {
		return {}, false
	}
	x0 := max(rb.x0, c.b.x0)
	y0 := max(rb.y0, c.b.y0)
	x1 := min(rb.x1, c.b.x1)
	y1 := min(rb.y1, c.b.y1)
	if !(x1 > x0) || !(y1 > y0) {
		return {}, false
	}
	out = Rect{x0, y0, x1 - x0, y1 - y0}
	// Hand-built clips may span more than F32_MAX; reject overflowed extents.
	if !rect_valid(out) {
		return {}, false
	}
	return out, true
}
