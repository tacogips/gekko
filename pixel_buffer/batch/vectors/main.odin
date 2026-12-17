package main

// Headless Odin differential vector producer for pixel_buffer/decisions/batch.odin.
// Reads an input-only TSV file (no result columns), evaluates prepare_batch and
// finish_batch, and emits the exact canonical TSV format produced by Batch.lean.
//
// Input line (55 + 14 * n_layers tab-separated canonical base-10 integers):
//   Prefix (7): owner, capacity, frame_fail, tw, th, enc_fail, n_layers
//   Initial 16 slots (48 = 16 * 3): ph_0, gen_0, path_0, ..., ph_15, gen_15, path_15
//   Per-layer (14 * n_layers):
//     t_owner, t_gen, t_slot, alpha, dx, dy, dw, dh, cx, cy, cw, ch, orient, source_fail
//
// Output line:
//   <exact_input_line>\t|\t<outputs>
// where <outputs> (55 + 14 * req.count tab-separated integers) is:
//   Summary (7): req.status, req.count, req.visible_count, req.pipeline_binds,
//                res.status, res.encoded, res.fx.cmd_acq
//   Post-state 16 slots (48 = 16 * 3): ph_0, gen_0, path_0, ..., ph_15, gen_15, path_15
//   Per-entry (14 * req.count):
//     res_vis_i, slot_i, plan_status_i, plan_vis_i, px_i, py_i, pw_i, ph_i,
//     u_dir_i, u_start_i, u_denom_i, v_dir_i, v_start_i, v_denom_i

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import dec "../../decisions"

parse_u64_canon :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	n: int
	v, ok = strconv.parse_u64_of_base(s, 10, &n)
	if !ok || n != len(s) || fmt.tprintf("%d", v) != s {return 0, false}
	return v, true
}

parse_i64_canon :: proc(s: string) -> (v: i64, ok: bool) {
	if len(s) == 0 || len(s) > 20 {return 0, false}
	n: int
	v, ok = strconv.parse_i64_of_base(s, 10, &n)
	if !ok || n != len(s) || fmt.tprintf("%d", v) != s {return 0, false}
	return v, true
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

eval_row :: proc(line: string) -> bool {
	cells, err := strings.split(line, "\t", context.temp_allocator)
	if err != nil || len(cells) < 55 {return false}

	owner := parse_u64_canon(cells[0]) or_return
	cap_u := parse_u64_canon(cells[1]) or_return
	ff_u := parse_u64_canon(cells[2]) or_return
	tw := parse_u64_canon(cells[3]) or_return
	th := parse_u64_canon(cells[4]) or_return
	ef_u := parse_u64_canon(cells[5]) or_return
	n_u := parse_u64_canon(cells[6]) or_return

	if cap_u > 64 || ff_u > 255 || ef_u > 255 || n_u > 32 {return false}
	n_layers := int(n_u)
	if len(cells) != 55 + 14 * n_layers {return false}

	s := dec.State {
		last_epoch   = owner,
		active_owner = owner,
		capacity     = int(cap_u),
	}
	for i in 0 ..< dec.MAX_SLOTS {
		base := 7 + i * 3
		ph := parse_u64_canon(cells[base]) or_return
		gen := parse_u64_canon(cells[base + 1]) or_return
		pa := parse_u64_canon(cells[base + 2]) or_return
		if ph > 3 || pa > 2 {return false}
		s.slots[i] = dec.Slot {
			phase = dec.Phase(ph),
			gen   = gen,
			path  = dec.Path(pa),
		}
	}

	layers: [32]dec.Batch_Layer_Input
	for i in 0 ..< n_layers {
		base := 55 + i * 14
		t_own := parse_u64_canon(cells[base]) or_return
		t_gen := parse_u64_canon(cells[base + 1]) or_return
		t_slot := parse_u64_canon(cells[base + 2]) or_return
		alpha := parse_u64_canon(cells[base + 3]) or_return
		dx := parse_i64_canon(cells[base + 4]) or_return
		dy := parse_i64_canon(cells[base + 5]) or_return
		dw := parse_i64_canon(cells[base + 6]) or_return
		dh := parse_i64_canon(cells[base + 7]) or_return
		cx := parse_i64_canon(cells[base + 8]) or_return
		cy := parse_i64_canon(cells[base + 9]) or_return
		cw := parse_i64_canon(cells[base + 10]) or_return
		ch := parse_i64_canon(cells[base + 11]) or_return
		ori := parse_u64_canon(cells[base + 12]) or_return
		sf := parse_u64_canon(cells[base + 13]) or_return
		if t_slot > u64(max(u32)) || alpha > 255 || ori > 255 || sf > 255 {return false}
		layers[i] = dec.Batch_Layer_Input {
			ticket      = dec.Ticket{owner = t_own, generation = t_gen, slot = u32(t_slot)},
			alpha       = u8(alpha),
			destination = dec.Pixel_Rect{dx, dy, dw, dh},
			clip        = dec.Pixel_Rect{cx, cy, cw, ch},
			orientation = u8(ori),
			source_fail = dec.Draw_Fail(sf),
		}
	}

	before := s
	req := dec.prepare_batch(&s, dec.Draw_Fail(ff_u), tw, th, layers[:n_layers])
	// prepare_batch must be strictly read-only and return zeroed Batch_Request{status = err} on rejection.
	if s != before {return false}
	if req.status != .Ok && req != (dec.Batch_Request{status = req.status}) {return false}
	res := dec.finish_batch(&s, req, dec.Draw_Fail(ef_u))
	if res.status != .Ok && res != (dec.Batch_Result{status = res.status}) {return false}

	// Cross-check the hot-path pointer APIs (prepare_batch_into + finish_batch_ptr) on poisoned storage.
	s_ptr := before
	req_ptr := poison_batch_request()
	dec.prepare_batch_into(&req_ptr, &s_ptr, dec.Draw_Fail(ff_u), tw, th, layers[:n_layers])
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
	res_ptr := dec.finish_batch_ptr(&s_ptr, &req_ptr, dec.Draw_Fail(ef_u))
	if res_ptr != res || s_ptr != s {return false}
	s_into := before
	res_into_buf := [1]dec.Batch_Result{{
		status  = .Overflow,
		encoded = 77,
		visible = {0 = true, 1 = true, 15 = true},
		fx      = {cmd_acq = 77, flush = 7},
	}}
	dec.finish_batch_into(&res_into_buf[0], &s_into, &req_ptr, dec.Draw_Fail(ef_u))
	if res_into_buf[0] != res || s_into != s {return false}

	b: strings.Builder
	strings.builder_init(&b, 0, 512, context.temp_allocator)
	fmt.sbprintf(&b, "%s\t|\t%d\t%d\t%d\t%d\t%d\t%d\t%d",
		line, u8(req.status), req.count, req.visible_count, req.pipeline_binds,
		u8(res.status), res.encoded, res.fx.cmd_acq)
	for i in 0 ..< dec.MAX_SLOTS {
		sl := s.slots[i]
		fmt.sbprintf(&b, "\t%d\t%d\t%d", u8(sl.phase), sl.gen, u8(sl.path))
	}
	for i in u32(0) ..< req.count {
		p := req.plans[i]
		rv := 1 if res.visible[i] else 0
		pv := 1 if p.visible else 0
		fmt.sbprintf(&b, "\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d",
			rv, req.slots[i], u8(p.status), pv,
			p.x, p.y, p.width, p.height,
			p.u.axis, p.u.start, p.u.denominator,
			p.v.axis, p.v.start, p.v.denominator)
	}
	fmt.println(strings.to_string(b))
	return true
}

run_file :: proc(path: string) -> bool {
	raw, err := os.read_entire_file(path, context.allocator)
	if err != nil {return false}
	defer delete(raw)
	if len(raw) == 0 || raw[len(raw) - 1] != '\n' {return false}
	seen := make(map[string]bool)
	defer delete(seen)
	text := string(raw)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {continue}
		if seen[line] || !eval_row(line) {return false}
		seen[line] = true
		free_all(context.temp_allocator)
	}
	return len(seen) > 0
}

main :: proc() {
	if len(os.args) != 2 || !run_file(os.args[1]) {
		os.exit(3)
	}
}
