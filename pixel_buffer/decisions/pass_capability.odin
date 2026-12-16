package gekko_pixel_buffer_decisions

// The caller supplies observations only after the preceding identity checks.
// In particular, a native adapter must not eagerly dereference a candidate
// cell or renderer to construct these observations.
Pass_Phase :: enum u8 {Idle, Opening, Body, Painting, Drawing, Closing}
Pass_Admission :: struct {
	main_thread: bool,
	cell_matches: bool,
	id_matches: bool,
	cell_intact: bool,
	renderer_matches: bool,
	renderer_intact: bool,
}
Pass_State :: struct {
	phase: Pass_Phase,
	last_serial, active_serial: u64,
	first_error: Status,
	end_owed: bool,
}

pass_latch :: proc "contextless" (s: ^Pass_State, status: Status) {
	if s.first_error == .Ok && status != .Ok {s.first_error = status}
}

pass_normalize :: proc "contextless" (raw: u8) -> Status {
	if raw > 22 {return .Input}
	return Status(raw)
}

pass_reserve :: proc "contextless" (s: ^Pass_State) -> Status {
	if s.phase != .Idle {return .Busy}
	if s.last_serial == max(u64) {return .Exhausted}
	s.last_serial += 1
	s.active_serial = s.last_serial
	s.first_error = .Ok
	s.end_owed = false
	s.phase = .Opening
	return .Ok
}

pass_admit :: proc "contextless" (s: ^Pass_State, v: Pass_Admission) -> Status {
	if !v.main_thread {return .Owner}
	if s.phase == .Idle {return .Closed}
	if s.phase != .Body {return .Busy}
	if !v.cell_matches {return .Owner}
	if !v.id_matches {return .Stale}
	if !v.cell_intact {
		pass_latch(s, .Stale)
		return .Stale
	}
	if !v.renderer_matches {return .Owner}
	if !v.renderer_intact {
		pass_latch(s, .Owner)
		return .Owner
	}
	return s.first_error
}

// Exit checks run before invalidating the published serial, even if a child
// already latched an error. Closing and ending the native encoder are owned by
// the adapter; this function records the obligation rather than ending it.
pass_body_exit :: proc "contextless" (s: ^Pass_State, cell_intact, renderer_intact: bool, raw: u8) -> Status {
	if s.phase != .Body {return .Busy}
	if !cell_intact {pass_latch(s, .Stale)}
	if !renderer_intact {pass_latch(s, .Owner)}
	pass_latch(s, pass_normalize(raw))
	s.active_serial = 0
	s.phase = .Closing
	return s.first_error
}

// An encoder creates an end obligation even when a subsequent opening check
// fails. Opening failures without an encoder create no such obligation.
pass_open_result :: proc "contextless" (s: ^Pass_State, encoder_created: bool, result: Status) -> Status {
	if s.phase != .Opening {return .Busy}
	s.end_owed = encoder_created
	if result != .Ok || !encoder_created {
		failure := result
		if failure == .Ok {failure = .Encoding}
		pass_latch(s, failure)
		s.active_serial = 0
		s.phase = .Closing
		return failure
	}
	s.phase = .Body
	return .Ok
}

pass_child_enter :: proc "contextless" (s: ^Pass_State, v: Pass_Admission, kind: Pass_Phase) -> Status {
	status := pass_admit(s, v)
	if status != .Ok {return status}
	if kind != .Painting && kind != .Drawing {return .Input}
	s.phase = kind
	return .Ok
}

pass_child_exit :: proc "contextless" (s: ^Pass_State, raw: u8) -> Status {
	if s.phase != .Painting && s.phase != .Drawing {return .Busy}
	pass_latch(s, pass_normalize(raw))
	s.phase = .Body
	return s.first_error
}

// The adapter consumes a true result by ending its saved encoder exactly once.
pass_take_end :: proc "contextless" (s: ^Pass_State) -> bool {
	if s.phase != .Closing || !s.end_owed {return false}
	s.end_owed = false
	return true
}

pass_finish_close :: proc "contextless" (s: ^Pass_State) -> Status {
	if s.phase != .Closing || s.end_owed {return .Busy}
	result := s.first_error
	s.active_serial = 0
	s.phase = .Idle
	return result
}

// Validate the callback and command before an empty parent can skip the callout.
Pass_Paint_Decision :: struct {
	status: Status,
	invoke: bool,
}

// The adapter must collect these observations lazily, in this order: device
// checks may call native methods, and phase and target checks must not run when
// a preceding check has already failed. This scalar function records their
// required precedence for replay; it does not make pointer access safe.
pass_open_observation :: proc "contextless" (device_ok, command_ready, target_ok: bool) -> Status {
	if !device_ok {return .Device}
	if !command_ready {return .Phase}
	if !target_ok {return .Target}
	return .Ok
}

pass_prepare_paint :: proc "contextless" (s: ^Pass_State, has_paint, command_ready, parent_nonempty: bool) -> Pass_Paint_Decision {
	if s.phase != .Painting {return {.Busy, false}}
	if !has_paint {
		pass_latch(s, .Input)
		return {.Input, false}
	}
	if !command_ready {
		pass_latch(s, .Phase)
		return {.Phase, false}
	}
	return {.Ok, parent_nonempty}
}
