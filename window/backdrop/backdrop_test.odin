#+test
package backdrop

import "core:math"
import "core:testing"

Resolve_Case :: struct {
	req:   Backdrop_Request,
	red:   bool,
	sup:   bool,
	surf:  Surface,
	fb:    Backdrop_Fallback,
	title: bool,
}

@(test)
resolve_table :: proc(t: ^testing.T) {
	cases := []Resolve_Case{
		{{.Opaque, true}, true, true, .Opaque, .None, true},
		{{.Opaque, false}, true, false, .Opaque, .None, false},
		{{.Transparent, true}, true, true, .Opaque, .Reduced_Transparency, false},
		{{.Transparent, true}, true, false, .Opaque, .Reduced_Transparency, false},
		{{.Transparent, false}, false, false, .Transparent, .None, false},
		{{.Transparent, true}, false, true, .Transparent, .None, true},
		{{.Blurred, true}, true, true, .Opaque, .Reduced_Transparency, false},
		{{.Blurred, true}, true, false, .Opaque, .Reduced_Transparency, false},
		{{.Blurred, false}, false, false, .Opaque, .Unsupported_Material, false},
		{{.Blurred, true}, false, true, .Blurred, .None, true},
		{{.Blurred, false}, false, true, .Blurred, .None, false},
	}
	for c in cases {
		got := resolve(c.req, c.red, c.sup)
		testing.expect_value(t, got.valid, true)
		testing.expect_value(t, got.surface, c.surf)
		testing.expect_value(t, got.fallback, c.fb)
		testing.expect_value(t, got.transparent_titlebar, c.title)
		s, fb := resolve_surface(c.req.surface, c.red, c.sup)
		testing.expect_value(t, s, c.surf)
		testing.expect_value(t, fb, c.fb)
		testing.expect_value(t, got.transparent_titlebar, chrome(c.req.transparent_titlebar, c.fb))
	}
	// Exhaustive cross-check of resolve against resolve_surface.
	for surf in Surface {
		for red in ([2]bool{false, true}) {
			for sup in ([2]bool{false, true}) {
				got := resolve({surf, true}, red, sup)
				s, fb := resolve_surface(surf, red, sup)
				testing.expect_value(t, got.surface, s)
				testing.expect_value(t, got.fallback, fb)
				if s == .Blurred {
					testing.expect(t, surf == .Blurred && !red && sup, "effect iff blurred request, supported, not reduced")
				}
			}
		}
	}
}

@(test)
refresh_is_sticky :: proc(t: ^testing.T) {
	down := refresh({valid = true, surface = .Blurred, transparent_titlebar = true}, true)
	testing.expect_value(t, down.surface, .Opaque)
	testing.expect_value(t, down.fallback, .Reduced_Transparency)
	testing.expect_value(t, down.transparent_titlebar, false)
	testing.expect_value(t, down.valid, true)
	// Staying reduced, or clearing it, never re-enables transmission.
	testing.expect(t, refresh(down, true) == down, "sticky under repeat")
	testing.expect(t, refresh(down, false) == down, "sticky after clearing")
	// Already solid is unchanged whatever the setting.
	solid := Appearance{valid = true, surface = .Opaque, transparent_titlebar = true}
	testing.expect(t, refresh(solid, true) == solid, "solid unchanged reduced")
	testing.expect(t, refresh(solid, false) == solid, "solid unchanged")
	// Transparent downgrades the same way.
	tr := refresh({valid = true, surface = .Transparent}, true)
	testing.expect_value(t, tr.surface, .Opaque)
	testing.expect_value(t, tr.fallback, .Reduced_Transparency)
	// resolve then refresh at reduced transparency is always solid.
	for surf in Surface {
		for sup in ([2]bool{false, true}) {
			testing.expect_value(t, refresh(resolve({surf, true}, false, sup), true).surface, .Opaque)
		}
	}
}

@(test)
setup_plans_and_snapshot :: proc(t: ^testing.T) {
	testing.expect_value(t, setup_count(.Opaque), 3)
	testing.expect_value(t, setup_count(.Transparent), 5)
	testing.expect_value(t, setup_count(.Blurred), 7)
	solid_plan := []Token{.Window, .Metal, .Content}
	trans_plan := []Token{.Window, .Metal, .Root, .Metal_Parent, .Content}
	blur_plan := []Token{.Window, .Metal, .Root, .Effect, .Effect_Parent, .Metal_Parent, .Content}
	plans := [3][]Token{solid_plan, trans_plan, blur_plan}
	for surf in Surface {
		plan := plans[int(surf)]
		testing.expect_value(t, len(plan), setup_count(surf))
		for tok, i in plan {
			got, ok := setup_token(surf, i)
			testing.expect(t, ok && got == tok, "setup token")
			rt, rok := release_token(surf, i + 1)
			testing.expect(t, rok && rt == tok, "release token")
		}
		_, ok := setup_token(surf, setup_count(surf))
		testing.expect(t, !ok, "past the plan")
		_, ok = setup_token(surf, -1)
		testing.expect(t, !ok, "before the plan")
	}
	// Publication requires the full prefix and completed delegates.
	cand := resolve({.Blurred, true}, false, true)
	got, ok := snapshot(cand, 7, true)
	testing.expect(t, ok && got == cand, "full prefix publishes")
	_, ok = snapshot(cand, 7, false)
	testing.expect(t, !ok, "tracking failure never publishes")
	_, ok = snapshot(cand, 6, true)
	testing.expect(t, !ok, "partial prefix never publishes")
	testing.expect(t, !published(cand, 3, true), "solid length is not the blurred plan")
	zero, ok2 := snapshot(cand, 7, false)
	testing.expect(t, !ok2 && zero == Appearance{}, "unpublished is the invalid zero value")
}

@(test)
visibility_edges :: proc(t: ^testing.T) {
	testing.expect_value(t, visibility_transition(false, false, true), .Rising)
	testing.expect_value(t, visibility_transition(false, false, false), .None)
	testing.expect_value(t, visibility_transition(true, false, true), .Rising)
	testing.expect_value(t, visibility_transition(true, true, false), .Falling)
	testing.expect_value(t, visibility_transition(true, true, true), .None)
	testing.expect_value(t, visibility_transition(true, false, false), .None)
}

@(test)
arithmetic_bounds_and_bytes :: proc(t: ^testing.T) {
	// Dyadic endpoints are exact.
	for d in ([5]u64{1, 2, 4, 16, 255}) {
		testing.expect_value(t, over_alpha(d, d, 0), d * d) // opaque foreground alpha = 1
		testing.expect_value(t, over_alpha(d, 0, d), d * d) // clear alpha 1 shows through
		testing.expect_value(t, over_alpha(d, 0, 0), u64(0))
		testing.expect_value(t, clear_byte(d, d, d), u64(255))
		testing.expect_value(t, clear_byte(d, 0, d), u64(0))
		// Full channel stays full under any destination.
		testing.expect_value(t, over_channel(d, d, d, 0, 0), d * d * d)
	}
	// Half-up oracle: 1/2 -> 128 (255*1 + 1) / 2 = 128.
	testing.expect_value(t, byte_round(1, 2), u64(128))
	testing.expect_value(t, byte_round(0, 7), u64(0))
	testing.expect_value(t, byte_round(7, 7), u64(255))
	// Bounds: alpha and channel numerators never exceed their denominators.
	for d in ([4]u64{1, 3, 17, 256}) {
		for a in ([3]u64{0, d / 2, d}) {
			for b in ([3]u64{0, d / 2, d}) {
				oa := over_alpha(d, a, b)
				testing.expect(t, oa <= d * d, "alpha bounded")
				testing.expect(t, over_alpha_byte(d, a, b) <= 255, "alpha byte bounded")
				for c in ([2]u64{0, d}) {
					oc := over_channel(d, c, a, 0, b)
					testing.expect(t, oc <= oa * d, "channel bounded by alpha")
					testing.expect(t, over_channel_byte(d, c, a, 0, b) <= 255, "channel byte bounded")
				}
			}
		}
	}
	// Rejection outside the bounded domain.
	_, _, ok := blend_bounded(0, 0, 0, 0, 0)
	testing.expect(t, !ok, "d=0 rejected")
	_, _, ok = blend_bounded(257, 0, 0, 0, 0)
	testing.expect(t, !ok, "d>256 rejected")
	_, _, ok = blend_bounded(4, 5, 0, 0, 0)
	testing.expect(t, !ok, "channel above d rejected")
	_, _, ok = blend_bounded(4, 0, 0, 0, 5)
	testing.expect(t, !ok, "clear above d rejected")
	_, _, ok = blend_bounded(256, 256, 256, 256, 256)
	testing.expect(t, ok, "max domain accepted")
}

@(test)
color_admission :: proc(t: ^testing.T) {
	testing.expect(t, color_valid({0, 0, 0, 0}), "zero")
	testing.expect(t, color_valid({1, 0.5, 0.25, 1}), "in range")
	testing.expect(t, color_valid({-0.0, 0, 0, 1}), "signed zero")
	testing.expect(t, !color_valid({1.25, 0, 0, 1}), "above 1")
	testing.expect(t, !color_valid({-0.25, 0, 0, 1}), "below 0")
	testing.expect(t, !color_valid({f32(math.nan_f64()), 0, 0, 1}), "NaN")
	testing.expect(t, !color_valid({0, f32(math.inf_f64(1)), 0, 1}), "inf")
	testing.expect(t, !color_valid({f32(math.inf_f64(-1)), 0, 0, 1}), "negative inf")
}

@(test)
surface_validity :: proc(t: ^testing.T) {
	testing.expect(t, surface_valid(.Opaque))
	testing.expect(t, surface_valid(.Transparent))
	testing.expect(t, surface_valid(.Blurred))
	testing.expect(t, !surface_valid(Surface(3)))
	testing.expect(t, !surface_valid(Surface(250)))
}
