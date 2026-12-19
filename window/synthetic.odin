#+build darwin
package window

// Synthetic input for unattended smoke runs. Events are built natively and sent
// only to THIS window or its view. Nothing is posted to
// the application queue, injected globally or allowed to move the cursor.

import "base:intrinsics"
import AK "vendor:darwin/AppKit"
import CG "core:sys/darwin/CoreGraphics"
import CF "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"

Synthetic_Scroll :: struct {
	dx, dy:  f64, // native scrollingDeltaX/Y of the created event
	precise: bool, // native hasPreciseScrollingDeltas
}

// The scripted NSEvent currently being delivered by this library (identity only), so a
// host can distinguish scripted events from real ones during synchronous delivery.
synthetic_event :: proc(w: ^Window) -> rawptr {
	return w.native_state.synthetic
}

// Sends a mouse event at a top-left logical point to this view's responder method.
// Supports Move, Down, Drag and Up. through_window lets AppKit select
// the target, including first-click policy and drag capture. A true result
// means the event was sent, not that a responder accepted it.
send_synthetic_mouse :: proc(w: ^Window, kind: Pointer_Kind, x, y: f64, through_window := false) -> bool {
	ns := &w.native_state
	if ns.view == nil || ns.window == nil || !ns.bound {
		return false
	}
	b := ns.view->bounds()
	u, v, ok := from_top_left(x, y, f64(b.origin.x), f64(b.origin.y), f64(b.size.width), f64(b.size.height))
	if !ok {
		return false
	}
	in_window := ns.view->convertPoint_toView(NS.Point{NS.Float(u), NS.Float(v)}, nil)
	et := AK.EventType.MouseMoved
	pressure: f32 = 1
	#partial switch kind {
	case .Move:
		pressure = 0
	case .Down:
		et = .LeftMouseDown
	case .Drag:
		et = .LeftMouseDragged
	case .Up:
		et = .LeftMouseUp
		pressure = 0
	case:
		return false
	}
	ns.event_number += 1
	ev := AK.Event.mouseEventWithType(et, in_window, {}, 0, ns.window->windowNumber(), nil, NS.Integer(ns.event_number), 1, pressure)
	if ev == nil {
		return false
	}
	prev := ns.synthetic
	ns.synthetic = ev
	defer ns.synthetic = prev
	if through_window {
		ns.window->sendEvent(ev)
		return true
	}
	// objc_send needs constant selectors.
	#partial switch kind {
	case .Move:
		intrinsics.objc_send(nil, ns.view, "mouseMoved:", ev)
	case .Down:
		intrinsics.objc_send(nil, ns.view, "mouseDown:", ev)
	case .Drag:
		intrinsics.objc_send(nil, ns.view, "mouseDragged:", ev)
	case .Up:
		intrinsics.objc_send(nil, ns.view, "mouseUp:", ev)
	}
	return true
}

// Creates a pixel-unit scroll event with distinct signed axes via CoreGraphics, wraps
// it as an NSEvent, balances the CG reference and sends `scrollWheel:` to this view.
// The native deltas are returned for comparison with what the host received.
send_synthetic_scroll :: proc(w: ^Window, vertical, horizontal: i32) -> (Synthetic_Scroll, bool) {
	ns := &w.native_state
	if ns.view == nil || !ns.bound {
		return {}, false
	}
	cg := CG.EventCreateScrollWheelEvent2(nil, .Pixel, 2, vertical, horizontal, 0)
	if cg == nil {
		return {}, false
	}
	defer CF.Release(auto_cast cg)
	ev := AK.Event.eventWithCGEvent(cg)
	if ev == nil {
		return {}, false
	}
	native := Synthetic_Scroll {
		dx      = f64(ev->scrollingDeltaX()),
		dy      = f64(ev->scrollingDeltaY()),
		precise = bool(ev->hasPreciseScrollingDeltas()),
	}
	if !finite(native.dx) || !finite(native.dy) || (vertical != 0 && native.dy == 0) || (horizontal != 0 && native.dx == 0) || (vertical == 0 && horizontal == 0) {
		return native, false // a scroll with no native delta proves nothing
	}
	ns.synthetic = ev
	defer ns.synthetic = nil
	intrinsics.objc_send(nil, ns.view, "scrollWheel:", ev)
	return native, true
}

// Changes this window's content size by a known amount (AppKit resize path).
resize_content_by :: proc(w: ^Window, dw, dh: f64) -> bool {
	ns := &w.native_state
	if ns.view == nil || ns.window == nil {
		return false
	}
	b := ns.view->bounds()
	nw, nh := f64(b.size.width) + dw, f64(b.size.height) + dh
	if !finite(nw) || !finite(nh) || !(nw > 0) || !(nh > 0) {
		return false
	}
	ns.window->setContentSize(NS.Size{NS.Float(nw), NS.Float(nh)})
	return true
}
