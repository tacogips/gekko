// Strict headless ITF replay driver for pixel_buffer/optimization/staging.qnt.
// Drives the REAL pixel_buffer/decisions.{apply, plan_copy_staging, staging_*} procedures
// solely from decoded `act` inputs and compares every state field, effect, release_mask,
// slot_to_entry_plus1, frame_id, and physical/logical cumulative ledger against the trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import dec "../../decisions"

LINEAR_ALIGN :: u64(16)
MAX_BUFFER_LEN :: u64(21474836480)

Action :: struct {
	op:          string,
	cap_arg:     u64,
	src_path:    u64,
	geom:        u64,
	force_tiled: bool,
	fault:       u64,
	slot:        u64,
	stale:       bool,
	cmd:         u64,
}

Expected :: struct {
	status:              i64,
	idx:                 u64,
	tk:                  dec.Ticket,
	path:                u64,
	fx:                  dec.Effects,
	tot:                 dec.Effects,
	pool:                dec.State,
	st:                  dec.Staging_State,
	prep:                dec.Staging_Prep,
	st_fx:               dec.Staging_Effects,
	slot_to_entry_plus1: [3]u64,
	next_frame_id:       u64,
	written_frame_id:    [3]u64,
	slot_expected_frame: [3]u64,
	phys_alloc:          u64,
	phys_rel:            u64,
	phys_alloc_bytes:    u64,
	phys_rel_bytes:      u64,
	log_up_acq:          u64,
	log_up_rel:          u64,
}

Sut :: struct {
	using actual: Expected,
	started:      bool,
}

Edges :: struct {
	linear_alloc:              u64,
	tiled_alloc:               u64,
	reuse_hit:                 u64,
	miss_evict:                u64,
	post_evict_abort_fresh:    u64,
	retire_park:               u64,
	retire_exact_cap_64mib:    u64,
	retire_multi_victim_evict: u64,
	retire_oversize_release:   u64,
	retire_budget_evict:       u64,
	abort_fresh:               u64,
	abort_reuse_access:        u64,
	abort_reuse_invalid:       u64,
	direct_acquire:            u64,
	reordered_complete:        u64,
	bound_discard_cancel:      u64,
	ready_cancel:              u64,
	gpu_error:                 u64,
	destroy_drain:             u64,
	reinit:                    u64,
}

VAR_NAMES := [?]string{
	"act", "status", "idx", "tk", "path", "fx", "tot", "pool", "st", "prep", "st_fx",
	"slot_to_entry_plus1", "next_frame_id", "written_frame_id", "slot_expected_frame",
	"phys_alloc", "phys_rel", "phys_alloc_bytes", "phys_rel_bytes", "log_up_acq", "log_up_rel",
}

traces: u64
steps: u64
cur_steps: u64
empty_traces: u64
edges: Edges

fault :: proc(msg: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, msg, 0}
}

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

get_u64_list3 :: proc(r: q.Record, name: string) -> (out: [3]u64, err: q.Decode_Error) {
	raw, e := q.require_field(r, name)
	if e != nil {return {}, q.in_field(e, name)}
	list, e2 := q.expect_list(raw)
	if e2 != nil {return {}, q.in_field(e2, name)}
	if len(list) != 3 {return {}, q.in_field(fault("list length is not 3"), name)}
	for item, i in list {
		v, e3 := q.expect_int(item, u64)
		if e3 != nil {return {}, q.in_index(q.in_field(e3, name), i)}
		out[i] = v
	}
	return out, nil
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

decode_st_fx :: proc(row: q.Record, name: string) -> (fx: dec.Staging_Effects, err: q.Decode_Error) {
	rec := get_record(row, name, {
		"allocated", "released", "reused", "evicted", "parked",
		"allocated_bytes", "released_bytes", "release_mask",
	}) or_return
	fx.allocated = get_int(rec, "allocated", u64) or_return
	fx.released = get_int(rec, "released", u64) or_return
	fx.reused = get_int(rec, "reused", u64) or_return
	fx.evicted = get_int(rec, "evicted", u64) or_return
	fx.parked = get_int(rec, "parked", u64) or_return
	fx.allocated_bytes = get_int(rec, "allocated_bytes", u64) or_return
	fx.released_bytes = get_int(rec, "released_bytes", u64) or_return
	fx.release_mask = get_int(rec, "release_mask", u32) or_return
	return fx, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	_ = a
	if e := q.require_exact_fields(row, VAR_NAMES[:]); e != nil {return {}, e}
	r := get_record(row, "act", {"op", "capArg", "srcPath", "geom", "forceTiled", "fault", "slot", "stale", "cmd"}) or_return
	raw := q.require_field(r, "op") or_return
	v.op = q.expect_string(raw) or_return
	v.cap_arg = get_int(r, "capArg", u64) or_return
	v.src_path = get_int(r, "srcPath", u64) or_return
	v.geom = get_int(r, "geom", u64) or_return
	v.force_tiled = get_bool(r, "forceTiled") or_return
	v.fault = get_int(r, "fault", u64) or_return
	v.slot = get_int(r, "slot", u64) or_return
	v.stale = get_bool(r, "stale") or_return
	v.cmd = get_int(r, "cmd", u64) or_return
	if v.cap_arg > 3 || v.src_path < 1 || v.src_path > 2 || v.geom > 5 || v.fault > 3 || v.slot > 2 || v.cmd > 4 {
		return {}, q.in_field(fault("act field out of range"), "act")
	}
	switch v.op {
	case "init", "open", "destroy", "acquire", "draw", "cancel", "poll":
	case:
		return {}, q.in_field(fault("unknown act.op"), "act")
	}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	_ = a
	e.status = get_int(row, "status", i64) or_return
	e.idx = get_int(row, "idx", u64) or_return
	tk := get_record(row, "tk", {"o", "g", "s"}) or_return
	e.tk.owner = get_int(tk, "o", u64) or_return
	e.tk.generation = get_int(tk, "g", u64) or_return
	e.tk.slot = get_int(tk, "s", u32) or_return
	e.path = get_int(row, "path", u64) or_return
	e.fx = decode_effects(row, "fx") or_return
	e.tot = decode_effects(row, "tot") or_return

	pr := get_record(row, "pool", {"last", "owner", "cap", "sl"}) or_return
	e.pool.last_epoch = get_int(pr, "last", u64) or_return
	e.pool.active_owner = get_int(pr, "owner", u64) or_return
	capv := get_int(pr, "cap", i64) or_return
	if capv < 0 || capv > 3 {return {}, q.in_field(fault("pool.cap out of range"), "pool")}
	e.pool.capacity = int(capv)
	raw_sl := q.require_field(pr, "sl") or_return
	sl_list := q.expect_list(raw_sl) or_return
	if len(sl_list) != 3 {return {}, q.in_field(fault("pool.sl length is not 3"), "pool")}
	for item, i in sl_list {
		rec := q.expect_record(item) or_return
		if f := q.require_exact_fields(rec, {"ph", "gen", "path"}); f != nil {
			return {}, q.in_index(q.in_field(f, "sl"), i)
		}
		ph := get_int(rec, "ph", i64) or_return
		pa := get_int(rec, "path", i64) or_return
		if ph < 0 || ph > 3 || pa < 0 || pa > 2 {
			return {}, q.in_index(q.in_field(fault("slot enum out of range"), "sl"), i)
		}
		e.pool.slots[i] = {
			phase = dec.Phase(ph),
			gen   = get_int(rec, "gen", u64) or_return,
			path  = dec.Path(pa),
		}
	}

	sr := get_record(row, "st", {
		"cap", "next_seq", "in_use", "idle", "idle_bytes", "live_bytes",
		"hw_entries", "hw_bytes", "entries",
	}) or_return
	scap := get_int(sr, "cap", i64) or_return
	if scap < 0 || scap > 3 {return {}, q.in_field(fault("st.cap out of range"), "st")}
	e.st.capacity = int(scap)
	e.st.next_seq = get_int(sr, "next_seq", u64) or_return
	e.st.in_use_count = get_int(sr, "in_use", u64) or_return
	e.st.idle_count = get_int(sr, "idle", u64) or_return
	e.st.idle_bytes = get_int(sr, "idle_bytes", u64) or_return
	e.st.live_bytes = get_int(sr, "live_bytes", u64) or_return
	e.st.high_water_entries = get_int(sr, "hw_entries", u64) or_return
	e.st.high_water_bytes = get_int(sr, "hw_bytes", u64) or_return
	raw_es := q.require_field(sr, "entries") or_return
	es_list := q.expect_list(raw_es) or_return
	if len(es_list) != 3 {return {}, q.in_field(fault("st.entries length is not 3"), "st")}
	for item, i in es_list {
		rec := q.expect_record(item) or_return
		if f := q.require_exact_fields(rec, {
			"phase", "kind", "width", "height", "dst_pitch", "backing_bytes",
			"owner_slot", "owner_gen", "last_used_seq",
		}); f != nil {
			return {}, q.in_index(q.in_field(f, "entries"), i)
		}
		ph := get_int(rec, "phase", i64) or_return
		kd := get_int(rec, "kind", i64) or_return
		if ph < 0 || ph > 2 || kd < 0 || kd > 2 {
			return {}, q.in_index(q.in_field(fault("entry enum out of range"), "entries"), i)
		}
		e.st.entries[i] = {
			phase         = dec.Staging_Phase(ph),
			kind          = dec.Staging_Kind(kd),
			width         = get_int(rec, "width", u64) or_return,
			height        = get_int(rec, "height", u64) or_return,
			dst_pitch     = get_int(rec, "dst_pitch", u64) or_return,
			backing_bytes = get_int(rec, "backing_bytes", u64) or_return,
			owner_slot    = get_int(rec, "owner_slot", u32) or_return,
			owner_gen     = get_int(rec, "owner_gen", u64) or_return,
			last_used_seq = get_int(rec, "last_used_seq", u64) or_return,
		}
	}

	prepr := get_record(row, "prep", {"mode", "index", "evict_bytes"}) or_return
	pm := get_int(prepr, "mode", i64) or_return
	if pm < 0 || pm > 3 {return {}, q.in_field(fault("prep.mode out of range"), "prep")}
	e.prep.mode = dec.Staging_Prep_Mode(pm)
	e.prep.index = get_int(prepr, "index", u32) or_return
	e.prep.evict_bytes = get_int(prepr, "evict_bytes", u64) or_return

	e.st_fx = decode_st_fx(row, "st_fx") or_return
	e.slot_to_entry_plus1 = get_u64_list3(row, "slot_to_entry_plus1") or_return
	e.next_frame_id = get_int(row, "next_frame_id", u64) or_return
	e.written_frame_id = get_u64_list3(row, "written_frame_id") or_return
	e.slot_expected_frame = get_u64_list3(row, "slot_expected_frame") or_return
	e.phys_alloc = get_int(row, "phys_alloc", u64) or_return
	e.phys_rel = get_int(row, "phys_rel", u64) or_return
	e.phys_alloc_bytes = get_int(row, "phys_alloc_bytes", u64) or_return
	e.phys_rel_bytes = get_int(row, "phys_rel_bytes", u64) or_return
	e.log_up_acq = get_int(row, "log_up_acq", u64) or_return
	e.log_up_rel = get_int(row, "log_up_rel", u64) or_return
	return e, nil
}

geom_dims :: proc(g: u64) -> (w, h: u64) {
	switch g {
	case 0: return 1920, 1080
	case 1: return 3840, 2160
	case 2: return 4096, 4096
	case 3: return 5120, 4096
	case 4: return 1280, 720
	case:   return 7, 5
	}
}

add_st_fx :: proc(a, b: dec.Staging_Effects) -> dec.Staging_Effects {
	return {
		allocated       = a.allocated + b.allocated,
		released        = a.released + b.released,
		reused          = a.reused + b.reused,
		evicted         = a.evicted + b.evicted,
		parked          = a.parked + b.parked,
		allocated_bytes = a.allocated_bytes + b.allocated_bytes,
		released_bytes  = a.released_bytes + b.released_bytes,
		release_mask    = a.release_mask | b.release_mask,
	}
}

clear_written_by_mask :: proc(wf: ^[3]u64, mask: u32) {
	for i in 0 ..< 3 {
		if (mask & (u32(1) << u32(i))) != 0 {
			wf[i] = 0
		}
	}
}

apply_init :: proc(s: ^Sut, a: Action) -> bool {
	if traces > 0 && cur_steps == 0 {
		empty_traces += 1
	}
	if a != (Action{op = "init", src_path = 1}) {return false}
	s^ = {started = true}
	traces += 1
	cur_steps = 0
	return true
}

apply_step :: proc(s: ^Sut, a: Action) -> bool {
	if !s.started {return false}
	slt := u32(a.slot)
	live_sl := s.pool.slots[slt]
	ticket := dec.Ticket {
		owner      = s.pool.active_owner,
		generation = (live_sl.gen - 1 if live_sl.gen > 1 else live_sl.gen + 1) if a.stale else live_sl.gen,
		slot       = slt,
	}

	s.prep = {}
	s.st_fx = {}
	r: dec.Result

	switch a.op {
	case "open":
		before_last := s.pool.last_epoch
		r = dec.apply(&s.pool, {op = .Init, capacity_arg = a.cap_arg, renderer_ready = true})
		if r.status == .Ok {
			dec.staging_open(&s.st, int(a.cap_arg))
			s.slot_to_entry_plus1 = {}
			s.written_frame_id = {}
			s.slot_expected_frame = {}
			if before_last > 0 {edges.reinit += 1}
		}

	case "destroy":
		r = dec.apply(&s.pool, {op = .Destroy})
		if r.fx.pool_rel > 0 {
			sf := dec.staging_close(&s.st)
			s.st_fx = sf
			s.slot_to_entry_plus1 = {}
			s.written_frame_id = {}
			s.slot_expected_frame = {}
			s.phys_alloc += sf.allocated
			s.phys_rel += sf.released
			s.phys_alloc_bytes += sf.allocated_bytes
			s.phys_rel_bytes += sf.released_bytes
			if sf.released > 0 {edges.destroy_drain += 1}
		}

	case "acquire":
		if a.src_path == 1 {
			af := dec.Acquire_Fail.Mapping if a.fault != 0 else dec.Acquire_Fail.None
			r = dec.apply(&s.pool, {op = .Acquire, layout_path = .Direct, acquire_fail = af, partial_image = af != .None})
			if r.status == .Ok {edges.direct_acquire += 1}
		} else {
			scratch := s.pool
			pre := dec.apply(&scratch, {op = .Acquire, layout_path = .Copy})
			if pre.status != .Ok {
				r = pre
			} else {
				w, h := geom_dims(a.geom)
				plan := dec.plan_copy_staging(w, h, 4 * w, true, LINEAR_ALIGN, MAX_BUFFER_LEN, a.force_tiled)
				pr := dec.staging_prepare(&s.st, plan)
				s.prep = pr
				ev_fx: dec.Staging_Effects
				if pr.mode == .Alloc_Evict {
					ev_fx = dec.staging_evict_for_miss(&s.st, pr)
					clear_written_by_mask(&s.written_frame_id, ev_fx.release_mask)
				}
				is_hit := pr.mode == .Hit
				if a.fault == 0 {
					cm_fx := dec.staging_commit(&s.st, pr, plan, u32(pre.index), pre.ticket.generation)
					sf := add_st_fx(ev_fx, cm_fx)
					s.st_fx = sf
					r = dec.apply(&s.pool, {op = .Acquire, layout_path = .Copy})
					s.next_frame_id += 1
					fid := s.next_frame_id
					s.slot_to_entry_plus1[r.index] = u64(pr.index) + 1
					s.written_frame_id[pr.index] = fid
					s.slot_expected_frame[r.index] = fid
					s.phys_alloc += sf.allocated
					s.phys_rel += sf.released
					s.phys_alloc_bytes += sf.allocated_bytes
					s.phys_rel_bytes += sf.released_bytes
					s.log_up_acq += 1

					if is_hit {
						edges.reuse_hit += 1
					} else {
						if plan.kind == .Linear {edges.linear_alloc += 1}
						if plan.kind == .Tiled {edges.tiled_alloc += 1}
						if pr.mode == .Alloc_Evict {edges.miss_evict += 1}
					}
				} else {
					af: dec.Acquire_Fail
					if a.fault == 1 && !is_hit {
						af = .Allocation
					} else if a.fault == 3 {
						af = .Device
					} else {
						af = .Access
					}
					part := !(a.fault == 1 && !is_hit)
					alloc_fresh := part && !is_hit
					inv_reused := is_hit && a.fault == 3
					ab_fx := dec.staging_abort(&s.st, pr, alloc_fresh, inv_reused, plan)
					clear_written_by_mask(&s.written_frame_id, ab_fx.release_mask)
					sf := add_st_fx(ev_fx, ab_fx)
					s.st_fx = sf
					r = dec.apply(&s.pool, {op = .Acquire, layout_path = .Copy, acquire_fail = af, partial_image = part})
					s.phys_alloc += sf.allocated
					s.phys_rel += sf.released
					s.phys_alloc_bytes += sf.allocated_bytes
					s.phys_rel_bytes += sf.released_bytes
					if part {
						s.log_up_acq += 1
						s.log_up_rel += 1
					}

					if pr.mode == .Alloc_Evict && alloc_fresh {edges.post_evict_abort_fresh += 1}
					if alloc_fresh {edges.abort_fresh += 1}
					if is_hit && !inv_reused {edges.abort_reuse_access += 1}
					if inv_reused {edges.abort_reuse_invalid += 1}
				}
			}
		}

	case "draw":
		r = dec.apply(&s.pool, {op = .Draw, ticket = ticket})

	case "cancel", "poll":
		before_phase := s.pool.slots[slt].phase
		other_live := false
		for j in 0 ..< s.pool.capacity {
			if u32(j) != slt && s.pool.slots[j].phase != .Vacant {
				other_live = true
			}
		}
		op := dec.Op.Cancel if a.op == "cancel" else dec.Op.Poll
		r = dec.apply(&s.pool, {op = op, ticket = ticket, cmd = dec.Cmd_Obs(a.cmd)})
		if r.fx.image_rel > 0 {
			ep1 := s.slot_to_entry_plus1[slt]
			if ep1 > 0 {
				sf := dec.staging_retire(&s.st, u32(ep1 - 1), slt, s.pool.slots[slt].gen)
				s.st_fx = sf
				clear_written_by_mask(&s.written_frame_id, sf.release_mask)
				s.phys_alloc += sf.allocated
				s.phys_rel += sf.released
				s.phys_alloc_bytes += sf.allocated_bytes
				s.phys_rel_bytes += sf.released_bytes
				s.log_up_rel += 1

				if sf.parked == 1 {edges.retire_park += 1}
				if sf.parked == 1 && s.st.idle_bytes == dec.COPY_IDLE_MAX_BYTES {edges.retire_exact_cap_64mib += 1}
				if sf.evicted >= 2 {edges.retire_multi_victim_evict += 1}
				if sf.parked == 0 && sf.released == 1 && sf.evicted == 0 {edges.retire_oversize_release += 1}
				if sf.parked == 1 && sf.evicted >= 1 {edges.retire_budget_evict += 1}
			}
			s.slot_to_entry_plus1[slt] = 0
			s.slot_expected_frame[slt] = 0

			if a.op == "cancel" && before_phase == .Ready {edges.ready_cancel += 1}
			if a.op == "cancel" && before_phase == .Bound && r.fx.cmd_rel == 1 {edges.bound_discard_cancel += 1}
			if a.op == "poll" && r.status == .GPU_Error {edges.gpu_error += 1}
			if a.op == "poll" && other_live {edges.reordered_complete += 1}
		}

	case:
		return false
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

	cmp(diffs, &ok, "pool.last", e.pool.last_epoch, s.pool.last_epoch)
	cmp(diffs, &ok, "pool.owner", e.pool.active_owner, s.pool.active_owner)
	cmp(diffs, &ok, "pool.cap", e.pool.capacity, s.pool.capacity)
	for i in 0 ..< 3 {
		cmp(diffs, &ok, fmt.tprintf("pool.sl[%d].ph", i), e.pool.slots[i].phase, s.pool.slots[i].phase)
		cmp(diffs, &ok, fmt.tprintf("pool.sl[%d].gen", i), e.pool.slots[i].gen, s.pool.slots[i].gen)
		cmp(diffs, &ok, fmt.tprintf("pool.sl[%d].path", i), e.pool.slots[i].path, s.pool.slots[i].path)
	}

	cmp(diffs, &ok, "st.cap", e.st.capacity, s.st.capacity)
	cmp(diffs, &ok, "st.next_seq", e.st.next_seq, s.st.next_seq)
	cmp(diffs, &ok, "st.in_use", e.st.in_use_count, s.st.in_use_count)
	cmp(diffs, &ok, "st.idle", e.st.idle_count, s.st.idle_count)
	cmp(diffs, &ok, "st.idle_bytes", e.st.idle_bytes, s.st.idle_bytes)
	cmp(diffs, &ok, "st.live_bytes", e.st.live_bytes, s.st.live_bytes)
	cmp(diffs, &ok, "st.hw_entries", e.st.high_water_entries, s.st.high_water_entries)
	cmp(diffs, &ok, "st.hw_bytes", e.st.high_water_bytes, s.st.high_water_bytes)
	for i in 0 ..< 3 {
		we, ge := e.st.entries[i], s.st.entries[i]
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].phase", i), we.phase, ge.phase)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].kind", i), we.kind, ge.kind)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].width", i), we.width, ge.width)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].height", i), we.height, ge.height)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].dst_pitch", i), we.dst_pitch, ge.dst_pitch)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].backing_bytes", i), we.backing_bytes, ge.backing_bytes)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].owner_slot", i), we.owner_slot, ge.owner_slot)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].owner_gen", i), we.owner_gen, ge.owner_gen)
		cmp(diffs, &ok, fmt.tprintf("st.entries[%d].last_used_seq", i), we.last_used_seq, ge.last_used_seq)
	}

	cmp(diffs, &ok, "prep.mode", e.prep.mode, s.prep.mode)
	cmp(diffs, &ok, "prep.index", e.prep.index, s.prep.index)
	cmp(diffs, &ok, "prep.evict_bytes", e.prep.evict_bytes, s.prep.evict_bytes)

	cmp(diffs, &ok, "st_fx.allocated", e.st_fx.allocated, s.st_fx.allocated)
	cmp(diffs, &ok, "st_fx.released", e.st_fx.released, s.st_fx.released)
	cmp(diffs, &ok, "st_fx.reused", e.st_fx.reused, s.st_fx.reused)
	cmp(diffs, &ok, "st_fx.evicted", e.st_fx.evicted, s.st_fx.evicted)
	cmp(diffs, &ok, "st_fx.parked", e.st_fx.parked, s.st_fx.parked)
	cmp(diffs, &ok, "st_fx.allocated_bytes", e.st_fx.allocated_bytes, s.st_fx.allocated_bytes)
	cmp(diffs, &ok, "st_fx.released_bytes", e.st_fx.released_bytes, s.st_fx.released_bytes)
	cmp(diffs, &ok, "st_fx.release_mask", e.st_fx.release_mask, s.st_fx.release_mask)

	for i in 0 ..< 3 {
		cmp(diffs, &ok, fmt.tprintf("slot_to_entry_plus1[%d]", i), e.slot_to_entry_plus1[i], s.slot_to_entry_plus1[i])
		cmp(diffs, &ok, fmt.tprintf("written_frame_id[%d]", i), e.written_frame_id[i], s.written_frame_id[i])
		cmp(diffs, &ok, fmt.tprintf("slot_expected_frame[%d]", i), e.slot_expected_frame[i], s.slot_expected_frame[i])
	}
	cmp(diffs, &ok, "next_frame_id", e.next_frame_id, s.next_frame_id)
	cmp(diffs, &ok, "phys_alloc", e.phys_alloc, s.phys_alloc)
	cmp(diffs, &ok, "phys_rel", e.phys_rel, s.phys_rel)
	cmp(diffs, &ok, "phys_alloc_bytes", e.phys_alloc_bytes, s.phys_alloc_bytes)
	cmp(diffs, &ok, "phys_rel_bytes", e.phys_rel_bytes, s.phys_rel_bytes)
	cmp(diffs, &ok, "log_up_acq", e.log_up_acq, s.log_up_acq)
	cmp(diffs, &ok, "log_up_rel", e.log_up_rel, s.log_up_rel)

	// Production invariant checks on SUT state (do not pollute diffs when trace expected field is falsified).
	slot_map: [dec.MAX_SLOTS]u32
	for i in 0 ..< 3 {slot_map[i] = u32(s.slot_to_entry_plus1[i])}
	pool_ok, _ := dec.invariant(&s.pool)
	staging_ok, _ := dec.staging_invariant(&s.pool, &s.st, &slot_map)
	cmp(diffs, &ok, "pool_invariant", true, pool_ok)
	cmp(diffs, &ok, "staging_invariant", true, staging_ok)
	cmp(diffs, &ok, "ledger_balanced", true, dec.ledger_balanced(&s.pool, s.tot))
	cmp(diffs, &ok, "phys_balanced", true, s.phys_alloc - s.phys_rel == s.st.in_use_count + s.st.idle_count)
	cmp(diffs, &ok, "phys_bytes_balanced", true, s.phys_alloc_bytes - s.phys_rel_bytes == s.st.live_bytes)
	cmp(diffs, &ok, "log_up_balanced", true, s.log_up_acq - s.log_up_rel == s.st.in_use_count)
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

driver :: proc() -> q.Driver(Sut, Expected, Action) {
	return {
		name            = "pixel-buffer-staging",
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
	if traces == 0 || cur_steps == 0 || empty_traces > 0 {
		fmt.eprintln("staging: trace has zero transitions")
		os.exit(1)
	}
	fmt.printfln(
		"COVERAGE traces=%d steps=%d linear_alloc=%d tiled_alloc=%d reuse_hit=%d miss_evict=%d post_evict_abort_fresh=%d retire_park=%d retire_exact_cap_64mib=%d retire_multi_victim_evict=%d retire_oversize_release=%d retire_budget_evict=%d abort_fresh=%d abort_reuse_access=%d abort_reuse_invalid=%d direct_acquire=%d reordered_complete=%d bound_discard_cancel=%d ready_cancel=%d gpu_error=%d destroy_drain=%d reinit=%d",
		traces, steps,
		edges.linear_alloc, edges.tiled_alloc, edges.reuse_hit, edges.miss_evict,
		edges.post_evict_abort_fresh, edges.retire_park, edges.retire_exact_cap_64mib,
		edges.retire_multi_victim_evict, edges.retire_oversize_release, edges.retire_budget_evict,
		edges.abort_fresh, edges.abort_reuse_access, edges.abort_reuse_invalid,
		edges.direct_acquire, edges.reordered_complete, edges.bound_discard_cancel,
		edges.ready_cancel, edges.gpu_error, edges.destroy_drain, edges.reinit,
	)
}
