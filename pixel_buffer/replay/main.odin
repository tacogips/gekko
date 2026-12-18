package main

// Test-only ITF replay runner for pixel_buffer/lifecycle.qnt. Not part of any shipping package.
//
// Imports only pixel_buffer/decisions and the pinned vendor/raven/quint-odin: no GPU, Metal,
// CoreVideo or Objective-C code. Each trace row's `act` column is decoded into a decisions.Step
// and driven through the REAL decisions.apply. The start row names a scenario (act.layStatus
// 0 closed, 1 near the last epoch, 2 saturated); the replay builds that initial state itself and
// compares it with the trace. Expected columns are decoded separately and only compared.
//
//   replay TRACE...        replay every trace (quint-odin run_cli: 0 ok, 1 failure, 2 usage, 3 memory)
//
// After a successful run the coverage counters of every replayed step are printed as
// "COVERAGE key=value ..." and "HIST op status count" lines for check.py to assert.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../vendor/raven/quint-odin"
import dec "../decisions"

MAXU :: u64(max(u64))

Action :: struct {
	start:    bool,
	scenario: u64,
	step:     dec.Step,
}

Expected :: struct {
	status: i64,
	idx:    u64,
	tk:     dec.Ticket,
	path:   u64,
	fx:     dec.Effects,
	tot:    dec.Effects,
	state:  dec.State,
}

Sut :: struct {
	state:   dec.State,
	status:  i64,
	idx:     u64,
	tk:      dec.Ticket,
	path:    u64,
	fx:      dec.Effects,
	tot:     dec.Effects,
	started: bool,
	seq:     [2]u64, // acquisition order of the live slots
	next:    u64,
}

VAR_NAMES := [?]string{"act", "status", "idx", "tk", "path", "fx", "tot", "last", "owner", "cap", "sl"}

// ---- coverage ---------------------------------------------------------------------------------

hist: [dec.Op][32]u64
traces: u64
steps: u64
reordered: u64
initial_scenarios: [3]u64

// Machine-counted edges of the replayed production transitions.
Edges :: struct {
	submit:      u64, // submit observation edge (fx.submit > 0)
	reuse:       u64, // acquire Ok on a slot at generation >= 2
	import_fail: u64, // acquire rejected after the input was retained
	full:        u64, // acquire Full
	pending:     u64, // poll Pending
	completed:   u64, // poll Ok (normal completion)
	gpu_error:   u64, // poll GPU_Error
	abandoned:   u64, // cancel Ok that released a drawn command
	ready_cancel: u64, // cancel Ok of an undrawn slot
	stale:       u64, // any Stale ticket
	owner_rej:   u64, // any Owner rejection
	duplicate:   u64, // any Duplicate rejection
}

edges: Edges
cur_steps: u64
empty_traces: u64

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

decode_effects :: proc(row: q.Record, name: string) -> (fx: dec.Effects, err: q.Decode_Error) {
	raw, e := q.require_field(row, name)
	if e != nil {return {}, e}
	return effects_value(raw)
}

effects_value :: proc(raw: q.Value) -> (fx: dec.Effects, err: q.Decode_Error) {
	rec := q.expect_record(raw) or_return
	if e := q.require_exact_fields(rec, {"epoch", "pa", "pr", "ia", "ir", "ma", "mr", "ca", "cr", "sub", "fl"}); e != nil {return {}, e}
	fx.epoch = get_int(rec, "epoch", u64) or_return
	fx.pool_acq = get_int(rec, "pa", u64) or_return
	fx.pool_rel = get_int(rec, "pr", u64) or_return
	fx.input_acq = get_int(rec, "ia", u64) or_return
	fx.input_rel = get_int(rec, "ir", u64) or_return
	fx.image_acq = get_int(rec, "ma", u64) or_return
	fx.image_rel = get_int(rec, "mr", u64) or_return
	fx.cmd_acq = get_int(rec, "ca", u64) or_return
	fx.cmd_rel = get_int(rec, "cr", u64) or_return
	fx.submit = get_int(rec, "sub", u64) or_return
	fx.flush = get_int(rec, "fl", u64) or_return
	return fx, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	return decode_input(row, "act")
}

decode_input :: proc(row: q.Record, key: string) -> (act: Action, err: q.Decode_Error) {
	rec := get_record(
		row,
		key,
		{
			"op", "ident", "reent", "capArg", "ready", "failAt", "srcNil", "layStatus", "layPath", "afail",
			"part", "dfail", "cmd", "tOwner", "tGen", "tSlot",
		},
	) or_return
	opv, _ := q.record_get(rec, "op")
	name, e1 := q.expect_string(opv)
	if e1 != nil {return {}, q.in_field(e1, "act/op")}
	op_names := dec.OP_NAMES
	known := false
	if name == "start" {
		act.start = true
		known = true
	} else {
		for n, op in op_names {
			if n == name {
				act.step.op = op
				known = true
			}
		}
	}
	if !known {return {}, q.in_field(fault("unknown operation"), "act/op")}
	s := &act.step
	s.identity_bad = get_bool(rec, "ident") or_return
	s.reentrant = get_bool(rec, "reent") or_return
	cap_arg := get_int(rec, "capArg", i64) or_return
	if cap_arg < 0 {return {}, q.in_field(fault("negative capacity"), "act/capArg")}
	s.capacity_arg = u64(cap_arg)
	s.renderer_ready = get_bool(rec, "ready") or_return
	fail_at := get_int(rec, "failAt", i64) or_return
	if fail_at < 0 || fail_at > 7 {return {}, q.in_field(fault("failAt out of range"), "act/failAt")}
	s.init_fail_at = u8(fail_at)
	s.source_nil = get_bool(rec, "srcNil") or_return
	lay := get_int(rec, "layStatus", i64) or_return
	if lay < 0 || lay > 22 {return {}, q.in_field(fault("layStatus out of range"), "act/layStatus")}
	if act.start {act.scenario = u64(lay)} else {s.layout_status = dec.Status(lay)}
	lp := get_int(rec, "layPath", i64) or_return
	if lp < 0 || lp > 2 {return {}, q.in_field(fault("layPath out of range"), "act/layPath")}
	s.layout_path = dec.Path(lp)
	af := get_int(rec, "afail", i64) or_return
	if af < 0 || af > 5 {return {}, q.in_field(fault("afail out of range"), "act/afail")}
	s.acquire_fail = dec.Acquire_Fail(af)
	s.partial_image = get_bool(rec, "part") or_return
	df := get_int(rec, "dfail", i64) or_return
	if df < 0 || df > 5 {return {}, q.in_field(fault("dfail out of range"), "act/dfail")}
	s.draw_fail = dec.Draw_Fail(df)
	cm := get_int(rec, "cmd", i64) or_return
	if cm < 0 || cm > 4 {return {}, q.in_field(fault("cmd out of range"), "act/cmd")}
	s.cmd = dec.Cmd_Obs(cm)
	s.ticket.owner = get_int(rec, "tOwner", u64) or_return
	s.ticket.generation = get_int(rec, "tGen", u64) or_return
	slot := get_int(rec, "tSlot", i64) or_return
	if slot < 0 || slot > i64(max(u32)) {return {}, q.in_field(fault("tSlot out of range"), "act/tSlot")}
	s.ticket.slot = u32(slot)
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	if e0 := q.require_exact_fields(row, VAR_NAMES[:]); e0 != nil {return {}, e0}
	e = decode_result(row, "status") or_return
	e.tot = decode_effects(row, "tot") or_return
	e.state = decode_state(row) or_return
	return e, nil
}

decode_result :: proc(row: q.Record, key: string) -> (e: Expected, err: q.Decode_Error) {
	e.status = get_int(row, key, i64) or_return
	e.idx = get_int(row, "idx", u64) or_return
	tk := get_record(row, "tk", {"o", "g", "s"}) or_return
	e.tk.owner = get_int(tk, "o", u64) or_return
	e.tk.generation = get_int(tk, "g", u64) or_return
	e.tk.slot = get_int(tk, "s", u32) or_return
	e.path = get_int(row, "path", u64) or_return
	e.fx = decode_effects(row, "fx") or_return
	return e, nil
}

decode_state :: proc(row: q.Record) -> (state: dec.State, err: q.Decode_Error) {
	state.last_epoch = get_int(row, "last", u64) or_return
	state.active_owner = get_int(row, "owner", u64) or_return
	capv := get_int(row, "cap", i64) or_return
	if capv < 0 || capv > 2 {return {}, q.in_field(fault("capacity out of range"), "cap")}
	state.capacity = int(capv)
	raw, e1 := q.require_field(row, "sl")
	if e1 != nil {return {}, q.in_field(e1, "sl")}
	list, e2 := q.expect_list(raw)
	if e2 != nil {return {}, q.in_field(e2, "sl")}
	if len(list) != 2 {return {}, q.in_field(fault("slot list length is not 2"), "sl")}
	for item, i in list {
		rec, e3 := q.expect_record(item)
		if e3 != nil {return {}, q.in_index(q.in_field(e3, "sl"), i)}
		if e4 := q.require_exact_fields(rec, {"ph", "gen", "path"}); e4 != nil {return {}, q.in_index(q.in_field(e4, "sl"), i)}
		ph := get_int(rec, "ph", i64) or_return
		pa := get_int(rec, "path", i64) or_return
		if ph < 0 || ph > 3 || pa < 0 || pa > 2 {return {}, q.in_index(q.in_field(fault("slot enum out of range"), "sl"), i)}
		state.slots[i] = {
			phase = dec.Phase(ph),
			gen   = get_int(rec, "gen", u64) or_return,
			path  = dec.Path(pa),
		}
	}
	return state, nil
}

// ---- the implementation side -----------------------------------------------------------------

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if !a.start {return false}
	s^ = {}
	switch a.scenario {
	case 0:
	case 1:
		s.state.last_epoch = MAXU - 1
	case 2:
		s.state = {
			last_epoch   = 3,
			active_owner = 3,
			capacity     = 2,
		}
		s.state.slots[0] = {.Vacant, MAXU, .None}
		s.state.slots[1] = {.Vacant, MAXU - 1, .None}
		s.tot.pool_acq = 5
		s.tot.epoch = 3
	case:
		return false
	}
	if a.scenario < 3 {initial_scenarios[a.scenario] += 1}
	s.started = true
	if traces > 0 && cur_steps == 0 {empty_traces += 1}
	cur_steps = 0
	traces += 1
	if ok, why := dec.invariant(&s.state); !ok {
		fmt.eprintfln("  initial state is not well formed: %s", why)
		return false
	}
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if a.start || !s.started {return false}
	r := dec.apply(&s.state, a.step)
	s.status = i64(r.status)
	s.idx = u64(r.index)
	s.tk = r.ticket
	s.path = u64(r.path)
	s.fx = r.fx
	dec.effects_add(&s.tot, r.fx)
	steps += 1
	cur_steps += 1
	hist[a.step.op][u8(r.status)] += 1
	if r.fx.submit > 0 {edges.submit += 1}
	#partial switch a.step.op {
	case .Acquire:
		if r.status == .Ok && r.ticket.generation >= 2 {edges.reuse += 1}
		if r.status == .Full {edges.full += 1}
		if r.status != .Ok && r.fx.input_acq > 0 {edges.import_fail += 1}
	case .Poll:
		if r.status == .Pending {edges.pending += 1}
		if r.status == .Ok {edges.completed += 1}
		if r.status == .GPU_Error {edges.gpu_error += 1}
	case .Cancel:
		if r.status == .Ok && r.fx.cmd_rel > 0 {edges.abandoned += 1}
		if r.status == .Ok && r.fx.cmd_rel == 0 {edges.ready_cancel += 1}
	}
	if r.status == .Stale {edges.stale += 1}
	if r.status == .Owner {edges.owner_rej += 1}
	if r.status == .Duplicate {edges.duplicate += 1}

	// Independent bookkeeping for reordering evidence.
	if a.step.op == .Acquire && r.status == .Ok {
		s.next += 1
		s.seq[r.index] = s.next
	}
	if a.step.op == .Poll && (r.status == .Ok || r.status == .GPU_Error) {
		done := a.step.ticket.slot
		for i in 0 ..< 2 {
			if u32(i) != done && s.state.slots[i].phase != .Vacant && s.seq[i] < s.seq[done] {
				reordered += 1
			}
		}
	}

	if ok, why := dec.invariant(&s.state); !ok {
		fmt.eprintfln("  structural invariant violated: %s", why)
		return false
	}
	if !dec.ledger_balanced(&s.state, s.tot) {
		fmt.eprintfln("  ledger does not balance against live obligations")
		return false
	}
	return true
}

cmp :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, name: string, want, got: $T) {
	if !q.check_field(diffs, name, want, got) {ok^ = false}
}

compare_effects :: proc(diffs: ^[dynamic]q.Field_Diff, ok: ^bool, prefix: string, want, got: dec.Effects) {
	cmp(diffs, ok, fmt.tprintf("%s.epoch", prefix), want.epoch, got.epoch)
	cmp(diffs, ok, fmt.tprintf("%s.pa", prefix), want.pool_acq, got.pool_acq)
	cmp(diffs, ok, fmt.tprintf("%s.pr", prefix), want.pool_rel, got.pool_rel)
	cmp(diffs, ok, fmt.tprintf("%s.ia", prefix), want.input_acq, got.input_acq)
	cmp(diffs, ok, fmt.tprintf("%s.ir", prefix), want.input_rel, got.input_rel)
	cmp(diffs, ok, fmt.tprintf("%s.ma", prefix), want.image_acq, got.image_acq)
	cmp(diffs, ok, fmt.tprintf("%s.mr", prefix), want.image_rel, got.image_rel)
	cmp(diffs, ok, fmt.tprintf("%s.ca", prefix), want.cmd_acq, got.cmd_acq)
	cmp(diffs, ok, fmt.tprintf("%s.cr", prefix), want.cmd_rel, got.cmd_rel)
	cmp(diffs, ok, fmt.tprintf("%s.sub", prefix), want.submit, got.submit)
	cmp(diffs, ok, fmt.tprintf("%s.fl", prefix), want.flush, got.flush)
}

compare :: proc(s: ^Sut, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	cmp(diffs, &ok, "status", e.status, s.status)
	cmp(diffs, &ok, "idx", e.idx, s.idx)
	cmp(diffs, &ok, "tk.o", e.tk.owner, s.tk.owner)
	cmp(diffs, &ok, "tk.g", e.tk.generation, s.tk.generation)
	cmp(diffs, &ok, "tk.s", e.tk.slot, s.tk.slot)
	cmp(diffs, &ok, "path", e.path, s.path)
	compare_effects(diffs, &ok, "fx", e.fx, s.fx)
	compare_effects(diffs, &ok, "tot", e.tot, s.tot)
	a, w := s.state, e.state
	cmp(diffs, &ok, "last", w.last_epoch, a.last_epoch)
	cmp(diffs, &ok, "owner", w.active_owner, a.active_owner)
	cmp(diffs, &ok, "cap", w.capacity, a.capacity)
	for i in 0 ..< 2 {
		cmp(diffs, &ok, fmt.tprintf("sl[%d].ph", i), w.slots[i].phase, a.slots[i].phase)
		cmp(diffs, &ok, fmt.tprintf("sl[%d].gen", i), w.slots[i].gen, a.slots[i].gen)
		cmp(diffs, &ok, fmt.tprintf("sl[%d].path", i), w.slots[i].path, a.slots[i].path)
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	if a.start {return "start"}
	names := dec.OP_NAMES
	return names[a.step.op]
}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name = "pixel-buffer-lifecycle",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

print_coverage :: proc() {
	fmt.printfln("COVERAGE traces=%d steps=%d reordered=%d scenario0=%d scenario1=%d scenario2=%d", traces, steps, reordered,
		initial_scenarios[0], initial_scenarios[1], initial_scenarios[2])
	if traces > 0 && cur_steps == 0 {empty_traces += 1}
	fmt.printfln(
		"EDGES submit=%d reuse=%d import_fail=%d full=%d pending=%d completed=%d gpu_error=%d abandoned=%d ready_cancel=%d stale=%d owner=%d duplicate=%d empty_traces=%d",
		edges.submit, edges.reuse, edges.import_fail, edges.full, edges.pending, edges.completed, edges.gpu_error,
		edges.abandoned, edges.ready_cancel, edges.stale, edges.owner_rej, edges.duplicate, empty_traces,
	)
	names := dec.OP_NAMES
	for op in dec.Op {
		for st in 0 ..< 32 {
			if hist[op][st] > 0 {fmt.printfln("HIST %s %d %d", names[op], st, hist[op][st])}
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	when #config(GEKKO_SCOPED_TWO_POOL, false) {
		os.exit(run_scoped_dual())
	}
	when #config(GEKKO_SCOPED_POOL, false) {
		os.exit(run_scoped())
	}
	when #config(GEKKO_TWO_POOL, false) {
		os.exit(run_dual())
	}
	code := q.run_cli(driver())
	if code == 0 {print_coverage()}
	os.exit(code)
}
