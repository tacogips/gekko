#+test
package backdrop

// Final test-step additions: alpha symmetry/complement identities the
// numerator bounds do not imply, premultiply algebra, the byte-level
// channel<=alpha consequence, the full refresh grid (validity
// preservation and idempotence for every field combination), the
// all-inputs-at-the-boundary blend corner, and interleaved
// close/reopen cycles across different Quint open arguments through
// the production decisions. Oracles reuse the u128 forms and the LCG
// from backdrop_independent_test.odin; the replay sim reuses
// Audit_Sim/audit_open/audit_take/audit_drop from
// backdrop_audit_test.odin.

import "core:testing"

@(test)
final_alpha_symmetry_and_complement :: proc(t: ^testing.T) {
	// over_alpha(d,a,b) = a*d + (d-a)*b is symmetric in the source and
	// clear alphas, and its complement is (d-a)*(d-b): the two pieces
	// partition d^2 exactly. Exhaustive for small d, sampled wide.
	for di in 1 ..= 16 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				testing.expect_value(t, over_alpha(d, a, b), over_alpha(d, b, a))
				testing.expect_value(
					t,
					u128(over_alpha(d, a, b)) + u128(d - a) * u128(d - b),
					u128(d) * u128(d),
				)
				testing.expect_value(t, over_alpha_byte(d, a, b), over_alpha_byte(d, b, a))
			}
		}
	}
	state := u64(0x853c49e6748fea9b)
	for _ in 0 ..< 2000 {
		d := 1 + ind_lcg(&state) % 256
		a := ind_lcg(&state) % (d + 1)
		b := ind_lcg(&state) % (d + 1)
		testing.expect_value(t, over_alpha(d, a, b), over_alpha(d, b, a))
		testing.expect_value(
			t,
			u128(over_alpha(d, a, b)) + u128(d - a) * u128(d - b),
			u128(d) * u128(d),
		)
	}
}

@(test)
final_premul_algebra :: proc(t: ^testing.T) {
	// Premultiplication commutes, annihilates at zero, is the identity
	// at d, and distributes over the clear alpha step.
	for d in ([5]u64{1, 2, 3, 255, 256}) {
		for ki in 0 ..= int(d) {
			k := u64(ki)
			testing.expect_value(t, premul(k, 0), u64(0))
			testing.expect_value(t, premul(0, k), u64(0))
			for bi in 0 ..= int(d) {
				b := u64(bi)
				testing.expect_value(t, premul(k, b), premul(b, k))
				if b < d {
					testing.expect_value(t, premul(k, b + 1), premul(k, b) + k)
				}
			}
			testing.expect_value(t, premul(k, d), k * d)
			testing.expect_value(t, premul(d, k), k * d)
		}
	}
}

@(test)
final_channel_byte_not_above_alpha_byte :: proc(t: ^testing.T) {
	// Numerator bound channel <= alpha*d, rounded at d^3 versus d^2,
	// keeps the channel byte at or below the alpha byte.
	for di in 1 ..= 8 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				ab := over_alpha_byte(d, a, b)
				for ci in 0 ..= di {
					c := u64(ci)
					for ki in 0 ..= di {
						k := u64(ki)
						testing.expect(t, over_channel_byte(d, c, a, k, b) <= ab, "channel byte within alpha byte")
					}
				}
			}
		}
	}
	d := u64(256)
	vals := [6]u64{0, 1, 127, 128, 255, 256}
	for a in vals {
		for b in vals {
			ab := over_alpha_byte(d, a, b)
			for c in vals {
				for k in vals {
					testing.expect(t, over_channel_byte(d, c, a, k, b) <= ab, "channel byte within alpha byte at d=256")
				}
			}
		}
	}
}

@(test)
final_refresh_grid_idempotent_and_validity_preserving :: proc(t: ^testing.T) {
	// Every field combination: not-reduced is the identity, a reduced
	// downgrade preserves validity (including an invalid candidate),
	// and the downgraded result is a fixed point of both settings.
	fbs := [3]Backdrop_Fallback{.None, .Reduced_Transparency, .Unsupported_Material}
	bools := [2]bool{false, true}
	for surf in Surface {
		for valid in bools {
			for title in bools {
				for fb in fbs {
					x := Appearance{valid = valid, surface = surf, transparent_titlebar = title, fallback = fb}
					testing.expect_value(t, refresh(x, false), x)
					down := refresh(x, true)
					if surf != .Opaque {
						testing.expect_value(t, down.valid, valid)
						testing.expect_value(t, down.surface, Surface.Opaque)
						testing.expect_value(t, down.fallback, Backdrop_Fallback.Reduced_Transparency)
						testing.expect_value(t, down.transparent_titlebar, false)
						testing.expect_value(t, refresh(down, true), down)
						testing.expect_value(t, refresh(down, false), down)
					} else {
						testing.expect_value(t, down, x)
					}
				}
			}
		}
	}
}

@(test)
final_blend_bounded_all_at_boundary :: proc(t: ^testing.T) {
	// The all-inputs-at-d corner is accepted with saturated numerators;
	// raising any single input to d+1 rejects with zeroed outputs,
	// whether the rest sit at d or at 0.
	for d in ([4]u64{1, 2, 255, 256}) {
		alpha_n, chan_n, ok := blend_bounded(d, d, d, d, d)
		testing.expect(t, ok, "all inputs at d accepted")
		testing.expect_value(t, alpha_n, d * d)
		testing.expect_value(t, chan_n, d * d * d)
		testing.expect_value(t, over_alpha_byte(d, d, d), u64(255))
		testing.expect_value(t, over_channel_byte(d, d, d, d, d), u64(255))
		for rest in ([2]u64{d, 0}) {
			vals := [4]u64{rest, rest, rest, rest}
			for i in 0 ..< 4 {
				v := vals
				v[i] = d + 1
				an, cn, rok := blend_bounded(d, v[0], v[1], v[2], v[3])
				testing.expect(t, !rok, "single input above d rejected")
				testing.expect(t, an == 0 && cn == 0, "rejection zeroes both outputs")
			}
		}
	}
}

@(test)
final_replay_interleaved_reopen_cycles :: proc(t: ^testing.T) {
	// Quint open 20 resolves blurred with titlebar; open 0 resolves
	// opaque. Full take/drop cycles on one, a partial prefix cycle on
	// the other, then reopening the first reproduces it exactly --
	// no plan, candidate or depth state leaks across arguments.
	blur_num := [7]int{1, 2, 3, 4, 5, 6, 7}
	s: Audit_Sim
	audit_open(&s, 20)
	testing.expect(t, s.cand.valid && s.cand.surface == .Blurred && s.cand.transparent_titlebar && s.cand.fallback == .None, "open 20 is blurred with titlebar")
	cand20 := s.cand
	for i in 0 ..< 7 {
		fx, ok := audit_take(&s)
		testing.expect(t, ok && fx == blur_num[i], "open 20 full take sequence")
	}
	snap, pub := snapshot(s.cand, s.got, true)
	testing.expect(t, pub && snap == cand20, "open 20 publishes at full prefix")
	_, pub = snapshot(s.cand, s.got, false)
	testing.expect(t, !pub, "open 20 held at delegates failure")
	for d := 7; d >= 1; d -= 1 {
		fx, ok := audit_drop(&s)
		testing.expect(t, ok && fx == 10 + blur_num[d - 1], "open 20 deep-first unwind")
	}
	_, ok := audit_drop(&s)
	testing.expect(t, !ok && s.got - s.freed == 0, "open 20 drained")
	// Interleave a partial opaque cycle on the same sim storage.
	audit_open(&s, 0)
	testing.expect(t, s.cand.valid && s.cand.surface == .Opaque && s.cand.fallback == .None, "open 0 is opaque")
	testing.expect(t, s.got == 0 && s.freed == 0, "open resets depth state")
	fx, tok := audit_take(&s)
	testing.expect(t, tok && fx == 1, "open 0 first token")
	_, pub = snapshot(s.cand, s.got, true)
	testing.expect(t, !pub, "open 0 partial prefix never publishes")
	fx, tok = audit_drop(&s)
	testing.expect(t, tok && fx == 11 && s.got - s.freed == 0, "open 0 partial unwind balanced")
	// Reopen 20 twice: identical candidate, partial prefix private.
	audit_open(&s, 20)
	testing.expect_value(t, s.cand, cand20)
	for _ in 0 ..< 3 {audit_take(&s)}
	_, pub = snapshot(s.cand, s.got, true)
	testing.expect(t, !pub, "reopened 20 partial prefix private")
	for d := 3; d >= 1; d -= 1 {
		fx2, ok2 := audit_drop(&s)
		testing.expect(t, ok2 && fx2 == 10 + blur_num[d - 1], "reopened 20 unwind")
	}
	audit_open(&s, 20)
	testing.expect_value(t, s.cand, cand20)
	testing.expect_value(t, s.plan, Surface.Blurred)
}
