package main

// Typed ITF replay for tests/close_request/close.qnt. Every action drives the production
// window procedures on the fake backend from `act` alone. The expected columns are decoded
// separately and never fed back.
//
//   replay TRACE...   exit 0 all passed, 1 a trace failed, 2 usage, 3 memory error.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import gm "../../../metal"
import win "../../../window"

Action :: struct {
	op, win, id, a, b: int,
	allow, modal:      bool,
}

Slot :: struct {
	live, quit: bool,
	ord, pend:  int,
}

Expected :: struct {
	w:                     [2]Slot,
	asks, closes, res:     int,
	quitting, exited, bad: bool,
}

Sut :: struct {
	started:  bool,
	f:        [2]win.Fake,
	w:        [2]win.Window,
	made:     [2]bool,
	script:   [2]int,
	ids:      [dynamic]win.Close_Id, // observed id of every hook call, in order
	order0:   u64, // registration order before this trace
	ordered:  bool,
	closes:   int,
	exited:   bool,
	res:      int,
	bad:      bool, // a hook call on a window that is not live, or a reused id
}

ACT_FIELDS := [?]string{"op", "win", "id", "allow", "a", "b", "modal"}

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

get_record :: proc(r: q.Record, name: string) -> (q.Record, q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return {}, q.in_field(e, name)}
	rec, e2 := q.expect_record(raw)
	if e2 != nil {return {}, q.in_field(e2, name)}
	return rec, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, {"st", "act"}); e != nil {return {}, e}
	r := get_record(row, "act") or_return
	if e := q.require_exact_fields(r, ACT_FIELDS[:]); e != nil {return {}, q.in_field(e, "act")}
	x.op = get_int(r, "op", 0, 6) or_return
	x.win = get_int(r, "win", 0, 1) or_return
	x.id = get_int(r, "id", 0, 100000) or_return
	x.a = get_int(r, "a", 0, 5) or_return
	x.b = get_int(r, "b", 0, 5) or_return
	x.allow = get_bool(r, "allow") or_return
	x.modal = get_bool(r, "modal") or_return
	return x, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
	st := get_record(row, "st") or_return
	for name, i in ([2]string{"w0", "w1"}) {
		r := get_record(st, name) or_return
		x.w[i].live = get_bool(r, "live") or_return
		x.w[i].quit = get_bool(r, "quit") or_return
		x.w[i].ord = get_int(r, "ord", 0, 100000) or_return
		x.w[i].pend = get_int(r, "pend", 0, 100000) or_return
	}
	x.asks = get_int(st, "asks", 0, 100000) or_return
	x.closes = get_int(st, "closes", 0, 100000) or_return
	x.res = get_int(st, "res", 0, 1) or_return
	x.quitting = get_bool(st, "quitting") or_return
	x.exited = get_bool(st, "exited") or_return
	x.bad = get_bool(st, "bad") or_return
	return x, nil
}

// ---- hooks ------------------------------------------------------------------------

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, r: ^gm.Renderer) -> bool {return true}
h_close :: proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {}
h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {return true}

h_request :: proc(w: ^win.Window, user: rawptr, request: win.Close_Request) -> win.Close_Answer {
	s := (^Sut)(user)
	i := 0 if w == &s.w[0] else 1
	if w.phase != .Live || w.stopped || len(s.ids) > 0 && s.ids[len(s.ids) - 1] >= request.id {
		s.bad = true
	}
	append(&s.ids, request.id)
	switch s.script[i] {
	case 1:
		return .Allow
	case 2:
		return .Defer
	case 3:
		win.request_close(w)
		return .Allow // ignored: the window already stopped
	case 4, 5:
		if !win.complete_close(request.id, s.script[i] == 4) || win.complete_close(request.id, false) {
			s.bad = true
		}
		return .Defer
	}
	return .Refuse
}

// ---- actions ----------------------------------------------------------------------

retire :: proc(s: ^Sut, i: int) {
	if !s.made[i] {return}
	w := &s.w[i]
	win.request_close(w)
	win.window_unwind_begin(w)
	if !win.window_cleanup(w) {s.bad = true}
	win.fake_destroy(&s.f[i])
	s.made[i] = false
}

destroy :: proc(s: ^Sut) {
	retire(s, 0)
	retire(s, 1)
	delete(s.ids)
	s.ids = nil
}

open :: proc(s: ^Sut, i: int) -> bool {
	retire(s, i)
	win.fake_init(&s.f[i])
	s.made[i] = true
	w := &s.w[i]
	cfg := win.Config{width = 800, height = 600, backend = &s.f[i].b}
	if !win.window_begin(w, cfg, {init = h_init, draw = h_draw, close = h_close, close_request = h_request}, s, &s.f[i].b) {
		return false
	}
	for w.acquired != win.SLOTS_ALL && win.window_acquire_next(w) {}
	if !win.window_enter_init(w) {return false}
	if !s.ordered {
		s.ordered = true
		s.order0 = w.close.order - 1
	}
	return true
}

alive :: proc(s: ^Sut, i: int) -> bool {
	return s.made[i] && s.w[i].phase == .Live && !s.w[i].stopped
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	destroy(s)
	s^ = {}
	s.started = true
	return a == (Action{})
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started || a.op < 1 {return false}
	s.script = {a.a, a.b}
	s.res = 0
	if s.exited {
		if a.op == 6 {
			retire(s, 0)
			retire(s, 1)
			s.exited = false
			s.res = 1
		}
		return true
	}
	for i in 0 ..< 2 {s.f[i].modal = a.modal}
	closes := [2]int{s.f[0].counts[.Close_Now], s.f[1].counts[.Close_Now]}
	exits := [2]int{s.f[0].exits, s.f[1].exits}
	switch a.op {
	case 1:
		if !alive(s, a.win) {
			if !open(s, a.win) {return false}
			closes[a.win], exits[a.win] = 0, 0
			s.res = 1
		}
	case 2:
		s.res = int(win.perform_close(&s.w[a.win]))
	case 3:
		if alive(s, 0) {
			win.request_quit(&s.w[0])
		} else if alive(s, 1) {
			win.request_quit(&s.w[1])
		} else if win.window_quit_requested() { // no window: AppKit has nobody to ask
			s.exited = true
			s.res = 1
		}
	case 4:
		id: win.Close_Id
		if a.id >= 1 && a.id <= len(s.ids) {
			id = s.ids[a.id - 1]
		} else if a.id > 0 {
			id = max(win.Close_Id) // not issued yet
		}
		s.res = int(win.complete_close(id, a.allow))
	case 5:
		if alive(s, a.win) {
			win.request_close(&s.w[a.win])
			s.res = 1
		}
	}
	for i in 0 ..< 2 {
		s.closes += s.f[i].counts[.Close_Now] - closes[i]
		if s.f[i].exits != exits[i] {
			s.exited = true
			s.res = 1
		}
	}
	return true
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	quitting := false
	for i in 0 ..< 2 {
		w := &s.w[i]
		all := [2][4]string{{"w0.live", "w0.ord", "w0.pend", "w0.quit"}, {"w1.live", "w1.ord", "w1.pend", "w1.quit"}}
		names := all[i]
		live := alive(s, i)
		pend, ord := 0, 0
		waiting_quit := false
		if live {
			ord = int(w.close.order - s.order0)
			for id, n in s.ids {
				if id == w.close.pending {pend = n + 1}
			}
			waiting_quit = pend != 0 && w.close.source == .Quit
		} else if s.made[i] && w.close != {} {
			s.bad = true // a stopped window keeps request state
		}
		quitting |= waiting_quit
		ok &= q.check_field(diffs, names[0], e.w[i].live, live)
		ok &= q.check_field(diffs, names[1], e.w[i].ord, ord)
		ok &= q.check_field(diffs, names[2], e.w[i].pend, pend)
		ok &= q.check_field(diffs, names[3], e.w[i].quit, waiting_quit)
	}
	ok &= q.check_field(diffs, "quitting", e.quitting, quitting)
	ok &= q.check_field(diffs, "asks", e.asks, len(s.ids))
	ok &= q.check_field(diffs, "closes", e.closes, s.closes)
	ok &= q.check_field(diffs, "exited", e.exited, s.exited)
	ok &= q.check_field(diffs, "res", e.res, s.res)
	ok &= q.check_field(diffs, "bad", e.bad, s.bad)
	return ok
}

OP_NAMES := [?]string{"start", "open", "press", "quit", "complete", "request-close", "relaunch"}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op] if a.op >= 0 && a.op < len(OP_NAMES) else "?"
}

main :: proc() {
	os.exit(q.run_cli(q.Driver(Sut, Expected, Action) {
		name            = "close-request",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = destroy,
	}))
}
