package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import win "../../../window"

Op :: enum {Init, Request, Event, Tick, Push, Pop, Replace, Stop, Open}
OP_NAMES := [Op]string {
	.Init = "init", .Request = "request", .Event = "event", .Tick = "tick",
	.Push = "push", .Pop = "pop", .Replace = "replace", .Stop = "stop", .Open = "open",
}

Action :: struct {op: Op, arg: int}
Expected :: struct {
	live, sent, failed: bool,
	now, ask, ticks, told, depth: int,
	answer, toggled, heard: int,
}

Sut :: struct {
	w: win.Window,
	f: win.Fake,
	made: bool,
	answer, toggled, heard: int,
}

get_int :: proc(r: q.Record, name: string) -> (value: int, error: q.Decode_Error) {
	raw := q.require_field(r, name) or_return
	n, err := q.expect_int(raw, int)
	return n, q.in_field(err, name) if err != nil else nil
}

get_bool :: proc(r: q.Record, name: string) -> (value: bool, error: q.Decode_Error) {
	raw := q.require_field(r, name) or_return
	b, err := q.expect_bool(raw)
	return b, q.in_field(err, name) if err != nil else nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (action: Action, error: q.Decode_Error) {
	name := q.expect_string(q.require_field(row, "op") or_return) or_return
	arg := get_int(row, "arg") or_return
	max_args := [Op]int {
		.Init = 0, .Request = 2, .Event = 5, .Tick = 3, .Push = 0,
		.Pop = 0, .Replace = 0, .Stop = 0, .Open = 0,
	}
	for s, op in OP_NAMES {
		if s != name do continue
		if arg < 0 || arg > max_args[op] {
			return {}, q.Decode_Fault{.Type_Mismatch, "arg is out of range for op", 0}
		}
		return {op, arg}, nil
	}
	return {}, q.Decode_Fault{.Type_Mismatch, "unknown full-screen operation", 0}
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (expected: Expected, error: q.Decode_Error) {
	st := q.expect_record(q.require_field(row, "state") or_return) or_return
	e: Expected
	e.live = get_bool(st, "live") or_return
	e.now = get_int(st, "now") or_return
	e.ask = get_int(st, "ask") or_return
	e.sent = get_bool(st, "sent") or_return
	e.ticks = get_int(st, "ticks") or_return
	e.told = get_int(st, "told") or_return
	e.failed = get_bool(st, "failed") or_return
	e.depth = get_int(st, "depth") or_return
	e.answer = get_int(row, "answer") or_return
	e.toggled = get_int(row, "toggled") or_return
	e.heard = get_int(row, "heard") or_return
	return e, nil
}

live :: proc(s: ^Sut) -> bool {
	return s.w.phase == .Live && !s.w.stopped
}

retire :: proc(s: ^Sut) -> bool {
	if !s.made do return true
	if s.w.depth != 0 do win.dispatch_end(&s.w)
	win.request_close(&s.w)
	ok := win.window_unwind_begin(&s.w) && win.window_cleanup(&s.w)
	win.fake_destroy(&s.f)
	s.made = false
	return ok
}

cleanup :: proc(s: ^Sut) {
	retire(s)
}

open :: proc(s: ^Sut) -> bool {
	if !retire(s) do return false
	win.fake_init(&s.f)
	s.made = true
	h := win.Hooks {
		draw = proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {return true},
		full_screen = proc(w: ^win.Window, user: rawptr, change: win.Full_Screen_Change) {
			// lifetime: the replay driver owns the SUT through the session's cleanup.
			s := (^Sut)(user)
			s.heard = 1 + int(change.state) + 4 * int(change.failed)
		},
	}
	if !win.window_begin(&s.w, {width = 800, height = 600}, h, s, &s.f.b) do return false
	for s.w.acquired != win.SLOTS_ALL && win.window_acquire_next(&s.w) {}
	return win.window_enter_init(&s.w)
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	return a.op == .Init && open(s)
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.made do return false
	s.answer, s.toggled, s.heard = 0, 0, 0
	before := s.f.counts[.Toggle_Full_Screen]
	switch a.op {
	case .Init:
		return false
	case .Request:
		// The model varies eligibility at the dispatch tick only.
		s.f.full_screen_facts.can = true
		s.answer = int(win.request_full_screen(&s.w, win.Full_Screen_Request(a.arg)))
	case .Event:
		win.window_full_screen_event(&s.w, win.Full_Screen_Event(a.arg))
	case .Tick:
		s.f.full_screen_facts = {full = a.arg & 1 != 0, can = a.arg & 2 != 0}
		win.window_health_tick(&s.w)
	case .Push:
		return s.w.depth == 0 && win.dispatch_begin(&s.w)
	case .Pop:
		if s.w.depth != 1 do return false
		win.dispatch_end(&s.w)
	case .Replace:
		if !live(s) || s.w.depth != 0 do return false
		win.window_full_screen_content(&s.w)
	case .Stop:
		if !live(s) do return false
		win.request_close(&s.w)
	case .Open:
		return !live(s) && s.w.depth == 0 && open(s)
	}
	s.toggled = s.f.counts[.Toggle_Full_Screen] - before
	return true
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "live", e.live, live(s))
	ok &= q.check_field(diffs, "now", e.now, int(win.full_screen(&s.w)))
	ok &= q.check_field(diffs, "ask", e.ask, int(s.w.full.ask))
	ok &= q.check_field(diffs, "sent", e.sent, s.w.full.sent)
	ok &= q.check_field(diffs, "ticks", e.ticks, s.w.full.ticks)
	ok &= q.check_field(diffs, "told", e.told, int(s.w.full.told))
	ok &= q.check_field(diffs, "failed", e.failed, s.w.full.failed)
	ok &= q.check_field(diffs, "depth", e.depth, s.w.depth)
	ok &= q.check_field(diffs, "answer", e.answer, s.answer)
	ok &= q.check_field(diffs, "toggled", e.toggled, s.toggled)
	ok &= q.check_field(diffs, "heard", e.heard, s.heard)
	return ok
}

main :: proc() {
	os.exit(q.run_cli(q.Driver(Sut, Expected, Action) {
		name = "full-screen",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = proc(a: Action) -> string {return OP_NAMES[a.op]},
		cleanup = cleanup,
	}))
}
