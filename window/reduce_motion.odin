package window

// The system's reduce-motion setting, read and told to the host. No Apple import.

Motion_State :: struct {
	known:   bool, // sampled in this session
	reduced: bool, // what the host was last told
}

@(private)
motion_backend_ok :: proc(b: ^Backend, c: Config, h: Hooks) -> bool {
	return h.reduce_motion == nil || c.unattended || b.reduce_motion != nil
}

// The setting as this window last told it, from the init hook on: the hook and this value
// never disagree. True, the safe answer, when unknown and in unattended mode.
reduced_motion :: proc(w: ^Window) -> bool {
	return w == nil || !w.motion.known || w.motion.reduced
}

// Before the init hook, so that a change during startup is told once the window is Live.
@(private)
window_motion_seed :: proc(w: ^Window) {
	if w.b.reduce_motion != nil && !w.config.unattended {
		w.motion = {known = true, reduced = w.b.reduce_motion(w.b, w)}
	}
}

// After a system notification and at every health tick. Inside another hook nothing is
// sampled; the next tick catches up.
window_motion_poll :: proc(w: ^Window) {
	if w == nil || !w.motion.known || w.depth != 0 || w.startup_frame_guard || !deliverable(w) {
		return
	}
	now := w.b.reduce_motion(w.b, w)
	if now == w.motion.reduced {
		return
	}
	w.motion.reduced = now
	if w.hooks.reduce_motion == nil || !dispatch_begin(w) {
		return
	}
	defer dispatch_end(w)
	context = w.ctx
	w.hooks.reduce_motion(w, w.user, now)
}
