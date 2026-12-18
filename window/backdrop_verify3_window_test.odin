#+test
package window

// Third-round window-level tests from the test step: initial-metrics
// and prepare-loop failure retention (the two go-live/loop failure
// paths not covered for backdrop snapshots), and visibility-edge
// coalescing at the session sampler. Fake backend only; helpers in
// backdrop_window_test.odin.

import "core:testing"

@(test)
backdrop_verify3_metrics_failure_retains_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_sample = true
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, !window_enter_init(&w), "metrics failure refuses entry")
	testing.expect_value(t, w.failure, Failure.Metrics)
	testing.expect(t, w.init_entered && w.init_ok, "init succeeded before sampling")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "committed snapshot survives metrics failure")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Metrics && res.appearance.valid && res.appearance.surface == .Blurred, "result retains committed snapshot")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}

@(test)
backdrop_verify3_prepare_loop_failure_retains_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	f.fail_prepare = true
	testing.expect(t, !window_loop_begin(&w), "prepare-loop failure refuses loop entry")
	testing.expect_value(t, w.failure, Failure.Wake)
	testing.expect(t, !w.loop_active && !w.wake_ready, "loop never became active")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Transparent, "published snapshot survives loop-prepare failure")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Wake && res.appearance.valid && res.appearance.surface == .Transparent, "result retains snapshot under Wake")
}

@(test)
backdrop_verify3_visibility_edges_coalesce :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	// Fake front seeded the cache visible; a duplicate visible
	// sample is no edge and schedules nothing.
	w.dirty = false
	w.metrics_stale = false
	before := f.counts[.Display]
	window_visibility_sampled(&w, true)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.metrics_stale && !w.dirty, "duplicate visible sample is silent")
	// Falling edge caches only.
	window_visibility_sampled(&w, false)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, !w.metrics_stale && !w.dirty, "falling edge schedules nothing")
	// Rising edge marks stale and requests exactly one display.
	window_visibility_sampled(&w, true)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, w.metrics_stale, "rising edge marks metrics stale")
	// A repeated rising-level sample coalesces: no second display,
	// no second stale marking.
	w.metrics_stale = false
	window_visibility_sampled(&w, true)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, !w.metrics_stale, "repeated visible sample coalesces")
	testing.expect(t, finish(&w))
}
