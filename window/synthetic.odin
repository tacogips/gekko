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

// The order of Modifier matches the eight AppKit device-independent bits.
// Replace any physical keyboard state captured at CG event creation.
@(private)
set_scroll_modifiers :: proc(event: CG.EventRef, modifiers: Modifiers) {
	CG.EventSetFlags(event, transmute(CG.EventFlags)(u64(transmute(u8)modifiers) << 16))
}

// Creates a pixel-unit scroll event with distinct signed axes via CoreGraphics, wraps
// it as an NSEvent and balances the CG reference. With no target this
// sends scrollWheel: to this view. With a target it uses the scroll hook
// at the specified logical point, independent of the current cursor.
// The native deltas are returned for comparison with what the host received.
send_synthetic_scroll :: proc(w: ^Window, vertical, horizontal: i32, at: ^[2]f64 = nil, modifiers: Modifiers = {}) -> (Synthetic_Scroll, bool) {
	if w == nil {return {},false}
	ns := &w.native_state
	if ns.view == nil || !ns.bound {
		return {}, false
	}
	cg := CG.EventCreateScrollWheelEvent2(nil, .Pixel, 2, vertical, horizontal, 0)
	if cg == nil {
		return {}, false
	}
	defer CF.Release(auto_cast cg)
	set_scroll_modifiers(cg, modifiers)
	ev := AK.Event.eventWithCGEvent(cg)
	if ev == nil {
		return {}, false
	}
	flags := transmute(u64)ev->modifierFlags()
	if modifiers_from_flags(flags) != modifiers {return {},false}
	native := Synthetic_Scroll {
		dx      = f64(ev->scrollingDeltaX()),
		dy      = f64(ev->scrollingDeltaY()),
		precise = bool(ev->hasPreciseScrollingDeltas()),
	}
	if !finite(native.dx) || !finite(native.dy) || (vertical != 0 && native.dy == 0) || (horizontal != 0 && native.dx == 0) || (vertical == 0 && horizontal == 0) {
		return native, false // a scroll with no native delta proves nothing
	}
	prev := ns.synthetic
	ns.synthetic = ev
	defer ns.synthetic = prev
	// A CG scroll event has no window association. For an explicit
	// view-local target, dispatch the measured deltas through the window
	// hook without depending on the system cursor or display origin.
	if at != nil {
		if !finite(at.x) || !finite(at.y) || w.hooks.scroll == nil {return native,false}
		return native, window_deliver_scroll(w, {
			x=at.x, y=at.y, dx=native.dx, dy=native.dy, precise=native.precise,
			flags=flags, modifiers=modifiers_from_flags(flags),
		})
	}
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

// The caller's autorelease pool owns the returned event through synchronous delivery.
@(private = "file")
synthetic_key_event :: proc(ns: ^Native_State, kind: Key_Kind, code: u16, chars: string, flags: u64, repeat: bool) -> ^AK.Event {
	text := NS.String.alloc()
	if text == nil {return nil}
	text = text->initWithBytes(raw_data(chars), NS.UInteger(len(chars)), NS.UTF8StringEncoding)
	if text == nil {return nil}
	defer text->release()
	et := AK.EventType.KeyDown if kind == .Down else AK.EventType.KeyUp
	return AK.Event.keyEventWithType(et, {}, transmute(AK.EventModifierFlags)flags, 0,
		ns.window->windowNumber(), nil, text, text, kind == .Down && repeat, code)
}

// Delivers an NSEvent to the bound view only. The return value reports
// dispatch, not consumption. The receiver may forward unhandled keys.
send_synthetic_key :: proc(w: ^Window, kind: Key_Kind, code: u16, chars: string, flags: u64 = 0, repeat := false) -> bool {
	if w == nil || kind != .Down && kind != .Up {return false}
	ns := &w.native_state
	if !ns.bound || ns.view == nil || ns.window == nil {return false}
	NS.scoped_autoreleasepool()
	ev := synthetic_key_event(ns, kind, code, chars, flags, repeat)
	if ev == nil {return false}
	prev := ns.synthetic
	ns.synthetic = ev
	defer ns.synthetic = prev
	if kind == .Down {
		intrinsics.objc_send(nil, ns.view, "keyDown:", ev)
	} else {
		intrinsics.objc_send(nil, ns.view, "keyUp:", ev)
	}
	return true
}

// Sends one scripted key-down to the bound view's performKeyEquivalent:.
// If it declines and fall_through is set, sends the same event to keyDown:.
// handled is the result of performKeyEquivalent: alone.
send_synthetic_key_equivalent :: proc(w: ^Window, code: u16, chars: string, flags: u64 = 0, repeat := false, fall_through := false) -> (sent, handled: bool) {
	if w == nil {return false, false}
	ns := &w.native_state
	if !ns.bound || ns.view == nil || ns.window == nil {return false, false}
	NS.scoped_autoreleasepool()
	ev := synthetic_key_event(ns, .Down, code, chars, flags, repeat)
	if ev == nil {return false, false}
	// lifetime: the native session owns the view throughout synchronous delivery.
	view := ns.view
	prev := ns.synthetic
	ns.synthetic = ev
	defer ns.synthetic = prev
	accepted := intrinsics.objc_send(bool, view, "performKeyEquivalent:", ev)
	if !accepted && fall_through {
		intrinsics.objc_send(nil, view, "keyDown:", ev)
	}
	return true, accepted
}

// Exercise a drawable-only change without resizing the AppKit view. Pass the
// original extent and restore_auto=true to return control to MetalKit.
// The normal frame cycle publishes metrics from the acquired texture.
set_synthetic_drawable_size :: proc(w: ^Window, width, height: int, restore_auto := false) -> bool {
	if w == nil || !w.native_state.bound || width <= 0 || height <= 0 ||
	   width > 16384 || height > 16384 {return false}
	v := w.native_state.view
	if v == nil {return false}
	size := NS.Size{NS.Float(width), NS.Float(height)}
	v->setAutoResizeDrawable(false)
	v->setDrawableSize(size)
	if restore_auto {v->setAutoResizeDrawable(true)}
	window_geometry_changed(w)
	return v->drawableSize() == size && v->autoResizeDrawable() == restore_auto
}
