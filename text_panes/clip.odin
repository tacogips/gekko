package gekko_text_panes

import "core:math"
import ime "../ime"

@(private)
finite :: proc(x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

@(private)
valid_part :: proc(r: ime.Rect) -> bool {
	return r.x >= 0 && r.y >= 0 && r.w > 0 && r.h > 0 &&
		finite(r.x + r.w) && finite(r.y + r.h)
}

// Both the input and the parts use the same coordinate system. Parts have positive size.
clip_rect :: proc(r: ime.Rect, parts: []ime.Rect) -> (ime.Rect, bool) {
	if len(parts) == 0 do return {}, false
	best_area: f64
	intersection: ime.Rect
	for p in parts {
		x, y := max(r.x, p.x), max(r.y, p.y)
		w, h := min(r.x+r.w, p.x+p.w)-x, min(r.y+r.h, p.y+p.h)-y
		if w > 0 && h > 0 && w*h > best_area {
			best_area = w*h
			intersection = {x, y, w, h}
		}
	}
	if best_area > 0 do return intersection, true

	nearest := parts[0]
	best_distance := gap(r, nearest)
	for p in parts[1:] {
		distance := gap(r, p)
		if distance < best_distance {
			nearest, best_distance = p, distance
		}
	}
	w := clamp(r.w, min(1, nearest.w), nearest.w)
	h := clamp(r.h, 0, nearest.h)
	x := clamp(r.x, nearest.x, max(nearest.x, nearest.x+nearest.w-w))
	y := clamp(r.y, nearest.y, max(nearest.y, nearest.y+nearest.h-h))
	return {x, y, w, h}, true
}

@(private)
gap :: proc(a, b: ime.Rect) -> f64 {
	x := max(0, a.x-b.x-b.w, b.x-a.x-a.w)
	y := max(0, a.y-b.y-b.h, b.y-a.y-a.h)
	return math.hypot(x, y)
}
