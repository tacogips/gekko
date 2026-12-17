#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(private = "file")
make_ready_pool :: proc(cap: int, owner: u64 = 1) -> (s: State, tickets: [MAX_SLOTS]Ticket) {
	s = State {
		last_epoch   = owner,
		active_owner = owner,
		capacity     = cap,
	}
	for i in 0 ..< cap {
		s.slots[i] = Slot {
			phase = .Ready,
			gen   = u64(i + 1),
			path  = .Direct if i % 2 == 0 else .Copy,
		}
		tickets[i] = Ticket {
			owner      = owner,
			generation = u64(i + 1),
			slot       = u32(i),
		}
	}
	return
}

@(private = "file")
vis_layer :: proc(t: Ticket, alpha: u8 = 0, orient: u8 = 0) -> Batch_Layer_Input {
	full := Pixel_Rect{0, 0, 8, 8}
	return Batch_Layer_Input {
		ticket      = t,
		alpha       = alpha,
		destination = full,
		clip        = full,
		orientation = orient,
		source_fail = .None,
	}
}

@(private = "file")
hid_layer :: proc(t: Ticket, alpha: u8 = 0, orient: u8 = 0) -> Batch_Layer_Input {
	return Batch_Layer_Input {
		ticket      = t,
		alpha       = alpha,
		destination = Pixel_Rect{0, 0, 8, 8},
		clip        = Pixel_Rect{8, 0, 4, 4},
		orientation = orient,
		source_fail = .None,
	}
}

@(test)
test_batch_closed_and_count_bounds :: proc(t: ^testing.T) {
	closed: State
	before := closed
	req := prepare_batch(&closed, .None, 8, 8, nil)
	testing.expect_value(t, req.status, Status.Closed)
	testing.expect(t, req == Batch_Request{status = .Closed})
	testing.expect(t, closed == before)
	res := finish_batch(&closed, req, .None)
	testing.expect_value(t, res.status, Status.Closed)
	testing.expect(t, res.encoded == 0 && res.fx == (Effects{}) && closed == before)

	// Closed beats invalid count, invalid frame_fail, and invalid target extent.
	one := [1]Batch_Layer_Input{vis_layer({owner = 1, generation = 1, slot = 0})}
	req = prepare_batch(&closed, .Device, 0, 0, one[:])
	testing.expect_value(t, req.status, Status.Closed)

	// Live pool count bounds: empty, > capacity, > MAX_SLOTS, and invalid s.capacity.
	s, tickets := make_ready_pool(4)
	before = s
	req = prepare_batch(&s, .Device, 0, 0, nil)
	testing.expect_value(t, req.status, Status.Input)
	testing.expect(t, req == Batch_Request{status = .Input} && s == before)

	five: [5]Batch_Layer_Input
	for i in 0 ..< 5 {five[i] = vis_layer(tickets[i % 4])}
	req = prepare_batch(&s, .Device, 0, 0, five[:])
	testing.expect_value(t, req.status, Status.Input)
	testing.expect(t, s == before)

	seventeen: [MAX_SLOTS + 1]Batch_Layer_Input
	s16, t16 := make_ready_pool(MAX_SLOTS)
	for i in 0 ..< MAX_SLOTS {seventeen[i] = vis_layer(t16[i])}
	seventeen[MAX_SLOTS] = vis_layer(t16[0])
	req = prepare_batch(&s16, .None, 8, 8, seventeen[:])
	testing.expect_value(t, req.status, Status.Input)

	bad_cap := State{last_epoch = 1, active_owner = 1, capacity = 0}
	testing.expect_value(t, prepare_batch(&bad_cap, .None, 8, 8, one[:]).status, Status.Input)
	bad_cap.capacity = -3
	testing.expect_value(t, prepare_batch(&bad_cap, .None, 8, 8, one[:]).status, Status.Input)
	bad_cap.capacity = MAX_SLOTS + 1
	testing.expect_value(t, prepare_batch(&bad_cap, .None, 8, 8, one[:]).status, Status.Input)
}

@(test)
test_batch_frame_and_target_precedence :: proc(t: ^testing.T) {
	s, tickets := make_ready_pool(4)
	s.slots[1].phase = .Bound
	s.slots[2].phase = .Vacant
	s.slots[2].gen = 3
	s.slots[2].path = .None
	before := s

	// Priority 5-8 frame_fail beats bad target extents and invalid layer 0.
	bad_layer := Batch_Layer_Input {
		ticket      = {owner = 99, generation = 0, slot = 99},
		alpha       = 255,
		destination = {max(i64), 0, 1, 0},
		clip        = {0, 0, -1, -1},
		orientation = 255,
		source_fail = .Target,
	}
	for ff in ([?]struct {
		f: Draw_Fail,
		s: Status,
	}{
		{.Input, .Input},
		{.Device, .Device},
		{.Target, .Target},
		{.Encoding, .Encoding},
		{.Phase, .Phase},
		{Draw_Fail(99), .Input},
	}) {
		layers := [1]Batch_Layer_Input{bad_layer}
		req := prepare_batch(&s, ff.f, 0, 0, layers[:])
		testing.expect_value(t, req.status, ff.s)
		testing.expect(t, req == Batch_Request{status = ff.s} && s == before)
	}

	// Priority 8 target extent beats every Priority 9 per-layer error when frame_fail == .None.
	bad_layers := [?]Batch_Layer_Input {
		vis_layer({owner = 99, generation = 1, slot = 0}),           // foreign owner
		vis_layer({owner = 1, generation = 0, slot = 0}),            // zero gen
		vis_layer({owner = 1, generation = 99, slot = 0}),           // stale gen
		vis_layer({owner = 1, generation = 1, slot = 4}),            // out-of-range slot
		vis_layer({owner = 1, generation = 3, slot = 2}),            // vacant matching gen (Duplicate)
		vis_layer(tickets[1]),                                       // Bound (Phase)
		vis_layer(tickets[0], alpha = 2),                            // bad alpha
		{tickets[0], 0, {0, 0, 4, 4}, {0, 0, 4, 4}, 0, .Device},     // source device
		{tickets[0], 0, {0, 0, 4, 4}, {0, 0, 4, 4}, 0, .Target},     // source alias
		vis_layer(tickets[0], orient = 8),                           // bad orient
		{tickets[0], 0, {0, 0, 0, 4}, {0, 0, 4, 4}, 0, .None},       // bad dims
		{tickets[0], 0, {max(i64), 0, 1, 1}, {0, 0, 4, 4}, 0, .None}, // overflow
	}
	bad_extents := [?][2]u64{
		{0, 8},
		{8, 0},
		{MAX_AXIS + 1, 8},
		{8, MAX_AXIS + 1},
		{max(u64), 1},
		{1, max(u64)},
	}
	for ext in bad_extents {
		for bl in bad_layers {
			arr := [1]Batch_Layer_Input{bl}
			req := prepare_batch(&s, .None, ext[0], ext[1], arr[:])
			testing.expect_value(t, req.status, Status.Target)
			testing.expect(t, req == Batch_Request{status = .Target})
		}
	}
	testing.expect(t, s == before)
}

@(test)
test_batch_per_layer_precedence_and_hidden_duplicate :: proc(t: ^testing.T) {
	s, tickets := make_ready_pool(4)
	s.slots[2].phase = .Bound
	s.slots[3].phase = .Vacant
	s.slots[3].gen = 4
	s.slots[3].path = .None
	before := s

	// Hidden earlier layer followed by duplicate of the same slot (both visible and hidden).
	for second_vis in ([2]bool{true, false}) {
		second := vis_layer(tickets[0], alpha = 1) if second_vis else hid_layer(tickets[0], alpha = 1)
		arr := [2]Batch_Layer_Input{hid_layer(tickets[0], alpha = 0), second}
		req := prepare_batch(&s, .None, 8, 8, arr[:])
		testing.expect_value(t, req.status, Status.Duplicate)
		testing.expect(t, req == Batch_Request{status = .Duplicate})
	}
	// Visible earlier layer followed by hidden duplicate.
	arr_vh := [2]Batch_Layer_Input{vis_layer(tickets[0]), hid_layer(tickets[0])}
	testing.expect_value(t, prepare_batch(&s, .None, 8, 8, arr_vh[:]).status, Status.Duplicate)

	// Per-layer precedence chain on a single layer:
	// 9a Owner > 9b Stale > 9c Vacant Duplicate > 9d Phase > 9e Seen Duplicate > 9f Alpha > 9g/9h Source > 9i Orient > 9j Dims > 9k Overflow.
	l_owner := Batch_Layer_Input{{99, 0, 99}, 2, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	testing.expect_value(t, prepare_batch(&s, .None, 8, 8, []Batch_Layer_Input{l_owner}).status, Status.Owner)

	l_stale := Batch_Layer_Input{{1, 0, 0}, 2, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	testing.expect_value(t, prepare_batch(&s, .None, 8, 8, []Batch_Layer_Input{l_stale}).status, Status.Stale)

	l_vac := Batch_Layer_Input{{1, 4, 3}, 2, {0, 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	testing.expect_value(t, prepare_batch(&s, .None, 8, 8, []Batch_Layer_Input{l_vac}).status, Status.Duplicate)

	l_phase := Batch_Layer_Input{tickets[2], 2, {0, 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	testing.expect_value(t, prepare_batch(&s, .None, 8, 8, []Batch_Layer_Input{l_phase}).status, Status.Phase)

	// Duplicate slot beats invalid alpha/source/orient/dims/overflow on second layer.
	// Every rejection after a visible earlier layer must return a completely zeroed Batch_Request{status = err}.
	expect_later_rej :: proc(t: ^testing.T, s: ^State, layers: []Batch_Layer_Input, want: Status) {
		req := prepare_batch(s, .None, 8, 8, layers)
		testing.expect_value(t, req.status, want)
		testing.expect(t, req == Batch_Request{status = want})
	}

	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), l_owner}, .Owner)
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), l_stale}, .Stale)
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), l_vac}, .Duplicate)
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), l_phase}, .Phase)

	dup_bad := Batch_Layer_Input{tickets[0], 2, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), dup_bad}, .Duplicate)

	// Invalid alpha beats source_fail, orient, dims, overflow.
	bad_alpha := Batch_Layer_Input{tickets[1], 2, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_alpha}, .Input)

	// source_fail beats orient, dims, overflow.
	bad_src_dev := Batch_Layer_Input{tickets[1], 0, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Device}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_src_dev}, .Device)
	bad_src := Batch_Layer_Input{tickets[1], 0, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 9, .Target}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_src}, .Target)

	// orient beats dims and overflow.
	bad_ori := Batch_Layer_Input{tickets[1], 0, {max(i64), 0, 0, 0}, {0, 0, -1, 0}, 8, .None}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_ori}, .Input)

	// dims beats overflow.
	bad_dim := Batch_Layer_Input{tickets[1], 0, {max(i64), 0, 0, 1}, {0, 0, 4, 4}, 0, .None}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_dim}, .Dimensions)

	// overflow reported when dims are valid.
	bad_ovf := Batch_Layer_Input{tickets[1], 0, {max(i64), 0, 1, 1}, {0, 0, 4, 4}, 0, .None}
	expect_later_rej(t, &s, []Batch_Layer_Input{vis_layer(tickets[0]), bad_ovf}, .Overflow)

	// First failing index wins over later index with different error.
	first_wins := [3]Batch_Layer_Input{vis_layer(tickets[0]), bad_ovf, l_owner}
	expect_later_rej(t, &s, first_wins[:], .Overflow)

	testing.expect(t, s == before)
}

@(test)
test_batch_pipeline_binds_and_all_hidden :: proc(t: ^testing.T) {
	s, tickets := make_ready_pool(5)
	before := s

	// S, S, S, S -> 1 bind
	ssss := [4]Batch_Layer_Input{vis_layer(tickets[0], 0), vis_layer(tickets[1], 0), vis_layer(tickets[2], 0), vis_layer(tickets[3], 0)}
	req := prepare_batch(&s, .None, 8, 8, ssss[:])
	testing.expect(t, req.status == .Ok && req.count == 4 && req.visible_count == 4 && req.pipeline_binds == 1)

	// P, P, P, P -> 1 bind
	pppp := [4]Batch_Layer_Input{vis_layer(tickets[0], 1), vis_layer(tickets[1], 1), vis_layer(tickets[2], 1), vis_layer(tickets[3], 1)}
	req = prepare_batch(&s, .None, 8, 8, pppp[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 4 && req.pipeline_binds == 1)

	// S, P, S, P -> 4 binds
	spsp := [4]Batch_Layer_Input{vis_layer(tickets[0], 0), vis_layer(tickets[1], 1), vis_layer(tickets[2], 0), vis_layer(tickets[3], 1)}
	req = prepare_batch(&s, .None, 8, 8, spsp[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 4 && req.pipeline_binds == 4)

	// S, S, P, P, S -> 3 binds
	sspps := [5]Batch_Layer_Input{vis_layer(tickets[0], 0), vis_layer(tickets[1], 0), vis_layer(tickets[2], 1), vis_layer(tickets[3], 1), vis_layer(tickets[4], 0)}
	req = prepare_batch(&s, .None, 8, 8, sspps[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 5 && req.pipeline_binds == 3)

	// S(vis), P(hid), S(vis) -> 1 bind (hidden layer does not break streak)
	shs := [3]Batch_Layer_Input{vis_layer(tickets[0], 0), hid_layer(tickets[1], 1), vis_layer(tickets[2], 0)}
	req = prepare_batch(&s, .None, 8, 8, shs[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 2 && req.pipeline_binds == 1)

	// S(vis), S(hid), P(vis) -> 2 binds
	shp := [3]Batch_Layer_Input{vis_layer(tickets[0], 0), hid_layer(tickets[1], 0), vis_layer(tickets[2], 1)}
	req = prepare_batch(&s, .None, 8, 8, shp[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 2 && req.pipeline_binds == 2)

	// All hidden -> 0 visible, 0 binds, finish_batch returns Ok and no mutation even with enc_fail.
	all_hid := [3]Batch_Layer_Input{hid_layer(tickets[0], 0), hid_layer(tickets[1], 1), hid_layer(tickets[2], 0)}
	req = prepare_batch(&s, .None, 8, 8, all_hid[:])
	testing.expect(t, req.status == .Ok && req.count == 3 && req.visible_count == 0 && req.pipeline_binds == 0)
	for ef in ([3]Draw_Fail{.None, .Encoding, .Device}) {
		res := finish_batch(&s, req, ef)
		testing.expect(t, res.status == .Ok && res.encoded == 0 && res.fx == (Effects{}) && s == before)
		for v in res.visible {testing.expect(t, !v)}
	}
}

@(test)
test_batch_commit_rollback_and_defensive_finish :: proc(t: ^testing.T) {
	s, tickets := make_ready_pool(4)
	before := s
	mixed := [3]Batch_Layer_Input{vis_layer(tickets[0], 0, 1), hid_layer(tickets[1], 1, 2), vis_layer(tickets[2], 0, 5)}
	req := prepare_batch(&s, .None, 8, 8, mixed[:])
	testing.expect(t, req.status == .Ok && req.visible_count == 2 && req.pipeline_binds == 1 && s == before)

	// Encoder failure rolls back cleanly.
	res_enc := finish_batch(&s, req, .Encoding)
	testing.expect(t, res_enc.status == .Encoding && res_enc.encoded == 0 && res_enc.fx == (Effects{}) && s == before)
	res_dev := finish_batch(&s, req, .Device)
	testing.expect(t, res_dev.status == .Device && res_dev.encoded == 0 && res_dev.fx == (Effects{}) && s == before)

	// Defensive checks on malformed state/request never panic, never mutate, and return zeroed Batch_Result{status = err}.
	closed_s := State{}
	testing.expect(t, finish_batch(&closed_s, req, .None) == Batch_Result{status = .Closed})

	neg_cap := s
	neg_cap.capacity = -1
	testing.expect(t, finish_batch(&neg_cap, req, .None) == Batch_Result{status = .Input})
	testing.expect(t, neg_cap.slots == s.slots)

	over_cap := s
	over_cap.capacity = MAX_SLOTS + 1
	testing.expect(t, finish_batch(&over_cap, req, .None) == Batch_Result{status = .Input})

	bad_req := req
	bad_req.count = 0
	testing.expect(t, finish_batch(&s, bad_req, .None) == Batch_Result{status = .Input})
	bad_req = req
	bad_req.count = 5
	testing.expect(t, finish_batch(&s, bad_req, .None) == Batch_Result{status = .Input})
	bad_req = req
	bad_req.slots[2] = 4
	testing.expect(t, finish_batch(&s, bad_req, .None) == Batch_Result{status = .Stale})
	bad_req = req
	bad_req.slots[2] = bad_req.slots[0]
	testing.expect(t, finish_batch(&s, bad_req, .None) == Batch_Result{status = .Duplicate})
	bad_req = req
	bad_req.visible_count = 1
	testing.expect(t, finish_batch(&s, bad_req, .None) == Batch_Result{status = .Input})
	testing.expect(t, s == before)

	// Valid atomic commit transitions only visible slots; hidden slot 1 and unreferenced slot 3 stay Ready.
	res := finish_batch(&s, req, .None)
	testing.expect(t, res.status == .Ok && res.encoded == 2 && res.fx == (Effects{cmd_acq = 2}))
	testing.expect(t, res.visible[0] && !res.visible[1] && res.visible[2] && !res.visible[3])
	testing.expect_value(t, s.slots[0].phase, Phase.Bound)
	testing.expect_value(t, s.slots[1].phase, Phase.Ready)
	testing.expect_value(t, s.slots[2].phase, Phase.Bound)
	testing.expect_value(t, s.slots[3].phase, Phase.Ready)
	inv_ok, _ := invariant(&s)
	testing.expect(t, inv_ok)

	// Re-committing same request fails atomically with .Phase and does not mutate.
	after_commit := s
	res_again := finish_batch(&s, req, .None)
	testing.expect(t, res_again.status == .Phase && res_again.encoded == 0 && res_again.fx == (Effects{}) && s == after_commit)

	// Pointer helpers prepare_batch_into and finish_batch_ptr match value wrappers even with poisoned input storage.
	make_poison :: proc() -> (p: Batch_Request) {
		p.status = .Overflow
		p.count = 15
		p.visible_count = 15
		p.pipeline_binds = 15
		for i in 0 ..< MAX_SLOTS {
			p.slots[i] = 99
			p.alphas[i] = 7
			p.plans[i].status = .Overflow
			p.plans[i].visible = true
		}
		return
	}

	s2, t2 := make_ready_pool(4)
	s2_val := s2
	ptr_layers := [3]Batch_Layer_Input{vis_layer(t2[0], 0), hid_layer(t2[1], 1), vis_layer(t2[2], 0)}
	ptr_layers_copy := ptr_layers
	poison_buf := [1]Batch_Request{make_poison()}
	poison := &poison_buf[0]
	// Rejection on poisoned [1]Batch_Request buffer must zero the entire request except status,
	// leave caller layers untouched, and finish_batch_ptr propagates the rejection.
	bad_layers := [2]Batch_Layer_Input{vis_layer(t2[0], 0), vis_layer(t2[0], 0)}
	bad_layers_copy := bad_layers
	prepare_batch_into(poison, &s2, .None, 8, 8, bad_layers[:])
	testing.expect(t, bad_layers == bad_layers_copy)
	testing.expect(t, poison^ == Batch_Request{status = .Duplicate})
	testing.expect(t, finish_batch_ptr(&s2, poison, .None) == Batch_Result{status = .Duplicate} && s2 == s2_val)

	// All-hidden batch on poisoned buffer ignores enc_fail and preserves state.
	poison^ = make_poison()
	hid_only := [2]Batch_Layer_Input{hid_layer(t2[0], 0), hid_layer(t2[1], 1)}
	prepare_batch_into(poison, &s2, .None, 8, 8, hid_only[:])
	testing.expect(t, poison.status == .Ok && poison.count == 2 && poison.visible_count == 0 && poison.pipeline_binds == 0)
	testing.expect(t, finish_batch_ptr(&s2, poison, .Encoding) == Batch_Result{status = .Ok} && s2 == s2_val)

	// Success on poisoned buffer must overwrite all active header and 0..<count entries, leave caller
	// layers untouched, roll back cleanly on enc_fail, reject malformed pointers defensively, and commit identically to value wrappers.
	poison^ = make_poison()
	prepare_batch_into(poison, &s2, .None, 8, 8, ptr_layers[:])
	testing.expect(t, ptr_layers == ptr_layers_copy)
	val_req := prepare_batch(&s2_val, .None, 8, 8, ptr_layers[:])
	testing.expect(t, poison.status == val_req.status && poison.count == val_req.count &&
		poison.visible_count == val_req.visible_count && poison.pipeline_binds == val_req.pipeline_binds)
	for i in u32(0) ..< val_req.count {
		testing.expect(t, poison.slots[i] == val_req.slots[i] && poison.alphas[i] == val_req.alphas[i] &&
			poison.plans[i] == val_req.plans[i])
	}
	testing.expect(t, finish_batch_ptr(&s2, poison, .Encoding) == Batch_Result{status = .Encoding} && s2 == s2_val)
	testing.expect(t, finish_batch_ptr(&s2, poison, .Device) == Batch_Result{status = .Device} && s2 == s2_val)

	bad_ptr := poison^
	bad_ptr.slots[2] = bad_ptr.slots[0]
	testing.expect(t, finish_batch_ptr(&s2, &bad_ptr, .None) == Batch_Result{status = .Duplicate} && s2 == s2_val)
	bad_ptr = poison^
	bad_ptr.visible_count = 1
	testing.expect(t, finish_batch_ptr(&s2, &bad_ptr, .None) == Batch_Result{status = .Input} && s2 == s2_val)

	res_ptr := finish_batch_ptr(&s2, poison, .None)
	res_val := finish_batch(&s2_val, val_req, .None)
	testing.expect(t, res_ptr == res_val && s2 == s2_val)

	// finish_batch_into must overwrite poisoned [1]Batch_Result storage on rejections,
	// all-hidden no-ops, encoder failures, defensive failures, and commits.
	make_poison_res :: proc() -> (r: Batch_Result) {
		r.status = .Overflow
		r.encoded = 99
		for i in 0 ..< MAX_SLOTS {r.visible[i] = true}
		r.fx = Effects{pool_acq = 9, cmd_acq = 9, flush = 9}
		return
	}
	s3, t3 := make_ready_pool(4)
	s3_before := s3
	res_buf := [1]Batch_Result{make_poison_res()}
	req_bad := prepare_batch(&s3, .Device, 8, 8, ptr_layers[:])
	finish_batch_into(&res_buf[0], &s3, &req_bad, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Device} && s3 == s3_before)

	res_buf[0] = make_poison_res()
	hid3 := [2]Batch_Layer_Input{hid_layer(t3[0], 0), hid_layer(t3[1], 1)}
	req_hid := prepare_batch(&s3, .None, 8, 8, hid3[:])
	finish_batch_into(&res_buf[0], &s3, &req_hid, .Encoding)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Ok} && s3 == s3_before)

	res_buf[0] = make_poison_res()
	mix3 := [3]Batch_Layer_Input{vis_layer(t3[0], 0), hid_layer(t3[1], 1), vis_layer(t3[2], 0)}
	req_ok_buf := [1]Batch_Request{make_poison()}
	prepare_batch_into(&req_ok_buf[0], &s3, .None, 8, 8, mix3[:])
	req_ok := &req_ok_buf[0]
	finish_batch_into(&res_buf[0], &s3, req_ok, .Device)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Device} && s3 == s3_before)

	// Defensive failures on poisoned [1]Batch_Result must zero res^ and preserve state.
	s3_closed := s3
	s3_closed.active_owner = 0
	s3_closed_before := s3_closed
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3_closed, req_ok, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Closed} && s3_closed == s3_closed_before)

	for bad_cap in ([2]int{0, MAX_SLOTS + 1}) {
		s3_cap := s3
		s3_cap.capacity = bad_cap
		s3_cap_before := s3_cap
		res_buf[0] = make_poison_res()
		finish_batch_into(&res_buf[0], &s3_cap, req_ok, .None)
		testing.expect(t, res_buf[0] == Batch_Result{status = .Input} && s3_cap == s3_cap_before)
	}

	for bad_cnt in ([2]u32{0, u32(s3.capacity + 1)}) {
		req_cnt := req_ok^
		req_cnt.count = bad_cnt
		res_buf[0] = make_poison_res()
		finish_batch_into(&res_buf[0], &s3, &req_cnt, .None)
		testing.expect(t, res_buf[0] == Batch_Result{status = .Input} && s3 == s3_before)
	}

	req_stale := req_ok^
	req_stale.slots[2] = u32(s3.capacity)
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3, &req_stale, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Stale} && s3 == s3_before)

	req_dup := req_ok^
	req_dup.slots[2] = req_dup.slots[0]
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3, &req_dup, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Duplicate} && s3 == s3_before)

	s3_phase := s3
	s3_phase.slots[req_ok.slots[2]].phase = .Bound
	s3_phase_before := s3_phase
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3_phase, req_ok, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Phase} && s3_phase == s3_phase_before)

	req_vis := req_ok^
	req_vis.visible_count = 1
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3, &req_vis, .None)
	testing.expect(t, res_buf[0] == Batch_Result{status = .Input} && s3 == s3_before)

	// Commit from poisoned [1]Batch_Request (with poisoned trailing plans[3..15].visible=true)
	// into poisoned [1]Batch_Result must clear all trailing visible bits and emit exact effects.
	res_buf[0] = make_poison_res()
	finish_batch_into(&res_buf[0], &s3, req_ok, .None)
	testing.expect(t, res_buf[0].status == .Ok && res_buf[0].encoded == 2 && res_buf[0].fx == Effects{cmd_acq = 2})
	testing.expect(t, res_buf[0].visible == ([MAX_SLOTS]bool{0 = true, 2 = true}))
	testing.expect(t, s3.slots[0].phase == .Bound && s3.slots[1].phase == .Ready && s3.slots[2].phase == .Bound)
}

@(private = "file")
xorshift64 :: proc(state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(test)
test_batch_seeded_property_walk :: proc(t: ^testing.T) {
	rng := u64(0x2026_1216_BA7C_1001)
	for cap in ([?]int{1, 2, 4, 8, 16}) {
		s: State
		tot: Effects
		regs: [MAX_SLOTS]Ticket

		init_res := apply(&s, {op = .Init, capacity_arg = u64(cap), renderer_ready = true})
		testing.expect_value(t, init_res.status, Status.Ok)
		effects_add(&tot, init_res.fx)
		inv_init, _ := invariant(&s)
		testing.expect(t, inv_init && ledger_balanced(&s, tot))

		for _ in 0 ..< 160 {
			op := xorshift64(&rng) % 10
			if op < 4 {
				// Acquire
				path := Path.Direct if (xorshift64(&rng) & 1) == 0 else Path.Copy
				r := apply(&s, {op = .Acquire, layout_path = path})
				effects_add(&tot, r.fx)
				if r.status == .Ok {
					regs[r.index] = r.ticket
				}
			} else if op < 7 {
				// Batch draw (random subset of slots, random vis/hid, random alpha, occasional faults)
				n := int(xorshift64(&rng) % u64(cap + 2))
				if n > MAX_SLOTS {n = MAX_SLOTS}
				layers: [MAX_SLOTS]Batch_Layer_Input
				for i in 0 ..< n {
					slot := int(xorshift64(&rng) % u64(cap))
					tk := regs[slot]
					if (xorshift64(&rng) % 17) == 0 {tk.generation += 1}
					alpha := u8(xorshift64(&rng) % 2)
					if (xorshift64(&rng) % 29) == 0 {alpha = 2}
					vis := (xorshift64(&rng) % 3) != 0
					layers[i] = vis_layer(tk, alpha, u8(xorshift64(&rng) % 8)) if vis else hid_layer(tk, alpha, u8(xorshift64(&rng) % 8))
				}
				ff := Draw_Fail.None
				if (xorshift64(&rng) % 19) == 0 {ff = .Device}
				ef := Draw_Fail.None
				if (xorshift64(&rng) % 11) == 0 {ef = .Encoding}
				before := s
				req := prepare_batch(&s, ff, 8, 8, layers[:n])
				testing.expect(t, s == before)
				if req.status == .Ok {
					// Independent alpha-run oracle.
					runs: u32
					has_prev := false
					prev_a: u8
					vc: u32
					for i in u32(0) ..< req.count {
						if req.plans[i].visible {
							vc += 1
							if !has_prev || prev_a != req.alphas[i] {
								runs += 1
								prev_a = req.alphas[i]
								has_prev = true
							}
						}
					}
					testing.expect_value(t, req.visible_count, vc)
					testing.expect_value(t, req.pipeline_binds, runs)
				}
				res := finish_batch(&s, req, ef)
				// Cross-check poisoned prepare_batch_into + finish_batch_ptr equivalence on every random step.
				s_ptr := before
				req_ptr: Batch_Request
				req_ptr.status = .Overflow
				req_ptr.count = 15
				req_ptr.visible_count = 15
				req_ptr.pipeline_binds = 15
				for i in 0 ..< MAX_SLOTS {
					req_ptr.slots[i] = 99
					req_ptr.alphas[i] = 7
					req_ptr.plans[i].visible = true
				}
				prepare_batch_into(&req_ptr, &s_ptr, ff, 8, 8, layers[:n])
				testing.expect(t, s_ptr == before && req_ptr.status == req.status && req_ptr.count == req.count &&
					req_ptr.visible_count == req.visible_count && req_ptr.pipeline_binds == req.pipeline_binds)
				if req_ptr.status != .Ok {
					testing.expect(t, req_ptr == Batch_Request{status = req_ptr.status})
				} else {
					for i in u32(0) ..< req_ptr.count {
						testing.expect(t, req_ptr.slots[i] == req.slots[i] && req_ptr.alphas[i] == req.alphas[i] &&
							req_ptr.plans[i] == req.plans[i])
					}
				}
				res_ptr := finish_batch_ptr(&s_ptr, &req_ptr, ef)
				testing.expect(t, res_ptr == res && s_ptr == s)
				// Also verify finish_batch_into on poisoned [1]Batch_Result storage.
				s_into := before
				res_into_buf := [1]Batch_Result{{
					status  = .Overflow,
					encoded = 77,
					visible = {0 = true, 1 = true, 15 = true},
					fx      = {cmd_acq = 77, flush = 7},
				}}
				finish_batch_into(&res_into_buf[0], &s_into, &req_ptr, ef)
				testing.expect(t, res_into_buf[0] == res && s_into == s)
				effects_add(&tot, res.fx)
				if res.status != .Ok || res.encoded == 0 {
					testing.expect(t, s == before && res.fx == (Effects{}))
				} else {
					testing.expect_value(t, res.fx.cmd_acq, u64(res.encoded))
				}
			} else if op == 7 {
				// Cancel
				slot := int(xorshift64(&rng) % u64(cap))
				r := apply(&s, {op = .Cancel, ticket = regs[slot], cmd = .Not_Enqueued})
				effects_add(&tot, r.fx)
			} else {
				// Poll
				slot := int(xorshift64(&rng) % u64(cap))
				cmd := Cmd_Obs.Completed if (xorshift64(&rng) % 3) != 0 else Cmd_Obs.Error
				r := apply(&s, {op = .Poll, ticket = regs[slot], cmd = cmd})
				effects_add(&tot, r.fx)
			}
			inv_step, _ := invariant(&s)
			testing.expect(t, inv_step && ledger_balanced(&s, tot))
		}

		// Drain remaining live slots and destroy.
		for i in 0 ..< cap {
			if s.slots[i].phase == .Ready {
				r := apply(&s, {op = .Cancel, ticket = regs[i], cmd = .Not_Enqueued})
				testing.expect_value(t, r.status, Status.Ok)
				effects_add(&tot, r.fx)
			} else if s.slots[i].phase != .Vacant {
				r := apply(&s, {op = .Poll, ticket = regs[i], cmd = .Completed})
				testing.expect_value(t, r.status, Status.Ok)
				effects_add(&tot, r.fx)
			}
		}
		d := apply(&s, {op = .Destroy})
		testing.expect_value(t, d.status, Status.Ok)
		effects_add(&tot, d.fx)
		inv_done, _ := invariant(&s)
		testing.expect(t, inv_done && ledger_balanced(&s, tot))
	}
}
