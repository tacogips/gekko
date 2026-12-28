#+build darwin
package window

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

@(private)
BUTTON_ACTIONS :: [?]struct {
	name: cstring,
	button: Mouse_Button,
	kind: Pointer_Kind,
	event_type: AK.EventType,
}{
	{"rightMouseDown:",     .Secondary, .Down, .RightMouseDown},
	{"rightMouseDragged:",  .Secondary, .Drag, .RightMouseDragged},
	{"rightMouseUp:",       .Secondary, .Up,   .RightMouseUp},
	{"otherMouseDown:",     .Middle,    .Down, .OtherMouseDown},
	{"otherMouseDragged:",  .Middle,    .Drag, .OtherMouseDragged},
	{"otherMouseUp:",       .Middle,    .Up,   .OtherMouseUp},
}

// lifetime: AppKit owns self and event; the binding borrows the live window.
@(private)
imp_button :: proc "c" (self: ^MTK.View, sel: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	w := bound_window(self)
	if w == nil || event == nil || !deliverable(w) {return}
	NS.scoped_autoreleasepool()
	for action in BUTTON_ACTIONS {
		if sel != ObjC.sel_registerName(action.name) {continue}
		if action.button == .Middle {
			number := w.native_state.synthetic_button if rawptr(event) == w.native_state.synthetic else
			          intrinsics.objc_send(int, (^NS.Object)(event), "buttonNumber")
			if number != 2 {
				super_event(self, sel, event)
				return
			}
		}
		p, ok := read_pointer(self, event, action.kind)
		if ok && window_deliver_button(w, {action.button, p}) {return}
		if w.hooks.button == nil && deliverable(w) {super_event(self, sel, event)}
		return
	}
}

// An installer may own any of these methods. An inherited implementation
// alone does not account for a failed add on the subclass.
@(private)
add_extra_input :: proc(c, super: NS.Class) -> bool {
	add :: proc(c, super: NS.Class, name: cstring, imp: rawptr) -> bool {
		sel := ObjC.sel_registerName(name)
		if bool(ObjC.class_addMethod(c, sel, auto_cast imp, "v@:@")) {return true}
		local := class_getInstanceMethod(c, sel)
		inherited := class_getInstanceMethod(super, sel)
		return local != nil &&
		       (inherited == nil || method_getImplementation(local) != method_getImplementation(inherited))
	}
	for action in BUTTON_ACTIONS {
		if !add(c, super, action.name, auto_cast imp_button) {return false}
	}
	return add(c, super, "magnifyWithEvent:", auto_cast imp_magnify) &&
	       add(c, super, "cursorUpdate:", auto_cast imp_cursor_update)
}

// Targets only the bound view. True means dispatched, including when a host
// installer handles the event or AppKit forwards it to its next responder.
send_synthetic_button :: proc(w: ^Window, button: Mouse_Button, kind: Pointer_Kind, x, y: f64) -> bool {
	if w == nil || !deliverable(w) || !bool(NS.Thread.isMainThreadStatic()) {return false}
	// lifetime: the caller owns the session across synchronous event dispatch.
	ns := &w.native_state
	if ns.view == nil || !ns.bound {return false}
	NS.scoped_autoreleasepool()
	for action in BUTTON_ACTIONS {
		if action.button != button || action.kind != kind {continue}
		b := ns.view->bounds()
		u, v, ok := from_top_left(x, y, f64(b.origin.x), f64(b.origin.y), f64(b.size.width), f64(b.size.height))
		if !ok {return false}
		point := ns.view->convertPoint_toView(NS.Point{NS.Float(u), NS.Float(v)}, nil)
		window_number := ns.window->windowNumber() if ns.window != nil else 0
		ns.event_number = 1 if ns.event_number == max(int) else ns.event_number + 1
		pressure: f32 = 0 if kind == .Up else 1
		event := AK.Event.mouseEventWithType(action.event_type, point, {}, 0, window_number, nil,
		                                   NS.Integer(ns.event_number), 1, pressure)
		if event == nil {return false}
		previous, previous_button := ns.synthetic, ns.synthetic_button
		ns.synthetic = event
		ns.synthetic_button = 2 if button == .Middle else 1
		defer {
			ns.synthetic = previous
			ns.synthetic_button = previous_button
		}
		// The runtime selector comes from the same table used to register the view methods.
		return call_view_event(object_getClass(ns.view), ns.view, ObjC.sel_registerName(action.name), event)
	}
	return false
}
