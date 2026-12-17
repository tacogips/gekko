// Strict ITF replay driver for pixel_buffer/batch/batch.qnt.
// Drives production dec.apply, dec.prepare_batch, dec.finish_batch,
// dec.prepare_region, and dec.finish_region solely from action inputs.
// Expected fields are never used as inputs.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import dec "../../decisions"

MAX_ACTION_LAYERS :: 8

Layer_Act :: struct {
	reg:       u8,
	owner_off: i64,
	gen_mode:  u8,
	slot_off:  i64,
	alpha:     u8,
	dest:      dec.Pixel_Rect,
	clip:      dec.Pixel_Rect,
	orient:    u8,
	src_fail:  u8,
}

Action :: struct {
	op:          string,
	cmd_slot:    u8,
	reg:         u8,
	obs:         u8,
	init_fail:   u8,
	acq_path:    u8,
	acq_fail:    u8,
	frame_fail:  u8,
	enc_fail:    u8,
	tw:          u64,
	th:          u64,
	layer_count: int,
	layers:      [MAX_ACTION_LAYERS]Layer_Act,
}

Expected :: struct {
	status:               i64,
	state:                dec.State,
	fx:                   dec.Effects,
	tot:                  dec.Effects,
	regs:                 [5]dec.Ticket,
	disp:                 [2]u64,
	binding:              [4]u64,
	encoders_opened:      u64,
	encoders_ended:       u64,
	draws_emitted:        u64,
	pipeline_binds_total: u64,
	batch_encoded:        u64,
	batch_binds:          u64,
	batch_visible:        [4]bool,
}

Sut :: struct {
	using actual: Expected,
	started:      bool,
}

VAR_NAMES := [?]string{
	"act", "status", "st", "fx", "tot", "regs", "disp", "binding",
	"encoders_opened", "encoders_ended", "draws_emitted", "pipeline_binds_total",
	"batch_encoded", "batch_binds", "batch_visible", "legal",
}

traces, steps, cur_steps: int

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

// ---- field decoders (fail-closed, exact field sets) ----------------------------------------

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

decode_rect :: proc(r: q.Record, key: string) -> (v: dec.Pixel_Rect, err: q.Decode_Error) {
	x := get_record(r, key, {"x", "y", "w", "h"}) or_return
	v.x = get_int(x, "x", i64) or_return
	v.y = get_int(x, "y", i64) or_return
	v.width = get_int(x, "w", i64) or_return
	v.height = get_int(x, "h", i64) or_return
	return v, nil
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

decode_layer_act :: proc(item: q.Value) -> (l: Layer_Act, err: q.Decode_Error) {
	rec := q.expect_record(item) or_return
	if e := q.require_exact_fields(rec, {"reg", "owner_off", "gen_mode", "slot_off", "alpha", "dest", "clip", "orient", "src_fail"}); e != nil {
		return {}, e
	}
	l.reg = get_int(rec, "reg", u8) or_return
	l.owner_off = get_int(rec, "owner_off", i64) or_return
	l.gen_mode = get_int(rec, "gen_mode", u8) or_return
	l.slot_off = get_int(rec, "slot_off", i64) or_return
	l.alpha = get_int(rec, "alpha", u8) or_return
	l.dest = decode_rect(rec, "dest") or_return
	l.clip = decode_rect(rec, "clip") or_return
	l.orient = get_int(rec, "orient", u8) or_return
	l.src_fail = get_int(rec, "src_fail", u8) or_return
	if l.reg > 4 || l.gen_mode > 3 || l.alpha > 2 || l.orient > 8 || (l.src_fail != 0 && l.src_fail != 2 && l.src_fail != 3) {
		return {}, fault("layer act out of range")
	}
	return l, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	_ = a
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	r := get_record(row, "act", {
		"op", "cmd_slot", "reg", "obs", "init_fail", "acq_path", "acq_fail",
		"frame_fail", "enc_fail", "tw", "th", "layers",
	}) or_return
	raw_op := q.require_field(r, "op") or_return
	v.op = q.expect_string(raw_op) or_return
	v.cmd_slot = get_int(r, "cmd_slot", u8) or_return
	v.reg = get_int(r, "reg", u8) or_return
	v.obs = get_int(r, "obs", u8) or_return
	v.init_fail = get_int(r, "init_fail", u8) or_return
	v.acq_path = get_int(r, "acq_path", u8) or_return
	v.acq_fail = get_int(r, "acq_fail", u8) or_return
	v.frame_fail = get_int(r, "frame_fail", u8) or_return
	v.enc_fail = get_int(r, "enc_fail", u8) or_return
	v.tw = get_int(r, "tw", u64) or_return
	v.th = get_int(r, "th", u64) or_return

	raw_layers, le := q.require_field(r, "layers")
	if le != nil {return {}, q.in_field(q.in_field(le, "layers"), "act")}
	list, le2 := q.expect_list(raw_layers)
	if le2 != nil {return {}, q.in_field(q.in_field(le2, "layers"), "act")}
	if len(list) > MAX_ACTION_LAYERS {return {}, fault("too many layers")}
	v.layer_count = len(list)
	for item, i in list {
		la, lerr := decode_layer_act(item)
		if lerr != nil {return {}, q.in_index(q.in_field(q.in_field(lerr, "layers"), "act"), i)}
		v.layers[i] = la
	}

	if v.cmd_slot > 1 || v.reg > 4 || v.obs > 3 || v.init_fail > 7 ||
	   v.acq_path < 1 || v.acq_path > 2 || v.acq_fail > 5 ||
	   v.frame_fail > 5 || v.enc_fail > 3 {
		return {}, fault("act field out of range")
	}
	switch v.op {
	case "init", "open", "destroy", "acquire", "cancel", "poll", "draw_batch":
	case "draw_single":
		if v.layer_count != 1 {return {}, fault("draw_single requires 1 layer")}
	case:
		return {}, fault("unknown op")
	}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	_ = a
	if !(get_bool(row, "legal") or_return) {return {}, fault("illegal transition")}
	e.status = get_int(row, "status", i64) or_return
	e.fx = decode_effects(row, "fx") or_return
	e.tot = decode_effects(row, "tot") or_return
	e.encoders_opened = get_int(row, "encoders_opened", u64) or_return
	e.encoders_ended = get_int(row, "encoders_ended", u64) or_return
	e.draws_emitted = get_int(row, "draws_emitted", u64) or_return
	e.pipeline_binds_total = get_int(row, "pipeline_binds_total", u64) or_return
	e.batch_encoded = get_int(row, "batch_encoded", u64) or_return
	e.batch_binds = get_int(row, "batch_binds", u64) or_return

	raw_vis := q.require_field(row, "batch_visible") or_return
	vis_list := q.expect_list(raw_vis) or_return
	if len(vis_list) != 4 {return {}, fault("batch_visible length")}
	for item, i in vis_list {
		e.batch_visible[i] = q.expect_bool(item) or_return
	}

	raw_regs := q.require_field(row, "regs") or_return
	regs_list := q.expect_list(raw_regs) or_return
	if len(regs_list) != 5 {return {}, fault("regs length")}
	for item, i in regs_list {
		t := q.expect_record(item) or_return
		if fe := q.require_exact_fields(t, {"o", "g", "s"}); fe != nil {return {}, q.in_index(q.in_field(fe, "regs"), i)}
		e.regs[i].owner = get_int(t, "o", u64) or_return
		e.regs[i].generation = get_int(t, "g", u64) or_return
		e.regs[i].slot = get_int(t, "s", u32) or_return
	}

	raw_disp := q.require_field(row, "disp") or_return
	disp_list := q.expect_list(raw_disp) or_return
	if len(disp_list) != 2 {return {}, fault("disp length")}
	for item, i in disp_list {
		e.disp[i] = q.expect_int(item, u64) or_return
	}

	raw_bind := q.require_field(row, "binding") or_return
	bind_list := q.expect_list(raw_bind) or_return
	if len(bind_list) != 4 {return {}, fault("binding length")}
	for item, i in bind_list {
		e.binding[i] = q.expect_int(item, u64) or_return
	}

	st := get_record(row, "st", {"last", "owner", "cap", "sl"}) or_return
	e.state.last_epoch = get_int(st, "last", u64) or_return
	e.state.active_owner = get_int(st, "owner", u64) or_return
	capv := get_int(st, "cap", i64) or_return
	if capv < 0 || capv > 4 {return {}, q.in_field(fault("capacity out of range"), "cap")}
	e.state.capacity = int(capv)
	raw_sl, se1 := q.require_field(st, "sl")
	if se1 != nil {return {}, q.in_field(se1, "sl")}
	sl_list, se2 := q.expect_list(raw_sl)
	if se2 != nil {return {}, q.in_field(se2, "sl")}
	if len(sl_list) != 4 {return {}, q.in_field(fault("slot list length is not 4"), "sl")}
	for item, i in sl_list {
		rec, se3 := q.expect_record(item)
		if se3 != nil {return {}, q.in_index(q.in_field(se3, "sl"), i)}
		if se4 := q.require_exact_fields(rec, {"ph", "gen", "path"}); se4 != nil {
			return {}, q.in_index(q.in_field(se4, "sl"), i)
		}
		ph := get_int(rec, "ph", i64) or_return
		pa := get_int(rec, "path", i64) or_return
		if ph < 0 || ph > 3 || pa < 0 || pa > 2 {
			return {}, q.in_index(q.in_field(fault("slot enum out of range"), "sl"), i)
		}
		e.state.slots[i] = {
			phase = dec.Phase(ph),
			gen   = get_int(rec, "gen", u64) or_return,
			path  = dec.Path(pa),
		}
	}
	return e, nil
}

// ---- state machine replay ------------------------------------------------------------------

resolve_ticket :: proc(regs: [5]dec.Ticket, l: Layer_Act) -> dec.Ticket {
	base := regs[l.reg]
	g := base.generation
	switch l.gen_mode {
	case 0:
		g = base.generation
	case 1:
		g = 0
	case 2:
		g = base.generation + 1
	case 3:
		g = base.generation - 1 if base.generation > 0 else 0
	}
	owner := u64(i64(base.owner) + l.owner_off)
	slot := u32(i64(base.slot) + l.slot_off)
	return dec.Ticket{owner = owner, generation = g, slot = slot}
}

poison_batch_request :: proc() -> (req: dec.Batch_Request) {
	req.status = .Overflow
	req.count = 15
	req.visible_count = 15
	req.pipeline_binds = 15
	for i in 0 ..< dec.MAX_SLOTS {
		req.slots[i] = 99
		req.alphas[i] = 7
		req.plans[i].status = .Overflow
		req.plans[i].visible = true
	}
	return
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if traces > 0 && cur_steps == 0 {return false}
	if a.op != "init" || a.layer_count != 0 || a.tw != 4 || a.th != 4 || a.acq_path != 1 {return false}
	s^ = {started = true}
	traces += 1
	cur_steps = 0
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started {return false}
	s.batch_encoded = 0
	s.batch_binds = 0
	s.batch_visible = {}
	s.fx = {}

	switch a.op {
	case "open":
		r := dec.apply(&s.state, {op = .Init, capacity_arg = 4, renderer_ready = true, init_fail_at = a.init_fail})
		s.status = i64(r.status)
		s.fx = r.fx
	case "destroy":
		r := dec.apply(&s.state, {op = .Destroy})
		s.status = i64(r.status)
		s.fx = r.fx
	case "acquire":
		r := dec.apply(&s.state, {op = .Acquire, layout_path = dec.Path(a.acq_path), acquire_fail = dec.Acquire_Fail(a.acq_fail), partial_image = true})
		if r.status == .Ok {
			s.regs[4] = s.regs[r.index]
			s.regs[r.index] = r.ticket
		}
		s.status = i64(r.status)
		s.fx = r.fx
	case "cancel", "poll":
		tk := s.regs[a.reg]
		bound_cmd := s.binding[tk.slot] if (tk.slot < 4 && tk == s.regs[tk.slot]) else 0
		active := bound_cmd > 0
		c_idx := bound_cmd - 1 if active else 0
		cur_disp := s.disp[c_idx]
		seen := cur_disp
		if active {
			if cur_disp < 2 {
				if a.op == "cancel" {
					seen = 4 if cur_disp == 0 else cur_disp
				} else {
					seen = max(cur_disp, u64(a.obs))
				}
			}
			s.disp[c_idx] = seen
		}
		cmd_obs := dec.Cmd_Obs(0) if (!active || seen == 4) else dec.Cmd_Obs(seen)
		op := dec.Op.Cancel if a.op == "cancel" else dec.Op.Poll
		r := dec.apply(&s.state, {op = op, ticket = tk, cmd = cmd_obs})
		if r.fx.cmd_rel == 1 {
			s.binding[tk.slot] = 0
			for c in 0 ..< 2 {
				any_bound := false
				for i in 0 ..< 4 {
					if s.binding[i] == u64(c + 1) {any_bound = true}
				}
				if !any_bound {s.disp[c] = 0}
			}
		}
		s.status = i64(r.status)
		s.fx = r.fx
	case "draw_batch":
		draw_disp := s.disp[a.cmd_slot]
		eff_ff := a.frame_fail
		if a.frame_fail == 1 {
			eff_ff = 1
		} else if a.frame_fail == 2 {
			eff_ff = 2
		} else if draw_disp != 0 {
			eff_ff = 5
		}
		inputs: [MAX_ACTION_LAYERS]dec.Batch_Layer_Input
		for i in 0 ..< a.layer_count {
			l := a.layers[i]
			inputs[i] = dec.Batch_Layer_Input {
				ticket      = resolve_ticket(s.regs, l),
				alpha       = l.alpha,
				destination = l.dest,
				clip        = l.clip,
				orientation = l.orient,
				source_fail = dec.Draw_Fail(l.src_fail),
			}
		}
		before := s.state
		req := dec.prepare_batch(&s.state, dec.Draw_Fail(eff_ff), a.tw, a.th, inputs[:a.layer_count])
		if s.state != before {return false}
		if req.status != .Ok && req != (dec.Batch_Request{status = req.status}) {return false}
		enc_fail := dec.Draw_Fail.None
		if req.status == .Ok && req.visible_count > 0 {
			if a.enc_fail == 1 || a.enc_fail == 2 {
				enc_fail = .Encoding
			} else if a.enc_fail == 3 {
				s.encoders_opened += 1
				s.encoders_ended += 1
				enc_fail = .Device
			} else {
				s.encoders_opened += 1
				s.encoders_ended += 1
			}
		}
		bres := dec.finish_batch(&s.state, req, enc_fail)
		// Cross-check hot-path pointer APIs on poisoned storage against value wrappers.
		s_ptr := before
		req_ptr := poison_batch_request()
		dec.prepare_batch_into(&req_ptr, &s_ptr, dec.Draw_Fail(eff_ff), a.tw, a.th, inputs[:a.layer_count])
		if s_ptr != before {return false}
		if req_ptr.status != req.status || req_ptr.count != req.count ||
		   req_ptr.visible_count != req.visible_count || req_ptr.pipeline_binds != req.pipeline_binds {
			return false
		}
		if req_ptr.status != .Ok {
			if req_ptr != (dec.Batch_Request{status = req_ptr.status}) {return false}
		} else {
			for i in u32(0) ..< req_ptr.count {
				if req_ptr.slots[i] != req.slots[i] || req_ptr.alphas[i] != req.alphas[i] ||
				   req_ptr.plans[i] != req.plans[i] {
					return false
				}
			}
		}
		bres_ptr := dec.finish_batch_ptr(&s_ptr, &req_ptr, enc_fail)
		if bres_ptr != bres || s_ptr != s.state {return false}
		s_into := before
		bres_into_buf := [1]dec.Batch_Result{{
			status  = .Overflow,
			encoded = 77,
			visible = {0 = true, 1 = true, 15 = true},
			fx      = {cmd_acq = 77, flush = 7},
		}}
		dec.finish_batch_into(&bres_into_buf[0], &s_into, &req_ptr, enc_fail)
		if bres_into_buf[0] != bres || s_into != s.state {return false}
		s.status = i64(bres.status)
		s.fx = bres.fx
		if bres.encoded > 0 {
			s.batch_encoded = u64(bres.encoded)
			s.batch_binds = u64(req.pipeline_binds)
			s.draws_emitted += u64(bres.encoded)
			s.pipeline_binds_total += u64(req.pipeline_binds)
			for i in 0 ..< 4 {
				s.batch_visible[i] = bres.visible[i]
			}
			for i in u32(0) ..< req.count {
				if bres.visible[i] {
					s.binding[req.slots[i]] = u64(a.cmd_slot + 1)
				}
			}
		} else if s.state != before {
			return false
		}
	case "draw_single":
		l := a.layers[0]
		tk := resolve_ticket(s.regs, l)
		draw_disp := s.disp[a.cmd_slot]
		eff_ff := a.frame_fail
		if a.frame_fail == 1 {
			eff_ff = 1
		} else if a.frame_fail == 2 {
			eff_ff = 2
		} else if draw_disp != 0 {
			eff_ff = 5
		}
		pre := dec.Draw_Fail.None
		switch {
		case l.alpha > 1 || eff_ff == 1:
			pre = .Input
		case eff_ff == 2 || l.src_fail == 2:
			pre = .Device
		case eff_ff == 5:
			pre = .Phase
		case eff_ff == 3 || l.src_fail == 3:
			pre = .Target
		}
		before := s.state
		req := dec.prepare_region(&s.state, tk, pre, a.tw, a.th, l.dest, l.clip, l.orient)
		if s.state != before {return false}
		enc_fail := dec.Draw_Fail.None
		if req.plan.visible {
			if a.enc_fail == 1 || a.enc_fail == 2 {
				enc_fail = .Encoding
			} else if a.enc_fail == 3 {
				s.encoders_opened += 1
				s.encoders_ended += 1
				enc_fail = .Device
			} else {
				s.encoders_opened += 1
				s.encoders_ended += 1
			}
		}
		r, encoded := dec.finish_region(&s.state, req, enc_fail)
		s.status = i64(r.status)
		s.fx = r.fx
		if encoded {
			s.batch_encoded = 1
			s.batch_binds = 1
			s.batch_visible[0] = true
			s.draws_emitted += 1
			s.pipeline_binds_total += 1
			s.binding[tk.slot] = u64(a.cmd_slot + 1)
		} else if s.state != before {
			return false
		}
	case:
		return false
	}

	dec.effects_add(&s.tot, s.fx)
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
	compare_effects(diffs, &ok, "fx", e.fx, s.fx)
	compare_effects(diffs, &ok, "tot", e.tot, s.tot)
	a, w := s.state, e.state
	cmp(diffs, &ok, "st.last", w.last_epoch, a.last_epoch)
	cmp(diffs, &ok, "st.owner", w.active_owner, a.active_owner)
	cmp(diffs, &ok, "st.cap", w.capacity, a.capacity)
	for i in 0 ..< 4 {
		cmp(diffs, &ok, fmt.tprintf("st.sl[%d].ph", i), w.slots[i].phase, a.slots[i].phase)
		cmp(diffs, &ok, fmt.tprintf("st.sl[%d].gen", i), w.slots[i].gen, a.slots[i].gen)
		cmp(diffs, &ok, fmt.tprintf("st.sl[%d].path", i), w.slots[i].path, a.slots[i].path)
	}
	for i in 0 ..< 5 {
		cmp(diffs, &ok, fmt.tprintf("regs[%d].owner", i), e.regs[i].owner, s.regs[i].owner)
		cmp(diffs, &ok, fmt.tprintf("regs[%d].generation", i), e.regs[i].generation, s.regs[i].generation)
		cmp(diffs, &ok, fmt.tprintf("regs[%d].slot", i), e.regs[i].slot, s.regs[i].slot)
	}
	for i in 0 ..< 2 {
		cmp(diffs, &ok, fmt.tprintf("disp[%d]", i), e.disp[i], s.disp[i])
	}
	for i in 0 ..< 4 {
		cmp(diffs, &ok, fmt.tprintf("binding[%d]", i), e.binding[i], s.binding[i])
		cmp(diffs, &ok, fmt.tprintf("batch_visible[%d]", i), e.batch_visible[i], s.batch_visible[i])
	}
	cmp(diffs, &ok, "encoders_opened", e.encoders_opened, s.encoders_opened)
	cmp(diffs, &ok, "encoders_ended", e.encoders_ended, s.encoders_ended)
	cmp(diffs, &ok, "draws_emitted", e.draws_emitted, s.draws_emitted)
	cmp(diffs, &ok, "pipeline_binds_total", e.pipeline_binds_total, s.pipeline_binds_total)
	cmp(diffs, &ok, "batch_encoded", e.batch_encoded, s.batch_encoded)
	cmp(diffs, &ok, "batch_binds", e.batch_binds, s.batch_binds)

	inv_ok, _ := dec.invariant(&s.state)
	cmp(diffs, &ok, "invariant", true, inv_ok)
	cmp(diffs, &ok, "balanced", true, dec.ledger_balanced(&s.state, s.tot))
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name            = "pixel-buffer-batch",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	code := q.run_cli(driver())
	if code != 0 {os.exit(code)}
	if traces == 0 || cur_steps == 0 {
		fmt.eprintln("batch: no transitions")
		os.exit(1)
	}
	fmt.printfln("COVERAGE traces=%d steps=%d", traces, steps)
}
