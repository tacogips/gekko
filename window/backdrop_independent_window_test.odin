#+test
package window

// Independent session-level verification for composited backgrounds:
// allocation failure at every slot, balanced ownership, repeated
// cleanup, reuse of the same Window after downgrade and after a
// tracking failure, and counterexamples where refresh/layer/visibility
// must stay no-ops. These tests drive the fake backend only; the fake
// publishes explicitly in its .Delegates acquisition and never implies
// native publication.

import "core:testing"

@(test)
backdrop_allocation_failure_every_slot_balanced :: proc(t: ^testing.T) {
	slots := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	failures := [5]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	// A .View held at cleanup is closed natively exactly once; without
	// it there is nothing to close.
	closes := [5]int{0, 0, 0, 1, 1}
	// Only the .Timer failure happens after the .Delegates commit, so
	// only it retains a verified last snapshot.
	published := [5]bool{false, false, false, false, true}
	for idx in 0 ..< 5 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_acquire = true
		f.fail_slot = slots[idx]
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, failures[idx])
		testing.expect(t, !w.init_entered, "init never entered on acquisition failure")
		prefix: Slots
		for j in 0 ..< idx {prefix += {slots[j]}}
		testing.expect_value(t, w.acquired, prefix)
		testing.expect_value(t, current_appearance(&w).valid, published[idx])
		testing.expect_value(t, w.last_appearance.valid, published[idx])
		if published[idx] {
			testing.expect_value(t, w.last_appearance.surface, Surface.Blurred)
		}
		releases_before := f.counts[.Release]
		testing.expect(t, finish(&w))
		// Balanced ownership: exactly the acquired prefix is released,
		// in reverse slot order, with no double release.
		testing.expect_value(t, w.released, prefix)
		testing.expect_value(t, w.double_release, 0)
		testing.expect_value(t, f.counts[.Release] - releases_before, idx)
		testing.expect_value(t, f.counts[.Close_Native], closes[idx])
		testing.expect_value(t, w.native_state.n_tokens, 0)
		res := window_result(&w)
		testing.expect_value(t, res.failure, failures[idx])
		testing.expect_value(t, res.appearance.valid, published[idx])
		// Repeated cleanup is a no-op: no second close or release.
		testing.expect(t, window_cleanup(&w))
		testing.expect(t, finish(&w))
		testing.expect_value(t, f.counts[.Release] - releases_before, idx)
		testing.expect_value(t, f.counts[.Close_Native], closes[idx])
		testing.expect_value(t, w.double_release, 0)
	}
}

@(test)
backdrop_preflight_failure_acquires_nothing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.preflight_fail = .Window
	p := BProbe{}
	w: Window
	testing.expect(t, !window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	testing.expect_value(t, w.failure, Failure.Window)
	testing.expect_value(t, w.acquired, Slots{})
	testing.expect_value(t, f.counts[.Acquire], 0)
	testing.expect(t, finish(&w))
	testing.expect_value(t, f.counts[.Close_Native], 0)
	testing.expect_value(t, f.counts[.Release], 0)
	testing.expect(t, !window_result(&w).appearance.valid)
}

@(test)
backdrop_window_reuse_after_downgrade_and_tracking_failure :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	// First life: blurred, live-downgraded, then closed.
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect(t, window_apply_appearance_refresh(&w, true))
	testing.expect_value(t, current_appearance(&w).surface, Surface.Opaque)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	// Second life on the same Window storage: the sticky downgrade and
	// the blurred token plan must not leak into the new open.
	p = {}
	testing.expect(t, b_go_live(&w, &f, &p, .Opaque))
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .None, "fresh open is solid/normal")
	testing.expect_value(t, w.native_state.n_tokens, 3)
	testing.expect(t, !window_apply_appearance_refresh(&w, false), "no stale downgrade to re-apply")
	testing.expect(t, finish(&w))
	// A tracking failure poisons nothing beyond its own attempt: the
	// same storage opens cleanly once the fault clears.
	f.fail_tracking = true
	p = {}
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Delegate)
	testing.expect(t, !current_appearance(&w).valid)
	testing.expect(t, finish(&w))
	f.fail_tracking = false
	p = {}
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	snap = current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "retry after tracking failure publishes")
	testing.expect_value(t, w.native_state.n_tokens, 7)
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Blurred)
}

@(test)
backdrop_unpublished_refresh_and_layer_are_noops :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	// Acquire through .View only: the candidate exists privately in the
	// fake (7 tokens recorded) but nothing is published yet.
	for _ in 0 ..< 3 {testing.expect(t, window_acquire_next(&w))}
	testing.expect_value(t, w.native_state.candidate.surface, Surface.Blurred)
	testing.expect(t, !current_appearance(&w).valid)
	w.dirty = false
	before := f.counts[.Display]
	testing.expect(t, !window_apply_appearance_refresh(&w, true), "refresh before publication is a no-op")
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.dirty, "no scheduling from unpublished refresh")
	window_layer_replaced(&w)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.dirty, "no scheduling from unpublished layer replacement")
	// A rising visibility sample before publication only caches the bit:
	// no stale marking and no display request.
	window_visibility_sampled(&w, true)
	testing.expect(t, w.native_state.vis_seeded && w.native_state.vis_cached)
	testing.expect(t, !w.metrics_stale)
	testing.expect_value(t, f.counts[.Display], before)
	// Completing acquisition publishes; the same refresh now applies.
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, window_enter_init(&w))
	testing.expect(t, current_appearance(&w).valid && current_appearance(&w).surface == .Blurred)
	testing.expect(t, window_apply_appearance_refresh(&w, true))
	testing.expect_value(t, current_appearance(&w).surface, Surface.Opaque)
	testing.expect(t, finish(&w))
}

@(test)
backdrop_solid_chrome_survives_reduced_sample :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Opaque))
	snap0 := current_appearance(&w)
	testing.expect(t, snap0.valid && snap0.transparent_titlebar)
	before := f.counts[.Display]
	testing.expect(t, !window_apply_appearance_refresh(&w, true), "solid window ignores reduced sampling")
	testing.expect(t, !window_apply_appearance_refresh(&w, false))
	testing.expect(t, current_appearance(&w) == snap0, "snapshot bit-identical after reduced sample")
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, finish(&w))
}

@(test)
backdrop_fallback_candidate_never_publishes_early :: proc(t: ^testing.T) {
	// A fallback candidate is resolved at .View but stays private: a
	// tracking failure after attachment must not publish the fallback.
	for mode in 0 ..< 2 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		if mode == 0 {
			f.reduced = true
		} else {
			f.material_supported = false
		}
		f.fail_tracking = true
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, Failure.Delegate)
		cand := w.native_state.candidate
		testing.expect(t, cand.valid && cand.surface == .Opaque, "fallback candidate resolved privately")
		testing.expect_value(t, cand.fallback, Backdrop_Fallback.Reduced_Transparency if mode == 0 else Backdrop_Fallback.Unsupported_Material)
		testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid, "candidate never published")
		testing.expect(t, finish(&w))
		testing.expect_value(t, f.counts[.Close_Native], 1)
		testing.expect(t, !window_result(&w).appearance.valid)
	}
}
