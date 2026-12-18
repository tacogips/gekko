#+test
package backdrop

// Second-round independent tests from the test step: the full
// visibility table, per-position blend boundaries at the extremes,
// byte rounding above the byte range, the byte-level partition of a
// blend with its complement, two-bad-component colors, and the Quint
// reduce sequence generalised over every open argument (the live
// downgrade keeps the original ownership plan while the snapshot
// gate for the downgraded candidate is the solid count). Oracles are
// the u128 rearranged forms from backdrop_independent_test.odin.

import "core:testing"

@(test)
verify2_visibility_transition_full_table :: proc(t: ^testing.T) {
	cases := [8]struct {
		seeded, was, now: bool,
		edge:             Visibility_Edge,
	}{
		{false, false, false, .None},
		{false, false, true, .Rising},
		{false, true, false, .None},
		{false, true, true, .Rising},
		{true, false, false, .None},
		{true, false, true, .Rising},
		{true, true, false, .Falling},
		{true, true, true, .None},
	}
	for cs in cases {
		testing.expect_value(t, visibility_transition(cs.seeded, cs.was, cs.now), cs.edge)
	}
}

@(test)
verify2_blend_boundaries_per_position_extremes :: proc(t: ^testing.T) {
	// At d in {1,2,255,256}: any single input at d+1 is rejected with
	// zeroed outputs whether the other inputs sit at d or at 0, and
	// any single input at exactly d is accepted against the oracles.
	for d in ([4]u64{1, 2, 255, 256}) {
		for pos in 0 ..< 4 {
			for other in ([2]u64{d, 0}) {
				inp := [4]u64{other, other, other, other}
				inp[pos] = d + 1
				alpha_n, chan_n, ok := blend_bounded(d, inp[0], inp[1], inp[2], inp[3])
				testing.expect(t, !ok && alpha_n == 0 && chan_n == 0, "d+1 in any position rejected at both extremes")
				inp[pos] = d
				alpha_n, chan_n, ok = blend_bounded(d, inp[0], inp[1], inp[2], inp[3])
				testing.expect(t, ok, "exactly d in any position accepted")
				testing.expect(t, u128(alpha_n) == ind_oracle_alpha(d, inp[1], inp[3]), "boundary alpha oracle")
				testing.expect(t, u128(chan_n) == ind_oracle_channel(d, inp[0], inp[1], inp[2], inp[3]), "boundary channel oracle")
			}
		}
	}
}

@(test)
verify2_byte_round_above_range :: proc(t: ^testing.T) {
	// byte_round is unbounded as a function: exact multiples scale by
	// 255 and off-multiples still satisfy the nearest-integer
	// characterization (ties upward), at small and blend-scale
	// denominators alike.
	for den in ([7]u64{1, 2, 3, 255, 256, 65536, 16777216}) {
		for mult in ([4]u64{0, 1, 2, 3}) {
			testing.expect_value(t, byte_round(mult * den, den), 255 * mult)
			for off in ([4]u64{0, den / 2, den - 1, den}) {
				num := mult * den + off
				testing.expect(t, ind_byte_characterized(num, den), "above-range byte nearest, ties up")
			}
		}
	}
}

@(test)
verify2_alpha_byte_partition_with_complement :: proc(t: ^testing.T) {
	// Numerator level: alpha + complement partitions d^2. At byte
	// level each half rounds up, so the two bytes sum to 255, or to
	// 256 exactly when both fractions tie at a half.
	for di in 1 ..= 32 {
		d := u64(di)
		for ai in 0 ..= di {
			for bi in 0 ..= di {
				a, b := u64(ai), u64(bi)
				sum := over_alpha_byte(d, a, b) + byte_round((d - a) * (d - b), d * d)
				testing.expect(t, sum == 255 || sum == 256, "complementary bytes partition 255")
				testing.expect(t, over_alpha_byte(d, a, b) <= 255, "alpha byte within range")
			}
		}
	}
}

@(test)
verify2_color_two_bad_components :: proc(t: ^testing.T) {
	above_one := transmute(f32)u32(0x3f800001)
	neg_inf := transmute(f32)u32(0xff800000)
	largest_finite := transmute(f32)u32(0x7f7fffff)
	bads := [3]f32{above_one, neg_inf, largest_finite}
	// Two bad components at once, in every pair of positions and
	// every pairing of bad patterns, are rejected.
	for p in 0 ..< 4 {
		for q in p + 1 ..< 4 {
			for b1 in bads {
				for b2 in bads {
					c := [4]f32{0.25, 0.5, 0.75, 1}
					c[p] = b1
					c[q] = b2
					testing.expect(t, !color_valid(c), "two bad components rejected")
				}
			}
		}
	}
	// Exact-one bit patterns plus signed zero are accepted in pairs.
	one := transmute(f32)u32(0x3f800000)
	neg_zero := transmute(f32)u32(0x80000000)
	for p in 0 ..< 4 {
		for q in p + 1 ..< 4 {
			c := [4]f32{0, 0, 0, 0}
			c[p] = one
			c[q] = neg_zero
			testing.expect(t, color_valid(c), "exact one and signed zero accepted")
		}
	}
}

// ---- Quint reduce over every open argument --------------------------------

V2_Sim :: struct {
	cand: Appearance,
	plan: Surface,
	got:  int,
	freed: int,
}

v2_open :: proc(s: ^V2_Sim, k: int) {
	cand := resolve({Surface(k % 3), k / 12 == 1}, (k / 3) % 2 == 1, (k / 6) % 2 == 1)
	s^ = {cand = cand, plan = cand.surface}
}

v2_take :: proc(s: ^V2_Sim) -> bool {
	if s.got >= setup_count(s.plan) {return false}
	_, ok := setup_token(s.plan, s.got)
	if !ok {return false}
	s.got += 1
	return true
}

@(test)
verify2_replay_reduce_retains_plan_every_open :: proc(t: ^testing.T) {
	// Generalises the directed nativeTest reduce (fx 8): for every
	// Quint open argument, a full take publishes through the gate;
	// reduced refresh then downgrades a transmitting candidate to
	// solid/reduced with chrome off and sticks, while the held token
	// plan is byte-identical. The downgraded candidate's own gate
	// count is the solid count, distinct from the held prefix.
	for k in 0 ..= 23 {
		s: V2_Sim
		v2_open(&s, k)
		total := setup_count(s.plan)
		for v2_take(&s) {}
		testing.expect_value(t, s.got, total)
		snap, pub := snapshot(s.cand, s.got, true)
		testing.expect(t, pub && snap == s.cand, "full prefix publishes")
		if s.cand.surface == .Opaque {
			testing.expect(t, refresh(s.cand, true) == s.cand)
			testing.expect(t, refresh(s.cand, false) == s.cand)
		} else {
			down := refresh(s.cand, true)
			testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "reduce downgrades sticky candidate")
			testing.expect(t, !chrome(down.transparent_titlebar, down.fallback), "reduced candidate suppresses chrome")
			testing.expect(t, refresh(down, true) == down)
			testing.expect(t, refresh(down, false) == down)
			for i in 0 ..< total {
				tok, ok := setup_token(s.plan, i)
				testing.expect(t, ok && int(tok) >= 1 && int(tok) <= 7, "held plan unchanged by reduce")
			}
			_, ok_solid := snapshot(down, setup_count(.Opaque), true)
			testing.expect(t, ok_solid, "downgraded gate is the solid count")
			if total != setup_count(.Opaque) {
				_, ok_held := snapshot(down, total, true)
				testing.expect(t, !ok_held, "held prefix is not the downgraded gate count")
			}
			// An interleaved second sim neither disturbs nor is
			// disturbed by the first sim's held prefix.
			other: V2_Sim
			v2_open(&other, (k + 1) % 24)
			_ = v2_take(&other)
			testing.expect_value(t, s.got, total)
			testing.expect_value(t, s.cand.surface, s.plan)
		}
		// Balanced deep-first drain of the held plan.
		for s.got - s.freed > 0 {
			depth := s.got - s.freed
			_, ok := release_token(s.plan, depth)
			testing.expect(t, ok, "release token present at depth")
			s.freed += 1
		}
		testing.expect_value(t, s.freed, total)
		_, ok := release_token(s.plan, 0)
		testing.expect(t, !ok, "drained plan releases nothing further")
	}
}
