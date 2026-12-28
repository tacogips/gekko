#+test
package window

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

Input_Probe :: struct {
	button: Button_Event,
	pinch: Pinch,
	buttons, pinches, primary, forwarded: int,
	same_event: bool,
}

input_probe_hooks :: proc() -> Hooks {
	return {
		pinch = proc(w: ^Window, user: rawptr, e: Pinch) {
			// lifetime: the fixture owns the probe until dispatch ends.
			p := (^Input_Probe)(user)
			p.pinch = e
			p.pinches += 1
		},
		button = proc(w: ^Window, user: rawptr, e: Button_Event) {
			// lifetime: the fixture owns the probe until dispatch ends.
			p := (^Input_Probe)(user)
			p.button = e
			p.buttons += 1
		},
		pointer = proc(w: ^Window, user: rawptr, e: Pointer) {
			// lifetime: the fixture owns the probe until dispatch ends.
			p := (^Input_Probe)(user)
			p.primary += 1
		},
	}
}

// Transfers the view's +1 to the test. The fixture owns w until it unbinds the view.
input_test_view :: proc(t: ^testing.T, w: ^Window, name: cstring) -> ^MTK.View {
	cls, err := build_view_class(.Normal, nil, name)
	if !testing.expect(t, cls != nil && err == .None) {return nil}
	obj := intrinsics.objc_send(^MTK.View, (^NS.Object)(cls), "alloc")
	if !testing.expect(t, obj != nil) {return nil}
	view := intrinsics.objc_send(^MTK.View, obj, "initWithFrame:", NS.Rect{{0, 0}, {128, 96}})
	if !testing.expect(t, view != nil) {return nil}
	if !testing.expect(t, bind_view(view, w)) {
		view->release()
		return nil
	}
	w.native_state.view = view
	w.native_state.bound = true
	return view
}

@(test)
buttons_keep_the_name :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	heard: Input_Probe
	// lifetime: the fixture owns heard through the view's last callback.
	w := Window{phase = .Live, callbacks = true, ctx = context, user = &heard,
	            hooks = input_probe_hooks()}
	view := input_test_view(t, &w, "GekkoInputButtonView")
	if view == nil {return}
	defer {
		unbind_view(view)
		view->release()
	}
	count := 0
	for button in Mouse_Button {
		for kind in ([?]Pointer_Kind{.Down, .Drag, .Up}) {
			testing.expect(t, send_synthetic_button(&w, button, kind, 9, 19))
			count += 1
			clicks := 0 if kind == .Drag else 1
			testing.expect_value(t, heard.buttons, count)
			testing.expect_value(t, heard.button, Button_Event{button, {kind, 9, 19, clicks, {}, 0}})
			testing.expect(t, synthetic_event(&w) == nil && w.native_state.synthetic_button == 0)
		}
	}
	testing.expect(t, !send_synthetic_button(&w, .Middle, .Move, 9, 19))
	testing.expect_value(t, heard.primary, 0)
}

@(test)
extra_events_without_a_hook_go_on :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	heard: Input_Probe
	// lifetime: the test keeps both the window and its probe alive through forwarding.
	w := Window{phase = .Live, callbacks = true, ctx = context, user = &heard}
	view := input_test_view(t, &w, "GekkoInputForwardingView")
	if view == nil {return}
	defer {
		unbind_view(view)
		view->release()
	}
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSResponder"), "GekkoInputNextResponder", 0)
	if !testing.expect(t, cls != nil) {return}
	// lifetime: the responder borrows the fixture window; the incoming event is call scoped.
	record :: proc "c" (self: ^NS.Object, _: NS.SEL, event: ^AK.Event) {
		context = runtime.default_context()
		slot := slot_for(self, VIEW_IVAR)
		if slot == nil || slot^ == nil {return}
		owner := slot^
		p := (^Input_Probe)(owner.user)
		p.forwarded += 1
		p.same_event = event != nil && rawptr(event) == synthetic_event(owner)
	}
	if !testing.expect(t, class_addIvar(cls, VIEW_IVAR, size_of(rawptr), 3, "^v") &&
		bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("rightMouseDown:"), auto_cast record, "v@:@"))) {
		ObjC.objc_disposeClassPair(cls)
		return
	}
	ObjC.objc_registerClassPair(cls)
	raw := intrinsics.objc_send(^AK.Responder, (^NS.Object)(cls), "alloc")
	if !testing.expect(t, raw != nil) {return}
	next := intrinsics.objc_send(^AK.Responder, raw, "init")
	if !testing.expect(t, next != nil) {return}
	defer next->release()
	if !testing.expect(t, bind_view(next, &w)) {return}
	defer unbind_view(next)
	view->setNextResponder(next)
	defer view->setNextResponder(nil)

	testing.expect(t, send_synthetic_button(&w, .Secondary, .Down, 7, 11))
	testing.expectf(t, heard.forwarded == 1 && heard.same_event, "next responder must receive the original event")
	w.hooks = input_probe_hooks()
	testing.expect(t, send_synthetic_button(&w, .Secondary, .Down, 7, 11))
	testing.expect_value(t, heard.forwarded, 1)
	testing.expect_value(t, heard.buttons, 1)
}

INPUT_INSTALLER_METHODS :: [?]cstring{
	"rightMouseDown:", "rightMouseDragged:", "rightMouseUp:",
	"otherMouseDown:", "otherMouseDragged:", "otherMouseUp:",
	"magnifyWithEvent:", "cursorUpdate:",
}

// lifetime: the selector claims a call-scoped receiver and event without storing them.
input_installer_event :: proc "c" (_: ^MTK.View, _: NS.SEL, _: ^AK.Event) {}

@(test)
installer_keeps_its_own_methods :: proc(t: ^testing.T) {
	install :: proc(cls: NS.Class) -> bool {
		for name in INPUT_INSTALLER_METHODS {
			if !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName(name), auto_cast input_installer_event, "v@:@")) {
				return false
			}
		}
		return true
	}
	cls, err := build_view_class(.Normal, install, "GekkoInputInstallerView")
	if !testing.expectf(t, cls != nil && err == .None, "installer must keep its input methods: %v", err) {return}
	for name in INPUT_INSTALLER_METHODS {
		method := class_getInstanceMethod(cls, ObjC.sel_registerName(name))
		testing.expectf(t, method != nil && method_getImplementation(method) == rawptr(input_installer_event),
			"installer method changed: %s", name)
	}
}
