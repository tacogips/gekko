// Replay only external requests. No expected fields are used as inputs.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../../vendor/raven/quint-odin"
import dec "../../../decisions"
Action :: struct {
	op: string,
	reg, fault, src, obs, code: u8,
	w, h: u64,
	dest, clip, parent: dec.Pixel_Rect,
	source_nil, partial, ident, reent, foreign_ticket: bool,
	layout_status: u8,
}

Expected :: struct {
	status: i64,
	idx, path: u64,
	tk: dec.Ticket,
	fx, tot: dec.Effects,
	state: dec.State,
	batch, disposition, draws, opened, ended, staging: u64,
	binding: [2]u64,
	regs: [3]dec.Ticket,
	box: dec.Pixel_Rect,
}

Sut :: struct {
	using actual: Expected,
	started: bool,
}

VAR_NAMES := [?]string{"act", "result", "tot", "batch", "binding", "disposition", "regs", "box", "opened", "ended", "draws", "legal", "staging"}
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

decode_effects :: proc(row: q.Record, name: string) -> (fx: dec.Effects, err: q.Decode_Error) {
	rec := get_record(row, name, {"epoch", "pa", "pr", "ia", "ir", "ma", "mr", "ca", "cr", "sub", "fl"}) or_return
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

rect :: proc(r: q.Record, key: string) -> (v: dec.Pixel_Rect, err: q.Decode_Error) {
	x := get_record(r, key, {"x", "y", "w", "h"}) or_return
	v.x = get_int(x, "x", i64) or_return
	v.y = get_int(x, "y", i64) or_return
	v.width = get_int(x, "w", i64) or_return
	v.height = get_int(x, "h", i64) or_return
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	r := get_record(row, "act", {"op", "reg", "src", "fault", "obs", "w", "h", "dest", "clip", "parent", "code", "sourceNil", "layoutStatus", "partial", "ident", "reent", "foreign"}) or_return
	raw := q.require_field(r, "op") or_return
	v.op = q.expect_string(raw) or_return
	v.reg = get_int(r, "reg", u8) or_return
	v.fault = get_int(r, "fault", u8) or_return
	v.src = get_int(r, "src", u8) or_return
	v.obs = get_int(r, "obs", u8) or_return
	v.w = get_int(r, "w", u64) or_return
	v.h = get_int(r, "h", u64) or_return
	v.code = get_int(r, "code", u8) or_return
	v.source_nil = get_bool(r, "sourceNil") or_return
	v.partial = get_bool(r, "partial") or_return
	v.ident = get_bool(r, "ident") or_return
	v.reent = get_bool(r, "reent") or_return
	v.foreign_ticket = get_bool(r, "foreign") or_return
	v.layout_status = get_int(r, "layoutStatus", u8) or_return
	v.dest = rect(r, "dest") or_return
	v.clip = rect(r, "clip") or_return
	v.parent = rect(r, "parent") or_return
	if (v.foreign_ticket && v.op != "draw" && v.op != "poll" && v.op != "cancel") || (v.op == "draw" && (v.ident || v.reent)) || v.reg > 2 || v.src < 1 || v.src > 2 || v.fault > 7 || v.obs > 3 ||
	   (v.w > 4 && v.w != 16385) || (v.h > 4 && v.h != 16385) || v.code > 8 || v.layout_status > 22 || (v.op == "acquire" && v.fault > 5) {
		return {}, fault("act out of range")
	}
	switch v.op {
	case "init", "open", "destroy", "acquire", "draw", "poll", "cancel":
	case: return {}, fault("unknown op")
	}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	if ! (get_bool(row, "legal") or_return) {return {}, fault("illegal transition")}
	e.box = rect(row, "box") or_return
	e.batch = get_int(row, "batch", u64) or_return
	e.disposition = get_int(row, "disposition", u64) or_return
	e.draws = get_int(row, "draws", u64) or_return
	e.staging = get_int(row, "staging", u64) or_return
	e.opened = get_int(row, "opened", u64) or_return
	e.ended = get_int(row, "ended", u64) or_return
	raw_regs := q.require_field(row, "regs") or_return
	regs := q.expect_list(raw_regs) or_return
	if len(regs) != 3 {return {}, fault("regs length")}
	for item, i in regs {
		t := q.expect_record(item) or_return
		if f := q.require_exact_fields(t, {"o", "g", "s"}); f != nil {return {}, f}
		e.regs[i].owner = get_int(t, "o", u64) or_return
		e.regs[i].generation = get_int(t, "g", u64) or_return
		e.regs[i].slot = get_int(t, "s", u32) or_return
	}
	raw_ids := q.require_field(row, "binding") or_return
	ids := q.expect_list(raw_ids) or_return
	if len(ids) != 2 {return {}, fault("binding length")}
	for item, i in ids {e.binding[i] = q.expect_int(item, u64) or_return}
	r := get_record(row, "result", {"st", "idx", "tk", "path", "fx", "s"}) or_return
	st := get_record(r, "s", {"last", "owner", "cap", "sl"}) or_return
	e.status = get_int(r, "st", i64) or_return
	e.idx = get_int(r, "idx", u64) or_return
	tk := get_record(r, "tk", {"o", "g", "s"}) or_return
	e.tk.owner = get_int(tk, "o", u64) or_return
	e.tk.generation = get_int(tk, "g", u64) or_return
	e.tk.slot = get_int(tk, "s", u32) or_return
	e.path = get_int(r, "path", u64) or_return
	e.fx = decode_effects(r, "fx") or_return
	e.tot = decode_effects(row, "tot") or_return
	e.state.last_epoch = get_int(st, "last", u64) or_return
	e.state.active_owner = get_int(st, "owner", u64) or_return
	capv := get_int(st, "cap", i64) or_return
	if capv < 0 || capv > 2 {return {}, q.in_field(fault("capacity out of range"), "cap")}
	e.state.capacity = int(capv)
	raw, e1 := q.require_field(st, "sl")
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
		e.state.slots[i] = {
			phase = dec.Phase(ph),
			gen   = get_int(rec, "gen", u64) or_return,
			path  = dec.Path(pa),
		}
	}
	return e, nil
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if traces > 0 && cur_steps == 0 {return false}
	full := dec.Pixel_Rect{0, 0, 4, 4}
	base := Action{op = "init", src = 1, w = 4, h = 4, dest = full, clip = full, parent = full, partial = true}
	fixture := a
	fixture.src = 1
	fixture.fault = 0
	if fixture != base || a.src < 1 || a.src > 2 || a.fault > 1 || (a.src == 1 && a.fault != 0) {return false}
	s^ = {started = true}
	if a.src == 2 && a.fault == 0 {
		s.state.last_epoch = max(u64) - 1
	} else if a.src == 2 {
		s.state.last_epoch = 3
		s.state.active_owner = 3
		s.state.capacity = 2
		s.state.slots[0].gen = max(u64)
		s.state.slots[1].gen = max(u64) - 1
		s.tot.epoch = 3
		s.tot.pool_acq = 5
	}
	traces += 1
	cur_steps = 0
	return true
}
// Forward-transform the candidate inverse axes back to the two display axes.
// Each inverse coefficient is +/-1, so checking the origin and direction covers
// every pixel in the scissor without walking its area.
reverse_axis :: proc(a: dec.Region_Axis) -> dec.Region_Axis {
	return {-a.axis, a.denominator - 1 - a.start, a.denominator}
}

valid_axes :: proc(p: dec.Region_Plan, a: Action) -> bool {
	if a.code > 7 || p.status != .Ok || p.width == 0 || p.height == 0 {return false}
	axes := [2]dec.Region_Axis{p.u, p.v}
	for axis in axes {
		if axis.axis < -2 || axis.axis > 2 || axis.axis == 0 ||
		   axis.start < 0 || axis.start >= axis.denominator {return false}
	}
	x, y := p.u, p.v
	if a.code >= 4 {x = reverse_axis(x)}
	for _ in 0 ..< int(a.code % 4) {x, y = reverse_axis(y), x}
	return x == (dec.Region_Axis{1, i64(p.x) - a.dest.x, a.dest.width}) &&
	       y == (dec.Region_Axis{2, i64(p.y) - a.dest.y, a.dest.height})
}


apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started {return false}
	t := s.regs[a.reg]
	if a.foreign_ticket {
		t.owner = t.owner == max(u64) ? 1 : t.owner + 1
	}
	s.box = {}
	r: dec.Result
	switch a.op {
	case "open":
		r = dec.apply(&s.state, {op = .Init, capacity_arg = u64(a.src), renderer_ready = true, init_fail_at = a.fault, identity_bad = a.ident, reentrant = a.reent})
	case "destroy":
		r = dec.apply(&s.state, {op = .Destroy, identity_bad = a.ident, reentrant = a.reent})
	case "acquire":
		r = dec.apply(&s.state, {op = .Acquire, source_nil = a.source_nil, layout_status = dec.Status(a.layout_status), layout_path = dec.Path(a.src), acquire_fail = dec.Acquire_Fail(a.fault), partial_image = a.partial, identity_bad = a.ident, reentrant = a.reent})
		if r.status == .Ok {
			s.regs[2] = s.regs[r.index]
			s.regs[r.index] = r.ticket
		}
	case "cancel", "poll":
		cmd: dec.Cmd_Obs
		if !a.ident && !a.reent && s.binding[t.slot] != 0 && s.regs[t.slot] == t {
			if a.op == "cancel" && s.disposition == 0 {
				s.disposition = 4
			} else if a.op == "poll" && s.disposition < 2 {
				s.disposition = max(s.disposition, u64(a.obs))
			}
			if s.disposition != 4 {cmd = dec.Cmd_Obs(s.disposition)}
		}
		op: dec.Op = a.op == "cancel" ? .Cancel : .Poll
		r = dec.apply(&s.state, {op = op, ticket = t, cmd = cmd, identity_bad = a.ident, reentrant = a.reent})
		if r.fx.cmd_rel == 1 {
			s.binding[t.slot] = 0
			if s.binding == ([2]u64{}) {s.disposition = 0}
		}
	case "draw":
		pre, failure: dec.Draw_Fail
		switch {
		case a.fault == 1: pre = .Input
		case a.fault == 2 || a.fault == 7: pre = .Device
		case s.disposition != 0: pre = .Phase
		case a.fault == 3: pre = .Target
		}
		before := s.state
		req := dec.prepare_scoped_region(&s.state, t, pre, a.w, a.h, a.dest, a.clip, a.code, {a.parent.x, a.parent.y, a.parent.x+a.parent.width, a.parent.y+a.parent.height})
		if before != s.state {return false}
		p := req.plan
		if p.visible {
			if !valid_axes(p, a) {return false}
			s.box = {i64(p.x), i64(p.y), i64(p.width), i64(p.height)}
			if a.fault == 4 || a.fault == 5 {
				failure = .Encoding
			} else {
				s.opened += 1
				if a.fault == 6 {failure = .Device}
				s.ended += 1
			}
		} else if p != (dec.Region_Plan{status = p.status}) {return false}
		encoded: bool
		r, encoded = dec.finish_region(&s.state, req, failure)
		if encoded {
			s.draws += 1
			if s.binding == ([2]u64{}) {s.batch += 1}
			s.binding[t.slot] = s.batch
		} else if s.state != before {return false}
	case: return false
	}
	s.staging = 0
	for slot in s.state.slots {
		if slot.phase != .Vacant && slot.path == .Copy {s.staging += 1}
	}
	s.status = i64(r.status)
	s.idx = u64(r.index)
	s.tk = r.ticket
	s.path = u64(r.path)
	s.fx = r.fx
	dec.effects_add(&s.tot, r.fx)
	cur_steps += 1
	steps += 1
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
	for i in 0 ..< 3 {
		cmp(diffs, &ok, fmt.tprintf("regs[%d].owner", i), e.regs[i].owner, s.regs[i].owner)
		cmp(diffs, &ok, fmt.tprintf("regs[%d].generation", i), e.regs[i].generation, s.regs[i].generation)
		cmp(diffs, &ok, fmt.tprintf("regs[%d].slot", i), e.regs[i].slot, s.regs[i].slot)
	}
	cmp(diffs, &ok, "batch", e.batch, s.batch)
	cmp(diffs, &ok, "disposition", e.disposition, s.disposition)
	cmp(diffs, &ok, "draws", e.draws, s.draws)
	cmp(diffs, &ok, "staging", e.staging, s.staging)
	cmp(diffs, &ok, "opened", e.opened, s.opened)
	cmp(diffs, &ok, "ended", e.ended, s.ended)
	cmp(diffs, &ok, "box.x", e.box.x, s.box.x)
	cmp(diffs, &ok, "box.y", e.box.y, s.box.y)
	cmp(diffs, &ok, "box.width", e.box.width, s.box.width)
	cmp(diffs, &ok, "box.height", e.box.height, s.box.height)
	cmp(diffs, &ok, "binding[0]", e.binding[0], s.binding[0])
	cmp(diffs, &ok, "binding[1]", e.binding[1], s.binding[1])
	// Check the ledger after comparing effects so a broken retain reports
	// the actual field and step, even when it also violates conservation.
	cmp(diffs, &ok, "balanced", true, dec.ledger_balanced(&s.state, s.tot))
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name = "pass-pool-scope",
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
		fmt.eprintln("pass-pool-scope: no transitions")
		os.exit(1)
	}
	fmt.printfln("COVERAGE traces=%d steps=%d", traces, steps)
}
