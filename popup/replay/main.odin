package main

// Typed ITF replay for popup/owner.qnt. Drives the public procedures from the
// recorded action alone; the trace columns are decoded separately and never fed
// back. Layer k covers {k, 0, 1, 1}; a point is at x + 0.5.
//
//   replay TRACE...   exit 0 all passed, 1 a trace failed, 2 usage, 3 memory error.

import "core:mem"
import "core:os"
import popup ".."
import q "../../vendor/raven/quint-odin"

// History variables of the model: known, checked by its invariant, not replayed.
VAR_NAMES := [?]string{"s", "out", "act", "contentDown", "contentKeys", "popupDown", "popupKeys", "focus", "ran", "bad"}

Policy :: struct {outside, chord: int, report, dismiss, paint, stay: bool}
Action :: struct {op: string, arg: int, pol: Policy, flag: bool}

Out :: struct {consumed: bool, target, chosen, closed, restore, err: int}

Expected :: struct {
	serials:        [dynamic]int,
	painted:        [dynamic]bool,
	held:           [dynamic]int,
	serial, press:  int,
	ptok, ppart:    int,
	ended:          bool,
	out:            Out,
}

Sut :: struct {
	o:       popup.Owner,
	focus:   popup.Focus,
	out:     Out,
	started: bool,
}

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

get_int :: proc(r: q.Record, name: string, lo, hi: int) -> (int, q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return 0, q.in_field(e, name)}
	n, e2 := q.expect_int(raw, int)
	if e2 != nil {return 0, q.in_field(e2, name)}
	if n < lo || n > hi {return 0, q.in_field(fault("integer out of range"), name)}
	return n, nil
}

get_bool :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return false, q.in_field(e, name)}
	b, e2 := q.expect_bool(raw)
	if e2 != nil {return false, q.in_field(e2, name)}
	return b, nil
}

get_record :: proc(r: q.Record, name: string, fields: []string) -> (q.Record, q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return {}, q.in_field(e, name)}
	rec, e2 := q.expect_record(raw)
	if e2 != nil {return {}, q.in_field(e2, name)}
	if e3 := q.require_exact_fields(rec, fields); e3 != nil {return {}, q.in_field(e3, name)}
	return rec, nil
}

POLICY_FIELDS := [?]string{"outside", "chord", "report", "dismiss", "paint", "stay"}

decode_policy :: proc(r: q.Record) -> (p: Policy, err: q.Decode_Error) {
	p.outside = get_int(r, "outside", 0, 3) or_return
	p.chord = get_int(r, "chord", 0, 2) or_return
	p.report = get_bool(r, "report") or_return
	p.dismiss = get_bool(r, "dismiss") or_return
	p.paint = get_bool(r, "paint") or_return
	p.stay = get_bool(r, "stay") or_return
	return p, nil
}

OPS := [?]string{"init", "open", "replace", "down", "up", "key", "keyup", "blur", "paint", "close", "end"}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (ev: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	rec := get_record(row, "act", {"op", "arg", "pol", "flag"}) or_return
	raw, e := q.require_field(rec, "op")
	if e != nil {return {}, q.in_field(e, "op")}
	op, e2 := q.expect_string(raw)
	if e2 != nil {return {}, q.in_field(e2, "op")}
	for name in OPS {
		if name == op {ev.op = name}
	}
	if ev.op == "" {return {}, q.in_field(fault("unknown operation"), "op")}
	ev.arg = get_int(rec, "arg", 0, 99) or_return
	ev.flag = get_bool(rec, "flag") or_return
	pol := get_record(rec, "pol", POLICY_FIELDS[:]) or_return
	ev.pol = decode_policy(pol) or_return
	return ev, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
	state := get_record(row, "s", {"layers", "serial", "press", "ptok", "ppart", "held", "ended"}) or_return
	x.serial = get_int(state, "serial", 0, 100) or_return
	x.press = get_int(state, "press", 0, 3) or_return
	x.ptok = get_int(state, "ptok", 0, 100) or_return
	x.ppart = get_int(state, "ppart", 0, 100) or_return
	x.ended = get_bool(state, "ended") or_return
	raw, e := q.require_field(state, "layers")
	if e != nil {return {}, q.in_field(e, "layers")}
	list, e2 := q.expect_list(raw)
	if e2 != nil {return {}, q.in_field(e2, "layers")}
	x.serials = make([dynamic]int, a)
	x.painted = make([dynamic]bool, a)
	for item in list {
		layer, e3 := q.expect_record(item)
		if e3 != nil {return {}, q.in_field(e3, "layers")}
		if e4 := q.require_exact_fields(layer, {"serial", "pol", "focus", "painted"}); e4 != nil {
			return {}, q.in_field(e4, "layers")
		}
		serial := get_int(layer, "serial", 1, 100) or_return
		painted := get_bool(layer, "painted") or_return
		append(&x.serials, serial)
		append(&x.painted, painted)
	}
	held_raw, e5 := q.require_field(state, "held")
	if e5 != nil {return {}, q.in_field(e5, "held")}
	set, e6 := q.expect_set(held_raw)
	if e6 != nil {return {}, q.in_field(e6, "held")}
	x.held = make([dynamic]int, a)
	for item in set {
		n, e7 := q.expect_int(item, int)
		if e7 != nil {return {}, q.in_field(e7, "held")}
		append(&x.held, n)
	}
	out := get_record(row, "out", {"consumed", "target", "chosen", "closed", "restore", "err"}) or_return
	x.out.consumed = get_bool(out, "consumed") or_return
	x.out.target = get_int(out, "target", 0, 100) or_return
	x.out.chosen = get_int(out, "chosen", 0, 100) or_return
	x.out.closed = get_int(out, "closed", 0, 4) or_return
	x.out.restore = get_int(out, "restore", 0, 200) or_return
	x.out.err = get_int(out, "err", 0, 7) or_return
	return x, nil
}

policy_of :: proc(p: Policy) -> popup.Policy {
	return {
		outside = popup.Outside(p.outside),
		chord = popup.Chord(p.chord),
		escape = .Report if p.report else .Close,
		dismiss = p.dismiss,
		needs_paint = p.paint,
		stay = {.Blur} if p.stay else {},
	}
}

closed_out :: proc(s: ^Sut, c: popup.Closed) {
	s.out.closed = c.count
	if c.restore {
		s.out.restore = int(c.focus)
		if c.count > 0 {s.focus = c.focus}
	}
}

reply_out :: proc(s: ^Sut, r: popup.Reply) {
	s.out.consumed = r.consumed
	s.out.target = int(r.target.serial)
	s.out.chosen = int(r.chosen.serial)
	closed_out(s, r.closed)
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if a.op != "init" {return false}
	s^ = {focus = 1, started = true}
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started {return false}
	s.out = {}
	o := &s.o
	token_at :: proc(o: ^popup.Owner, i: int) -> popup.Token {
		return o.layers[i].token if i < o.depth else {}
	}
	switch a.op {
	case "open":
		opening := popup.Opening {
			id = 1,
			rect = {f64(o.depth), 0, 1, 1},
			policy = policy_of(a.pol),
			focus = s.focus,
			parent = popup.top(o),
			claim_press = a.flag,
		}
		token, err := popup.open(o, opening)
		s.out.err = int(err)
		if err == .None {s.focus = popup.Focus(100 + token.serial)}
	case "replace":
		opening := popup.Opening{id = 1, rect = {f64(a.arg), 0, 1, 1}, policy = policy_of(a.pol)}
		token, closed, err := popup.replace(o, token_at(o, a.arg), opening)
		s.out.err = int(err)
		closed_out(s, closed)
		if err == .None {s.focus = popup.Focus(100 + token.serial)}
	case "down", "up":
		x, part := a.arg / 10, a.arg % 10
		kind: popup.Pointer_Kind = .Down if a.op == "down" else .Up
		reply_out(s, popup.pointer(o, {kind, f64(x) + 0.5, 0.5, popup.Part(part)}))
	case "key":
		e: popup.Key_Event
		switch a.arg {
		case 0: e = {code = 0, key = .Other}
		case 1: e = {code = 1, key = .Escape}
		case 2: e = {code = 2, chord = true}
		case: return false
		}
		reply_out(s, popup.key(o, e))
	case "keyup":
		r := popup.key(o, {code = u16(a.arg), up = true})
		s.out.consumed = r.consumed
	case "blur":
		closed_out(s, popup.interrupt(o, .Blur))
	case "paint":
		if !popup.mark_painted(o, token_at(o, a.arg)) {return false}
	case "close":
		closed_out(s, popup.close(o, token_at(o, a.arg)))
	case "end":
		closed_out(s, popup.end(o))
	case:
		return false
	}
	return true
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	o := &s.o
	serials := make([dynamic]int, context.temp_allocator)
	painted := make([dynamic]bool, context.temp_allocator)
	for i in 0 ..< o.depth {
		append(&serials, int(o.layers[i].token.serial))
		append(&painted, o.layers[i].painted)
	}
	held := make([dynamic]int, context.temp_allocator)
	for code in 0 ..< 256 {
		if o.held[code / 64] & (1 << uint(code % 64)) != 0 {append(&held, code)}
	}
	ok := true
	ok &= q.check_list(diffs, "serials", e.serials[:], serials[:])
	ok &= q.check_list(diffs, "painted", e.painted[:], painted[:])
	ok &= q.check_set(diffs, "held", e.held[:], held[:])
	ok &= q.check_field(diffs, "serial", e.serial, int(o.serial))
	ok &= q.check_field(diffs, "press", e.press, int(o.press))
	ok &= q.check_field(diffs, "ptok", e.ptok, int(o.press_token.serial))
	ok &= q.check_field(diffs, "ppart", e.ppart, int(o.press_part))
	ok &= q.check_field(diffs, "ended", e.ended, o.ended)
	ok &= q.check_field(diffs, "out.consumed", e.out.consumed, s.out.consumed)
	ok &= q.check_field(diffs, "out.target", e.out.target, s.out.target)
	ok &= q.check_field(diffs, "out.chosen", e.out.chosen, s.out.chosen)
	ok &= q.check_field(diffs, "out.closed", e.out.closed, s.out.closed)
	ok &= q.check_field(diffs, "out.restore", e.out.restore, s.out.restore)
	ok &= q.check_field(diffs, "out.err", e.out.err, s.out.err)
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(Sut, Expected, Action) {
		name            = "popup-owner",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
