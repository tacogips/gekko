#+build darwin
package window

// Read-only observation of an unattended session for consumers and tests. Nothing here
// mutates a window, application or desktop state.

import "base:intrinsics"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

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

// Reads every fact once, in one call on the main thread, and changes nothing. Never creates
// NSApp. The policy is a LaunchServices query; the other facts are AppKit's own state.
unattended_process_facts :: proc() -> Unattended_Process_Facts {
	return unattended_facts_of(existing_app())
}

// lifetime: app and its windows are borrowed for this call; class names are copied.
@(private)
unattended_facts_of :: proc(app: ^NS.Object) -> (f: Unattended_Process_Facts) {
	if app == nil {
		return
	}
	f.exists = true
	f.policy = int(intrinsics.objc_send(NS.Integer, app, "activationPolicy"))
	f.active = intrinsics.objc_send(bool, app, "isActive")
	f.running = intrinsics.objc_send(bool, app, "isRunning")
	f.key_window = intrinsics.objc_send(^NS.Object, app, "keyWindow") != nil
	list := intrinsics.objc_send(^NS.Object, app, "windows")
	if list == nil {
		return
	}
	f.windows = int(intrinsics.objc_send(NS.UInteger, list, "count"))
	for i in 0 ..< f.windows {
		win := intrinsics.objc_send(^NS.Object, list, "objectAtIndex:", NS.UInteger(i))
		if win == nil || !intrinsics.objc_send(bool, win, "isVisible") {
			continue
		}
		if f.visible_windows < UNATTENDED_FACT_CLASSES {
			c := &f.visible_classes[f.visible_windows]
			c.len = copy(c.bytes[:], string(ObjC.object_getClassName((ObjC.id)(win))))
		}
		f.visible_windows += 1
	}
	return
}

// True when NSApp exists, is Accessory and inactive, runs no loop, and has no key or
// visible window. False when NSApp does not exist yet. Process state only.
unattended_process_inert :: proc() -> bool {
	return unattended_facts_inert(unattended_process_facts())
}

// Whether the NSApp singleton exists (never creates it).
unattended_app_exists :: proc() -> bool {
	return existing_app() != nil
}
