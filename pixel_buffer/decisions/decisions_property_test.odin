#+test
package gekko_pixel_buffer_decisions

// Independent property tests added by the test stage. They share no code with plan_layout or
// apply: the layout oracle uses 128-bit arithmetic, and the walk checks transition contracts
// (rejections leave state alone, stale tickets never release, ledger balance, monotonic
// generations) instead of replaying the reducer's own branches.

import "core:testing"

@(private = "file")
Lcg :: struct {
	state: u64,
}

@(private = "file")
lcg_below :: proc(g: ^Lcg, n: u64) -> u64 {
	g.state = g.state * 6364136223846793005 + 1442695040888963407
	return (g.state >> 33) % n
}

// plan_layout re-derived with u128 so that no intermediate can overflow.
@(private = "file")
wide_oracle :: proc(v: Layout_Input) -> Layout_Plan {
	if v.policy > 1 {return {status = .Input}}
	if v.fourcc != 0x42475241 || v.planar || v.planes != 0 {return {status = .Format}}
	if v.width < 1 || v.width > 16384 || v.height < 1 || v.height > 16384 {return {status = .Dimensions}}
	if v.extended {return {status = .Layout}}
	row := u128(v.width) * 4
	pitch := u128(v.pitch)
	if pitch < row {return {status = .Layout}}
	span := (u128(v.height) - 1) * pitch + row
	limit := u128(max(i64))
	if pitch > limit || span > limit {return {status = .Overflow}}
	if u128(v.data_size) < span {return {status = .Layout}}
	path := Path.Direct
	if !v.has_surface {
		if v.policy == 0 {return {status = .Not_Shareable}}
		if pitch > 65536 || pitch % 4 != 0 {return {status = .Layout}}
		path = .Copy
	}
	return {status = .Ok, path = path, row = u64(row), packed = u64(row) * v.height, span = u64(span)}
}

@(test)
test_layout_matches_wide_oracle :: proc(t: ^testing.T) {
	widths := [?]int{0, 1, 3, 4, 16383, 16384, 16385}
	heights := [?]int{0, 1, 2, 16384, 16385}
	deltas := [?]int{-5, -1, 0, 1, 3, 4}
	checked := 0
	for w in widths {
		for h in heights {
			for d in deltas {
				base := 4 * w + d
				if base < 0 {continue}
				pitches := [?]u64{u64(base), u64(max(i64)), u64(max(i64)) + 1, max(u64)}
				for pitch in pitches {
					span := u64(0)
					if h > 0 {span = u64(h - 1) * pitch + u64(4 * w)}
					sizes := [?]u64{0, span - 1, span, span + 1, max(u64)}
					for size in sizes {
						for surface in ([2]bool{false, true}) {
							for policy in ([3]u8{0, 1, 2}) {
								for ext in ([2]bool{false, true}) {
									v := Layout_Input {
										fourcc      = FOURCC_BGRA,
										width       = u64(w),
										height      = u64(h),
										extended    = ext,
										pitch       = pitch,
										data_size   = size,
										has_surface = surface,
										policy      = policy,
									}
									got := plan_layout(v)
									want := wide_oracle(v)
									if got != want {
										testing.expectf(t, false, "layout differs for %v: got %v want %v", v, got, want)
										return
									}
									checked += 1
								}
							}
						}
					}
				}
			}
		}
	}
	testing.expectf(t, checked > 40000, "only %d layouts checked", checked)

	// Format rejections carry through the same oracle.
	base := Layout_Input {
		fourcc      = FOURCC_BGRA,
		width       = 3,
		height      = 2,
		pitch       = 16,
		data_size   = 28,
		has_surface = true,
	}
	variants := [4]Layout_Input{base, base, base, base}
	variants[0].fourcc = FOURCC_BGRA + 1
	variants[1].planar = true
	variants[2].planes = 1
	variants[3].planes = 2
	for variant in variants {
		testing.expect_value(t, plan_layout(variant), wide_oracle(variant))
		testing.expect_value(t, plan_layout(variant).status, Status.Format)
	}
}

@(test)
test_seeded_walk_preserves_contracts :: proc(t: ^testing.T) {
	g := Lcg {
		state = 20261216,
	}
	s: State
	tot: Effects
	issued: [64]Ticket
	n_issued := 0
	seen: [Status]int
	statuses := [?]Status{.Layout, .Format, .Dimensions, .Overflow, .Not_Shareable, .Input}

	for i in 0 ..< 30000 {
		st: Step
		roll := lcg_below(&g, 100)
		switch {
		case roll < 8:
			st.op = .Init
		case roll < 14:
			st.op = .Destroy
		case roll < 45:
			st.op = .Acquire
		case roll < 62:
			st.op = .Draw
		case roll < 75:
			st.op = .Cancel
		case:
			st.op = .Poll
		}
		st.identity_bad = lcg_below(&g, 50) == 0
		st.reentrant = lcg_below(&g, 50) == 0
		st.capacity_arg = 1 + lcg_below(&g, 3)
		if lcg_below(&g, 10) == 0 {st.capacity_arg = lcg_below(&g, 19)}
		st.renderer_ready = lcg_below(&g, 20) != 0
		if lcg_below(&g, 8) == 0 {st.init_fail_at = u8(1 + lcg_below(&g, 7))}
		st.source_nil = lcg_below(&g, 30) == 0
		st.layout_status = .Ok
		if lcg_below(&g, 8) == 0 {st.layout_status = statuses[lcg_below(&g, len(statuses))]}
		st.layout_path = .Direct if lcg_below(&g, 2) == 0 else .Copy
		if lcg_below(&g, 8) == 0 {st.acquire_fail = Acquire_Fail(u8(1 + lcg_below(&g, 5)))}
		st.partial_image = lcg_below(&g, 2) == 0
		if lcg_below(&g, 8) == 0 {st.draw_fail = Draw_Fail(u8(1 + lcg_below(&g, 5)))}
		cmd_roll := lcg_below(&g, 100)
		switch {
		case cmd_roll < 30:
			st.cmd = .Submitted
		case cmd_roll < 60:
			st.cmd = .Completed
		case cmd_roll < 70:
			st.cmd = .Error
		case cmd_roll < 85:
			st.cmd = .Not_Enqueued
		case:
			st.cmd = .Unknown
		}
		pick := lcg_below(&g, 100)
		switch {
		case n_issued > 0 && pick < 60:
			st.ticket = issued[lcg_below(&g, u64(min(n_issued, 64)))]
		case n_issued > 0 && pick < 85:
			st.ticket = issued[lcg_below(&g, u64(min(n_issued, 64)))]
			switch lcg_below(&g, 3) {
			case 0:
				st.ticket.owner += 1
			case 1:
				st.ticket.generation += 1
			case:
				st.ticket.slot = u32(lcg_below(&g, 20))
			}
		case:
			st.ticket = {
				owner      = lcg_below(&g, 6),
				generation = lcg_below(&g, 4),
				slot       = u32(lcg_below(&g, 18)),
			}
		}

		before := s
		r := apply(&s, st)
		effects_add(&tot, r.fx)
		seen[r.status] += 1
		if r.status == .Ok && st.op == .Acquire {
			issued[n_issued % 64] = r.ticket
			n_issued += 1
		}

		why := ""
		changed_ok := r.status == .Ok || r.status == .Pending || r.status == .GPU_Error
		burned :=
			st.op == .Init && before.active_owner == 0 && st.init_fail_at != 0 && !st.identity_bad && !st.reentrant &&
			st.capacity_arg >= 1 && st.capacity_arg <= MAX_SLOTS && st.renderer_ready && before.last_epoch != max(u64)
		if burned {
			expected := before
			expected.last_epoch += 1
			if s != expected {why = "failed init changed more than the epoch"}
		} else if !changed_ok && s != before {
			why = "rejected step changed state"
		}
		if why == "" && s.last_epoch < before.last_epoch {why = "epoch moved backwards"}
		if why == "" && (st.op == .Cancel || st.op == .Poll) && (r.status == .Ok || r.status == .GPU_Error) {
			released := st.ticket
			if released.owner != before.active_owner || released.slot >= MAX_SLOTS ||
			   released.generation != before.slots[released.slot].gen || before.slots[released.slot].phase == .Vacant {
				why = "a stale, foreign or duplicate ticket released a slot"
			}
		}
		if why == "" && s.active_owner != 0 && s.active_owner == before.active_owner {
			for k in 0 ..< MAX_SLOTS {
				if s.slots[k].gen < before.slots[k].gen {why = "slot generation moved backwards"}
			}
		}
		if why == "" && !ledger_balanced(&s, tot) {why = "effect ledger does not balance live obligations"}
		if why == "" {
			ok, reason := invariant(&s)
			if !ok {why = reason}
		}
		if why != "" {
			testing.expectf(t, false, "step %d op=%v status=%v: %s", i, st.op, r.status, why)
			return
		}
	}

	// Coverage: the walk must actually reach the interesting rejections, not only the happy path.
	for wanted in ([?]Status{.Ok, .Full, .Stale, .Duplicate, .Phase, .Pending, .GPU_Error, .Busy, .Owner, .Closed}) {
		testing.expectf(t, seen[wanted] > 0, "walk never produced status %v", wanted)
	}

	// Drain whatever is still live; every obligation must return to zero.
	if s.active_owner != 0 {
		for k in 0 ..< s.capacity {
			sl := s.slots[k]
			tk := Ticket {
				owner      = s.active_owner,
				generation = sl.gen,
				slot       = u32(k),
			}
			drained: Result
			switch sl.phase {
			case .Vacant:
				continue
			case .Ready:
				drained = apply(&s, Step{op = .Cancel, ticket = tk})
			case .Bound:
				drained = apply(&s, Step{op = .Cancel, ticket = tk, cmd = .Not_Enqueued})
			case .In_Flight:
				drained = apply(&s, Step{op = .Poll, ticket = tk, cmd = .Completed})
			}
			testing.expect_value(t, drained.status, Status.Ok)
			effects_add(&tot, drained.fx)
		}
		fin := apply(&s, Step{op = .Destroy})
		testing.expect_value(t, fin.status, Status.Ok)
		effects_add(&tot, fin.fx)
	}
	testing.expect_value(t, tot.pool_acq, tot.pool_rel)
	testing.expect_value(t, tot.input_acq, tot.input_rel)
	testing.expect_value(t, tot.image_acq, tot.image_rel)
	testing.expect_value(t, tot.cmd_acq, tot.cmd_rel)
	testing.expect(t, ledger_balanced(&s, tot))
}
