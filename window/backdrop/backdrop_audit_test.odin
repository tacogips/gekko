#+test
package backdrop

// Audit tests from the test step: properties the earlier suites did
// not pin. Channel numerators are not monotone in source alpha (the
// direction follows c*d versus k*b), two source-over blends associate
// exactly at the numerator level, ownership plans grow by exact token
// sets, and every Quint open argument at every take prefix fails and
// unwinds balanced through the production decisions. Oracles are the
// u128 rearranged forms from backdrop_independent_test.odin.

import "core:testing"

@(test)
audit_channel_direction_in_source_alpha :: proc(t: ^testing.T) {
	// over_channel(d,c,a,k,b) = k*b*d + a*(c*d - k*b) over d^3, so
	// stepping a up raises the channel iff c*d > k*b, lowers it iff
	// c*d < k*b, and leaves it unchanged iff equal. Exhaustive for
	// small d, including the decreasing counterexample (clear channel
	// brighter than the source channel).
	for di in 1 ..= 12 {
		d := u64(di)
		for ci in 0 ..= di {
			c := u64(ci)
			for ki in 0 ..= di {
				k := u64(ki)
				for bi in 0 ..= di {
					b := u64(bi)
					src := u128(c) * u128(d)
					dst := u128(k) * u128(b)
					for ai in 0 ..< di {
						a := u64(ai)
						lo := over_channel(d, c, a, k, b)
						hi := over_channel(d, c, a + 1, k, b)
						if src > dst {
							testing.expect(t, hi > lo, "channel rises in a when source brighter")
						} else if src < dst {
							testing.expect(t, hi < lo, "channel falls in a when clear brighter")
						} else {
							testing.expect_value(t, hi, lo)
						}
					}
				}
			}
		}
	}
}

@(test)
audit_clear_byte_monotone_in_clear_alpha :: proc(t: ^testing.T) {
	// clear_byte is non-decreasing in clear alpha b, and a translucent
	// clear never exceeds the opaque clear of the same channel.
	for di in 1 ..= 32 {
		d := u64(di)
		for ki in 0 ..= di {
			k := u64(ki)
			prev := u64(0)
			for bi in 0 ..= di {
				b := u64(bi)
				cb := clear_byte(d, k, b)
				testing.expect(t, cb >= prev, "clear byte monotone in b")
				testing.expect(t, cb <= byte_round(k, d), "translucent clear within opaque clear")
				testing.expect(t, premul(k, b) <= k * d && premul(k, b) <= b * d, "premul within each factor times d")
				prev = cb
			}
			testing.expect_value(t, clear_byte(d, k, d), byte_round(k, d))
		}
	}
}

@(test)
audit_double_blend_associates :: proc(t: ^testing.T) {
	// Source-over associates exactly: blending src1 over (src2 over
	// clear) equals blending (src1 over src2) over clear, at the
	// numerator level over d^4 (premultiplied channel) and d^3
	// (alpha). Both groupings are built only from the production
	// over_alpha/over_channel numerators and compared in u128.
	for di in 1 ..= 6 {
		d := u64(di)
		du := u128(d)
		for a1i in 0 ..= di {
			a1 := u64(a1i)
			for c1i in 0 ..= di {
				c1 := u64(c1i)
				for a2i in 0 ..= di {
					a2 := u64(a2i)
					for c2i in 0 ..= di {
						c2 := u64(c2i)
						for ki in 0 ..= di {
							k := u64(ki)
							for bi in 0 ..= di {
								b := u64(bi)
								a2n := u128(over_alpha(d, a2, b))
								c2n := u128(over_channel(d, c2, a2, k, b))
								a12 := u128(over_alpha(d, a1, a2))
								c12 := u128(over_channel(d, c1, a1, c2, a2))
								lhs_a := u128(a1) * du * du + (du - u128(a1)) * a2n
								rhs_a := a12 * du + (du * du - a12) * u128(b)
								testing.expect(t, lhs_a == rhs_a, "alpha associates over d^3")
								lhs_c := u128(c1) * u128(a1) * du * du + (du - u128(a1)) * c2n
								rhs_c := c12 * du + (du * du - a12) * u128(k) * u128(b)
								testing.expect(t, lhs_c == rhs_c, "channel associates over d^4")
								testing.expect(t, lhs_c <= lhs_a * du, "composed channel bounded by composed alpha")
								testing.expect(t, lhs_a <= du * du * du, "composed alpha within d^3")
							}
						}
					}
				}
			}
		}
	}
}

@(test)
audit_plan_growth_and_endpoints :: proc(t: ^testing.T) {
	// Plans grow by exact token sets: transparent adds {3, 6} to
	// opaque, blurred adds {4, 5} to transparent. Every plan starts
	// at the window token, ends at the content token, and uses each
	// token at most once.
	numeric := [3][]int{{1, 2, 7}, {1, 2, 3, 6, 7}, {1, 2, 3, 4, 5, 6, 7}}
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	seen := [3][8]bool{}
	for si in 0 ..< 3 {
		surf := surfs[si]
		for i in 0 ..< setup_count(surf) {
			tok, ok := setup_token(surf, i)
			testing.expect(t, ok && int(tok) == numeric[si][i], "plan token sequence")
			testing.expect(t, !seen[si][int(tok)], "token used once per plan")
			seen[si][int(tok)] = true
		}
		first, _ := setup_token(surf, 0)
		last, _ := setup_token(surf, setup_count(surf) - 1)
		testing.expect_value(t, first, Token.Window)
		testing.expect_value(t, last, Token.Content)
	}
	for tok in 1 ..= 7 {
		if seen[0][tok] {testing.expect(t, seen[1][tok] && seen[2][tok], "opaque tokens carried upward")}
		if seen[1][tok] && !seen[0][tok] {
			testing.expect(t, tok == 3 || tok == 6, "transparent growth is exactly root and metal-parent")
		}
		if seen[2][tok] && !seen[1][tok] {
			testing.expect(t, tok == 4 || tok == 5, "blurred growth is exactly effect and effect-parent")
		}
	}
	testing.expect(t, seen[1][3] && seen[1][6] && !seen[0][3] && !seen[0][6], "transparent adds 3 and 6")
	testing.expect(t, seen[2][4] && seen[2][5] && !seen[1][4] && !seen[1][5], "blurred adds 4 and 5")
}

@(test)
audit_chrome_and_refresh_counterexamples :: proc(t: ^testing.T) {
	// An unknown fallback code is not None, so chrome stays off.
	testing.expect(t, !chrome(true, Backdrop_Fallback(9)), "unknown fallback suppresses chrome")
	testing.expect(t, !chrome(false, .None), "unwanted chrome stays off")
	// A transmitting candidate carrying a stale reason keeps it when
	// not reduced, and reduced refresh overwrites it with the reduced
	// reason while preserving validity.
	stale := Appearance{valid = true, surface = .Blurred, transparent_titlebar = true, fallback = .Unsupported_Material}
	testing.expect(t, refresh(stale, false) == stale, "not reduced keeps stale reason")
	down := refresh(stale, true)
	testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "reduced refresh overwrites stale reason")
	// The zero appearance is unchanged by refresh either way.
	testing.expect(t, refresh(Appearance{}, true) == Appearance{}, "zero appearance unchanged reduced")
	testing.expect(t, refresh(Appearance{}, false) == Appearance{}, "zero appearance unchanged")
}

@(test)
audit_denominator_one_exhaustive :: proc(t: ^testing.T) {
	// d = 1 is the smallest admitted denominator: every input is a
	// bit, all 16 combinations match the u128 oracles, and any input
	// of 2 is rejected with zeroed outputs.
	for ci in 0 ..= 1 {
		for ai in 0 ..= 1 {
			for ki in 0 ..= 1 {
				for bi in 0 ..= 1 {
					c, a, k, b := u64(ci), u64(ai), u64(ki), u64(bi)
					alpha_n, chan_n, ok := blend_bounded(1, c, a, k, b)
					testing.expect(t, ok, "d=1 input accepted")
					testing.expect(t, u128(alpha_n) == ind_oracle_alpha(1, a, b), "d=1 alpha oracle")
					testing.expect(t, u128(chan_n) == ind_oracle_channel(1, c, a, k, b), "d=1 channel oracle")
					testing.expect(t, alpha_n <= 1 && chan_n <= 1, "d=1 numerators are bits")
				}
			}
		}
	}
	_, _, ok := blend_bounded(1, 2, 0, 0, 0)
	testing.expect(t, !ok, "d=1 input above domain rejected")
	testing.expect(t, denominator_ok(1) && !denominator_ok(0), "smallest denominator boundary")
	testing.expect(t, !denominator_ok(u64(1) << 63), "huge denominator rejected")
}

// ---- every Quint open at every take prefix -------------------------------

Audit_Sim :: struct {
	cand: Appearance,
	plan: Surface,
	got:  int,
	freed: int,
}

audit_open :: proc(s: ^Audit_Sim, k: int) {
	cand := resolve({Surface(k % 3), k / 12 == 1}, (k / 3) % 2 == 1, (k / 6) % 2 == 1)
	s^ = {cand = cand, plan = cand.surface}
}

audit_take :: proc(s: ^Audit_Sim) -> (int, bool) {
	if s.got >= setup_count(s.plan) {return 0, false}
	tok, ok := setup_token(s.plan, s.got)
	if !ok {return 0, false}
	s.got += 1
	return int(tok), true
}

audit_drop :: proc(s: ^Audit_Sim) -> (int, bool) {
	depth := s.got - s.freed
	if depth <= 0 {return 0, false}
	tok, ok := release_token(s.plan, depth)
	if !ok {return 0, false}
	s.freed += 1
	return 10 + int(tok), true
}

@(test)
audit_replay_all_open_prefix_failures :: proc(t: ^testing.T) {
	// Generalises the five directed Quint runs: for every open
	// argument 0..23 and every take prefix (including empty and
	// full), publication holds iff the prefix is full, the unwind
	// emits 10+token deep-first with each token once, an extra drop
	// emits nothing, and reopening the same argument reproduces the
	// identical candidate and plan after a balanced drain.
	numeric := [3][]int{{1, 2, 7}, {1, 2, 3, 6, 7}, {1, 2, 3, 4, 5, 6, 7}}
	for k in 0 ..= 23 {
		s: Audit_Sim
		audit_open(&s, k)
		total := setup_count(s.plan)
		cand0 := s.cand
		plan0 := s.plan
		for n in 0 ..= total {
			s2: Audit_Sim
			audit_open(&s2, k)
			testing.expect(t, s2.cand == cand0 && s2.plan == plan0, "open is deterministic")
			plan_num := numeric[int(plan0)]
			for i in 0 ..< n {
				fx, ok := audit_take(&s2)
				testing.expect(t, ok && fx == plan_num[i], "take prefix follows the plan")
			}
			if n < total {
				_, ok := audit_take(&s2)
				testing.expect(t, ok, "prefix below full can still take")
				// Undo that probe take by reopening; commit checks
				// below use n as the held count.
				s2 = {}
				audit_open(&s2, k)
				for _ in 0 ..< n {audit_take(&s2)}
			}
			snap, pub := snapshot(s2.cand, s2.got, true)
			testing.expect_value(t, pub, n == total)
			if pub {testing.expect_value(t, snap, cand0)}
			if n == total {
				_, ok := audit_take(&s2)
				testing.expect(t, !ok, "no take past a full plan")
			}
			for d := n; d >= 1; d -= 1 {
				fx, ok := audit_drop(&s2)
				testing.expect(t, ok && fx == 10 + plan_num[d - 1], "drop sequence deep-first")
			}
			testing.expect_value(t, s2.freed, n)
			_, ok := audit_drop(&s2)
			testing.expect(t, !ok, "extra drop after drain emits nothing")
			testing.expect_value(t, s2.got - s2.freed, 0)
			s3: Audit_Sim
			audit_open(&s3, k)
			testing.expect(t, s3.cand == cand0 && s3.plan == plan0, "reopen after drain reproduces open")
		}
	}
}
