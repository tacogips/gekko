#+test
package backdrop

// Fourth-round independent tests from the test step: a channel
// factorization identity and the source-alpha invariance case at
// `c*d == k*b` (neither is a monotonicity corollary of the earlier
// suites), refresh stickiness over a toggling reduced-transparency
// sequence, and a randomized open/prefix/drain replay sequence over
// one carried sim state. Oracles are the rearranged forms in
// backdrop_independent_test.odin.

import "core:testing"

@(test)
verify4_channel_factorization_and_alpha_invariance :: proc(t: ^testing.T) {
	for di in 1 ..= 16 {
		d := u64(di)
		for ci in 0 ..= di {
			c := u64(ci)
			for bi in 0 ..= di {
				b := u64(bi)
				for ai in 0 ..= di {
					a := u64(ai)
					// Equal source/clear channels factor: the channel
					// numerator is c times the alpha numerator.
					testing.expect_value(t, over_channel(d, c, a, c, b), c * over_alpha(d, a, b))
					_, chan_n, ok_c := blend_bounded(d, c, a, c, b)
					testing.expect(t, ok_c && u128(chan_n) == ind_oracle_channel(d, c, a, c, b), "factorization agrees with oracle")
				}
			}
		}
	}
	// When c*d == k*b the channel numerator does not depend on the
	// source alpha at all: it is exactly c*d^2 for every a.
	for di in 1 ..= 12 {
		d := u64(di)
		for ci in 0 ..= di {
			c := u64(ci)
			for ki in 0 ..= di {
				k := u64(ki)
				for bi in 0 ..= di {
					b := u64(bi)
					if c * d != k * b {continue}
					for ai in 0 ..= di {
						a := u64(ai)
						testing.expect_value(t, over_channel(d, c, a, k, b), c * d * d)
					}
				}
			}
		}
	}
}

@(test)
verify4_refresh_toggling_sequence_sticky :: proc(t: ^testing.T) {
	// Toggling the reduced setting after the first downgrade never
	// revives the transmitting surface; before it, refresh is the
	// identity. Opaque candidates never change at any step.
	pattern := [5]bool{false, true, false, true, false}
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	titles := [2]bool{false, true}
	for surf in surfs {
		for title in titles {
			cand := resolve({surf, title}, false, true)
			sticky := cand
			if surf != .Opaque {
				sticky = {valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency}
			}
			cur := cand
			for step in 0 ..< len(pattern) {
				cur = refresh(cur, pattern[step])
				want := cand if step == 0 else sticky
				testing.expect_value(t, cur, want)
			}
		}
	}
	// An invalid transmitting candidate keeps its invalidity through
	// the downgrade and stays downgraded when the setting clears.
	{
		bad := Appearance{valid = false, surface = .Blurred, transparent_titlebar = true, fallback = .Unsupported_Material}
		down := refresh(bad, true)
		testing.expect_value(t, down, Appearance{valid = false, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency})
		testing.expect_value(t, refresh(down, false), down)
		testing.expect_value(t, refresh(bad, false), bad)
	}
}

@(test)
verify4_lcg_open_prefix_drain_sequence :: proc(t: ^testing.T) {
	// One carried sim across 300 randomized cycles: each cycle opens
	// a Quint argument decoded as in backdrop_independent_test.odin,
	// takes a random prefix of the plan, publishes iff the prefix is
	// full, and drains deep-first with each held token exactly once.
	// The next cycle starts from the drained state, so leaks between
	// opens would surface as a wrong candidate or count.
	s: u64 = 0x2545f4914f6cdd1d
	for _ in 0 ..< 300 {
		k := int(ind_lcg(&s) % 24)
		r := k % 3
		red := (k / 3) % 2
		cap := (k / 6) % 2
		title := k / 12
		cand := resolve({Surface(r), title == 1}, red == 1, cap == 1)
		total := setup_count(cand.surface)
		prefix := int(ind_lcg(&s) % u64(total + 1))
		held: [7]Token
		for i in 0 ..< prefix {
			tok_i, ok_i := setup_token(cand.surface, i)
			testing.expect(t, ok_i, "prefix token in plan")
			held[i] = tok_i
		}
		got, pub := snapshot(cand, prefix, true)
		testing.expect_value(t, pub, prefix == total)
		testing.expect_value(t, published(cand, prefix, true), prefix == total)
		if prefix == total {
			testing.expect_value(t, got, cand)
		} else {
			testing.expect_value(t, got, Appearance{})
		}
		// Deep-first drain of exactly the held prefix.
		for depth := prefix; depth >= 1; depth -= 1 {
			rt, rok := release_token(cand.surface, depth)
			testing.expect(t, rok && rt == held[depth - 1], "drain pops the held prefix in reverse")
		}
		// A drained sim publishes nothing further for this candidate.
		_, after := snapshot(cand, 0, true)
		testing.expect(t, !after, "drained sim cannot publish")
	}
}
