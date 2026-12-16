package gekko_pixel_buffer_decisions

// Pure fixed-width ordered multi-layer batch preflight, consecutive pipeline-bind
// accounting, and atomic commit decisions. No IO, allocator, GPU, CoreVideo, or test
// imports. Shared verbatim by production draw_layers, differential vectors, and ITF replay.
//
// Precedence matches pixel_buffer/batch/design.md §3.2 and §4.1:
//   1. Closed pool (active_owner == 0)                         -> .Closed
//   2. Invalid capacity or layer count (0 or > capacity)       -> .Input
//   3. Frame failure (frame_fail != .None)                     -> draw_fail_status(frame_fail)
//   3b. Target extent outside 1..=MAX_AXIS                     -> .Target
//   4. Per-layer index order (0 ..< len(layers)):
//        ticket_gate -> .Ready phase -> duplicate slot (incl. hidden)
//        -> alpha <= 1 -> source_fail -> plan_region

Batch_Layer_Input :: struct {
	ticket:      Ticket,
	alpha:       u8, // 0 Straight, 1 Premultiplied
	destination: Pixel_Rect,
	clip:        Pixel_Rect,
	orientation: u8,
	source_fail: Draw_Fail, // .None, .Device (unowned source), or .Target (source-target alias)
}

Batch_Request :: struct {
	status:         Status,
	count:          u32, // 0 on error; len(layers) in 1..=capacity on Ok
	visible_count:  u32, // 0..=count
	pipeline_binds: u32, // exact consecutive-deduplicated pipeline bind count (0 iff visible_count == 0)
	slots:          [MAX_SLOTS]u32,
	alphas:         [MAX_SLOTS]u8,
	plans:          [MAX_SLOTS]Region_Plan,
}

Batch_Result :: struct {
	status:  Status,
	encoded: u32,
	visible: [MAX_SLOTS]bool,
	fx:      Effects,
}

draw_fail_status :: #force_inline proc "contextless" (f: Draw_Fail) -> Status {
	switch f {
	case .None:
		return .Ok
	case .Input:
		return .Input
	case .Device:
		return .Device
	case .Target:
		return .Target
	case .Encoding:
		return .Encoding
	case .Phase:
		return .Phase
	}
	return .Input
}

// Read-only all-or-nothing preflight across every layer including clipped-empty layers.
// Never mutates `s`; returns zeroed Batch_Request{status = err} on any rejection.
prepare_batch :: #force_inline proc "contextless" (
	s: ^State,
	frame_fail: Draw_Fail,
	tw, th: u64,
	layers: []Batch_Layer_Input,
) -> Batch_Request {
	if s.active_owner == 0 {return {status = .Closed}}
	if s.capacity < 1 || s.capacity > MAX_SLOTS || len(layers) == 0 ||
	   len(layers) > s.capacity || len(layers) > MAX_SLOTS {
		return {status = .Input}
	}
	if frame_fail != .None {return {status = draw_fail_status(frame_fail)}}
	if tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS {return {status = .Target}}

	req: Batch_Request
	seen_mask: u32
	has_last_alpha := false
	last_alpha: u8

	for layer, i in layers {
		idx, gate := ticket_gate(s, layer.ticket)
		if gate != .Ok {return {status = gate}}
		if s.slots[idx].phase != .Ready {return {status = .Phase}}
		bit := u32(1) << u32(idx)
		if (seen_mask & bit) != 0 {return {status = .Duplicate}}
		if layer.alpha > 1 {return {status = .Input}}
		if layer.source_fail != .None {return {status = draw_fail_status(layer.source_fail)}}
		plan := plan_region(tw, th, layer.destination, layer.clip, layer.orientation)
		if plan.status != .Ok {return {status = plan.status}}

		seen_mask |= bit
		req.slots[i] = u32(idx)
		req.alphas[i] = layer.alpha
		req.plans[i] = plan
		if plan.visible {
			req.visible_count += 1
			if !has_last_alpha || last_alpha != layer.alpha {
				req.pipeline_binds += 1
				last_alpha = layer.alpha
				has_last_alpha = true
			}
		}
	}

	req.status = .Ok
	req.count = u32(len(layers))
	return req
}

// Total atomic commit for a prepared batch. Never partially mutates `s` on rejection,
// all-hidden no-op, encoder failure, or malformed request.
finish_batch :: #force_inline proc "contextless" (
	s: ^State,
	req: Batch_Request,
	enc_fail: Draw_Fail,
) -> Batch_Result {
	if req.status != .Ok {return {status = req.status}}
	if req.visible_count == 0 {return {status = .Ok}}
	if enc_fail != .None {return {status = draw_fail_status(enc_fail)}}
	if s.active_owner == 0 {return {status = .Closed}}
	if s.capacity < 1 || s.capacity > MAX_SLOTS {return {status = .Input}}
	if req.count < 1 || u64(req.count) > u64(s.capacity) {return {status = .Input}}

	seen: u32
	vis_count: u32
	for i in u32(0) ..< req.count {
		if !req.plans[i].visible {continue}
		slot := req.slots[i]
		if u64(slot) >= u64(s.capacity) {return {status = .Stale}}
		bit := u32(1) << slot
		if (seen & bit) != 0 {return {status = .Duplicate}}
		if s.slots[slot].phase != .Ready {return {status = .Phase}}
		seen |= bit
		vis_count += 1
	}
	if vis_count != req.visible_count {return {status = .Input}}

	res: Batch_Result
	for i in u32(0) ..< req.count {
		if !req.plans[i].visible {continue}
		slot := req.slots[i]
		s.slots[slot].phase = .Bound
		res.visible[i] = true
		res.encoded += 1
	}
	res.status = .Ok
	res.fx.cmd_acq = u64(res.encoded)
	return res
}
