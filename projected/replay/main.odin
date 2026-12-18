package main

// Typed ITF replay for projected/lifetime.qnt. Drives the production
// lifetime reducer from act and actual prior state alone; the expected
// columns are decoded separately and only compared. The submitted pin
// ledger and legal predicate are reconstructed independently here from the
// prior state, the event and the observed result code, then compared
// against both the trace and the production reducer's own ledger.
//
//   replay TRACE...   exit 0 all passed, 1 a trace failed, 2 usage,
//                     3 memory error. Prints `Replayed <N> traces`.

import "core:fmt"
import "core:mem"
import "core:os"
import lt "../lifetime"
import q "../../vendor/raven/quint-odin"

VAR_NAMES := [?]string{"slots", "pins", "live", "act", "status", "legal"}

Expected :: struct {
	status: int,
	live:   bool,
	slots:  [2]lt.Slot,
	pins:   [2]lt.Pin,
	legal:  bool,
}

Sut :: struct {
	state:    lt.State,
	started:  bool,
	ind_pins: [2]lt.Pin,
	ind_legal: bool,
}

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

get_int :: proc(r: q.Record, name: string) -> (int, q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return 0, q.in_field(e, name)}
	n, e2 := q.expect_int(raw, int)
	if e2 != nil {return 0, q.in_field(e2, name)}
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
	if e != nil {return nil, q.in_field(e, name)}
	rr, e2 := q.expect_record(raw)
	if e2 != nil {return nil, q.in_field(e2, name)}
	if e3 := q.require_exact_fields(rr, fields); e3 != nil {return nil, q.in_field(e3, name)}
	return rr, nil
}

range_int :: proc(v: int, lo, hi: int) -> q.Decode_Error {
	if v < lo || v > hi {
		return fault("integer out of range")
	}
	return nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (ev: lt.Event, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	rec := get_record(row, "act", {"op", "i", "token", "size", "obs"}) or_return
	ev.op = get_int(rec, "op") or_return
	if e := range_int(ev.op, -1, 6); e != nil {return {}, q.in_field(e, "act/op")}
	ev.i = get_int(rec, "i") or_return
	if e := range_int(ev.i, 0, 1); e != nil {return {}, q.in_field(e, "act/i")}
	token := get_int(rec, "token") or_return
	if e := range_int(token, 0, 4); e != nil {return {}, q.in_field(e, "act/token")}
	ev.token = u64(token)
	ev.size = get_int(rec, "size") or_return
	if e := range_int(ev.size, 0, 2); e != nil {return {}, q.in_field(e, "act/size")}
	ev.obs = get_int(rec, "obs") or_return
	if e := range_int(ev.obs, 0, 2); e != nil {return {}, q.in_field(e, "act/obs")}
	return ev, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	if e0 := q.require_exact_fields(row, VAR_NAMES[:]); e0 != nil {return {}, e0}
	e.status = get_int(row, "status") or_return
	if er := range_int(e.status, 0, 7); er != nil {return {}, q.in_field(er, "status")}
	e.live = get_bool(row, "live") or_return
	e.legal = get_bool(row, "legal") or_return

	sraw, se := q.require_field(row, "slots")
	if se != nil {return {}, q.in_field(se, "slots")}
	slots, se2 := q.expect_list(sraw)
	if se2 != nil {return {}, q.in_field(se2, "slots")}
	if len(slots) != 2 {return {}, q.in_field(fault("slots length is not 2"), "slots")}
	for item, i in slots {
		rec, e1 := q.expect_record(item)
		if e1 != nil {return {}, q.in_index(q.in_field(e1, "slots"), i)}
		if e2 := q.require_exact_fields(rec, {"ph", "gen", "extent"}); e2 != nil {return {}, q.in_index(q.in_field(e2, "slots"), i)}
		ph := get_int(rec, "ph") or_return
		gen := get_int(rec, "gen") or_return
		ext := get_int(rec, "extent") or_return
		if er := range_int(ph, 0, 4); er != nil {return {}, q.in_index(q.in_field(er, "slots/ph"), i)}
		if er := range_int(gen, 0, 4); er != nil {return {}, q.in_index(q.in_field(er, "slots/gen"), i)}
		if er := range_int(ext, 0, 2); er != nil {return {}, q.in_index(q.in_field(er, "slots/extent"), i)}
		e.slots[i] = lt.Slot{ph = ph, gen = u64(gen), extent = ext}
	}

	praw, pe := q.require_field(row, "pins")
	if pe != nil {return {}, q.in_field(pe, "pins")}
	pins, pe2 := q.expect_list(praw)
	if pe2 != nil {return {}, q.in_field(pe2, "pins")}
	if len(pins) != 2 {return {}, q.in_field(fault("pins length is not 2"), "pins")}
	for item, i in pins {
		rec, e1 := q.expect_record(item)
		if e1 != nil {return {}, q.in_index(q.in_field(e1, "pins"), i)}
		if e2 := q.require_exact_fields(rec, {"gen", "extent"}); e2 != nil {return {}, q.in_index(q.in_field(e2, "pins"), i)}
		gen := get_int(rec, "gen") or_return
		ext := get_int(rec, "extent") or_return
		if er := range_int(gen, 0, 4); er != nil {return {}, q.in_index(q.in_field(er, "pins/gen"), i)}
		if er := range_int(ext, 0, 2); er != nil {return {}, q.in_index(q.in_field(er, "pins/extent"), i)}
		e.pins[i] = lt.Pin{gen = u64(gen), extent = ext}
	}
	return e, nil
}

// Independent reconstruction of the slot advance, pin ledger and legal
// predicate from the prior state, the event and the observed code. This is
// written from lifetime.qnt's applyEvent directly and shares no code with
// the production reducer it cross-checks.
ind_advance :: proc(s: lt.Slot, ev: lt.Event, code: int) -> lt.Slot {
	if code == 4 {
		return lt.Slot{ph = 4, gen = s.gen, extent = s.extent}
	}
	if code == 5 {
		return lt.Slot{ph = 0, gen = s.gen, extent = s.extent}
	}
	if code != 0 {
		return s
	}
	if ev.op == 0 {
		return lt.Slot{ph = 1, gen = s.gen + 1, extent = ev.size}
	}
	if ev.op == 1 {
		return lt.Slot{ph = 2, gen = s.gen, extent = s.extent}
	}
	if ev.op == 3 {
		return lt.Slot{ph = 3, gen = s.gen, extent = s.extent}
	}
	return lt.Slot{ph = 0, gen = s.gen, extent = s.extent}
}

apply_init :: proc(s: ^Sut, ev: lt.Event) -> bool {
	if !(ev.op == -1 && ev.i == 0 && ev.token == 0 && ev.size == 0 && ev.obs == 0) {
		return false
	}
	s.state = lt.fresh(4)
	s.ind_pins = {lt.NONE_HELD, lt.NONE_HELD}
	s.ind_legal = true
	s.started = true
	return true
}

apply_step :: proc(s: ^Sut, ev: lt.Event) -> bool {
	if !s.started {
		return false
	}
	if ev.op < 0 || ev.op > 6 || ev.i < 0 || ev.i > 1 || ev.token > 4 ||
	   ev.size < 1 || ev.size > 2 || ev.obs < 0 || ev.obs > 2 ||
	   (ev.obs == 2 && ev.op != 4) {
		return false
	}
	prior_slots := s.state.slots
	prior_pins := s.state.pins
	code := lt.apply(&s.state, ev)

	p := prior_pins[ev.i]
	slot := prior_slots[ev.i]
	n := ind_advance(slot, ev, code)
	closing := code == 0 && ev.op == 6
	release_pin := ev.op == 4 && p.gen > 0 && ev.token == p.gen && ev.obs != 0
	hold := ev.op == 3 && code == 0
	ledger := p
	if hold {
		ledger = lt.Pin{gen = slot.gen, extent = slot.extent}
	} else if release_pin {
		ledger = lt.NONE_HELD
	}
	both_idle := prior_slots[0].ph == 0 && prior_slots[1].ph == 0
	legal := true
	if hold && p.gen != 0 {legal = false}
	if !(p.gen == 0 || release_pin || (slot == n && !closing)) {legal = false}
	if !(slot.ph == 0 || (slot.extent == n.extent && slot.gen == n.gen)) {legal = false}
	if !(code == 0 || code == 4 || code == 5 || slot == n) {legal = false}
	if closing && !both_idle {legal = false}

	s.ind_pins = prior_pins
	s.ind_pins[ev.i] = ledger
	s.ind_legal = legal
	return true
}

cf :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, field: string, want, got: $T) {
	if !q.check_field(diffs, field, want, got) {ok^ = false}
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	cf(diffs, &ok, "status", e.status, s.state.status)
	cf(diffs, &ok, "live", e.live, s.state.live)
	for i in 0 ..< 2 {
		cf(diffs, &ok, fmt.tprintf("slots[%d].ph", i), e.slots[i].ph, s.state.slots[i].ph)
		cf(diffs, &ok, fmt.tprintf("slots[%d].gen", i), e.slots[i].gen, s.state.slots[i].gen)
		cf(diffs, &ok, fmt.tprintf("slots[%d].extent", i), e.slots[i].extent, s.state.slots[i].extent)
		cf(diffs, &ok, fmt.tprintf("pins[%d].gen", i), e.pins[i].gen, s.ind_pins[i].gen)
		cf(diffs, &ok, fmt.tprintf("pins[%d].extent", i), e.pins[i].extent, s.ind_pins[i].extent)
		cf(diffs, &ok, fmt.tprintf("pins[%d].gen.producer", i), s.ind_pins[i].gen, s.state.pins[i].gen)
		cf(diffs, &ok, fmt.tprintf("pins[%d].extent.producer", i), s.ind_pins[i].extent, s.state.pins[i].extent)
	}
	cf(diffs, &ok, "legal", e.legal, s.ind_legal)
	cf(diffs, &ok, "legal.producer", s.ind_legal, s.state.legal)
	return ok
}

OP_NAMES := [?]string{"init", "acquire", "encode", "cancel", "submit", "poll", "partial", "destroy"}

action_name :: proc(ev: lt.Event) -> string {
	idx := ev.op + 1
	if idx < 0 || idx >= len(OP_NAMES) {return "?"}
	return OP_NAMES[idx]
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	driver := q.Driver(Sut, Expected, lt.Event) {
		name            = "projected-lifetime",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	suite := q.Suite(Sut, Expected, lt.Event){driver = driver, traces = os.args[1:]}
	res := q.run_suite(suite, os.args[0])
	leaked := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaked > 0 || bad > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", leaked, bad)
	}
	mem.tracking_allocator_destroy(&track)
	if res.failed > 0 {
		os.exit(1)
	}
	if leaked > 0 || bad > 0 {
		os.exit(3)
	}
	fmt.printfln("Replayed %d traces", res.passed)
}
