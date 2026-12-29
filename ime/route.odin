package gekko_ime

// Optional host routing in front of the native client. An empty Route leaves every
// native message on the session path. See ime/design.md, "Routing".

Message_Kind :: enum u8 {
	Insert,
	Mark,
	Unmark,
	Cancel,
	Command,
	Query,
}

Key_State :: struct {
	present:         bool, // inside a keyDown: or key equivalent
	key_code:        u16,
	flags:           u64,
	is_repeat:       bool,
	marked_at_entry: bool,
}

// Borrowed for the duration of the call.
Message :: struct {
	kind:        Message_Kind,
	text:        string, // Insert, Mark
	selected:    Range,
	replacement: Range,
	selector:    rawptr, // Command, Cancel
	key:         Key_State,
}

Delivery :: enum u8 {
	Session, // continue with the session document
	Handled,
	Refused,
}

Key_Route :: enum u8 {
	Interpret,
	Consumed,
	Next_Responder,
}

// Every field is optional. `user` is Session.user.
Route :: struct {
	permit:     proc(user: rawptr, kind: Message_Kind) -> bool,
	deliver:    proc(user: rawptr, m: Message) -> Delivery,
	key:        proc(user: rawptr, event: rawptr, k: Key_State) -> Key_Route,
	equivalent: proc(user: rawptr, event: rawptr, k: Key_State) -> bool,
	action:     proc(user: rawptr, op: Edit_Op) -> bool,
	snapshot:   proc(user: rawptr) -> (View, bool), // the document, when the session does not hold it
	settled:    proc(user: rawptr),
}

// Only while unbound and idle.
session_set_route :: proc(s: ^Session, route: Route) -> Error {
	if s == nil || !s.inited {
		return .Not_Ready
	}
	if s.bound {
		return .Bound
	}
	if s.busy > 0 || s.pins > 0 {
		return .Busy
	}
	s.route = route
	return .None
}

// The key event being dispatched, or a zero value outside one.
current_key :: proc(s: ^Session) -> Key_State {
	if s == nil {
		return {}
	}
	return s.key
}

@(private = "package")
routed :: proc(s: ^Session) -> bool {
	r := s.route
	return s.gate != {} || r.permit != nil || r.deliver != nil || r.key != nil || r.equivalent != nil || r.action != nil || r.snapshot != nil || r.settled != nil
}

// The pair around every native edit message. A false result means the message is
// dropped and nothing is pinned.
@(private = "package")
message_begin :: proc(s: ^Session, kind: Message_Kind) -> bool {
	if !s.inited {
		s.last = .Not_Ready
		return false
	}
	if s.busy > 0 || s.delivering {
		s.last = .Busy
		return false
	}
	pin(s)
	if !gate_permitted(s, kind) || (s.route.permit != nil && !s.route.permit(s.user, kind)) {
		s.last = .Rejected
		message_end(s)
		return false
	}
	return true
}

// Unpins and, after the outermost message, calls settled. The callback may detach or
// destroy the session, so nothing touches `s` afterwards.
@(private = "package")
message_end :: proc(s: ^Session) {
	s.settlement_pending = true
	query_release(s)
}

@(private = "package")
query_release :: proc(s: ^Session) {
	gate := s.gate
	s.pins -= 1
	if s.pins == 0 && s.busy == 0 && s.settlement_pending {
		s.settlement_pending = false
		settled, user := s.route.settled, s.user
		if settled != nil do settled(user)
	}
	if gate.leave != nil do gate.leave(gate.user)
}

// Runs deliver with the guard down and the session pinned by the caller.
@(private = "package")
route_deliver :: proc(s: ^Session, m: Message) -> Delivery {
	if s.route.deliver == nil {
		return .Session
	}
	s.last = .None
	s.delivering = true
	d := s.route.deliver(s.user, m)
	s.delivering = false
	if d == .Refused && s.last == .None {
		s.last = .Rejected
	}
	return d
}

// The document that answers native queries for a routed host that keeps its own.
@(private = "package")
query_view :: proc(s: ^Session) -> (View, bool) {
	if s.route.snapshot != nil {
		return s.route.snapshot(s.user)
	}
	return view_of(s), true
}

@(private = "package")
query_permitted :: proc(s: ^Session) -> bool {
	return gate_permitted(s, .Query) && (s.route.permit == nil || s.route.permit(s.user, .Query))
}

@(private = "file")
scalar_boundary :: proc(value: string, b: int) -> bool {
	return b == 0 || b == len(value) || (b > 0 && b < len(value) && value[b] & 0xC0 != 0x80)
}

// Queries against a host snapshot. Same validation as the session queries.

// Each query converts only the range it was asked for.
@(private = "package")
view_selected :: proc(v: View) -> Range {
	r, ok := bytes_to_range(v.text, v.sel_lo, v.sel_hi)
	return r if ok else MISSING
}

@(private = "package")
view_marked :: proc(v: View) -> Range {
	if !v.has_mark {
		return MISSING
	}
	r, ok := bytes_to_range(v.text, v.mark_lo, v.mark_hi)
	return r if ok else MISSING
}

@(private = "package")
view_first_rect :: proc(s: ^Session, v: View, r: Range) -> (rect: Rect, actual: Range, ok: bool) {
	if s.busy > 0 || s.hooks.caret == nil {
		return {}, MISSING, false
	}
	lo, hi, rok := range_to_bytes(v.text, r)
	if !rok {
		return {}, MISSING, false
	}
	s.busy += 1
	rc, actual_hi, hok := s.hooks.caret(s.user, v, lo, hi)
	s.busy -= 1
	if !hok || !rect_valid(rc) || actual_hi < lo || actual_hi > hi || !scalar_boundary(v.text, actual_hi) || (hi > lo && actual_hi == lo) {
		return {}, MISSING, false
	}
	act, aok := bytes_to_range(v.text, lo, actual_hi)
	if !aok {
		return {}, MISSING, false
	}
	return rc, act, true
}

@(private = "package")
view_index_for_point :: proc(s: ^Session, v: View, p: Point) -> uint {
	if s.busy > 0 || s.hooks.hit == nil {
		return NOT_FOUND
	}
	s.busy += 1
	off, ok := s.hooks.hit(s.user, v, p)
	s.busy -= 1
	if !ok || off < 0 || off > len(v.text) || !scalar_boundary(v.text, off) {
		return NOT_FOUND
	}
	r, rok := bytes_to_range(v.text, off, off)
	return r.location if rok else NOT_FOUND
}
