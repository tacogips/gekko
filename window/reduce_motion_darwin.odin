#+build darwin
package window

import "base:intrinsics"
import "base:runtime"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

// Scripted setting for native checks. Consumers never set it.
MOTION_NATIVE_TEST_HOOKS :: #config(MOTION_NATIVE_TEST_HOOKS, false)
when MOTION_NATIVE_TEST_HOOKS {
	motion_test_reduced: Maybe(bool)
}

@(private)
OPTIONS_SEL: cstring : "gekkoDisplayOptionsChanged:"

@(private)
shared_workspace :: proc() -> ^NS.Object {
	cls := intrinsics.objc_find_class("NSWorkspace")
	return nil if cls == nil else intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "sharedWorkspace")
}

// An unreadable setting counts as reduced, like the reduce-transparency sample.
@(private)
ak_reduce_motion :: proc(b: ^Backend, w: ^Window) -> bool {
	when MOTION_NATIVE_TEST_HOOKS {
		if v, ok := motion_test_reduced.?; ok {return v}
	}
	ws := shared_workspace()
	sel := ObjC.sel_registerName("accessibilityDisplayShouldReduceMotion")
	return ws == nil || !intrinsics.objc_send(bool, ws, "respondsToSelector:", sel) || intrinsics.objc_send(bool, ws, "accessibilityDisplayShouldReduceMotion")
}

// The window delegate observes the workspace from .Delegates until detach. The health tick
// samples too, so a missing center only delays the hook.
@(private)
ak_motion_observe :: proc(w: ^Window, on: bool) {
	d := w.native_state.window_delegate
	ws := shared_workspace()
	if d == nil || ws == nil {
		return
	}
	NS.scoped_autoreleasepool()
	center := intrinsics.objc_send(^NS.Object, ws, "notificationCenter")
	if on {
		intrinsics.objc_send(nil, center, "addObserver:selector:name:object:", d, ObjC.sel_registerName(OPTIONS_SEL), AK.WorkspaceAccessibilityDisplayOptionsDidChangeNotification, (^NS.Object)(nil))
	} else {
		intrinsics.objc_send(nil, center, "removeObserver:", d)
	}
}

// Delegate lookups made by the observer; a test counts them to see that a delivery off the main
// thread makes none.
when ODIN_TEST {
	@(private)
	motion_lookups: int
}

@(private)
imp_display_options :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	// The thread comes first: the delegate and its session belong to the main thread.
	if !bool(NS.Thread.isMainThreadStatic()) {
		return
	}
	when ODIN_TEST {motion_lookups += 1}
	w := delegate_window(self)
	if w == nil {
		return
	}
	NS.scoped_autoreleasepool()
	window_motion_poll(w)
}
