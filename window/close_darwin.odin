#+build darwin
#+private
package window

// AppKit side of close requests (decisions: close_request.odin). Main thread only.
//
// The application delegate exists only to answer applicationShouldTerminate:. A deferred quit
// is answered NSTerminateCancel and terminate: is sent again once every window allowed it.
// NSTerminateLater is never used: it keeps the caller inside terminate: in a modal run loop
// mode, and a second terminate: during that wait exits without asking the delegate.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

TERMINATE_CANCEL :: NS.UInteger(0)
TERMINATE_NOW :: NS.UInteger(1)

@(private = "file")
g_app_delegate: ^NS.Object // process lifetime: NSApplication does not retain its delegate

imp_should_close :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) -> bool {
	context = runtime.default_context()
	w := delegate_window(self)
	if w == nil || rawptr(sender) != rawptr(w.native_state.window) {
		return true
	}
	NS.scoped_autoreleasepool()
	return window_close_requested(w)
}

imp_should_terminate :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) -> NS.UInteger {
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	return TERMINATE_NOW if window_quit_requested() else TERMINATE_CANCEL
}

app_delegate_object :: proc() -> ^NS.Object {
	if g_app_delegate != nil {
		return g_app_delegate
	}
	if ObjC.objc_lookUpClass("GekkoAppDelegate") != nil {
		return nil
	}
	c := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoAppDelegate", 0)
	if c == nil {
		return nil
	}
	if !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("applicationShouldTerminate:"), auto_cast imp_should_terminate, "Q@:@")) {
		ObjC.objc_disposeClassPair(c)
		return nil
	}
	if proto := objc_getProtocol("NSApplicationDelegate"); proto != nil {
		_ = class_addProtocol(c, proto)
	}
	ObjC.objc_registerClassPair(c)
	g_app_delegate = intrinsics_alloc_object(c)
	return g_app_delegate
}

// Installs the quit delegate for a window with a close_request hook. A delegate that belongs
// to the application is never replaced: startup fails instead, because quit would bypass the hook.
ak_quit_attach :: proc(w: ^Window) -> bool {
	if w.hooks.close_request == nil {
		return true
	}
	app := existing_app()
	d := app_delegate_object()
	if app == nil || d == nil {
		return false
	}
	if cur := intrinsics.objc_send(^NS.Object, app, "delegate"); cur != nil && cur != d {
		record_diag(w, "close_request needs the application delegate, which is already set")
		return false
	}
	intrinsics.objc_send(nil, app, "setDelegate:", d)
	w.native_state.quit_attached = true
	return true
}

ak_quit_detach :: proc(w: ^Window) {
	if !w.native_state.quit_attached {
		return
	}
	w.native_state.quit_attached = false
	if app := existing_app(); app != nil && intrinsics.objc_send(^NS.Object, app, "delegate") == g_app_delegate {
		intrinsics.objc_send(nil, app, "setDelegate:", (^NS.Object)(nil))
	}
}

// A sheet on this window or an application-modal window already has the user's attention.
ak_modal_busy :: proc(b: ^Backend, w: ^Window) -> bool {
	win := w.native_state.window
	if win != nil && intrinsics.objc_send(^NS.Object, win, "attachedSheet") != nil {
		return true
	}
	app := existing_app()
	return app != nil && intrinsics.objc_send(^NS.Object, app, "modalWindow") != nil
}

// close does not consult windowShouldClose:. windowWillClose: records it as a native close.
ak_close_now :: proc(b: ^Backend, w: ^Window) {
	if win := w.native_state.window; win != nil {
		NS.scoped_autoreleasepool()
		win->close()
	}
}

ak_terminate :: proc(b: ^Backend, w: ^Window) {
	if app := existing_app(); app != nil {
		intrinsics.objc_send(nil, app, "terminate:", (^NS.Object)(nil))
	}
}
