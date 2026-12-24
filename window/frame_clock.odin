package window

// Frame clock: one tick per display frame, only while the host asks for ticks and the
// window can be seen. No Apple import: the backend owns the native source and this file
// decides when it exists and what the host hears. Main thread only.

MAX_STEP_US :: i64(100_000) // the most animation time one tick can add
MAX_MISSED :: 120

Clock_Phase :: enum u8 {
	Stopped,
	Paused, // time is kept
	Running, // ticks arrive while the window is Visible
}

Frame_Tick :: struct {
	time_us:     i64, // animation time since the clock was started from Stopped
	delta_us:    i64, // 0 on the first tick after a start, pause or hidden window; at most MAX_STEP_US
	interval_us: i64, // refresh interval of the display the window is on
	missed:      int, // display frames skipped since the previous tick, at most MAX_MISSED
}

Clock_State :: struct {
	phase:   Clock_Phase,
	on:      bool, // the native source exists
	stamped: bool, // last_us belongs to this source
	again:   bool, // the host started the clock inside the current tick
	last_us: i64,
	time_us: i64,
}

@(private)
clock_backend_ok :: proc(b: ^Backend, c: Config, h: Hooks) -> bool {
	return h.frame_tick == nil || c.unattended || b.frame_clock != nil && b.visibility != nil
}

@(private)
clock_off :: proc(w: ^Window) {
	c := &w.clock
	c.stamped = false
	if c.on {
		c.on = false
		w.b.frame_clock(w.b, w, false)
	}
}

// Makes the native source match what the clock needs. False only when a source was needed
// and could not be made. An idle clock takes no visibility sample.
window_frame_clock_sync :: proc(w: ^Window) -> bool {
	if w == nil {
		return false
	}
	c := &w.clock
	if c.phase != .Running || !deliverable(w) || w.b.visibility(w.b, w) != .Visible {
		clock_off(w)
		return true
	}
	if !c.on {
		c.on = w.b.frame_clock(w.b, w, true)
	}
	return c.on
}

// The end of every clock: called by the stop gate before native teardown.
@(private)
window_frame_clock_end :: proc(w: ^Window) {
	clock_off(w)
	w.clock.phase = .Stopped
	w.clock.time_us = 0
}

// One frame of the native source. Late frames of a source that is off, frames for a window
// that cannot be seen and frames inside another hook deliver nothing. True if delivered.
window_frame_tick :: proc(w: ^Window, now_us, interval_us: i64) -> bool {
	if w == nil || !w.clock.on {
		return false
	}
	window_frame_clock_sync(w)
	c := &w.clock
	if !c.on || w.depth != 0 || w.startup_frame_guard {
		return false
	}
	t := Frame_Tick{interval_us = clamp(interval_us, 1, MAX_STEP_US)}
	if c.stamped && now_us > c.last_us {
		raw := now_us - c.last_us
		t.delta_us = min(raw, MAX_STEP_US)
		t.missed = int(clamp((raw + t.interval_us / 2) / t.interval_us - 1, 0, MAX_MISSED))
	}
	c.last_us = max(now_us, c.last_us) if c.stamped else now_us
	c.stamped = true
	c.time_us += t.delta_us
	t.time_us = c.time_us
	if !dispatch_begin(w) {
		return false
	}
	c.again = false
	more: bool
	{
		context = w.ctx
		more = w.hooks.frame_tick(w, w.user, t)
	}
	// The answer counts only if the host did not stop, pause or start the clock itself.
	if !more && !c.again && c.phase == .Running {
		window_frame_clock_end(w)
	}
	dispatch_end(w)
	return true
}

// ---- public controls (main thread) ------------------------------------------------

// From Stopped: a new clock at time 0. From Paused: continues. Running: no change. A start
// inside a tick overrides that tick's false answer. False, with the clock Stopped, without
// Hooks.frame_tick, before Live, after stop, in unattended mode, or if macOS has no display
// link (before 14): then show the end state at once.
frame_clock_start :: proc(w: ^Window) -> bool {
	if w == nil || w.hooks.frame_tick == nil || w.config.unattended || !deliverable(w) {
		return false
	}
	w.clock.phase = .Running
	w.clock.again = true
	if !window_frame_clock_sync(w) {
		window_frame_clock_end(w)
		return false
	}
	return true
}

// Keeps the time and removes the native source. Only a Running clock can be paused.
frame_clock_pause :: proc(w: ^Window) {
	if w != nil && w.clock.phase == .Running {
		w.clock.phase = .Paused
		clock_off(w)
	}
}

// No tick arrives after this returns, also when called inside a tick.
frame_clock_stop :: proc(w: ^Window) {
	if w != nil && w.clock.phase != .Stopped {
		window_frame_clock_end(w)
	}
}

frame_clock_phase :: proc(w: ^Window) -> Clock_Phase {
	return .Stopped if w == nil else w.clock.phase
}
