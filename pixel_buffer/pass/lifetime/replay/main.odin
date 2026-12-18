// Replay only external requests. No expected fields are used as inputs.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../../vendor/raven/quint-odin"
import dec "../../../decisions"

Action :: struct {
	op: string,
	who, raw: u8,
}
Snapshot :: struct {
	state: dec.Pass_State,
	opened, ended: u64,
}
Expected :: struct {
	cur, prev: Snapshot,
	status: dec.Status,
	consumed: bool,
}
Sut :: struct {
	using result: Expected,
	started: bool,
}

traces, steps, cur_steps: int

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

// ---- field decoders (every one fails closed) -------------------------------------------------

get_int :: proc(r: q.Record, name: string, $T: typeid) -> (v: T, err: q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return 0, q.in_field(e, name)}
	n, e2 := q.expect_int(raw, T)
	if e2 != nil {return 0, q.in_field(e2, name)}
	return n, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return false, q.in_field(e, name)}
	b, e2 := q.expect_bool(raw)
	if e2 != nil {return false, q.in_field(e2, name)}
	return b, nil
}

get_record :: proc(r: q.Record, name: string, fields: []string) -> (rec: q.Record, err: q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return nil, q.in_field(e, name)}
	rr, e2 := q.expect_record(raw)
	if e2 != nil {return nil, q.in_field(e2, name)}
	if e3 := q.require_exact_fields(rr, fields); e3 != nil {return nil, q.in_field(e3, name)}
	return rr, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, {"prev", "cur", "act", "status", "consumed"}); e != nil {return {}, e}
	r := get_record(row, "act", {"op", "who", "raw"}) or_return
	raw := q.require_field(r, "op") or_return
	v.op = q.expect_string(raw) or_return
	v.who = get_int(r, "who", u8) or_return
	v.raw = get_int(r, "raw", u8) or_return
	switch v.op {
	case "paint", "draw":
		if v.who > 7 || v.raw != 0 {return {}, fault("admission")}
	case "open":
		if v.who > 1 || v.raw > 22 {return {}, fault("opening")}
	case "leave":
		if v.who > 3 {return {}, fault("exit damage")}
	case "return":
		if v.who != 0 {return {}, fault("child")}
	case "reserve", "finish", "end", "init":
		if v.who != 0 || v.raw != 0 {return {}, fault("unexpected input")}
	case: return {}, fault("unknown op")
	}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (v: Snapshot, err: q.Decode_Error) {
	r := get_record(row, name, {"ph", "serial", "active", "error", "opened", "ended"}) or_return
	ph := get_int(r, "ph", u8) or_return
	st := get_int(r, "error", u8) or_return
	if ph > 5 || st > 22 {return {}, fault("invalid state")}
	v.state.phase = dec.Pass_Phase(ph)
	v.state.first_error = dec.Status(st)
	v.state.last_serial = get_int(r, "serial", u64) or_return
	v.state.active_serial = get_int(r, "active", u64) or_return
	v.opened = get_int(r, "opened", u64) or_return
	v.ended = get_int(r, "ended", u64) or_return
	v.state.end_owed = v.opened > v.ended
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: Expected, err: q.Decode_Error) {
	v.cur = snapshot(row, "cur") or_return
	v.prev = snapshot(row, "prev") or_return
	v.consumed = get_bool(row, "consumed") or_return
	st := get_int(row, "status", u8) or_return
	if st > 22 {return {}, fault("invalid status")}
	v.status = dec.Status(st)
	return v, nil
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if traces > 0 && cur_steps == 0 || a.op != "init" {return false}
	s^ = {started = true}
	traces += 1
	cur_steps = 0
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started {return false}
	s.prev = s.cur
	s.consumed = false
	p := &s.cur.state
	switch a.op {
	case "reserve": s.status = dec.pass_reserve(p)
	case "open":
		if p.phase == .Opening && a.who == 1 {s.cur.opened += 1}
		s.status = dec.pass_open_result(p, a.who == 1, dec.Status(a.raw))
	case "draw", "paint":
		obs := dec.Pass_Admission{
			main_thread = a.who != 1,
			cell_matches = a.who != 2,
			id_matches = a.who != 3,
			cell_intact = a.who != 4,
			renderer_matches = a.who != 5 && a.who != 6,
			renderer_intact = a.who != 7,
		}
		kind: dec.Pass_Phase = .Drawing if a.op == "draw" else .Painting
		s.status = dec.pass_child_enter(p, obs, kind)
	case "return": s.status = dec.pass_child_exit(p, a.raw)
	case "leave": s.status = dec.pass_body_exit(p, a.who & 1 == 0, a.who & 2 == 0, a.raw)
	case "end":
		s.status = .Ok
		s.consumed = dec.pass_take_end(p)
		if s.consumed {s.cur.ended += 1}
	case "finish": s.status = dec.pass_finish_close(p)
	case: return false
	}
	cur_steps += 1
	steps += 1
	return true
}

cmp :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, name: string, want, got: $T) {
	if !q.check_field(diffs, name, want, got) {ok^ = false}
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	cmp(diffs, &ok, "status", u8(e.status), u8(s.status))
	cmp(diffs, &ok, "consumed", e.consumed, s.consumed)
	labels := [2]string{"prev", "cur"}
	for label in labels {
		want := e.prev if label == "prev" else e.cur
		got := s.prev if label == "prev" else s.cur
		cmp(diffs, &ok, fmt.tprintf("%s.ph", label), u8(want.state.phase), u8(got.state.phase))
		cmp(diffs, &ok, fmt.tprintf("%s.error", label), u8(want.state.first_error), u8(got.state.first_error))
		cmp(diffs, &ok, fmt.tprintf("%s.active", label), want.state.active_serial, got.state.active_serial)
		cmp(diffs, &ok, fmt.tprintf("%s.serial", label), want.state.last_serial, got.state.last_serial)
		cmp(diffs, &ok, fmt.tprintf("%s.owed", label), want.state.end_owed, got.state.end_owed)
		cmp(diffs, &ok, fmt.tprintf("%s.opened", label), want.opened, got.opened)
		cmp(diffs, &ok, fmt.tprintf("%s.ended", label), want.ended, got.ended)
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name = "pass-lifetime",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	code := q.run_cli(driver())
	if code != 0 {os.exit(code)}
	if traces == 0 || cur_steps == 0 {
		fmt.eprintln("scope: no transitions")
		os.exit(1)
	}
	fmt.printfln("COVERAGE traces=%d steps=%d", traces, steps)
}
