#+test
package backdrop

// Counterexample and boundary tests added after the first verify failure.
// The byte oracle here is a brute-force nearest-integer search (ties to
// the larger quotient), not the production floor((255n + D/2)/D) form;
// alpha/channel oracles reuse the rearranged u128 forms from
// backdrop_independent_test.odin.

import "core:testing"

cx_brute_byte :: proc(num, den: u64) -> u64 {
	best_q := u64(0)
	best_d := i128(255) * i128(num)
	for q in 1 ..= 510 {
		diff := i128(255) * i128(num) - i128(q) * i128(den)
		dist := diff if diff >= 0 else -diff
		if dist <= best_d { // equal distance: the larger quotient wins ties
			best_d = dist
			best_q = u64(q)
		}
	}
	return best_q
}

@(test)
brute_nearest_byte_oracle_exhaustive :: proc(t: ^testing.T) {
	for den_i in 1 ..= 256 {
		den := u64(den_i)
		for num_i in 0 ..= den_i {
			testing.expect_value(t, byte_round(u64(num_i), den), cx_brute_byte(u64(num_i), den))
		}
	}
	// Above the byte range the oracle is still the nearest integer.
	for den_i in 1 ..= 32 {
		den := u64(den_i)
		for num_i in den_i ..= 2 * den_i {
			testing.expect_value(t, byte_round(u64(num_i), den), cx_brute_byte(u64(num_i), den))
		}
	}
	// The largest blend denominators: d^2 and d^3 at the top of the domain.
	for d in ([3]u64{200, 255, 256}) {
		for den in ([2]u64{d * d, d * d * d}) {
			for num in ([5]u64{0, 1, den / 2, den - 1, den}) {
				testing.expect_value(t, byte_round(num, den), cx_brute_byte(num, den))
			}
		}
	}
}

@(test)
max_denominator_alpha_exhaustive :: proc(t: ^testing.T) {
	d := u64(256)
	// Every (a, b) at d = 256: alpha matches the oracle, stays within
	// d^2, and is non-decreasing in each argument.
	for bi in 0 ..= 256 {
		b := u64(bi)
		prev := u64(0)
		for ai in 0 ..= 256 {
			a := u64(ai)
			alpha_n, _, ok := blend_bounded(d, 0, a, 0, b)
			testing.expect(t, ok && u128(alpha_n) == ind_oracle_alpha(d, a, b), "max-domain alpha oracle")
			testing.expect(t, alpha_n <= d * d && alpha_n >= prev, "alpha bounded and monotone in a")
			prev = alpha_n
			testing.expect_value(t, over_alpha_byte(d, a, b), u64(ind_oracle_byte(alpha_n, d * d)))
		}
	}
	for ai in 0 ..= 256 {
		a := u64(ai)
		prev := u64(0)
		for bi in 0 ..= 256 {
			b := u64(bi)
			alpha_n, _, ok := blend_bounded(d, 0, a, 0, b)
			testing.expect(t, ok && alpha_n >= prev, "alpha monotone in b")
			prev = alpha_n
		}
	}
	// Channel extremes over a coarse (a, b) grid at the max denominator.
	vals := [9]u64{0, 1, 32, 64, 128, 192, 254, 255, 256}
	ext := [4]u64{0, 1, 255, 256}
	for a in vals {
		for b in vals {
			alpha_n, _, _ := blend_bounded(d, 0, a, 0, b)
			for c in ext {
				for k in ext {
					_, chan_n, ok := blend_bounded(d, c, a, k, b)
					testing.expect(t, ok && u128(chan_n) == ind_oracle_channel(d, c, a, k, b), "max-domain channel oracle")
					testing.expect(t, chan_n <= alpha_n * d, "channel bounded by alpha at d=256")
					testing.expect_value(t, over_channel_byte(d, c, a, k, b), u64(ind_oracle_byte(chan_n, d * d * d)))
				}
			}
		}
	}
}

@(test)
premul_clear_exhaustive_bounds :: proc(t: ^testing.T) {
	d := u64(256)
	for bi in 0 ..= 256 {
		b := u64(bi)
		prev := u64(0)
		for ki in 0 ..= 256 {
			k := u64(ki)
			testing.expect_value(t, u128(premul(k, b)), u128(k) * u128(b))
			testing.expect(t, premul(k, b) <= d * b, "premul within clear alpha")
			cb := clear_byte(d, k, b)
			testing.expect_value(t, cb, u64(ind_oracle_byte(k * b, d * d)))
			testing.expect(t, cb >= prev, "clear byte monotone in k")
			prev = cb
		}
	}
	// A fully opaque clear channel or alpha reduces to the 1-D byte.
	for v in 0 ..= 256 {
		x := u64(v)
		testing.expect_value(t, clear_byte(d, x, d), byte_round(x, d))
		testing.expect_value(t, clear_byte(d, d, x), byte_round(x, d))
	}
}

@(test)
transparent_and_opaque_source_identities :: proc(t: ^testing.T) {
	// A transparent source leaves the clear showing through: its channel
	// byte equals the clear byte exactly for even d (the scaled rounding
	// term is exact) and within one code for odd d. An opaque source
	// byte is independent of the destination (k, b) and alpha is 255.
	for d in ([8]u64{1, 2, 3, 7, 16, 100, 255, 256}) {
		vals: [8]u64
		nv := 0
		if d <= 7 {
			for v in 0 ..= int(d) {
				vals[nv] = u64(v)
				nv += 1
			}
		} else {
			vals = {0, 1, d / 2, d - 1, d, 0, 0, 0}
			nv = 5
		}
		for ci in 0 ..< nv {
			c := vals[ci]
			for ki in 0 ..< nv {
				k := vals[ki]
				for bi in 0 ..< nv {
					b := vals[bi]
					want := clear_byte(d, k, b)
					got := over_channel_byte(d, c, 0, k, b)
					if d % 2 == 0 {
						testing.expect_value(t, got, want)
					} else {
						diff := got - want if got >= want else want - got
						testing.expect(t, diff <= 1, "transparent source within one code of clear")
					}
					testing.expect_value(t, over_alpha_byte(d, 0, b), u64(ind_oracle_byte(b * d, d * d)))
					testing.expect_value(t, over_alpha_byte(d, d, b), u64(255))
					testing.expect_value(t, over_channel_byte(d, c, d, k, b), over_channel_byte(d, c, d, 0, 0))
				}
			}
		}
	}
}

@(test)
color_boundary_bit_patterns :: proc(t: ^testing.T) {
	above_one := transmute(f32)u32(0x3f800001)
	below_one := transmute(f32)u32(0x3f7fffff)
	min_subnormal := transmute(f32)u32(0x00000001)
	neg_subnormal := transmute(f32)u32(0x80000001)
	neg_nan := transmute(f32)u32(0xffc00000)
	nan_payload := transmute(f32)u32(0x7fc00001)
	for pos in 0 ..< 4 {
		for v in ([4]f32{above_one, neg_subnormal, neg_nan, nan_payload}) {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, !color_valid(c), "boundary bit pattern rejected in any position")
		}
		for v in ([2]f32{below_one, min_subnormal}) {
			c := [4]f32{0.5, 0.5, 0.5, 0.5}
			c[pos] = v
			testing.expect(t, color_valid(c), "largest below-one and least subnormal accepted")
		}
	}
}

@(test)
invalid_surface_defaults_and_appearance_same :: proc(t: ^testing.T) {
	// Every unknown code is invalid, resolves solid/unsupported at the
	// surface level, and uses the defensive three-token default plan.
	// The session layer rejects these codes before resolution
	// (config_valid), so this pins only the portable defaults.
	for code_i in 3 ..= 255 {
		code := Surface(u8(code_i))
		testing.expect(t, !surface_valid(code), "unknown surface code invalid")
		for red in ([2]bool{false, true}) {
			for sup in ([2]bool{false, true}) {
				s, fb := resolve_surface(code, red, sup)
				testing.expect(t, s == .Opaque && fb == .Unsupported_Material, "unknown surface resolves solid/unsupported")
			}
		}
	}
	testing.expect_value(t, setup_count(Surface(3)), 3)
	_, ok := setup_token(Surface(3), 0)
	testing.expect(t, !ok, "no setup token for unknown surface")
	_, ok = release_token(Surface(3), 1)
	testing.expect(t, !ok, "no release token for unknown surface")
	// The snapshot gate is surface-agnostic (Lean snapshot over any
	// pair): an unknown-surface candidate gated at the default count.
	_, ok = snapshot({valid = true, surface = Surface(3)}, 3, true)
	testing.expect(t, ok, "gate publishes at the default count")
	_, ok = snapshot({valid = true, surface = Surface(3)}, 7, true)
	testing.expect(t, !ok, "gate rejects other counts for unknown surface")
	// appearance_same flips on every single field.
	base := Appearance{valid = true, surface = .Blurred, transparent_titlebar = true, fallback = .None}
	testing.expect(t, appearance_same(base, base), "identical appearances same")
	testing.expect(t, appearance_same({}, {}), "zero appearances same")
	for flipped in ([4]Appearance{
		{valid = false, surface = .Blurred, transparent_titlebar = true},
		{valid = true, surface = .Transparent, transparent_titlebar = true},
		{valid = true, surface = .Blurred, transparent_titlebar = false},
		{valid = true, surface = .Blurred, transparent_titlebar = true, fallback = .Reduced_Transparency},
	}) {
		testing.expect(t, !appearance_same(base, flipped), "single-field flip differs")
	}
}

@(test)
quint_directed_open_scenarios :: proc(t: ^testing.T) {
	// The five directed Quint runs, decoded from their open arguments:
	// effectFailure/attachment/nativetest start at blurred plans,
	// denied starts resolve to solid fallbacks, trackingFailure starts
	// transparent. Drop effects are 10 + token in reverse take order.
	ks := [6]int{20, 8, 14, 17, 1, 0}
	surfs := [6]Surface{.Blurred, .Blurred, .Opaque, .Opaque, .Transparent, .Opaque}
	fbs := [6]Backdrop_Fallback{.None, .None, .Unsupported_Material, .Reduced_Transparency, .None, .None}
	titles := [6]bool{true, false, false, false, false, false}
	totals := [6]int{7, 7, 3, 3, 5, 3}
	for i in 0 ..< 6 {
		k := ks[i]
		r := k % 3
		red := (k / 3) % 2
		cap := (k / 6) % 2
		title := k / 12
		cand := resolve({Surface(r), title == 1}, red == 1, cap == 1)
		testing.expect_value(t, cand.surface, surfs[i])
		testing.expect_value(t, cand.fallback, fbs[i])
		testing.expect_value(t, cand.transparent_titlebar, titles[i])
		testing.expect_value(t, setup_count(cand.surface), totals[i])
	}
	// effectFailureTest: blurred prefix of 3 drops token 3 first (fx 13).
	rt, rok := release_token(.Blurred, 3)
	testing.expect(t, rok && int(rt) == 3, "effect failure first drop is token 3")
	// attachmentFailureTest: blurred prefix of 6 drops 6 (fx 16), then 5 (fx 15).
	rt, rok = release_token(.Blurred, 6)
	testing.expect(t, rok && int(rt) == 6, "attachment failure first drop is token 6")
	rt, rok = release_token(.Blurred, 5)
	testing.expect(t, rok && int(rt) == 5, "attachment failure second drop is token 5")
	// nativeTest reduce: the candidate goes solid but the ownership
	// plan stays the blurred plan until the next open.
	down := refresh(resolve({.Blurred, true}, false, true), true)
	testing.expect_value(t, down.surface, Surface.Opaque)
	testing.expect_value(t, setup_count(.Blurred), 7)
}
