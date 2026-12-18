#+test
package backdrop

// Sixth-round independent tests from the test step.
//
// - `verify6_affine_steps_at_max_denominators`: the exact finite
//   differences of verify5, but at d in {255, 256} on boundary
//   values — the region where the u64 intermediates are largest.
//   Earlier step suites stop at d <= 20 and the wide suites check
//   values, not steps, at the top of the domain.
// - `verify6_color_all_components_same_pattern`: every component
//   carrying the same f32 bit pattern at once (earlier suites vary
//   one or two positions against valid others).
// - `verify6_refresh_invalid_fallback_codes`: refresh over every
//   unknown Backdrop_Fallback code (3..255) — opaque candidates are
//   bit-identical under both settings, transmitting candidates are
//   overwritten to the reduced fallback exactly when reduced, with
//   validity preserved either way.
// - `verify6_channel_extreme_corners_exhaustive_alpha_clear`: all
//   (a, b) at d = 256 for the four extreme (c, k) corners, against
//   the u128 oracles and the byte characterisation (the earlier
//   max-denominator suite uses a coarse (a, b) grid for channels).

import "core:testing"

@(test)
verify6_affine_steps_at_max_denominators :: proc(t: ^testing.T) {
	for d in ([2]u64{255, 256}) {
		vals := [4]u64{0, 1, d - 1, d}
		for a in vals {
			for b in vals {
				if a < d {
					testing.expect_value(t, over_alpha(d, a + 1, b) - over_alpha(d, a, b), d - b)
				}
				if b < d {
					testing.expect_value(t, over_alpha(d, a, b + 1) - over_alpha(d, a, b), d - a)
				}
				for k in vals {
					if b < d {
						testing.expect_value(t, premul(k, b + 1) - premul(k, b), k)
					}
					for c in vals {
						if c < d {
							testing.expect_value(t, over_channel(d, c + 1, a, k, b) - over_channel(d, c, a, k, b), a * d)
						}
						if k < d {
							testing.expect_value(t, over_channel(d, c, a, k + 1, b) - over_channel(d, c, a, k, b), b * (d - a))
						}
						if b < d {
							testing.expect_value(t, over_channel(d, c, a, k, b + 1) - over_channel(d, c, a, k, b), k * (d - a))
						}
					}
				}
			}
		}
	}
}

@(test)
verify6_color_all_components_same_pattern :: proc(t: ^testing.T) {
	patterns := [17]u32{
		0x00000000, // +0
		0x80000000, // -0
		0x3f800000, // 1
		0x3f7fffff, // largest below one
		0x00800000, // smallest normal
		0x007fffff, // largest subnormal
		0x00000001, // smallest subnormal
		0x3f800001, // just above one
		0xbf800000, // -1
		0x80000001, // negative smallest subnormal
		0x80800000, // negative smallest normal
		0x7f800000, // +infinity
		0xff800000, // -infinity
		0x7fc00000, // quiet NaN
		0xffc00000, // negative quiet NaN
		0x7f800001, // signaling NaN payload
		0x7f7fffff, // largest finite
	}
	admitted := [17]bool{
		true, true, true, true, true, true, true,
		false, false, false, false, false, false, false, false, false, false,
	}
	for pi in 0 ..< len(patterns) {
		v := transmute(f32)patterns[pi]
		c := [4]f32{v, v, v, v}
		testing.expect_value(t, color_valid(c), admitted[pi])
	}
}

@(test)
verify6_refresh_invalid_fallback_codes :: proc(t: ^testing.T) {
	for code in 3 ..= 255 {
		fb := Backdrop_Fallback(code)
		// Opaque candidates are untouched by refresh under either
		// setting, whatever (invalid) fallback code they carry.
		opaque := Appearance{valid = true, surface = .Opaque, transparent_titlebar = true, fallback = fb}
		testing.expect_value(t, refresh(opaque, true), opaque)
		testing.expect_value(t, refresh(opaque, false), opaque)
		testing.expect(t, appearance_same(refresh(opaque, true), opaque))
		// Transmitting candidates keep their validity, are lowered
		// to the reduced fallback exactly when reduced, and are
		// otherwise bit-identical.
		for valid in ([2]bool{true, false}) {
			blurred := Appearance{valid = valid, surface = .Blurred, transparent_titlebar = true, fallback = fb}
			testing.expect_value(t, refresh(blurred, false), blurred)
			testing.expect_value(
				t,
				refresh(blurred, true),
				Appearance{valid = valid, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency},
			)
		}
	}
}

@(test)
verify6_channel_extreme_corners_exhaustive_alpha_clear :: proc(t: ^testing.T) {
	d: u64 = 256
	corners := [4][2]u64{{256, 0}, {0, 256}, {256, 256}, {0, 0}}
	for corner in corners {
		c, k := corner[0], corner[1]
		for ai in 0 ..= 256 {
			a := u64(ai)
			for bi in 0 ..= 256 {
				b := u64(bi)
				alpha_n, chan_n, ok := blend_bounded(d, c, a, k, b)
				testing.expect(t, ok, "extreme corner accepted")
				testing.expect(t, u128(alpha_n) == ind_oracle_alpha(d, a, b), "corner alpha oracle")
				testing.expect(t, u128(chan_n) == ind_oracle_channel(d, c, a, k, b), "corner channel oracle")
				testing.expect(t, chan_n <= alpha_n * d, "corner channel bounded by alpha")
				testing.expect(t, over_channel_byte(d, c, a, k, b) <= 255, "corner channel byte in range")
				testing.expect(t, ind_byte_characterized(chan_n, d * d * d), "corner channel byte nearest")
				testing.expect(t, ind_byte_characterized(alpha_n, d * d), "corner alpha byte nearest")
			}
		}
	}
}
