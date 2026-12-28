#+build darwin
package window

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

// lifetime: the event is borrowed from AppKit during the responder call.
@(private)
read_pinch :: proc(event: ^AK.Event, x, y: f64) -> (Pinch, bool) {
	phase, ok := pinch_phase(transmute(u64)event->phase())
	if !ok {return {}, false}
	change := intrinsics.objc_send(f64, (^NS.Object)(event), "magnification")
	if !finite(x) || !finite(y) || !finite(change) {return {}, false}
	flags := transmute(u64)event->modifierFlags()
	return {phase = phase, x = x, y = y, change = change,
	        modifiers = modifiers_from_flags(flags), flags = flags}, true
}

// lifetime: AppKit owns the receiver and event throughout synchronous forwarding.
@(private)
super_event :: proc(self: ^MTK.View, sel: NS.SEL, event: ^AK.Event) {
	call_view_event(intrinsics.objc_find_class("MTKView"), self, sel, event)
}

// lifetime: the receiver and borrowed event stay valid across this synchronous call.
@(private)
call_view_event :: proc(cls: NS.Class, self: ^MTK.View, sel: NS.SEL, event: ^AK.Event) -> bool {
	method := class_getInstanceMethod(cls, sel)
	if method == nil {return false}
	imp := (proc "c" (^MTK.View, NS.SEL, ^AK.Event))(method_getImplementation(method))
	if imp == nil {return false}
	imp(self, sel, event)
	return true
}

// lifetime: the AppKit callback borrows self and event; bound_window borrows the live session.
@(private)
imp_magnify :: proc "c" (self: ^MTK.View, sel: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	w := bound_window(self)
	if w == nil || event == nil || !deliverable(w) {return}
	NS.scoped_autoreleasepool()
	if w.hooks.pinch == nil {
		super_event(self, sel, event)
		return
	}
	x, y, ok := event_point(self, event)
	if !ok {return}
	pinch, decoded := read_pinch(event, x, y)
	if decoded {window_deliver_pinch(w, pinch)}
}

// Targets the live window's hook directly. AppKit has no public magnify-event constructor.
send_synthetic_pinch :: proc(w: ^Window, phase: Pinch_Phase, x, y, change: f64, modifiers: Modifiers = {}) -> bool {
	if w == nil || phase > .Cancelled || !bool(NS.Thread.isMainThreadStatic()) {return false}
	previous := w.native_state.synthetic_pinch
	w.native_state.synthetic_pinch = true
	defer w.native_state.synthetic_pinch = previous
	flags := u64(transmute(u8)modifiers) << 16
	return window_deliver_pinch(w, {phase, x, y, change, modifiers, flags})
}
