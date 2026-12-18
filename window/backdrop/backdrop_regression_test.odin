#+test
package backdrop

// Regression and remaining-gap tests from the test step. The d=16 case
// is the exact failure in the latest verify log: the earlier identity
// test stored sampled values in a fixed 8-slot array and overflowed
// at d=16 (17 values). These loops iterate the range directly, so no
// fixed-size sample storage can truncate or overflow them. Oracles are
// the independent u128 forms and the brute-force nearest search from
// the sibling test files.

import "core:testing"

@(test)
regression_transparent_opaque_identities_d16_exhaustive :: proc(t: ^testing.T) {
	// Every d up to 20, every (c, k, b) in 0..=d, iterated directly.
	for di in 1 ..= 20 {
		d := u64(di)
		for ci in 0 ..= di {
			c := u64(ci)
			for ki in 0 ..= di {
				k := u64(ki)
				for bi in 0 ..= di {
					b := u64(bi)
					want_clear := clear_byte(d, k, b)
					got_clear := over_channel_byte(d, c, 0, k, b)
					if d % 2 == 0 {
						testing.expect_value(t, got_clear, want_clear)
					} else {
						diff := got_clear - want_clear if got_clear >= want_clear else want_clear - got_clear
						testing.expect(t, diff <= 1, "transparent source within one code of clear (odd d)")
					}
					testing.expect_value(t, over_alpha_byte(d, 0, b), u64(ind_oracle_byte(b * d, d * d)))
					testing.expect_value(t, over_alpha_byte(d, d, b), u64(255))
					// An opaque source's channel byte is the nearest
					// integer to 255*c/d, independent of (k, b); checked
					// against the brute-force search, not the production
					// formula.
					testing.expect_value(t, over_channel_byte(d, c, d, k, b), cx_brute_byte(c * d * d, d * d * d))
				}
			}
		}
	}
	// The sampled wide denominators keep the same identities at the
	// extremes of the domain without any fixed-size table.
	for d in ([4]u64{100, 200, 255, 256}) {
		for c in ([5]u64{0, 1, d / 2, d - 1, d}) {
			for k in ([3]u64{0, d / 3, d}) {
				for b in ([3]u64{0, d / 2, d}) {
					testing.expect_value(t, over_alpha_byte(d, d, b), u64(255))
					testing.expect_value(t, over_channel_byte(d, c, d, k, b), cx_brute_byte(c * d * d, d * d * d))
					testing.expect_value(t, over_alpha_byte(d, 0, b), u64(ind_oracle_byte(b * d, d * d)))
				}
			}
		}
	}
}

@(test)
regression_premul_clear_d255_exhaustive :: proc(t: ^testing.T) {
	// d=256 is covered exhaustively elsewhere; 255 is the largest odd
	// denominator and exercises the odd rounding term at full range.
	d := u64(255)
	for bi in 0 ..= 255 {
		b := u64(bi)
		prev := u64(0)
		for ki in 0 ..= 255 {
			k := u64(ki)
			testing.expect_value(t, u128(premul(k, b)), u128(k) * u128(b))
			testing.expect(t, premul(k, b) <= d * b, "premul within clear alpha at d=255")
			cb := clear_byte(d, k, b)
			testing.expect_value(t, cb, u64(ind_oracle_byte(k * b, d * d)))
			testing.expect(t, ind_byte_characterized(k * b, d * d), "clear byte is nearest, ties up, at d=255")
			testing.expect(t, cb >= prev, "clear byte monotone in k at d=255")
			prev = cb
		}
	}
	for v in 0 ..= 255 {
		x := u64(v)
		testing.expect_value(t, clear_byte(d, x, d), cx_brute_byte(x * d, d * d))
		testing.expect_value(t, clear_byte(d, d, x), cx_brute_byte(d * x, d * d))
	}
}

@(test)
regression_channel_monotone_in_b_and_endpoints :: proc(t: ^testing.T) {
	for di in 1 ..= 12 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for ci in 0 ..= di {
				c := u64(ci)
				for ki in 0 ..= di {
					k := u64(ki)
					// Channel is non-decreasing in the clear alpha b
					// (coefficient (d-a)*k >= 0 for every input).
					prev := u64(0)
					for bi in 0 ..= di {
						b := u64(bi)
						chan_n := over_channel(d, c, a, k, b)
						testing.expect(t, chan_n >= prev, "channel monotone in clear alpha b")
						prev = chan_n
					}
					// Endpoint reductions, exact at the numerator level.
					if a == d {
						testing.expect_value(t, over_channel(d, c, a, k, 0), c * d * d)
						testing.expect_value(t, over_channel(d, c, a, k, d), c * d * d)
					}
					if a == 0 {
						testing.expect_value(t, over_channel(d, c, a, k, d), k * d * d)
					}
					if c == 0 && k == 0 {
						testing.expect_value(t, over_channel(d, c, a, k, d), u64(0))
					}
				}
			}
		}
	}
}

@(test)
regression_byte_above_range_large_denominators :: proc(t: ^testing.T) {
	// Above the byte range the production oracle is unbounded; the
	// brute-force nearest search and the characterization must agree
	// with it at the largest blend denominators too.
	for d in ([3]u64{200, 255, 256}) {
		for den in ([2]u64{d * d, d * d * d}) {
			for num in ([4]u64{den + 1, den + den / 2, 2 * den - 1, 2 * den}) {
				testing.expect_value(t, byte_round(num, den), cx_brute_byte(num, den))
				testing.expect(t, ind_byte_characterized(num, den), "above-range byte is nearest, ties up")
			}
		}
	}
}

@(test)
regression_token_values_and_far_out_of_range :: proc(t: ^testing.T) {
	// Token enum values are the Quint numbering, each used once.
	testing.expect_value(t, int(Token.Window), 1)
	testing.expect_value(t, int(Token.Metal), 2)
	testing.expect_value(t, int(Token.Root), 3)
	testing.expect_value(t, int(Token.Effect), 4)
	testing.expect_value(t, int(Token.Effect_Parent), 5)
	testing.expect_value(t, int(Token.Metal_Parent), 6)
	testing.expect_value(t, int(Token.Content), 7)
	// Far out-of-range indices never yield a token, on any plan.
	for surf in Surface {
		for i in ([3]int{-100, setup_count(surf) + 100, 1 << 30}) {
			_, ok := setup_token(surf, i)
			testing.expect(t, !ok, "far setup index rejected")
		}
		for depth in ([3]int{-100, 0, setup_count(surf) + 100}) {
			_, ok := release_token(surf, depth)
			testing.expect(t, !ok, "far release depth rejected")
		}
	}
	// Unknown surfaces yield no token at any plan position.
	for i in 0 ..< 7 {
		_, ok := setup_token(Surface(3), i)
		testing.expect(t, !ok, "unknown surface has no setup token")
		_, ok = release_token(Surface(3), i + 1)
		testing.expect(t, !ok, "unknown surface has no release token")
	}
}

@(test)
regression_resolve_unknown_surface_first_match :: proc(t: ^testing.T) {
	// The session rejects unknown surface codes in config_valid before
	// acquisition, so resolve() is never reached with one there. This
	// pins the portable first-match behaviour itself: reduced wins
	// first; otherwise a non-blurred unknown code falls through with
	// its surface preserved and chrome following the fallback.
	code := Surface(9)
	down := resolve({code, true}, true, true)
	testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "unknown surface reduced first-match")
	fell := resolve({code, true}, false, false)
	testing.expect(t, fell.valid && fell.surface == code && fell.fallback == .None && fell.transparent_titlebar, "unknown surface falls through")
	s, fb := resolve_surface(code, false, false)
	testing.expect(t, s == .Opaque && fb == .Unsupported_Material, "resolve_surface defensive default differs by design")
}
