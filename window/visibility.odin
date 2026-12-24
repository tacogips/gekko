package window

// Window visibility for hosts that must drop transient UI, such as an open popup, when the
// window goes away. No Apple import: the backend supplies one sample, this file decides
// what the host hears.

Visibility :: enum u8 {
	Visible, // some part can be seen; assumed until a sample says otherwise
	Covered, // on screen, but no part can be seen: other windows, another space, a locked screen
	Hidden, // ordered out, minimised, or the application is hidden
}

Visibility_State :: struct {
	told:    Visibility, // what the host last heard
	covered: bool, // the previous health tick also found it covered
}

@(private)
visibility_backend_ok :: proc(b: ^Backend, c: Config, h: Hooks) -> bool {
	return h.visibility == nil || c.unattended || b.visibility != nil
}

// One sample, from a native notification or (tick) the health timer. AppKit reports a window
// as covered for a moment after it is ordered in, so Covered needs two ticks in a row.
// Inside another hook nothing is delivered; the next tick catches up.
window_visibility_poll :: proc(w: ^Window, tick: bool) {
	if w == nil || w.hooks.visibility == nil || w.config.unattended || w.depth != 0 || w.startup_frame_guard || !deliverable(w) {
		return
	}
	now := w.b.visibility(w.b, w)
	if now != .Covered {
		w.vis.covered = false
	} else if now != w.vis.told {
		if !tick {
			return
		}
		if !w.vis.covered {
			w.vis.covered = true
			return
		}
	}
	if now == w.vis.told || !dispatch_begin(w) {
		return
	}
	defer dispatch_end(w)
	w.vis.told = now
	context = w.ctx
	w.hooks.visibility(w, w.user, now)
}

// What can be seen of the window right now, sampled on the main thread; valid from the init
// hook through close. Hidden for a nil, closed or unattended window. `== .Visible` answers
// "should this window draw or animate?". Unlike the hook, Covered is not debounced.
current_visibility :: proc(w: ^Window) -> Visibility {
	if w == nil || w.b == nil || w.b.visibility == nil || w.config.unattended || w.phase == .New || w.phase == .Closed {
		return .Hidden
	}
	return w.b.visibility(w.b, w)
}
