#+build darwin
package gekko_ime

// View <-> screen conversion and the two input-context notifications every text
// host needs. `view` is an NSView. View points have a top-left origin.

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import "../text_index"

@(private = "file")
view_frame :: proc(view: rawptr) -> (v: ^NS.Object, window: ^NS.Object, bounds: NS.Rect, flipped, ok: bool) {
	if view == nil {
		return
	}
	v = (^NS.Object)(view)
	window = intrinsics.objc_send(^NS.Object, v, "window")
	if window == nil {
		return
	}
	bounds = intrinsics.objc_send(NS.Rect, v, "bounds")
	flipped = intrinsics.objc_send(bool, v, "isFlipped")
	ok = true
	return
}

@(private = "file")
finite_rect :: proc(x, y, w, h: f64) -> bool {
	return text_index.finite(x) && text_index.finite(y) && text_index.finite(w) && text_index.finite(h)
}

view_to_screen :: proc(view: rawptr, r: Rect) -> (Rect, bool) {
	v, window, bounds, flipped, ok := view_frame(view)
	if !ok || !finite_rect(r.x, r.y, r.w, r.h) {
		return {}, false
	}
	x := f64(bounds.origin.x) + r.x
	y := f64(bounds.origin.y) + r.y if flipped else f64(bounds.origin.y) + f64(bounds.size.height) - (r.y + r.h)
	local := NS.Rect{{NS.Float(x), NS.Float(y)}, {NS.Float(r.w), NS.Float(r.h)}}
	in_window := intrinsics.objc_send(NS.Rect, v, "convertRect:toView:", local, (^NS.Object)(nil))
	screen := intrinsics.objc_send(NS.Rect, window, "convertRectToScreen:", in_window)
	out := Rect{f64(screen.origin.x), f64(screen.origin.y), f64(screen.size.width), f64(screen.size.height)}
	if !finite_rect(out.x, out.y, out.w, out.h) {
		return {}, false
	}
	return out, true
}

screen_to_view :: proc(view: rawptr, p: Point) -> (Point, bool) {
	v, window, bounds, flipped, ok := view_frame(view)
	if !ok || !text_index.finite(p.x) || !text_index.finite(p.y) {
		return {}, false
	}
	in_window := intrinsics.objc_send(NS.Point, window, "convertPointFromScreen:", NS.Point{NS.Float(p.x), NS.Float(p.y)})
	local := intrinsics.objc_send(NS.Point, v, "convertPoint:fromView:", in_window, (^NS.Object)(nil))
	out := Point{f64(local.x) - f64(bounds.origin.x), f64(local.y) - f64(bounds.origin.y)}
	if !flipped {
		out.y = f64(bounds.origin.y) + f64(bounds.size.height) - f64(local.y)
	}
	if !text_index.finite(out.x) || !text_index.finite(out.y) {
		return {}, false
	}
	return out, true
}

@(private = "file")
input_context :: proc(view: rawptr) -> ^NS.Object {
	if view == nil {
		return nil
	}
	return intrinsics.objc_send(^NS.Object, (^NS.Object)(view), "inputContext")
}

// Candidate geometry changed. A view without an input context is a no-op.
invalidate_coordinates :: proc(view: rawptr) {
	if ctx := input_context(view); ctx != nil {
		intrinsics.objc_send(nil, ctx, "invalidateCharacterCoordinates")
	}
}

// Tells the input method that the host resolved its composition.
discard_marked_text :: proc(view: rawptr) {
	if ctx := input_context(view); ctx != nil {
		intrinsics.objc_send(nil, ctx, "discardMarkedText")
	}
}
