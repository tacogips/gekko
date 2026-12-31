package gekko_ime

Discard_State :: struct {
	owed, refused, sending, told: bool,
	holds: int,
}

Answered :: struct {
	sel, mark: Range,
}

// Reports a host-caused end in a document owned outside the session.
// lifetime: s remains bound and cannot be detached during discard.
composition_ended :: proc(s: ^Session) {
	if s == nil || !s.bound || s.discard.sending do return
	ended(s)
	flush(s)
}

// Delays the discard while the host finishes updating its own state.
discard_hold :: proc(s: ^Session) {
	if s == nil || !s.bound || s.discard.holds == max(int) do return
	s.discard.holds += 1
}

// A detach consumes the debt and clears the holds.
// lifetime: s remains bound and cannot be detached during discard.
discard_release :: proc(s: ^Session) {
	if s == nil || s.discard.holds == 0 do return
	s.discard.holds -= 1
	flush(s)
}

@(private)
// lifetime: the caller pins s or holds its mutation guard across the snapshot hook.
still_marked :: proc(s: ^Session) -> bool {
	v, ok := query_view(s)
	return ok && v.has_mark
}

@(private)
ended :: proc(s: ^Session) {
	told := s.discard.told
	s.discard.told = false
	s.answered.mark = MISSING
	if s.bound && !told do s.discard.owed = true
}

@(private)
// lifetime: send guards s against detachment and destruction.
flush :: proc(s: ^Session) {
	if !s.discard.owed || s.discard.sending || s.discard.holds > 0 || s.view == nil do return
	if s.pins > 0 || s.busy > 0 || s.delivering do return
	send(s)
}

@(private)
// lifetime: detach and destroy refuse while sending; s borrows its view from the host.
send :: proc(s: ^Session) {
	last := s.last
	s.discard.owed = false
	s.discard.sending = true
	discard_marked_text(s.view)
	s.discard.sending = false
	s.last = last
}

@(private)
// lifetime: the outermost message still pins s during the refusal and discard callbacks.
close_message :: proc(s: ^Session) {
	if s.discard.refused {
		last := s.last
		end_marked(s)
		s.last = last
		s.discard.refused = false
		s.discard.owed = true
	}
	if s.discard.owed && !s.discard.sending && s.discard.holds == 0 do send(s)
}

@(private)
// lifetime: the caller pins s until all host hooks return.
end_marked :: proc(s: ^Session) {
	if !still_marked(s) do return
	if s.route.deliver == nil {
		if unmark(s) != .None do cancel(s)
		return
	}
	if s.route.permit != nil && !s.route.permit(s.user, .Unmark) do return
	for kind in ([2]Message_Kind{.Unmark, .Cancel}) {
		m := Message{kind = kind, selected = MISSING, replacement = MISSING, key = s.key}
		if route_deliver(s, m) == .Session {
			if kind == .Unmark do unmark(s)
			else do cancel(s)
		}
		if !still_marked(s) do return
	}
}
