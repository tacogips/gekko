#+test
package window

// Second-round window-level tests from the test step: the
// publish-verified helper gates, in-draw folding of appearance
// invalidation, and per-token .View failure injection on the opaque
// and transparent plans (the blurred plan is covered in
// backdrop_darwin_window_test.odin). Fake backend only; the fake
// publishes explicitly in its .Delegates acquisition.

import "core:testing"
import bd "backdrop"

@(test)
backdrop_verify2_publish_verified_gates_and_no_schedule :: proc(t: ^testing.T) {
	down_next := Appearance{valid = true, surface = .Opaque, fallback = .Reduced_Transparency}
	testing.expect(t, !window_publish_verified_appearance(nil, down_next), "nil window publishes nothing")
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for _ in 0 ..< 3 {window_acquire_next(&w)}
	testing.expect(t, !current_appearance(&w).valid, "unpublished before Delegates")
	testing.expect(t, !window_publish_verified_appearance(&w, down_next), "unpublished live snapshot rejects verified publish")
	testing.expect(t, !w.appearance.valid && !w.last_appearance.valid, "rejected publish moves neither snapshot")
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, window_enter_init(&w))
	live := current_appearance(&w)
	testing.expect(t, live.valid && live.surface == .Blurred)
	testing.expect(t, !window_publish_verified_appearance(&w, live), "identical next publishes nothing")
	testing.expect(t, !window_publish_verified_appearance(&w, Appearance{}), "invalid next publishes nothing")
	testing.expect(t, current_appearance(&w) == live)
	testing.expect(t, w.last_appearance == live)
	// A verified downgrade moves both snapshots together and, by
	// itself, schedules nothing and marks nothing dirty.
	w.dirty = false
	before := f.counts[.Display]
	testing.expect(t, window_publish_verified_appearance(&w, down_next), "verified downgrade publishes")
	testing.expect(t, current_appearance(&w) == down_next)
	testing.expect(t, w.last_appearance == down_next)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.dirty, "publish without scheduling")
	// The single coalesced invalidation afterwards requests exactly
	// one display.
	window_appearance_invalidate(&w)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect(t, res.appearance == down_next)
}

@(test)
backdrop_verify2_in_draw_folding_and_waiting_coalesce :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	// In-draw: the downgrade publishes but folds into the current
	// eligible draw - no display request, no dirty, no deferred flag.
	w.in_draw = true
	w.dirty = false
	before := f.counts[.Display]
	testing.expect(t, window_apply_appearance_refresh(&w, true), "downgrade applies in draw")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.dirty && !w.deferred_display, "in-draw invalidation folds into current draw")
	w.in_draw = false
	window_layer_replaced(&w)
	testing.expect_value(t, f.counts[.Display], before + 1)
	// Waiting: invalidation marks dirty only and preserves the
	// host deferral, exactly once coalesced.
	w.dirty = false
	w.frame_deferral = .Waiting
	window_layer_replaced(&w)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty && !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], before + 1)
	w.frame_deferral = .None
	testing.expect(t, finish(&w))
}

@(test)
backdrop_verify2_fail_token_opaque_and_transparent_plans :: proc(t: ^testing.T) {
	// Per-token .View failure on the 3- and 5-token plans: the fake
	// rolls back the held prefix locally (independent disconnect /
	// close / release counts), nothing publishes, the candidate stays
	// private, and cleanup adds no further physical effects.
	for surf in ([2]Surface{.Opaque, .Transparent}) {
		plan: [7]bd.Token
		n := bd.setup_count(surf)
		for i in 0 ..< n {
			tok, ok := bd.setup_token(surf, i)
			testing.expect(t, ok)
			plan[i] = tok
		}
		for fail_at in 0 ..< n {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			f.fail_token = plan[fail_at]
			p := BProbe{}
			w: Window
			testing.expect(t, window_begin(&w, b_config(&f, surf, true), b_hooks(), &p, &f.b))
			for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
			testing.expect_value(t, w.failure, Failure.View)
			testing.expect(t, !w.init_entered, "init never entered on token failure")
			testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid, "failed token never publishes")
			testing.expect_value(t, w.native_state.candidate.surface, surf)
			disconnects, releases, closes := 0, 0, 0
			for i in 0 ..< fail_at {
				switch plan[i] {
				case .Content, .Metal_Parent, .Effect_Parent: disconnects += 1
				case .Window: closes += 1; releases += 1
				case .Metal, .Root, .Effect: releases += 1
				}
			}
			testing.expect_value(t, f.phys_disconnects, disconnects)
			testing.expect_value(t, f.phys_releases, releases)
			testing.expect_value(t, f.phys_closes, closes)
			testing.expect_value(t, w.native_state.n_tokens, 0)
			testing.expect(t, finish(&w))
			testing.expect_value(t, f.phys_disconnects, disconnects)
			testing.expect_value(t, f.phys_releases, releases)
			testing.expect_value(t, f.phys_closes, closes)
			testing.expect_value(t, w.native_state.n_tokens, 0)
			testing.expect(t, window_cleanup(&w))
			testing.expect_value(t, f.phys_disconnects, disconnects)
			testing.expect_value(t, f.phys_releases, releases)
			testing.expect_value(t, f.phys_closes, closes)
			testing.expect_value(t, w.double_release, 0)
			testing.expect(t, !window_result(&w).appearance.valid)
		}
	}
}
