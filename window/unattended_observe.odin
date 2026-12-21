#+build darwin
package window

// Read-only observation of an unattended session for consumers and tests. Nothing here
// mutates a window, application or desktop state.

import "base:intrinsics"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

Unattended_Target :: struct {
	path:           Present_Path,
	texture:        ^MTL.Texture, // offscreen path only; borrowed until close returns
	delegate_calls: int, // draws delivered by MTKView to the production delegate
	direct_draws:   int, // loop turns that had to invoke the same delegate procedure directly
}

// Main thread, from the hooks of an unattended session.
unattended_target :: proc(w: ^Window) -> Unattended_Target {
	if w == nil {
		return {}
	}
	ns := &w.native_state
	return {ns.u_path, ns.u_target, ns.u_delegate_calls, ns.u_direct_draws}
}

// Dispatch bookkeeping of the session, for asserting where a client hook runs.
Unattended_Dispatch :: struct {
	depth:          int, // dispatch depth: zero in a service call
	draw_depth:     int,
	in_draw:        bool,
	waiting:        bool, // a host deferral is waiting for an explicit display request
	service_active: bool, // the service hook is on the stack
}

unattended_dispatch_state :: proc(w: ^Window) -> Unattended_Dispatch {
	if w == nil {
		return {}
	}
	return {w.depth, w.draw_depth, w.in_draw, w.frame_deferral == .Waiting, w.native_state.u_service_active}
}

// Native window state without fronting anything: key, visible, miniaturized flags.
Unattended_Window_State :: struct {
	key:     bool,
	main:    bool,
	visible: bool,
}

unattended_window_state :: proc(w: ^Window) -> Unattended_Window_State {
	if w == nil || w.native_state.window == nil {
		return {}
	}
	win := w.native_state.window
	return {
		key     = bool(intrinsics.objc_send(bool, win, "isKeyWindow")),
		main    = bool(intrinsics.objc_send(bool, win, "isMainWindow")),
		visible = bool(intrinsics.objc_send(bool, win, "isVisible")),
	}
}

// True when NSApp exists, is Accessory and inactive, runs no loop, and has no key or
// visible window. False when NSApp does not exist yet. Process state only.
unattended_process_inert :: proc() -> bool {
	app := existing_app()
	if app == nil {
		return false
	}
	return intrinsics.objc_send(NS.Integer, app, "activationPolicy") == NS.Integer(RESIDENT_POLICY_ACCESSORY) &&
		!intrinsics.objc_send(bool, app, "isActive") && !intrinsics.objc_send(bool, app, "isRunning") &&
		intrinsics.objc_send(^NS.Object, app, "keyWindow") == nil && !app_any_visible_window(app)
}

// Whether the NSApp singleton exists (never creates it).
unattended_app_exists :: proc() -> bool {
	return existing_app() != nil
}
