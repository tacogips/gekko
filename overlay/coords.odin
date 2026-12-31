// Borderless, non-activating pixel overlay panel and multi-screen coordinate helpers.
// Points use top-left origin on the primary screen (NSScreen.screens[0]), y downwards.
package gekko_overlay

import "core:math"

Rect :: struct {
	x, y, w, h: f64,
}

Screen :: struct {
	frame:   Rect, // full display bounds in primary top-left points
	visible: Rect, // usable display bounds excluding menu bar and Dock
	scale:   f64,  // backing scale factor (pixels per point)
}

// Premultiplied BGRA8 pixel buffer borrowed for the duration of `present`.
// Row y starts at data[y * stride].
Image :: struct {
	data:   []u8,
	width:  int,
	height: int,
	stride: int,
}

Pointer_Proc :: proc(user: rawptr, x, y: f64) // view-local points, top-left origin, y down
Scroll_Proc :: proc(user: rawptr, x, y, dx, dy: f64) // view-local point + native scrollingDeltaX/Y

Hooks :: struct {
	user:         rawptr,
	pointer_down: Pointer_Proc,
	pointer_move: Pointer_Proc,
	scroll:       Scroll_Proc,
}

Error :: enum u8 {
	None,
	Not_Main_Thread,
	Nil_Overlay,
	Already_Initialized,
	Not_Initialized,
	Invalid_Argument,
	No_Screens,
	Out_Of_Memory,
	Native_Failure,
}

// Opaque handle owning one native overlay panel. Zero means uninitialized.
// Never copy a live Overlay; pass by pointer and release with `destroy`.
Overlay :: struct {
	state: rawptr,
}

// Converts between Cocoa screen coordinates (bottom-left of primary screen, y up)
// and overlay coordinates (top-left of primary screen, y down). Self-inverse.
from_cocoa :: proc "contextless" (rect: Rect, primary_height: f64) -> Rect {
	return Rect{
		x = rect.x,
		y = primary_height - (rect.y + rect.h),
		w = rect.w,
		h = rect.h,
	}
}

// Inverse of `from_cocoa` (identical formula).
to_cocoa :: proc "contextless" (rect: Rect, primary_height: f64) -> Rect {
	return from_cocoa(rect, primary_height)
}

// Converts one screen's Cocoa frame and visible frame into overlay coordinates.
screen_from_cocoa :: proc "contextless" (frame, visible: Rect, scale, primary_height: f64) -> Screen {
	return Screen{
		frame   = from_cocoa(frame, primary_height),
		visible = from_cocoa(visible, primary_height),
		scale   = scale,
	}
}

// Selects the screen containing (x, y) in top-left primary coordinates, or the
// nearest screen by Euclidean distance to its frame when (x, y) lies on a boundary
// or outside all displays. Returns false for empty screens or non-finite points.
screen_for_point :: proc "contextless" (screens: []Screen, x, y: f64) -> (Screen, bool) {
	if len(screens) == 0 || !is_finite(x) || !is_finite(y) {
		return {}, false
	}
	for s in screens {
		f := s.frame
		if !rect_valid(f) {
			continue
		}
		if x >= f.x && x < f.x + f.w && y >= f.y && y < f.y + f.h {
			return s, true
		}
	}
	best_idx := -1
	best_dist := math.inf_f64(1)
	for s, i in screens {
		f := s.frame
		if !rect_valid(f) {
			continue
		}
		cx := clamp(x, f.x, f.x + f.w)
		cy := clamp(y, f.y, f.y + f.h)
		dx := x - cx
		dy := y - cy
		d2 := dx * dx + dy * dy
		if best_idx < 0 || d2 < best_dist {
			best_idx = i
			best_dist = d2
		}
	}
	if best_idx < 0 {
		return {}, false
	}
	return screens[best_idx], true
}

@(private)
is_finite :: proc "contextless" (v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private)
rect_valid :: proc "contextless" (r: Rect) -> bool {
	return is_finite(r.x) && is_finite(r.y) && is_finite(r.w) && is_finite(r.h) && r.w > 0 && r.h > 0
}

@(private)
image_valid :: proc "contextless" (img: Image) -> bool {
	if img.width <= 0 || img.height <= 0 {
		return false
	}
	if img.width > max(int) / 4 {
		return false
	}
	row_bytes := img.width * 4
	if img.stride < row_bytes {
		return false
	}
	if img.height > max(int) / row_bytes {
		return false
	}
	if img.height > 1 && img.height - 1 > (max(int) - row_bytes) / img.stride {
		return false
	}
	needed := (img.height - 1) * img.stride + row_bytes
	return len(img.data) >= needed
}
