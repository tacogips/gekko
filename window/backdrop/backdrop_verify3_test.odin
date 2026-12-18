#+test
package backdrop

// Third-round independent tests from the test step: the snapshot
// publication gate over its full held/delegates grid for every valid
// surface (including fallback candidates, whose gate keys on the
// effective surface), a fresh wide-domain LCG blend sweep against
// the u128 oracles, and resolve/resolve_surface/chrome agreement
// over the whole valid input grid. Oracles are the rearranged forms
// in backdrop_independent_test.odin.

import "core:testing"

@(test)
verify3_snapshot_gate_full_grid :: proc(t: ^testing.T) {
	cands := [5]Appearance{
		{valid = true, surface = .Opaque, transparent_titlebar = true},
		{valid = true, surface = .Opaque, transparent_titlebar = false, fallback = .Reduced_Transparency},
		{valid = true, surface = .Transparent, transparent_titlebar = true},
		{valid = true, surface = .Blurred, transparent_titlebar = false},
		{valid = true, surface = .Blurred, transparent_titlebar = true},
	}
	for cand in cands {
		for held in -2 ..= 10 {
			for del_ok in ([2]bool{false, true}) {
				got, ok := snapshot(cand, held, del_ok)
				want := held == setup_count(cand.surface) && del_ok
				testing.expect_value(t, ok, want)
				testing.expect_value(t, published(cand, held, del_ok), want)
				if want {
					testing.expect_value(t, got, cand)
				} else {
					testing.expect_value(t, got, Appearance{})
				}
			}
		}
	}
}

@(test)
verify3_blend_wide_lcg_full_domain :: proc(t: ^testing.T) {
	// Fresh LCG stream over the whole d <= 256 domain: every input
	// drawn in [0, d] must agree with the u128 oracles, stay within
	// the numerator bounds, and round to the characterised bytes.
	s: u64 = 0x9e3779b97f4a7c15
	for _ in 0 ..< 20000 {
		d := 1 + ind_lcg(&s) % 256
		c := ind_lcg(&s) % (d + 1)
		a := ind_lcg(&s) % (d + 1)
		k := ind_lcg(&s) % (d + 1)
		b := ind_lcg(&s) % (d + 1)
		alpha_n, chan_n, ok := blend_bounded(d, c, a, k, b)
		testing.expect(t, ok, "in-bound blend accepted")
		testing.expect(t, u128(alpha_n) == ind_oracle_alpha(d, a, b), "wide alpha oracle")
		testing.expect(t, u128(chan_n) == ind_oracle_channel(d, c, a, k, b), "wide channel oracle")
		testing.expect(t, alpha_n <= d * d && chan_n <= alpha_n * d, "wide numerator bounds")
		testing.expect(t, over_alpha_byte(d, a, b) <= 255 && over_channel_byte(d, c, a, k, b) <= 255, "wide bytes in range")
		testing.expect(t, clear_byte(d, k, b) <= 255, "wide clear byte in range")
		testing.expect(t, ind_byte_characterized(over_alpha(d, a, b), d * d), "wide alpha byte nearest")
		testing.expect(t, ind_byte_characterized(chan_n, d * d * d), "wide channel byte nearest")
		testing.expect(t, ind_byte_characterized(k * b, d * d), "wide clear byte nearest")
	}
}

@(test)
verify3_resolve_surface_chrome_agreement :: proc(t: ^testing.T) {
	// Over the whole valid grid, resolve and resolve_surface agree
	// on surface and fallback, and the candidate's titlebar flag is
	// exactly chrome(wanted, fallback).
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	bools := [2]bool{false, true}
	for surf in surfs {
		for red in bools {
			for sup in bools {
				rs, fb := resolve_surface(surf, red, sup)
				for title in bools {
					r := resolve({surf, title}, red, sup)
					testing.expect(t, r.valid && r.surface == rs && r.fallback == fb, "resolve/resolve_surface agree")
					testing.expect_value(t, r.transparent_titlebar, chrome(title, fb))
				}
				// Precedence pins: opaque ignores both samples;
				// reduced beats unsupported for material surfaces.
				if surf == .Opaque {
					testing.expect_value(t, rs, Surface.Opaque)
					testing.expect_value(t, fb, Backdrop_Fallback.None)
				}
				if red && surf != .Opaque {
					testing.expect_value(t, fb, Backdrop_Fallback.Reduced_Transparency)
				}
				if !red && !sup && surf == .Blurred {
					testing.expect_value(t, fb, Backdrop_Fallback.Unsupported_Material)
				}
				if !red && surf == .Transparent {
					testing.expect_value(t, fb, Backdrop_Fallback.None)
				}
			}
		}
	}
}
