#+test
package backdrop

// Independent verification tests for the portable backdrop decisions.
//
// The oracles here are re-derived, not copied from the production
// expressions: alpha and channel numerators use the rearranged fraction
// forms a*d + b*d - a*b (over d^2) and c*a*d + k*b*d - k*b*a (over d^3)
// in u128, the byte oracle is checked through its nearest-integer
// characterization (ties upward), and the Quint replay expectations are
// transcribed from appearance.qnt rather than imported from replay/.

import "core:math"
import "core:testing"

ind_oracle_alpha :: proc(d, a, b: u64) -> u128 {
	return u128(a) * u128(d) + u128(b) * u128(d) - u128(a) * u128(b)
}

ind_oracle_channel :: proc(d, c, a, k, b: u64) -> u128 {
	return u128(c) * u128(a) * u128(d) + u128(k) * u128(b) * u128(d) - u128(k) * u128(b) * u128(a)
}

ind_oracle_byte :: proc(num, den: u64) -> u128 {
	return (255 * u128(num) + u128(den) / 2) / u128(den)
}

// Nearest integer to 255*num/den, halves rounding up, stated without the
// production formula: q-1/2 <= 255n/den < q+1/2 (left side vacuous at 0).
ind_byte_characterized :: proc(num, den: u64) -> bool {
	if den == 0 {return byte_round(num, den) == 0}
	q := u128(byte_round(num, den))
	lhs := u128(510) * u128(num)
	if q > 0 && lhs < (2 * q - 1) * u128(den) {return false}
	return lhs < (2 * q + 1) * u128(den)
}

ind_lcg :: proc(s: ^u64) -> u64 {
	s^ = s^ * 6364136223846793005 + 1442695040888963407
	return s^ >> 33
}

@(test)
independent_blend_oracle_exhaustive_small :: proc(t: ^testing.T) {
	for di in 1 ..= 8 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				alpha_n, _, ok := blend_bounded(d, 0, a, 0, b)
				testing.expect(t, ok && u128(alpha_n) == ind_oracle_alpha(d, a, b), "alpha oracle")
				testing.expect(t, alpha_n <= d * d, "alpha within d^2")
				testing.expect(t, over_alpha_byte(d, a, b) <= 255, "alpha byte within 255")
				// Endpoint identities (Lean full/foreground/clear-through).
				if a == d {testing.expect_value(t, alpha_n, d * d)}
				if a == 0 {testing.expect_value(t, alpha_n, b * d)}
				for ci in 0 ..= di {
					c := u64(ci)
					for ki in 0 ..= di {
						k := u64(ki)
						_, chan_n, ok2 := blend_bounded(d, c, a, k, b)
						testing.expect(t, ok2 && u128(chan_n) == ind_oracle_channel(d, c, a, k, b), "channel oracle")
						// Lean channelBound: channel <= alpha * d.
						testing.expect(t, chan_n <= alpha_n * d, "channel bounded by alpha")
						testing.expect(t, over_channel_byte(d, c, a, k, b) <= 255, "channel byte within 255")
						testing.expect(t, clear_byte(d, k, b) == u64(ind_oracle_byte(k * b, d * d)), "clear byte oracle")
						testing.expect(t, premul(k, b) <= d * b && d * b <= d * d, "premul bounds")
					}
				}
			}
		}
		// Alpha is non-decreasing in source alpha and in clear alpha.
		for a in 0 ..< di {
			for b in 0 ..= di {
				testing.expect(t, over_alpha(d, u64(a), u64(b)) <= over_alpha(d, u64(a + 1), u64(b)), "alpha monotone in a")
				testing.expect(t, over_alpha(d, u64(b), u64(a)) <= over_alpha(d, u64(b), u64(a + 1)), "alpha monotone in b")
			}
		}
	}
}

@(test)
independent_blend_oracle_sampled_wide :: proc(t: ^testing.T) {
	state := u64(0x853c49e6748fea9b)
	for _ in 0 ..< 4000 {
		d := 1 + ind_lcg(&state) % 256
		c := ind_lcg(&state) % (d + 1)
		a := ind_lcg(&state) % (d + 1)
		k := ind_lcg(&state) % (d + 1)
		b := ind_lcg(&state) % (d + 1)
		alpha_n, chan_n, ok := blend_bounded(d, c, a, k, b)
		testing.expect(t, ok, "sampled input accepted")
		testing.expect(t, u128(alpha_n) == ind_oracle_alpha(d, a, b), "sampled alpha")
		testing.expect(t, u128(chan_n) == ind_oracle_channel(d, c, a, k, b), "sampled channel")
		testing.expect(t, chan_n <= alpha_n * d, "sampled channel bound")
		testing.expect(t, u128(over_alpha_byte(d, a, b)) == ind_oracle_byte(alpha_n, d * d), "sampled alpha byte")
		testing.expect(t, u128(over_channel_byte(d, c, a, k, b)) == ind_oracle_byte(chan_n, d * d * d), "sampled channel byte")
		testing.expect(t, ind_byte_characterized(alpha_n, d * d), "alpha byte nearest, ties up")
		testing.expect(t, ind_byte_characterized(chan_n, d * d * d), "channel byte nearest, ties up")
	}
}

@(test)
byte_oracle_ties_and_bounds :: proc(t: ^testing.T) {
	for di in 1 ..= 256 {
		den := u64(di)
		testing.expect_value(t, byte_round(den, den), u64(255))
		testing.expect_value(t, byte_round(0, den), u64(0))
		// The oracle is unbounded as a function; callers keep num <= den.
		testing.expect_value(t, byte_round(2 * den, den), u64(510))
	}
	// Exact halves round up; neighbouring non-ties follow the floor form.
	testing.expect_value(t, byte_round(1, 2), u64(128)) // 127.5 -> 128
	testing.expect_value(t, byte_round(1, 6), u64(43)) // 42.5 -> 43
	testing.expect_value(t, byte_round(3, 10), u64(77)) // 76.5 -> 77
	testing.expect_value(t, byte_round(1, 4), u64(64)) // 63.75 -> 64
	testing.expect_value(t, byte_round(3, 4), u64(191)) // 191.25 -> 191
	testing.expect_value(t, byte_round(1, 3), u64(85))
	testing.expect_value(t, byte_round(2, 3), u64(170))
	testing.expect_value(t, byte_round(5, 0), u64(0)) // degenerate denominator
}

@(test)
blend_rejection_counterexamples :: proc(t: ^testing.T) {
	// Each input exceeding d on its own is rejected with zeroed outputs.
	for d in ([2]u64{4, 256}) {
		cases := [4][4]u64{
			{d + 1, 0, 0, 0}, {0, d + 1, 0, 0}, {0, 0, d + 1, 0}, {0, 0, 0, d + 1},
		}
		for cs in cases {
			alpha_n, chan_n, ok := blend_bounded(d, cs[0], cs[1], cs[2], cs[3])
			testing.expect(t, !ok && alpha_n == 0 && chan_n == 0, "input above d rejected and zeroed")
		}
		alpha_n, chan_n, ok := blend_bounded(d, d, d, d, d)
		testing.expect(t, ok && alpha_n == d * d && chan_n == d * d * d, "all-max accepted")
	}
	for d in ([3]u64{0, 257, u64(1) << 63}) {
		alpha_n, chan_n, ok := blend_bounded(d, 0, 0, 0, 0)
		testing.expect(t, !ok && alpha_n == 0 && chan_n == 0, "denominator outside 1..256 rejected")
	}
	testing.expect(t, denominator_ok(1) && denominator_ok(256), "denominator bounds accepted")
	testing.expect(t, !denominator_ok(0) && !denominator_ok(257), "denominator bounds rejected")
}

@(test)
color_admission_counterexamples :: proc(t: ^testing.T) {
	bad := [5]f32{f32(math.nan_f64()), f32(math.inf_f64(1)), f32(math.inf_f64(-1)), 1.0001, -0.0001}
	for pos in 0 ..< 4 {
		for v in bad {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, !color_valid(c), "bad component in any position rejected")
		}
		c := [4]f32{0.5, 0.5, 0.5, 0.5}
		c[pos] = -0.0
		testing.expect(t, color_valid(c), "signed zero accepted in any position")
	}
	testing.expect(t, color_valid({1, 1, 1, 1}), "all one")
	testing.expect(t, color_valid({0.99999, 0.00001, 0, 1}), "just inside")
}

@(test)
resolve_precedence_counterexamples :: proc(t: ^testing.T) {
	// Solid ignores reduced transparency and material support entirely.
	got := resolve({.Opaque, true}, true, false)
	testing.expect(t, got.surface == .Opaque && got.fallback == .None && got.transparent_titlebar, "solid unaffected")
	// Reduced transparency wins over unsupported material (first match).
	got = resolve({.Blurred, true}, true, false)
	testing.expect(t, got.surface == .Opaque && got.fallback == .Reduced_Transparency && !got.transparent_titlebar, "reduced precedence over unsupported")
	// Transparent never consults material support.
	got = resolve({.Transparent, true}, false, false)
	testing.expect(t, got.surface == .Transparent && got.fallback == .None && got.transparent_titlebar, "transparent ignores support")
	// Chrome is exactly wanted-and-no-fallback, over the full cross product.
	for wanted in ([2]bool{false, true}) {
		for fb in Backdrop_Fallback {
			testing.expect_value(t, chrome(wanted, fb), wanted && fb == .None)
		}
	}
}

@(test)
refresh_counterexamples :: proc(t: ^testing.T) {
	// An unpublished (invalid) candidate stays invalid through refresh.
	unpub := Appearance{valid = false, surface = .Blurred, transparent_titlebar = true}
	down := refresh(unpub, true)
	testing.expect(t, !down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "invalid candidate stays invalid")
	testing.expect(t, refresh(unpub, false) == unpub, "invalid candidate unchanged when not reduced")
	// A solid fallback keeps its original reason; refresh does not rewrite it.
	solid_fb := Appearance{valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Unsupported_Material}
	testing.expect(t, refresh(solid_fb, true) == solid_fb, "solid fallback reason preserved")
	solid_chrome := Appearance{valid = true, surface = .Opaque, transparent_titlebar = true}
	testing.expect(t, refresh(solid_chrome, true) == solid_chrome, "solid chrome preserved")
	// Idempotence (Lean sticky) over every surface and validity, both settings.
	for surf in Surface {
		for valid in ([2]bool{false, true}) {
			p := Appearance{valid = valid, surface = surf, transparent_titlebar = true}
			once := refresh(p, true)
			testing.expect(t, refresh(once, true) == once, "sticky under repeat")
			testing.expect(t, refresh(once, false) == once, "sticky after clearing")
		}
	}
}

@(test)
snapshot_gate_counterexamples :: proc(t: ^testing.T) {
	cand := resolve({.Blurred, true}, false, true)
	for held in ([5]int{-1, 0, 6, 8, 100}) {
		got, ok := snapshot(cand, held, true)
		testing.expect(t, !ok && got == Appearance{}, "wrong held count never publishes")
	}
	// A longer prefix from another plan is not this candidate's plan.
	_, ok := snapshot(resolve({.Transparent, true}, false, true), 7, true)
	testing.expect(t, !ok, "transparent candidate rejects blurred length")
	_, ok = snapshot(resolve({.Opaque, true}, false, true), 5, true)
	testing.expect(t, !ok, "opaque candidate rejects transparent length")
	// The gate inspects only held count and delegates completion (Lean
	// snapshot over any pair), even for a candidate not yet marked valid.
	invalid_cand := Appearance{valid = false, surface = .Blurred, transparent_titlebar = true}
	got, ok2 := snapshot(invalid_cand, 7, true)
	testing.expect(t, ok2 && got == invalid_cand, "gate publishes the candidate as-is")
	// published() agrees with snapshot over the whole grid.
	for surf in Surface {
		c := Appearance{valid = true, surface = surf}
		for held in -1 ..= 9 {
			for del in ([2]bool{false, true}) {
				_, sok := snapshot(c, held, del)
				testing.expect_value(t, published(c, held, del), sok)
			}
		}
	}
}

@(test)
visibility_unseeded_counterexamples :: proc(t: ^testing.T) {
	// Unseeded, the previous bit is meaningless: only `now` decides.
	testing.expect_value(t, visibility_transition(false, true, true), .Rising)
	testing.expect_value(t, visibility_transition(false, true, false), .None)
	testing.expect_value(t, visibility_transition(false, false, true), .Rising)
	testing.expect_value(t, visibility_transition(false, false, false), .None)
}

@(test)
ownership_prefix_unwind_and_reuse :: proc(t: ^testing.T) {
	// Numeric token values are the Quint encoding (window 1 .. content 7).
	numeric := [3][]int{{1, 2, 7}, {1, 2, 3, 6, 7}, {1, 2, 3, 4, 5, 6, 7}}
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	for si in 0 ..< 3 {
		surf := surfs[si]
		count := setup_count(surf)
		testing.expect_value(t, count, len(numeric[si]))
		for i in 0 ..< count {
			tok, ok := setup_token(surf, i)
			testing.expect(t, ok && int(tok) == numeric[si][i], "numeric token order")
		}
		// Every prefix unwinds deep-first, each token exactly once
		// (Lean balanced/onceOnly), and a second unwind emits nothing
		// (repeatClose). Prefixes longer than the plan clamp to the plan.
		for n in 0 ..= count + 1 {
			take := min(n, count)
			stack: [7]Token
			depth := 0
			for i in 0 ..< take {
				tok, ok := setup_token(surf, i)
				testing.expect(t, ok, "prefix token present")
				for j in 0 ..< depth {
					testing.expect(t, stack[j] != tok, "no duplicate token in prefix")
				}
				stack[depth] = tok
				depth += 1
			}
			for d := depth; d >= 1; d -= 1 {
				rt, rok := release_token(surf, d)
				testing.expect(t, rok && rt == stack[d - 1], "release pops deepest first")
			}
			_, rok := release_token(surf, 0)
			testing.expect(t, !rok, "second unwind at depth 0 emits nothing")
			_, rok = release_token(surf, -2)
			testing.expect(t, !rok, "negative depth emits nothing")
			_, rok = release_token(surf, count + 1)
			testing.expect(t, !rok, "past-plan release emits nothing")
			// Reuse (Lean reuse): the next surface's full plan acquires
			// cleanly onto the emptied stack.
			next := surfs[(si + 1) % 3]
			for i in 0 ..< setup_count(next) {
				tok, ok := setup_token(next, i)
				testing.expect(t, ok && tok == Token(numeric[(si + 1) % 3][i]), "reused plan tokens")
			}
		}
	}
}

@(test)
quint_open_encoding_replay :: proc(t: ^testing.T) {
	// Transcribed from appearance.qnt: open arg k decodes as
	// r=k%3, red=(k/3)%2, cap=(k/6)%2, title=k/12; the reason is
	// 1 when a non-solid request meets reduced transparency, else 2
	// when a blurred request lacks support, else 0; plan/mode are the
	// request surface when reason==0 and solid otherwise.
	for k in 0 ..= 23 {
		r := k % 3
		red := (k / 3) % 2
		cap := (k / 6) % 2
		title := k / 12
		why := 0
		if r != 0 && red == 1 {
			why = 1
		} else if r == 2 && cap == 0 {
			why = 2
		}
		m := r if why == 0 else 0
		cand := resolve({Surface(r), title == 1}, red == 1, cap == 1)
		testing.expect(t, cand.valid, "candidate valid")
		testing.expect_value(t, cand.surface, Surface(m))
		testing.expect_value(t, int(cand.fallback), why)
		testing.expect_value(t, cand.transparent_titlebar, why == 0 && title == 1)
		// Quint total/token: total is 3/5/7; the 1-based token is 7 at
		// the last position, 6 at position 4 of the transparent plan,
		// and the position itself otherwise. Take fx follows setup
		// order; drop fx is 10+token in reverse order.
		total := 7
		if m == 0 {total = 3} else if m == 1 {total = 5}
		testing.expect_value(t, setup_count(Surface(m)), total)
		surf := Surface(m)
		quint_token :: proc(m, pos, total: int) -> int {
			if pos == total {return 7}
			if m == 1 && pos == 4 {return 6}
			return pos
		}
		for i1 in 1 ..= total {
			tok, ok := setup_token(surf, i1 - 1)
			testing.expect(t, ok && int(tok) == quint_token(m, i1, total), "quint token encoding")
			rt, rok := release_token(surf, total - i1 + 1)
			testing.expect(t, rok && int(rt) == quint_token(m, total - i1 + 1, total), "quint drop token encoding")
		}
	}
}
