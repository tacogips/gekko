package window

// Full screen of the native window: what state it is in, one request at a time, and what the
// host hears. No Apple import: the backend supplies the facts and the toggle. The model is
// tests/full_screen/full_screen.qnt, the contract docs/migration/gekko-full-screen.md.

// Health ticks (0.1 s) that AppKit has to start a requested change. The replay builds with 3.
FULL_SCREEN_TICKS :: #config(FULL_SCREEN_TICKS, 30)

Full_Screen :: enum u8 {
	No,
	Entering,
	Yes,
	Leaving,
}

Full_Screen_Request :: enum u8 {
	Enter,
	Leave,
	Toggle,
}

// Accepted records a request for a later health tick.
Full_Screen_Answer :: enum u8 {
	Unavailable, // not Live, or a window that never goes full screen
	Busy, // a request is open or the window is on its way in or out: nothing was kept
	Already, // it is in the requested state
	Accepted, // AppKit is asked on a later turn, never inside this call
}

Full_Screen_Change :: struct {
	state:  Full_Screen, // as full_screen(w) reads now
	failed: bool, // a change since the last call did not happen
}

// What AppKit says about the window now.
Full_Screen_Facts :: struct {
	full: bool, // the style mask has the full screen bit
	can:  bool, // it may enter: resizable, on screen, not minimised, not excluded
}

Full_Screen_Event :: enum u8 {
	Will_Enter,
	Did_Enter,
	Will_Leave,
	Did_Leave,
	Enter_Failed,
	Leave_Failed,
}

Full_Screen_Ask :: enum u8 {
	None,
	Enter,
	Leave,
}

Full_Screen_State :: struct {
	now:    Full_Screen,
	told:   Full_Screen, // what the hook last heard
	ask:    Full_Screen_Ask, // the one open request
	sent:   bool, // the AppKit toggle selector was called for it
	failed: bool, // a failure the hook has not heard
	ticks:  int, // health ticks since it was sent
}

@(private)
full_screen_backend_ok :: proc(b: ^Backend, c: Config, h: Hooks) -> bool {
	return h.full_screen == nil || c.unattended || b.full_screen != nil && b.toggle_full_screen != nil
}

// No hook or startup callout of the window or its side view is on the stack.
@(private)
full_screen_quiet :: proc(w: ^Window) -> bool {
	// lifetime: the host owns its attached pane.
	p := w.side.pane
	return deliverable(w) && !callback_active(w) && !w.in_draw && (p == nil || !callback_active(p) && !p.in_draw)
}

// Ends the open request, if any. `failure`: a change did not happen. A request that ends in
// another state than the requested one failed too.
@(private)
full_screen_settle :: proc(s: ^Full_Screen_State, now: Full_Screen, failure: bool) {
	reached := true
	switch s.ask {
	case .None:
	case .Enter:
		reached = now == .Entering || now == .Yes
	case .Leave:
		reached = now == .Leaving || now == .No
	}
	s.failed = s.failed || failure || !reached
	s.now, s.ask, s.sent, s.ticks = now, .None, false, 0
}

@(private)
window_full_screen_tell :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	if !full_screen_quiet(w) || s.told == s.now && !s.failed {
		return
	}
	change := Full_Screen_Change{s.now, s.failed}
	s.told, s.failed = s.now, false
	if w.hooks.full_screen == nil || !dispatch_begin(w) {
		return
	}
	defer dispatch_end(w)
	context = w.ctx
	w.hooks.full_screen(w, w.user, change)
}

// A delegate call of AppKit. Any order is accepted. Ignored after the stop gate.
window_full_screen_event :: proc(w: ^Window, e: Full_Screen_Event) {
	if w == nil || w.stopped || w.phase != .Live && w.phase != .Starting {
		return
	}
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	next: Full_Screen
	failure := false
	switch e {
	case .Will_Enter:
		next = .Entering
	case .Did_Enter:
		next = .Yes
	case .Will_Leave:
		next = .Leaving
	case .Did_Leave:
		next = .No
	case .Enter_Failed:
		failure = s.now == .Entering || s.ask == .Enter && s.sent
		next = .No if failure else s.now
	case .Leave_Failed:
		failure = s.now == .Leaving || s.ask == .Leave && s.sent
		next = .Yes if failure else s.now
	}
	if next != s.now || failure {
		full_screen_settle(s, next, failure)
	}
	window_full_screen_tell(w)
}

// The health tick: asks AppKit for an accepted request, gives up one that AppKit never
// started, and tells what could not be told inside another hook.
@(private)
window_full_screen_step :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	if !full_screen_quiet(w) {
		return
	}
	if s.ask != .None && !s.sent {
		facts := w.b.full_screen(w.b, w)
		if facts.full == (s.ask == .Leave) && (facts.full || facts.can) {
			s.sent, s.ticks = true, 0
			w.b.toggle_full_screen(w.b, w) // may call the delegate, and so the hook, at once
		} else {
			full_screen_settle(s, s.now, true)
		}
	} else if s.sent {
		s.ticks += 1
		if s.ticks >= FULL_SCREEN_TICKS {
			full_screen_settle(s, s.now, true)
		}
	}
	window_full_screen_tell(w)
}

// The stop gate: an open request dies with the window. The last state stays readable.
@(private)
window_full_screen_end :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	s.ask, s.sent, s.ticks, s.failed = .None, false, 0, false
}

// New content starts from the state its init hook can read.
window_full_screen_content :: proc(w: ^Window) {
	w.full.told, w.full.failed = w.full.now, false
}

// ---- public controls (main thread) ------------------------------------------------

// The state of the native window, for a side view that of its host. It follows AppKit, whoever
// started the change. After close was requested it keeps the last state, so that the close hook
// can save it; No for a nil or closed window.
full_screen :: proc(w: ^Window) -> Full_Screen {
	// lifetime: the session owner keeps the host alive while its pane is attached.
	host := side_host(w)
	if host == nil || host.phase == .New || host.phase == .Closed {
		return .No
	}
	return host.full.now
}

// Asks for a change. Callable inside every hook, also a draw.
request_full_screen :: proc(w: ^Window, want: Full_Screen_Request) -> Full_Screen_Answer {
	if w == nil || !side_on_thread(w) || !deliverable(w) {
		return .Unavailable
	}
	// lifetime: the session owner keeps the host alive while its pane is attached.
	host := side_host(w)
	c := host.config
	if !deliverable(host) || c.unattended || c.nonactivating || c.utility_panel ||
	   host.b.full_screen == nil || host.b.toggle_full_screen == nil {
		return .Unavailable
	}
	// lifetime: the host session owns its full-screen state.
	s := &host.full
	if s.ask != .None || s.now == .Entering || s.now == .Leaving {
		return .Busy
	}
	enter := want == .Enter || want == .Toggle && s.now == .No
	if enter == (s.now == .Yes) {
		return .Already
	}
	if enter && !host.b.full_screen(host.b, host).can {
		return .Unavailable
	}
	s.ask = .Enter if enter else .Leave
	s.sent, s.ticks = false, 0
	replace_wake(host)
	return .Accepted
}
