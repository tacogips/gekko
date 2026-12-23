package main

// Typed ITF replay for region_blur/lifetime.qnt. Drives the production ticket
// ledger from the recorded action alone and compares its state with the trace
// columns, which are decoded separately and never fed back.
//
//   replay TRACE...   exit 0 all passed, 1 a trace failed, 2 usage, 3 memory error.

import "core:mem"
import "core:os"
import lt "../lifetime"
import q "../../vendor/raven/quint-odin"

CAPACITY :: 3
CEILING :: 6

VAR_NAMES := [?]string{"live", "inst", "nextSerial", "held", "res", "act", "issued", "legal"}

Action :: struct {
	op, owner, serial: int,
}

Expected :: struct {
	live, legal:     bool,
	inst, next, res: int,
	held:            [dynamic]int,
}

Sut :: struct {
	ledger:  lt.Ledger,
	started: bool,
	inst:    int,
	next:    int, // the model keeps next across a destroy; the ledger is cleared
	res:     int,
	issued:  [CEILING + 1]bool,
	legal:   bool,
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

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (ev: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	raw, e := q.require_field(row, "act")
	if e != nil {return {}, q.in_field(e, "act")}
	rec, e2 := q.expect_record(raw)
	if e2 != nil {return {}, q.in_field(e2, "act")}
	if e3 := q.require_exact_fields(rec, {"op", "owner", "serial"}); e3 != nil {return {}, q.in_field(e3, "act")}
	ev.op = get_int(rec, "op", -1, 7) or_return
	ev.owner = get_int(rec, "owner", 0, 1000) or_return
	ev.serial = get_int(rec, "serial", 0, 7) or_return
	return ev, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
	x.live = get_bool(row, "live") or_return
	x.legal = get_bool(row, "legal") or_return
	x.inst = get_int(row, "inst", 1, 1000) or_return
	x.next = get_int(row, "nextSerial", 1, CEILING + 1) or_return
	x.res = get_int(row, "res", 0, 5) or_return
	raw, e := q.require_field(row, "held")
	if e != nil {return {}, q.in_field(e, "held")}
	set, e2 := q.expect_set(raw)
	if e2 != nil {return {}, q.in_field(e2, "held")}
	x.held = make([dynamic]int, a)
	for item in set {
		n, e3 := q.expect_int(item, int)
		if e3 != nil {return {}, q.in_field(e3, "held")}
		if n < 1 || n > CEILING {return {}, q.in_field(fault("serial out of range"), "held")}
		append(&x.held, n)
	}
	return x, nil
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if a != (Action{-1, 0, 0}) {return false}
	s^ = {}
	s.started, s.inst, s.next, s.legal = true, 1, 1, true
	return lt.open(&s.ledger, 1, CAPACITY, CEILING) == .Ok
}

code_of :: proc(r: lt.Result) -> int {
	switch r {
	case .Ok:
		return 0
	case .Busy:
		return 1
	case .Incompatible:
		return 2
	case .Invalid_Use:
		return 3
	case .Exhausted:
		return 4
	}
	return -1
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started || a.op < 0 {return false}
	before := s.ledger
	s.legal = true
	switch a.op {
	case 0:
		serial, r := lt.issue(&s.ledger)
		s.res = code_of(r)
		if r == .Ok {
			if serial == 0 || serial > CEILING || s.issued[serial] {s.legal = false}
			if serial <= CEILING {s.issued[serial] = true}
		}
	case 1:
		// An invisible draw never consults the ledger beyond liveness.
		s.res = 0 if s.ledger.live else 3
	case 2:
		// Encoding failure: admitted, then no serial is recorded.
		r := lt.admit(&s.ledger)
		s.res = 5 if r == .Ok else code_of(r)
	case 3:
		s.res = code_of(lt.retire(&s.ledger, u64(a.owner), u64(a.serial)))
	case 4:
		lt.retire_all(&s.ledger)
		s.res = 0
	case 5:
		s.res = code_of(lt.trim(&s.ledger))
	case 6:
		r := lt.close(&s.ledger)
		s.res = code_of(r)
		if r == .Ok && before.count != 0 {s.legal = false}
	case 7:
		r := lt.open(&s.ledger, u64(s.inst + 1), CAPACITY, CEILING)
		s.res = code_of(r)
		if r == .Ok {
			s.inst += 1
			s.issued = {}
		}
	}
	if s.ledger.live {
		s.next = int(s.ledger.next)
	}
	if s.res != 0 && s.ledger != before {s.legal = false}
	if s.ledger.count > CAPACITY {s.legal = false}
	return true
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	ok &= q.check_field(diffs, "res", e.res, s.res)
	ok &= q.check_field(diffs, "live", e.live, s.ledger.live)
	ok &= q.check_field(diffs, "inst", e.inst, s.inst)
	ok &= q.check_field(diffs, "nextSerial", e.next, s.next)
	ok &= q.check_field(diffs, "outstanding", len(e.held), s.ledger.count)
	held := make([dynamic]int, context.temp_allocator)
	for v in s.ledger.serials {
		if v != 0 {append(&held, int(v))}
	}
	ok &= q.check_set(diffs, "held", e.held[:], held[:])
	ok &= q.check_field(diffs, "legal", e.legal, s.legal)
	return ok
}

OP_NAMES := [?]string{"start", "draw", "invisible", "encode-failure", "retire", "retire-all", "trim", "destroy", "init"}

action_name :: proc(a: Action) -> string {
	i := a.op + 1
	return OP_NAMES[i] if i >= 0 && i < len(OP_NAMES) else "?"
}

main :: proc() {
	driver := q.Driver(Sut, Expected, Action) {
		name            = "region-blur-lifetime",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
