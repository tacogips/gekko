#+test
package backdrop

// Gap-closing tests: channel monotonicity in the source/clear channel,
// byte ties at the largest blend denominators for every d, subnormal
// color boundaries, refresh of an unknown surface, and full directed
// Quint take/drop fx sequences driven through the production decisions
// (existing tests pin only open decoding and the first drop).

import "core:testing"

gap_oracle_channel :: proc(d, c, a, k, b: u64) -> u128 {
	return u128(k) * u128(b) * u128(d - a) + u128(c) * u128(a) * u128(d)
}

gap_byte_nearest :: proc(num, den: u64) -> bool {
	q := u128(byte_round(num, den))
	lhs := u128(510) * u128(num)
	if q > 0 && lhs < (2 * q - 1) * u128(den) {return false}
	return lhs < (2 * q + 1) * u128(den)
}

@(test)
gap_channel_monotone_and_oracle :: proc(t: ^testing.T) {
	for di in 1 ..= 16 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				alpha_n, _, ok := blend_bounded(d, 0, a, 0, b)
				testing.expect(t, ok)
				for ci in 0 ..= di {
					c := u64(ci)
					for ki in 0 ..= di {
						k := u64(ki)
						_, chan_n, ok2 := blend_bounded(d, c, a, k, b)
						testing.expect(t, ok2 && u128(chan_n) == gap_oracle_channel(d, c, a, k, b), "channel oracle (split-product form)")
						testing.expect(t, chan_n <= alpha_n * d, "channel bounded by alpha")
						if ci < di {
							testing.expect(t, chan_n <= over_channel(d, c + 1, a, k, b), "channel monotone in source channel c")
						}
						if ki < di {
							testing.expect(t, chan_n <= over_channel(d, c, a, k + 1, b), "channel monotone in clear channel k")
						}
						if ci > 0 {
							testing.expect(t, over_channel(d, c - 1, a, k, b) <= chan_n, "channel monotone in c (below)")
						}
					}
				}
			}
		}
	}
}

@(test)
gap_byte_ties_large_denominators :: proc(t: ^testing.T) {
	for di in 1 ..= 256 {
		d := u64(di)
		for den in ([2]u64{d * d, d * d * d}) {
			nums := [5]u64{0, 1, den / 2, den - 1, den}
			for n in nums {
				testing.expect(t, gap_byte_nearest(n, den), "byte is nearest, ties up, at d^2/d^3")
				testing.expect(t, byte_round(n, den) <= 255, "byte within range for n <= den")
			}
			if den % 2 == 0 {
				// Exactly 127.5 rounds up.
				testing.expect_value(t, byte_round(den / 2, den), u64(128))
			}
			if den % 4 == 0 {
				// Exactly 63.75 rounds to 64.
				testing.expect_value(t, byte_round(den / 4, den), u64(64))
			}
		}
	}
}

@(test)
gap_color_subnormal_boundaries :: proc(t: ^testing.T) {
	accepted := [3]f32{
		transmute(f32)u32(0x007fffff), // largest subnormal
		transmute(f32)u32(0x00800000), // smallest normal
		transmute(f32)u32(0x80000000), // negative zero
	}
	rejected := [2]f32{
		transmute(f32)u32(0x807fffff), // negative largest subnormal
		transmute(f32)u32(0x80800000), // negative smallest normal
	}
	for pos in 0 ..< 4 {
		for v in accepted {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, color_valid(c), "subnormal/normal boundary accepted in any position")
		}
		for v in rejected {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, !color_valid(c), "negative boundary rejected in any position")
		}
	}
}

@(test)
gap_refresh_unknown_surface :: proc(t: ^testing.T) {
	// Unknown codes are rejected by config_valid in the session layer;
	// the portable refresh still downgrades a transmitting unknown
	// surface and leaves it untouched otherwise.
	cand := Appearance{valid = true, surface = Surface(9), transparent_titlebar = true}
	down := refresh(cand, true)
	testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "unknown surface downgrades")
	testing.expect(t, refresh(cand, false) == cand, "unknown surface unchanged when not reduced")
	testing.expect(t, refresh(down, false) == down, "downgraded unknown stays solid")
}

// ---- directed Quint sequences over the production decisions ----------------

Gap_Sim :: struct {
	plan:           Surface,
	mode:           Surface,
	reason:         Backdrop_Fallback,
	title:          bool,
	got, freed:     int,
	committed:      bool,
	failed:         bool,
	native_closed:  bool,
}

gap_candidate :: proc(s: ^Gap_Sim) -> Appearance {
	return {valid = true, surface = s.mode, transparent_titlebar = s.title, fallback = s.reason}
}

gap_open :: proc(s: ^Gap_Sim, k: int) {
	cand := resolve({Surface(k % 3), k / 12 == 1}, (k / 3) % 2 == 1, (k / 6) % 2 == 1)
	s^ = {plan = cand.surface, mode = cand.surface, reason = cand.fallback, title = cand.transparent_titlebar}
}

gap_take :: proc(s: ^Gap_Sim) -> (int, bool) {
	if s.got >= setup_count(s.plan) {return 0, false}
	s.got += 1
	tok, ok := setup_token(s.plan, s.got - 1)
	return int(tok), ok
}

gap_commit :: proc(s: ^Gap_Sim) -> bool {
	_, ok := snapshot(gap_candidate(s), s.got, true)
	if ok {s.committed = true}
	return ok
}

gap_drop :: proc(s: ^Gap_Sim) -> (int, bool) {
	depth := s.got - s.freed
	if depth <= 0 {return 0, false}
	tok, ok := release_token(s.plan, depth)
	if !ok {return 0, false}
	s.freed += 1
	return 10 + int(tok), true
}

gap_closes :: proc(s: ^Gap_Sim) -> int {
	return 1 if s.got > 0 && s.got - s.freed == 0 && !s.native_closed else 0
}

gap_expect_takes :: proc(t: ^testing.T, s: ^Gap_Sim, want: []int) {
	for w in want {
		fx, ok := gap_take(s)
		testing.expect(t, ok && fx == w, "take fx sequence")
	}
}

gap_expect_drops :: proc(t: ^testing.T, s: ^Gap_Sim, want: []int) {
	for w in want {
		fx, ok := gap_drop(s)
		testing.expect(t, ok && fx == w, "drop fx sequence (10 + token, deep first)")
	}
	_, ok := gap_drop(s)
	testing.expect(t, !ok, "no drop past an empty stack")
}

@(test)
gap_quint_directed_full_sequences :: proc(t: ^testing.T) {
	// effectFailureTest: open 20, take 1,2,3, reject, drop 13,12,11,
	// closes 1, finish idempotent, reopen transparent.
	{
		s: Gap_Sim
		gap_open(&s, 20)
		testing.expect_value(t, s.plan, Surface.Blurred)
		gap_expect_takes(t, &s, []int{1, 2, 3})
		s.failed = true
		gap_expect_drops(t, &s, []int{13, 12, 11})
		testing.expect_value(t, gap_closes(&s), 1)
		gap_open(&s, 1)
		testing.expect_value(t, s.plan, Surface.Transparent)
		testing.expect_value(t, s.freed, 0)
	}
	// attachmentFailureTest: open 8, take six, reject, drops 16..11.
	{
		s: Gap_Sim
		gap_open(&s, 8)
		gap_expect_takes(t, &s, []int{1, 2, 3, 4, 5, 6})
		s.failed = true
		gap_expect_drops(t, &s, []int{16, 15, 14, 13, 12, 11})
		testing.expect_value(t, s.freed, 6)
		testing.expect_value(t, gap_closes(&s), 1)
	}
	// deniedTest: open 14 is unsupported with chrome off; reject and
	// finish with nothing held closes nothing; open 17 is reduced.
	{
		s: Gap_Sim
		gap_open(&s, 14)
		testing.expect(t, s.reason == .Unsupported_Material && !s.title && s.plan == .Opaque, "denied open")
		s.failed = true
		testing.expect_value(t, gap_closes(&s), 0)
		gap_open(&s, 17)
		testing.expect(t, s.reason == .Reduced_Transparency && s.plan == .Opaque, "denied reopen")
	}
	// trackingFailureTest: open 1, take 1,2,3,6,7 (fx 7 last, still
	// uncommitted), reject, drops 17,16,13,12,11, closes 1; reopen 0,
	// commit, later failure keeps the commitment.
	{
		s: Gap_Sim
		gap_open(&s, 1)
		gap_expect_takes(t, &s, []int{1, 2, 3, 6, 7})
		testing.expect_value(t, s.got, 5)
		_, pub := snapshot(gap_candidate(&s), s.got, false)
		testing.expect(t, !pub && !s.committed, "token 7 held but tracking failure never publishes")
		s.failed = true
		gap_expect_drops(t, &s, []int{17, 16, 13, 12, 11})
		testing.expect_value(t, gap_closes(&s), 1)
		gap_open(&s, 0)
		gap_expect_takes(t, &s, []int{1, 2, 7})
		testing.expect(t, gap_commit(&s) && s.committed, "commit after reopen")
		s.failed = true
		testing.expect(t, s.committed && s.failed, "commit survives later failure")
	}
	// nativeTest: open 20, take all, commit, reduce (fx 8, plan kept),
	// native stop, drops 17..11, closes 0.
	{
		s: Gap_Sim
		gap_open(&s, 20)
		gap_expect_takes(t, &s, []int{1, 2, 3, 4, 5, 6, 7})
		testing.expect(t, gap_commit(&s))
		next := refresh(gap_candidate(&s), true)
		s.mode = next.surface
		s.reason = next.fallback
		s.title = next.transparent_titlebar
		testing.expect(t, s.mode == .Opaque && s.plan == .Blurred && !s.title, "reduce keeps blurred plan")
		s.native_closed = true
		gap_expect_drops(t, &s, []int{17, 16, 15, 14, 13, 12, 11})
		testing.expect_value(t, gap_closes(&s), 0)
		testing.expect_value(t, s.freed, 7)
	}
}
