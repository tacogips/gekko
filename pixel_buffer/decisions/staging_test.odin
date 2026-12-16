#+test
package gekko_pixel_buffer_decisions

import "core:testing"

@(test)
test_plan_copy_staging_invalid_and_bounds :: proc(t: ^testing.T) {
	// Invalid axes and pitches return exact zero Staging_Plan (.None).
	testing.expect_value(t, plan_copy_staging(0, 1, 4, true, 16, 1 << 30, false), Staging_Plan{})
	testing.expect_value(t, plan_copy_staging(1, 0, 4, true, 16, 1 << 30, false), Staging_Plan{})
	testing.expect_value(t, plan_copy_staging(MAX_AXIS + 1, 1, 4, true, 16, 1 << 30, false), Staging_Plan{})
	testing.expect_value(t, plan_copy_staging(1, MAX_AXIS + 1, 4, true, 16, 1 << 30, false), Staging_Plan{})
	testing.expect_value(t, plan_copy_staging(5, 3, 16, true, 16, 1 << 30, false), Staging_Plan{}) // src_pitch < row (20)
	testing.expect_value(t, plan_copy_staging(5, 3, 22, true, 16, 1 << 30, false), Staging_Plan{}) // src_pitch % 4 != 0
	testing.expect_value(t, plan_copy_staging(5, 3, COPY_PITCH_LIMIT + 4, true, 16, 1 << 30, false), Staging_Plan{})

	// 1920x1080 tight linear: contiguous = true.
	p1080 := plan_copy_staging(1920, 1080, 7680, true, 16, 20 * 1024 * 1024 * 1024, false)
	testing.expect_value(t, p1080, Staging_Plan{
		kind          = .Linear,
		width         = 1920,
		height        = 1080,
		row_bytes     = 7680,
		dst_pitch     = 7680,
		backing_bytes = 7680 * 1080,
		contiguous    = true,
	})

	// 1920x1080 padded source: contiguous = false.
	p1080_pad := plan_copy_staging(1920, 1080, 7744, true, 16, 20 * 1024 * 1024 * 1024, false)
	testing.expect_value(t, p1080_pad.kind, Staging_Kind.Linear)
	testing.expect_value(t, p1080_pad.dst_pitch, u64(7680))
	testing.expect_value(t, p1080_pad.contiguous, false)

	// 7x5 with align=16: row=28, dst_pitch=32, even when src_pitch==dst_pitch==32, contiguous must be false.
	p7x5 := plan_copy_staging(7, 5, 32, true, 16, 1 << 20, false)
	testing.expect_value(t, p7x5, Staging_Plan{
		kind          = .Linear,
		width         = 7,
		height        = 5,
		row_bytes     = 28,
		dst_pitch     = 32,
		backing_bytes = 160,
		contiguous    = false,
	})

	// Fallbacks to .Tiled: non-unified, force_tiled, bad alignments, max_buffer_len too small.
	for bad_align in ([?]u64{0, 1, 2, 3, 6, 12, COPY_PITCH_LIMIT + 1}) {
		pt := plan_copy_staging(7, 5, 28, true, bad_align, 1 << 20, false)
		testing.expect_value(t, pt.kind, Staging_Kind.Tiled)
		testing.expect_value(t, pt.dst_pitch, u64(28))
		testing.expect_value(t, pt.backing_bytes, u64(140))
		testing.expect_value(t, pt.contiguous, false)
	}
	testing.expect_value(t, plan_copy_staging(1920, 1080, 7680, false, 16, 1 << 30, false).kind, Staging_Kind.Tiled)
	testing.expect_value(t, plan_copy_staging(1920, 1080, 7680, true, 16, 1 << 30, true).kind, Staging_Kind.Tiled)
	testing.expect_value(t, plan_copy_staging(1920, 1080, 7680, true, 16, 7680 * 1080 - 1, false).kind, Staging_Kind.Tiled)
	testing.expect_value(t, plan_copy_staging(1920, 1080, 7680, true, 16, 7680 * 1080, false).kind, Staging_Kind.Linear)
}

@(test)
test_staging_mru_lru_eviction_and_cap :: proc(t: ^testing.T) {
	st: Staging_State
	staging_open(&st, 3)

	p_small := plan_copy_staging(1920, 1080, 7680, true, 16, 1 << 30, false) // ~7.91 MiB
	p_4k := plan_copy_staging(3840, 2160, 15360, true, 16, 1 << 30, false)   // ~31.64 MiB
	p_64m := plan_copy_staging(4096, 4096, 16384, true, 16, 1 << 30, false)  // exact 64 MiB
	p_80m := plan_copy_staging(5120, 4096, 20480, true, 16, 1 << 30, false)  // 80 MiB > 64 MiB

	// Allocate 2 entries of p_small on slots 0 and 1, retire 0 (seq=1) then 1 (seq=2).
	pr0 := staging_prepare(&st, p_small)
	testing.expect_value(t, pr0, Staging_Prep{mode = .Alloc_Empty, index = 0})
	fx := staging_commit(&st, pr0, p_small, 0, 1)
	testing.expect_value(t, fx.allocated, u64(1))

	pr1 := staging_prepare(&st, p_small)
	testing.expect_value(t, pr1, Staging_Prep{mode = .Alloc_Empty, index = 1})
	fx = staging_commit(&st, pr1, p_small, 1, 1)
	testing.expect_value(t, fx.allocated, u64(1))

	fx = staging_retire(&st, 0, 0, 1)
	testing.expect_value(t, fx.parked, u64(1))
	testing.expect_value(t, st.entries[0].last_used_seq, u64(1))
	fx = staging_retire(&st, 1, 1, 1)
	testing.expect_value(t, fx.parked, u64(1))
	testing.expect_value(t, st.entries[1].last_used_seq, u64(2))

	// MRU hit must pick index 1 (seq=2 > seq=1).
	pr_hit := staging_prepare(&st, p_small)
	testing.expect_value(t, pr_hit, Staging_Prep{mode = .Hit, index = 1})

	// Equal-seq tie-break picks lowest index (0).
	st.entries[0].last_used_seq = 5
	st.entries[1].last_used_seq = 5
	testing.expect_value(t, staging_prepare(&st, p_small), Staging_Prep{mode = .Hit, index = 0})
	// Restore distinct seqs: entry 0 is older (seq=1), entry 1 is newer (seq=2).
	st.entries[0].last_used_seq = 1
	st.entries[1].last_used_seq = 2

	// Allocate 64 MiB in empty entry 2, then retire it: must evict BOTH idle entries 0 and 1!
	pr2 := staging_prepare(&st, p_64m)
	testing.expect_value(t, pr2, Staging_Prep{mode = .Alloc_Empty, index = 2})
	_ = staging_commit(&st, pr2, p_64m, 2, 1)
	ret2 := staging_retire(&st, 2, 2, 1)
	testing.expect_value(t, ret2.parked, u64(1))
	testing.expect_value(t, ret2.evicted, u64(2))
	testing.expect_value(t, ret2.released, u64(2))
	testing.expect_value(t, ret2.release_mask, u32(0b011))
	testing.expect_value(t, st.idle_bytes, COPY_IDLE_MAX_BYTES)
	testing.expect_value(t, st.idle_count, u64(1))

	// Allocate oversize 80 MiB entry in empty entry 0, retire it -> immediate release (parked=0, released=1).
	pr_over := staging_prepare(&st, p_80m)
	testing.expect_value(t, pr_over, Staging_Prep{mode = .Alloc_Empty, index = 0})
	_ = staging_commit(&st, pr_over, p_80m, 0, 2)
	ret_over := staging_retire(&st, 0, 0, 2)
	testing.expect_value(t, ret_over.parked, u64(0))
	testing.expect_value(t, ret_over.evicted, u64(0))
	testing.expect_value(t, ret_over.released, u64(1))
	testing.expect_value(t, ret_over.release_mask, u32(1 << 0))
	testing.expect_value(t, st.entries[0].phase, Staging_Phase.Empty)

	// Fill remaining empty entries 0 and 1 with 4K, park both, verify miss-eviction chooses LRU.
	_ = staging_commit(&st, staging_prepare(&st, p_4k), p_4k, 0, 3)
	_ = staging_commit(&st, staging_prepare(&st, p_4k), p_4k, 1, 3)
	// Retiring 4K while 64 MiB (entry 2) is idle evicts entry 2.
	ret_4k_0 := staging_retire(&st, 0, 0, 3)
	testing.expect_value(t, ret_4k_0.release_mask, u32(1 << 2))
	ret_4k_1 := staging_retire(&st, 1, 1, 3)
	testing.expect_value(t, ret_4k_1.evicted, u64(0))
	testing.expect_value(t, st.idle_count, u64(2))

	// Close drains the two idle entries.
	cl := staging_close(&st)
	testing.expect_value(t, cl.released, u64(2))
	testing.expect_value(t, cl.release_mask, u32(0b011))
	testing.expect_value(t, st, Staging_State{})
}

@(test)
test_staging_abort_and_out_of_domain_noops :: proc(t: ^testing.T) {
	st: Staging_State
	staging_open(&st, 0) // out-of-domain capacity closes state
	testing.expect_value(t, st.capacity, 0)
	p := plan_copy_staging(64, 64, 256, true, 16, 1 << 20, false)
	testing.expect_value(t, staging_prepare(&st, p).mode, Staging_Prep_Mode.Unavailable)

	staging_open(&st, 1)
	pr := staging_prepare(&st, p)
	testing.expect_value(t, pr, Staging_Prep{mode = .Alloc_Empty, index = 0})

	// Commit with gen == 0 or invalid plan is a no-op.
	before := st
	testing.expect_value(t, staging_commit(&st, pr, p, 0, 0), Staging_Effects{})
	testing.expect_value(t, st, before)
	testing.expect_value(t, staging_commit(&st, pr, {}, 0, 1), Staging_Effects{})
	testing.expect_value(t, st, before)

	// Abort allocated_fresh returns balanced {alloc=1, rel=1, bytes, mask=0} without mutating st or high_water.
	ab_fresh := staging_abort(&st, pr, true, false, p)
	testing.expect_value(t, ab_fresh, Staging_Effects{
		allocated       = 1,
		released        = 1,
		allocated_bytes = p.backing_bytes,
		released_bytes  = p.backing_bytes,
		release_mask    = 0,
	})
	testing.expect_value(t, st, before)

	// Commit and retire to make entry 0 Idle.
	_ = staging_commit(&st, pr, p, 0, 1)
	// Close while in_use_count > 0 is a no-op.
	in_use_snap := st
	testing.expect_value(t, staging_close(&st), Staging_Effects{})
	testing.expect_value(t, st, in_use_snap)
	// Duplicate owner_slot rejected.
	testing.expect_value(t, staging_commit(&st, pr, p, 0, 2), Staging_Effects{})
	testing.expect_value(t, st, in_use_snap)
	// Mismatched retire gen rejected.
	testing.expect_value(t, staging_retire(&st, 0, 0, 99), Staging_Effects{})
	testing.expect_value(t, st, in_use_snap)

	_ = staging_retire(&st, 0, 0, 1)

	// Calling staging_commit with .Alloc_Evict while entry 0 is still .Idle is rejected!
	p2 := plan_copy_staging(128, 64, 512, true, 16, 1 << 20, false)
	pr_ev := staging_prepare(&st, p2)
	testing.expect_value(t, pr_ev.mode, Staging_Prep_Mode.Alloc_Evict)
	idle_snap := st
	testing.expect_value(t, staging_commit(&st, pr_ev, p2, 0, 2), Staging_Effects{})
	testing.expect_value(t, st, idle_snap)

	// Proper Step 4 evict_for_miss then Step 7/8 abort fresh.
	ev_fx := staging_evict_for_miss(&st, pr_ev)
	testing.expect_value(t, ev_fx.evicted, u64(1))
	testing.expect_value(t, ev_fx.release_mask, u32(1 << 0))
	testing.expect_value(t, st.entries[0].phase, Staging_Phase.Empty)
	ab_after_ev := staging_abort(&st, pr_ev, true, false, p2)
	testing.expect_value(t, ab_after_ev.release_mask, u32(0))
	testing.expect_value(t, ab_after_ev.allocated, u64(1))
	testing.expect_value(t, ab_after_ev.released, u64(1))

	// Commit, park, then abort invalid_reused empties the Idle entry with release_mask bit set.
	_ = staging_commit(&st, staging_prepare(&st, p2), p2, 0, 2)
	_ = staging_retire(&st, 0, 0, 2)
	pr_hit := staging_prepare(&st, p2)
	testing.expect_value(t, pr_hit.mode, Staging_Prep_Mode.Hit)
	// Both true is out-of-domain no-op.
	testing.expect_value(t, staging_abort(&st, pr_hit, true, true, p2), Staging_Effects{})
	// Both false is no-op leaving Idle intact.
	testing.expect_value(t, staging_abort(&st, pr_hit, false, false, p2), Staging_Effects{})
	testing.expect_value(t, st.entries[0].phase, Staging_Phase.Idle)
	// invalid_reused evicts (with evicted=0, released=1, mask=1).
	ab_inv := staging_abort(&st, pr_hit, false, true, p2)
	testing.expect_value(t, ab_inv, Staging_Effects{
		released       = 1,
		released_bytes = p2.backing_bytes,
		release_mask   = u32(1 << 0),
	})
	testing.expect_value(t, st.entries[0].phase, Staging_Phase.Empty)
	testing.expect_value(t, st.live_bytes, u64(0))
}

@(test)
test_staging_seeded_walk_preserves_invariants :: proc(t: ^testing.T) {
	next_rng :: proc(s: ^u64) -> u64 {
		x := s^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		s^ = x
		return x
	}

	plans := [6]Staging_Plan {
		plan_copy_staging(1920, 1080, 7680, true, 16, 1 << 30, false),
		plan_copy_staging(3840, 2160, 15360, true, 16, 1 << 30, false),
		plan_copy_staging(4096, 4096, 16384, true, 16, 1 << 30, false),
		plan_copy_staging(5120, 4096, 20480, true, 16, 1 << 30, false),
		plan_copy_staging(1280, 720, 5120, true, 16, 1 << 30, false),
		plan_copy_staging(7, 5, 28, true, 16, 1 << 30, true),
	}

	rng := u64(0x5EED_CAFE_1234_9876)
	for cap_val in ([?]int{1, 2, 3, 16}) {
		pool: State
		st: Staging_State
		slot_map: [MAX_SLOTS]u32
		tot_alloc, tot_rel, tot_ab, tot_rb: u64
		tot_fx: Effects

		res := apply(&pool, {op = .Init, capacity_arg = u64(cap_val), renderer_ready = true})
		testing.expect_value(t, res.status, Status.Ok)
		effects_add(&tot_fx, res.fx)
		staging_open(&st, cap_val)

		for _ in 0 ..< 400 {
			ok, why := staging_invariant(&pool, &st, &slot_map)
			if !testing.expectf(t, ok, "cap=%d invariant failed: %s", cap_val, why) {return}
			testing.expect_value(t, tot_alloc - tot_rel, st.in_use_count + st.idle_count)
			testing.expect_value(t, tot_ab - tot_rb, st.live_bytes)
			testing.expect(t, ledger_balanced(&pool, tot_fx))

			r := next_rng(&rng)
			action := r % 10
			switch {
			case action < 4: // Acquire Direct or Copy (possibly with fault)
				is_copy := (next_rng(&rng) % 4) != 0
				step := Step {
					op            = .Acquire,
					layout_status = .Ok,
					layout_path   = .Copy if is_copy else .Direct,
				}
				scratch := pool
				pre := apply(&scratch, step)
				if pre.status != .Ok {
					r2 := apply(&pool, step)
					effects_add(&tot_fx, r2.fx)
					continue
				}
				if !is_copy {
					r2 := apply(&pool, step)
					effects_add(&tot_fx, r2.fx)
				} else {
					plan := plans[next_rng(&rng) % len(plans)]
					prep := staging_prepare(&st, plan)
					if prep.mode == .Unavailable {
						continue
					}
					if prep.mode == .Alloc_Evict {
						efx := staging_evict_for_miss(&st, prep)
						tot_alloc += efx.allocated
						tot_rel += efx.released
						tot_ab += efx.allocated_bytes
						tot_rb += efx.released_bytes
					}
					fault_roll := next_rng(&rng) % 10
					if fault_roll == 0 {
						// Allocation or upload abort
						alloc_fresh := prep.mode != .Hit
						inv_reused := prep.mode == .Hit && (next_rng(&rng) % 2 == 0)
						afx := staging_abort(&st, prep, alloc_fresh, inv_reused, plan)
						tot_alloc += afx.allocated
						tot_rel += afx.released
						tot_ab += afx.allocated_bytes
						tot_rb += afx.released_bytes
						step.acquire_fail = .Access
						step.partial_image = true
						r2 := apply(&pool, step)
						effects_add(&tot_fx, r2.fx)
					} else {
						cfx := staging_commit(&st, prep, plan, pre.index, pre.ticket.generation)
						tot_alloc += cfx.allocated
						tot_rel += cfx.released
						tot_ab += cfx.allocated_bytes
						tot_rb += cfx.released_bytes
						r2 := apply(&pool, step)
						effects_add(&tot_fx, r2.fx)
						slot_map[pre.index] = prep.index + 1
					}
				}
			case action < 6: // Draw
				slot := u32(next_rng(&rng) % u64(cap_val))
				sl := pool.slots[slot]
				tk := Ticket{owner = pool.active_owner, generation = sl.gen, slot = slot}
				r2 := apply(&pool, {op = .Draw, ticket = tk})
				effects_add(&tot_fx, r2.fx)
			case action < 8: // Poll
				slot := u32(next_rng(&rng) % u64(cap_val))
				sl := pool.slots[slot]
				tk := Ticket{owner = pool.active_owner, generation = sl.gen, slot = slot}
				cmd := Cmd_Obs(next_rng(&rng) % 4)
				r2 := apply(&pool, {op = .Poll, ticket = tk, cmd = cmd})
				effects_add(&tot_fx, r2.fx)
				if r2.status == .Ok || r2.status == .GPU_Error {
					if slot_map[slot] > 0 {
						rfx := staging_retire(&st, slot_map[slot] - 1, slot, pool.slots[slot].gen)
						tot_alloc += rfx.allocated
						tot_rel += rfx.released
						tot_ab += rfx.allocated_bytes
						tot_rb += rfx.released_bytes
						slot_map[slot] = 0
					}
				}
			case: // Cancel
				slot := u32(next_rng(&rng) % u64(cap_val))
				sl := pool.slots[slot]
				tk := Ticket{owner = pool.active_owner, generation = sl.gen, slot = slot}
				r2 := apply(&pool, {op = .Cancel, ticket = tk, cmd = .Not_Enqueued})
				effects_add(&tot_fx, r2.fx)
				if r2.status == .Ok {
					if slot_map[slot] > 0 {
						rfx := staging_retire(&st, slot_map[slot] - 1, slot, pool.slots[slot].gen)
						tot_alloc += rfx.allocated
						tot_rel += rfx.released
						tot_ab += rfx.allocated_bytes
						tot_rb += rfx.released_bytes
						slot_map[slot] = 0
					}
				}
			}
		}

		// Drain all live slots and close.
		for s in 0 ..< cap_val {
			sl := pool.slots[s]
			if sl.phase == .Vacant {continue}
			tk := Ticket{owner = pool.active_owner, generation = sl.gen, slot = u32(s)}
			r2: Result
			if sl.phase == .Ready {
				r2 = apply(&pool, {op = .Cancel, ticket = tk})
			} else {
				r2 = apply(&pool, {op = .Poll, ticket = tk, cmd = .Completed})
			}
			testing.expect_value(t, r2.status, Status.Ok)
			effects_add(&tot_fx, r2.fx)
			if slot_map[s] > 0 {
				rfx := staging_retire(&st, slot_map[s] - 1, u32(s), pool.slots[s].gen)
				tot_alloc += rfx.allocated
				tot_rel += rfx.released
				tot_ab += rfx.allocated_bytes
				tot_rb += rfx.released_bytes
				slot_map[s] = 0
			}
		}
		dres := apply(&pool, {op = .Destroy})
		testing.expect_value(t, dres.status, Status.Ok)
		effects_add(&tot_fx, dres.fx)
		cfx := staging_close(&st)
		tot_alloc += cfx.allocated
		tot_rel += cfx.released
		tot_ab += cfx.allocated_bytes
		tot_rb += cfx.released_bytes

		ok, why := staging_invariant(&pool, &st, &slot_map)
		testing.expectf(t, ok, "after close invariant failed: %s", why)
		testing.expect_value(t, tot_alloc, tot_rel)
		testing.expect_value(t, tot_ab, tot_rb)
		testing.expect(t, ledger_balanced(&pool, tot_fx))
	}
}
