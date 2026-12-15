package main

// Test-only ITF replay runner for gputest/lifecycle.qnt. Not part of any shipping package.
//
// Imports only gputest/lifecycle and the pinned vendor/raven/quint-odin: no GPU, Metal or
// Objective-C code. Each trace row's `act` column is decoded into a lifecycle.Step and driven
// through the REAL lifecycle.apply -> transition function from a fresh initial state. The
// expected columns (status, fx, tot, f, c, d, k) are decoded separately and are only ever
// compared with the implementation snapshot; nothing is copied into it.
//
//   replay TRACE...        replay every trace (quint-odin run_cli: exit 0 ok, 1 failure, 2 usage, 3 memory)
//   replay --itf FILE      replay one trace with the control exit codes:
//                          0 match, 2 decoded mismatch, 3 ITF decode rejection, 1 execution failure

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../vendor/raven/quint-odin"
import lc "../lifecycle"

Action :: struct {
	start: bool,
	step:  lc.Step,
}

Expected :: struct {
	status: i64,
	fx:     lc.Effects,
	tot:    lc.Effects,
	state:  lc.State,
}

Sut :: struct {
	state:   lc.State,
	status:  i64,
	fx:      lc.Effects,
	tot:     lc.Effects,
	started: bool,
}

VAR_NAMES := [?]string{"act", "status", "fx", "tot", "f", "c", "d", "k"}

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

// ---- field decoders (every one fails closed) -------------------------------------------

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

get_enum :: proc(r: q.Record, name: string, $E: typeid, hi: i64) -> (v: E, err: q.Decode_Error) {
	n, e := get_int(r, name, i64)
	if e != nil {return {}, e}
	if n < 0 || n > hi {return {}, q.in_field(fault("enum value out of range"), name)}
	return E(n), nil
}

decode_effects :: proc(row: q.Record, name: string) -> (fx: lc.Effects, err: q.Decode_Error) {
	rec := get_record(row, name, {"acq", "rel", "pin", "unp", "opn", "end", "blt", "sub", "wt", "cp"}) or_return
	fx.acquire = get_int(rec, "acq", u64) or_return
	fx.release = get_int(rec, "rel", u64) or_return
	fx.pin = get_int(rec, "pin", u64) or_return
	fx.unpin = get_int(rec, "unp", u64) or_return
	fx.open = get_int(rec, "opn", u64) or_return
	fx.end = get_int(rec, "end", u64) or_return
	fx.blit = get_int(rec, "blt", u64) or_return
	fx.submit = get_int(rec, "sub", u64) or_return
	fx.wait = get_int(rec, "wt", u64) or_return
	fx.copy = get_int(rec, "cp", u64) or_return
	return fx, nil
}

decode_list2 :: proc(row: q.Record, name: string) -> (items: [2]q.Value, err: q.Decode_Error) {
	raw, e := q.require_field(row, name)
	if e != nil {return {}, q.in_field(e, name)}
	l, e2 := q.expect_list(raw)
	if e2 != nil {return {}, q.in_field(e2, name)}
	if len(l) != 2 {return {}, q.in_field(fault("list length is not 2"), name)}
	return {l[0], l[1]}, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	rec := get_record(
		row,
		"act",
		{"op", "slot", "cidx", "stor", "egen", "epgen", "imm", "outcome", "opens", "cbok", "fault", "imb"},
	) or_return
	opv, _ := q.record_get(rec, "op")
	name, e1 := q.expect_string(opv)
	if e1 != nil {return {}, q.in_field(e1, "act/op")}
	if name == "start" {
		act.start = true
	} else {
		op, known := lc.op_from_name(name)
		if !known {return {}, q.in_field(fault("unknown operation"), "act/op")}
		act.step.inp.op = op
	}
	slot := get_int(rec, "slot", i64) or_return
	cidx := get_int(rec, "cidx", i64) or_return
	if slot < 0 || slot > 1 || cidx < 0 || cidx > 1 {return {}, q.in_field(fault("slot or cidx out of range"), "act")}
	act.step.slot = int(slot)
	act.step.inp.color_index = int(cidx)
	act.step.inp.storage = get_enum(rec, "stor", lc.Storage, 2) or_return
	act.step.inp.expected_gen = get_int(rec, "egen", u64) or_return
	act.step.inp.expected_parent_gen = get_int(rec, "epgen", u64) or_return
	act.step.inp.identity_mismatch = get_bool(rec, "imm") or_return
	act.step.inp.outcome = get_enum(rec, "outcome", lc.Outcome, 8) or_return
	act.step.inp.opens = get_int(rec, "opens", u64) or_return
	act.step.inp.callback_ok = get_bool(rec, "cbok") or_return
	act.step.inp.fault = get_bool(rec, "fault") or_return
	act.step.inp.imbalance = get_bool(rec, "imb") or_return
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	if e0 := q.require_exact_fields(row, VAR_NAMES[:]); e0 != nil {return {}, e0}
	e.status = get_int(row, "status", i64) or_return
	e.fx = decode_effects(row, "fx") or_return
	e.tot = decode_effects(row, "tot") or_return

	f := get_record(row, "f", {"live", "gen", "next", "children"}) or_return
	e.state.f.live = get_bool(f, "live") or_return
	e.state.f.gen = get_int(f, "gen", u64) or_return
	e.state.f.next_gen = get_int(f, "next", u64) or_return
	e.state.f.children = get_int(f, "children", u64) or_return

	colors := decode_list2(row, "c") or_return
	for item, i in colors {
		rec, e1 := q.expect_record(item)
		if e1 != nil {return {}, q.in_index(q.in_field(e1, "c"), i)}
		if e2 := q.require_exact_fields(rec, {"live", "gen", "fgen", "stor", "pin"}); e2 != nil {return {}, q.in_index(q.in_field(e2, "c"), i)}
		c := &e.state.c[i]
		c.live = get_bool(rec, "live") or_return
		c.gen = get_int(rec, "gen", u64) or_return
		c.fixture_gen = get_int(rec, "fgen", u64) or_return
		c.storage = get_enum(rec, "stor", lc.Storage, 2) or_return
		c.pin_cmd_gen = get_int(rec, "pin", u64) or_return
	}

	d := get_record(row, "d", {"live", "gen", "fgen"}) or_return
	e.state.d.live = get_bool(d, "live") or_return
	e.state.d.gen = get_int(d, "gen", u64) or_return
	e.state.d.fixture_gen = get_int(d, "fgen", u64) or_return

	cmds := decode_list2(row, "k") or_return
	for item, i in cmds {
		rec, e1 := q.expect_record(item)
		if e1 != nil {return {}, q.in_index(q.in_field(e1, "k"), i)}
		if e2 := q.require_exact_fields(rec, {"ph", "gen", "fgen", "ci", "cgen", "staged", "consumed"}); e2 != nil {return {}, q.in_index(q.in_field(e2, "k"), i)}
		k := &e.state.k[i]
		k.phase = get_enum(rec, "ph", lc.Phase, 8) or_return
		k.gen = get_int(rec, "gen", u64) or_return
		k.fixture_gen = get_int(rec, "fgen", u64) or_return
		ci := get_int(rec, "ci", i64) or_return
		if ci < -1 || ci > 1 {return {}, q.in_index(q.in_field(fault("color index out of range"), "k"), i)}
		k.color_index = int(ci)
		k.color_gen = get_int(rec, "cgen", u64) or_return
		k.staged = get_bool(rec, "staged") or_return
		k.consumed = get_bool(rec, "consumed") or_return
	}
	return e, nil
}

// ---- the implementation side ---------------------------------------------------------------

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if !a.start {return false}
	s^ = {}
	s.state = lc.initial()
	s.started = true
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if a.start || !s.started {return false}
	st, fx := lc.apply(&s.state, a.step)
	s.status = i64(st)
	s.fx = fx
	lc.effects_add(&s.tot, fx)
	// Independent structural check on every state. A violation is a replay failure.
	if ok, why := lc.invariant(&s.state); !ok {
		fmt.eprintfln("  structural invariant violated: %s", why)
		return false
	}
	return true
}

cmp :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, name: string, want, got: $T) {
	if !q.check_field(diffs, name, want, got) {ok^ = false}
}

compare_effects :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, prefix: string, want, got: lc.Effects) {
	cmp(diffs, ok, fmt.tprintf("%s.acq", prefix), want.acquire, got.acquire)
	cmp(diffs, ok, fmt.tprintf("%s.rel", prefix), want.release, got.release)
	cmp(diffs, ok, fmt.tprintf("%s.pin", prefix), want.pin, got.pin)
	cmp(diffs, ok, fmt.tprintf("%s.unp", prefix), want.unpin, got.unpin)
	cmp(diffs, ok, fmt.tprintf("%s.opn", prefix), want.open, got.open)
	cmp(diffs, ok, fmt.tprintf("%s.end", prefix), want.end, got.end)
	cmp(diffs, ok, fmt.tprintf("%s.blt", prefix), want.blit, got.blit)
	cmp(diffs, ok, fmt.tprintf("%s.sub", prefix), want.submit, got.submit)
	cmp(diffs, ok, fmt.tprintf("%s.wt", prefix), want.wait, got.wait)
	cmp(diffs, ok, fmt.tprintf("%s.cp", prefix), want.copy, got.copy)
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	cmp(diffs, &ok, "status", e.status, s.status)
	compare_effects(diffs, &ok, "fx", e.fx, s.fx)
	compare_effects(diffs, &ok, "tot", e.tot, s.tot)
	a, w := s.state, e.state
	cmp(diffs, &ok, "f.live", w.f.live, a.f.live)
	cmp(diffs, &ok, "f.gen", w.f.gen, a.f.gen)
	cmp(diffs, &ok, "f.next", w.f.next_gen, a.f.next_gen)
	cmp(diffs, &ok, "f.children", w.f.children, a.f.children)
	for i in 0 ..< 2 {
		cmp(diffs, &ok, fmt.tprintf("c[%d].live", i), w.c[i].live, a.c[i].live)
		cmp(diffs, &ok, fmt.tprintf("c[%d].gen", i), w.c[i].gen, a.c[i].gen)
		cmp(diffs, &ok, fmt.tprintf("c[%d].fgen", i), w.c[i].fixture_gen, a.c[i].fixture_gen)
		cmp(diffs, &ok, fmt.tprintf("c[%d].stor", i), w.c[i].storage, a.c[i].storage)
		cmp(diffs, &ok, fmt.tprintf("c[%d].pin", i), w.c[i].pin_cmd_gen, a.c[i].pin_cmd_gen)
	}
	cmp(diffs, &ok, "d.live", w.d.live, a.d.live)
	cmp(diffs, &ok, "d.gen", w.d.gen, a.d.gen)
	cmp(diffs, &ok, "d.fgen", w.d.fixture_gen, a.d.fixture_gen)
	for i in 0 ..< 2 {
		cmp(diffs, &ok, fmt.tprintf("k[%d].phase", i), w.k[i].phase, a.k[i].phase)
		cmp(diffs, &ok, fmt.tprintf("k[%d].gen", i), w.k[i].gen, a.k[i].gen)
		cmp(diffs, &ok, fmt.tprintf("k[%d].fgen", i), w.k[i].fixture_gen, a.k[i].fixture_gen)
		cmp(diffs, &ok, fmt.tprintf("k[%d].ci", i), w.k[i].color_index, a.k[i].color_index)
		cmp(diffs, &ok, fmt.tprintf("k[%d].cgen", i), w.k[i].color_gen, a.k[i].color_gen)
		cmp(diffs, &ok, fmt.tprintf("k[%d].staged", i), w.k[i].staged, a.k[i].staged)
		cmp(diffs, &ok, fmt.tprintf("k[%d].consumed", i), w.k[i].consumed, a.k[i].consumed)
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	if a.start {return "start"}
	names := lc.OP_NAMES
	return names[a.step.inp.op]
}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name = "gputest-lifecycle",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

// Control mode: exit 0 match, 2 decoded mismatch, 3 ITF decode rejection, 1 execution failure.
run_one :: proc(path: string) -> int {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := 0
	f: q.Failure
	if q.replay_file(driver(), path, &f) {
		fmt.printfln("MATCH %s", path)
	} else {
		q.print_failure(f, os.args[0])
		#partial switch f.kind {
		case .State_Mismatch:
			fmt.eprintfln("MISMATCH step %d action %s", f.step, f.action_name)
			code = 2
		case .Parse, .Decode, .Bad_Trace:
			fmt.eprintfln("ITF decode error: %s", f.detail)
			code = 3
		case:
			fmt.eprintfln("execution failure: %s", f.detail)
			code = 1
		}
		q.destroy_failure(&f)
	}
	leaks := len(track.allocation_map) > 0 || len(track.bad_free_array) > 0
	if leaks {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 1
	}
	mem.tracking_allocator_destroy(&track)
	return code
}

main :: proc() {
	args := os.args
	if len(args) == 3 && args[1] == "--itf" {
		os.exit(run_one(args[2]))
	}
	if len(args) >= 2 && args[1] != "--itf" {
		os.exit(q.run_cli(driver()))
	}
	fmt.eprintfln("usage: %s TRACE... | --itf FILE", args[0])
	os.exit(2)
}
