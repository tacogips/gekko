#+test
package window

// Sixth-round window tests from the test step.
//
// - `backdrop_verify6_timer_failure_opaque_retains_snapshot`:
//   `.Timer` acquisition failure on the opaque (titlebar-on) plan
//   retains the committed Opaque/`None` snapshot with the three-token
//   plan. Timer retention was covered for blurred, transparent
//   (verify5) and the initial fallbacks, but not the opaque plan.
// - `backdrop_verify6_reopen_after_metrics_failure`: a metrics
//   failure after a successful init retains the committed snapshot
//   (verify3), the attempt unwinds balanced, and the same Window
//   storage then reopens cleanly with no leaked failure (the
//   wake-failure reopen is covered in verify5; metrics is not).

import "core:testing"

@(test)
backdrop_verify6_timer_failure_opaque_retains_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_acquire = true
	f.fail_slot = .Timer
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Opaque, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Timer)
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .None && snap.transparent_titlebar, "committed Opaque snapshot retained at Timer failure")
	testing.expect_value(t, w.native_state.n_tokens, 3)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Timer && res.appearance.valid && res.appearance.surface == .Opaque && res.appearance.fallback == .None && res.appearance.transparent_titlebar, "result retains Opaque snapshot under Timer")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}

@(test)
backdrop_verify6_reopen_after_metrics_failure :: proc(t: ^testing.T) {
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
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "committed snapshot survives metrics failure")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Metrics && res.appearance.valid && res.appearance.surface == .Blurred, "first attempt retains snapshot under Metrics")
	// The same storage reopens cleanly once sampling works again:
	// the previous .Metrics does not leak into the fresh attempt.
	f.fail_sample = false
	p = {}
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	snap2 := current_appearance(&w)
	testing.expect(t, snap2.valid && snap2.surface == .Transparent && snap2.fallback == .None, "reopen publishes Transparent")
	testing.expect_value(t, w.native_state.n_tokens, 5)
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	res2 := window_result(&w)
	testing.expect(t, res2.failure == .None && res2.appearance.valid && res2.appearance.surface == .Transparent, "reopened attempt reports its own result")
}
