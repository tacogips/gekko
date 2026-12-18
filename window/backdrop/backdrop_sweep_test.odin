#+test
package backdrop

// Sweep tests from the test step: exhaustive tables where earlier
// suites sampled single codes, extreme rejected inputs (zero byte
// denominators with huge numerators, maximum-u64 blend inputs, the
// largest finite f32 colours), byte-level channel monotonicity in
// both channels, and nearest-integer characterisation of composed
// double blends. Oracles are the u128 forms in
// backdrop_independent_test.odin.

import "core:testing"

@(test)
sweep_denominator_table_and_token_indices :: proc(t: ^testing.T) {
	// denominator_ok is exactly 1 <= d <= 256 over a wide sweep,
	// including values far above the bound.
	for di in 0 ..= 600 {
		testing.expect_value(t, denominator_ok(u64(di)), di >= 1 && di <= 256)
	}
	for d in ([3]u64{u64(1) << 63, 0xffffffffffffffff, 257}) {
		testing.expect(t, !denominator_ok(d), "huge denominator rejected")
	}
	// setup_token/release_token accept exactly the in-plan indices
	// for every valid surface, on both sides of both ends.
	numeric := [3][]int{{1, 2, 7}, {1, 2, 3, 6, 7}, {1, 2, 3, 4, 5, 6, 7}}
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	for si in 0 ..< 3 {
		surf := surfs[si]
		count := setup_count(surf)
		for i in -5 ..= 12 {
			tok, ok := setup_token(surf, i)
			testing.expect_value(t, ok, i >= 0 && i < count)
			if ok {testing.expect_value(t, int(tok), numeric[si][i])}
		}
		for depth in -5 ..= 12 {
			tok, ok := release_token(surf, depth)
			testing.expect_value(t, ok, depth >= 1 && depth <= count)
			if ok {testing.expect_value(t, int(tok), numeric[si][depth - 1])}
		}
	}
	// Unknown surfaces: the defensive count is 3, yet no token is
	// ever handed out at any index, positive or negative.
	for code_i in 3 ..= 255 {
		code := Surface(u8(code_i))
		testing.expect_value(t, setup_count(code), 3)
		for i in -2 ..= 8 {
			_, ok := setup_token(code, i)
			testing.expect(t, !ok, "unknown surface has no setup token")
			_, rok := release_token(code, i)
			testing.expect(t, !rok, "unknown surface has no release token")
		}
	}
}

@(test)
sweep_unknown_surface_decisions_exhaustive :: proc(t: ^testing.T) {
	// First-match resolve for an unknown code, transcribed: reduced
	// transparency downgrades to solid, otherwise the unknown surface
	// is carried through with no fallback and the requested titlebar.
	bools := [2]bool{false, true}
	for code_i in 3 ..= 255 {
		code := Surface(u8(code_i))
		for red in bools {
			for sup in bools {
				for title in bools {
					got := resolve({code, title}, red, sup)
					testing.expect(t, got.valid, "unknown resolve stays valid")
					if red {
						testing.expect_value(t, got, Appearance{valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency})
					} else {
						testing.expect(t, got.surface == code && got.fallback == .None && got.transparent_titlebar == title, "unknown surface carried through")
					}
				}
			}
		}
		// Refresh: reduced downgrades every unknown code; not
		// reduced is the identity. Validity is preserved either way.
		cand := Appearance{valid = true, surface = code, transparent_titlebar = true, fallback = .Unsupported_Material}
		testing.expect_value(t, refresh(cand, false), cand)
		down := refresh(cand, true)
		testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "unknown surface downgrades")
		// The publication gate for an unknown surface accepts only
		// the defensive count 3 with delegates complete.
		for held in ([8]int{-1, 0, 2, 3, 4, 5, 7, 100}) {
			got, ok := snapshot(cand, held, true)
			testing.expect_value(t, ok, held == 3)
			if ok {testing.expect_value(t, got, cand)}
			_, ok2 := snapshot(cand, held, false)
			testing.expect(t, !ok2, "incomplete delegates never publishes")
		}
	}
	// Every unknown fallback code suppresses chrome.
	for fb_i in 3 ..= 255 {
		fb := Backdrop_Fallback(u8(fb_i))
		testing.expect(t, !chrome(true, fb) && !chrome(false, fb), "unknown fallback suppresses chrome")
	}
	testing.expect(t, chrome(true, .None), "no fallback keeps wanted chrome")
}

@(test)
sweep_byte_zero_denominator_and_huge_inputs :: proc(t: ^testing.T) {
	// A zero denominator yields 0 before any multiplication, even
	// for the largest numerator.
	for num in ([5]u64{0, 1, 255, u64(1) << 63, 0xffffffffffffffff}) {
		testing.expect_value(t, byte_round(num, 0), u64(0))
	}
	// Denominator 1 exposes the raw scaling without overflow for
	// numerators up to 2^56.
	for num in ([8]u64{0, 1, 2, 3, 255, 256, 65535, 0x0100000000000000}) {
		testing.expect_value(t, byte_round(num, 1), 255 * num)
	}
	// A single maximum-u64 blend input is rejected with zeroed
	// outputs in every position; a maximum denominator is too.
	maxu := u64(0xffffffffffffffff)
	for pos in 0 ..< 4 {
		vals := [4]u64{0, 0, 0, 0}
		vals[pos] = maxu
		alpha_n, chan_n, ok := blend_bounded(256, vals[0], vals[1], vals[2], vals[3])
		testing.expect(t, !ok && alpha_n == 0 && chan_n == 0, "maximum input rejected and zeroed")
	}
	alpha_n, chan_n, ok := blend_bounded(maxu, 0, 0, 0, 0)
	testing.expect(t, !ok && alpha_n == 0 && chan_n == 0, "maximum denominator rejected and zeroed")
	// The largest finite f32 values (both signs) are outside [0,1]
	// in every component position.
	extremes := [2]f32{transmute(f32)u32(0x7f7fffff), transmute(f32)u32(0xff7fffff)}
	for pos in 0 ..< 4 {
		for v in extremes {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, !color_valid(c), "largest finite f32 rejected in any position")
		}
	}
}

@(test)
sweep_channel_byte_monotone_in_channels :: proc(t: ^testing.T) {
	// At the byte level the channel is non-decreasing in the source
	// channel c and in the clear channel k (the numerator steps are
	// covered in the gap suite; the rounded byte is pinned here).
	for di in 1 ..= 12 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				for ki in 0 ..= di {
					k := u64(ki)
					for ci in 0 ..< di {
						c := u64(ci)
						testing.expect(t, over_channel_byte(d, c, a, k, b) <= over_channel_byte(d, c + 1, a, k, b), "channel byte monotone in source channel")
					}
				}
				for ci in 0 ..= di {
					c := u64(ci)
					for ki in 0 ..< di {
						k := u64(ki)
						testing.expect(t, over_channel_byte(d, c, a, k, b) <= over_channel_byte(d, c, a, k + 1, b), "channel byte monotone in clear channel")
					}
				}
			}
		}
	}
}

@(test)
sweep_double_blend_byte_characterization :: proc(t: ^testing.T) {
	// The audit suite pins double-blend associativity at the
	// numerator level; here the composed bytes (alpha over d^3,
	// premultiplied channel over d^4) satisfy the nearest-integer
	// characterisation and channel byte <= alpha byte.
	for di in 1 ..= 6 {
		d := u64(di)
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
								a2n := over_alpha(d, a2, b)
								c2n := over_channel(d, c2, a2, k, b)
								a12 := over_alpha(d, a1, a2)
								lhs_a := a1 * d * d + (d - a1) * a2n
								lhs_c := c1 * a1 * d * d + (d - a1) * c2n
								rhs_a := a12 * d + (d * d - a12) * b
								testing.expect_value(t, lhs_a, rhs_a)
								testing.expect(t, ind_byte_characterized(lhs_a, d * d * d), "composed alpha byte nearest, ties up")
								testing.expect(t, ind_byte_characterized(lhs_c, d * d * d * d), "composed channel byte nearest, ties up")
								testing.expect(t, byte_round(lhs_c, d * d * d * d) <= byte_round(lhs_a, d * d * d), "composed channel byte within alpha byte")
							}
						}
					}
				}
			}
		}
	}
}
