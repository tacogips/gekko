#+build darwin
package gekko_scene_paint

// Window adapter. `hooks()` returns window.Hooks whose init, draw and close procedures
// forward to a typed Host passed as the window.run context, so clients never name a native
// type or cast the context. Only this file casts that argument.
//
// Lifecycle (see design.md "Minimal borrowed-frame example"):
//   * init binds the painter to the window's renderer eagerly, then calls the optional
//     on_init. Any rejection undoes only this attempt and leaves the painter unchanged.
//   * An accepted session records the exact (Host, window) pair privately. draw forwards
//     only for that pair; close consumes the pair once, calls the optional on_close while the
//     painter is live and destroys the painter before the window releases its renderer.

import metal "../metal"
import window "../window"
import NS "core:sys/darwin/Foundation"

Host :: struct {
	painter:  ^Painter,
	scene:    Scene,
	user:     rawptr,
	on_init:  proc(host: ^Host, w: ^window.Window) -> bool,
	on_close: proc(host: ^Host, w: ^window.Window, reason: window.Reason),
	draw:     proc(host: ^Host, w: ^window.Window, frame: window.Frame) -> bool,
}

// The three adapter hooks belong together. Other window callbacks stay nil.
hooks :: proc() -> window.Hooks {
	return window.Hooks{init = host_init, draw = host_draw, close = host_close}
}

@(private)
host_state :: proc(h: ^Host) -> ^State {
	if h == nil || h.painter == nil || h.painter.state == nil {
		return nil
	}
	return (^State)(h.painter.state)
}

@(private)
host_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^metal.Renderer) -> bool {
	h := (^Host)(user)
	st := host_state(h)
	if st == nil || w == nil || h.draw == nil {
		return false
	}
	if st.mode != .Unbound || st.session_host != nil {
		return false
	}
	if !renderer_ready(renderer) {
		return false
	}
	NS.scoped_autoreleasepool()
	if bind_draw(st, renderer) != .None {
		return false
	}
	if h.on_init != nil && !h.on_init(h, w) {
		unbind(st)
		return false
	}
	st.adapter = true
	st.session_host = rawptr(h)
	st.session_window = rawptr(w)
	return true
}

@(private)
host_draw :: proc(w: ^window.Window, user: rawptr, frame: window.Frame) -> bool {
	h := (^Host)(user)
	st := host_state(h)
	if st == nil || w == nil || h.draw == nil {
		return false
	}
	if st.session_host != rawptr(h) || st.session_window != rawptr(w) {
		return false
	}
	return h.draw(h, w, frame)
}

@(private)
host_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	h := (^Host)(user)
	st := host_state(h)
	if st == nil || w == nil {
		return
	}
	if st.session_host != rawptr(h) || st.session_window != rawptr(w) {
		return
	}
	st.session_host, st.session_window = nil, nil
	if h.on_close != nil {
		h.on_close(h, w, reason)
	}
	destroy(h.painter)
}
