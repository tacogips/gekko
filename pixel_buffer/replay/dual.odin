package main

import "core:mem"
import q "../../vendor/raven/quint-odin"
import dec "../decisions"

// The result of a failed initialization reports the global epoch supplied
// to the decision. Only a successful reservation changes the local ledger.
Dual_Input :: struct {
	pool: int,
	action: Action,
}

Dual_Row :: struct {
	epoch:  u64,
	pools:  [2]dec.State,
	totals: [2]dec.Effects,
	result: Expected,
}

dual_input :: proc(row: q.Record, a: mem.Allocator) -> (input: Dual_Input, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, {"epoch", "pools", "totals", "request", "result"}); e != nil {return {}, e}
	request := get_record(row, "request", {"pool", "input"}) or_return
	input.pool = get_int(request, "pool", int) or_return
	if input.pool < 0 || input.pool > 1 {return {}, fault("invalid pool")}
	input.action = decode_input(request, "input") or_return
	return input, nil
}

dual_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Dual_Row, err: q.Decode_Error) {
	e.epoch = get_int(row, "epoch", u64) or_return
	r := get_record(row, "result", {"s", "st", "idx", "tk", "path", "fx"}) or_return
	e.result = decode_result(r, "st") or_return
	state := get_record(r, "s", {"last", "owner", "cap", "sl"}) or_return
	e.result.state = decode_state(state) or_return
	pools := q.expect_list(q.require_field(row, "pools") or_return) or_return
	totals := q.expect_list(q.require_field(row, "totals") or_return) or_return
	if len(pools) != 2 || len(totals) != 2 {return {}, fault("expected two ledgers")}
	for i in 0 ..< 2 {
		p := q.expect_record(pools[i]) or_return
		if problem := q.require_exact_fields(p, {"last", "owner", "cap", "sl"}); problem != nil {return {}, problem}
		e.pools[i] = decode_state(p) or_return
		e.totals[i] = effects_value(totals[i]) or_return
	}
	return e, nil
}

Dual :: struct {
	pools: [2]Sut,
	epoch: u64,
	last:  Sut,
}

dual_init :: proc(s: ^Dual, a: Dual_Input) -> bool {
	if a.pool != 0 || !a.action.start || a.action.scenario != 0 ||
	   a.action.step != (dec.Step{capacity_arg = 1, renderer_ready = true, layout_path = .Direct}) {return false}
	s^ = {}
	s.pools[1].started = true
	return apply_init(&s.pools[0], a.action)
}

dual_step :: proc(s: ^Dual, a: Dual_Input) -> bool {
	p := &s.pools[a.pool]
	old := p.state.last_epoch
	opening := a.action.step.op == .Init && p.state.active_owner == 0
	if opening {p.state.last_epoch = s.epoch}
	if !apply_step(p, a.action) {return false}
	s.last = p^
	s.last.tot = {}
	if opening && p.fx.epoch == 0 {p.state.last_epoch = old}
	s.epoch += p.fx.epoch
	return true
}

dual_compare :: proc(s: ^Dual, e: Dual_Row, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := compare(&s.last, e.result, diffs)
	cmp(diffs, &ok, "epoch", e.epoch, s.epoch)
	for p, i in &s.pools {
		cmp(diffs, &ok, "pool0" if i == 0 else "pool1", e.pools[i], p.state)
		compare_effects(diffs, &ok, "totals0" if i == 0 else "totals1", e.totals[i], p.tot)
	}
	return ok
}

dual_name :: proc(a: Dual_Input) -> string {return action_name(a.action)}

run_dual :: proc() -> int {
	d := q.Driver(Dual, Dual_Row, Dual_Input){
		name = "two-pool", decode_action = dual_input, decode_expected = dual_expected,
		apply_init = dual_init, apply_step = dual_step, compare = dual_compare, action_name = dual_name,
	}
	code := q.run_cli(d)
	if code == 0 {
		print_coverage()
		if traces == 0 || empty_traces != 0 {return 1}
	}
	return code
}
