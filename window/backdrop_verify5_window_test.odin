#+test
package window

// Fifth-round window tests from the test step.
//
// - `backdrop_verify5_wake_failure_on_close_retains_and_reopens`:
//   the loop-wake failure path in `window_stop` (session.odin): a
//   requested close while the loop is active latches `.Wake` when
//   `loop_wake` fails, the committed snapshot is retained until
//   cleanup, and the same Window storage reopens cleanly once the
//   fault clears. Neither the wake-failure retention for a backdrop
//   snapshot nor a previous `.Wake` leaking into the next attempt is
//   covered by the earlier rounds (verify3 covers prepare-loop
//   failure before the loop ever becomes active).
// - `backdrop_verify5_timer_failure_transparent_retains_snapshot`:
//   `.Timer` acquisition failure on a transparent request with the
//   titlebar off retains the committed Transparent/no-fallback
//   snapshot (publication already happened at `.Delegates`), with the
//   five-token plan recorded and balanced release at cleanup. The
//   earlier Timer-retention tests use blurred/fallback candidates.

import "core:testing"

@(test)
backdrop_verify5_wake_failure_on_close_retains_and_reopens :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect(t, window_loop_begin(&w))
	testing.expect(t, w.loop_active && w.wake_ready && w.wake_count == 0, "loop active, wake never fired")
	// Requested close wakes the loop; the wake backend fails, so the
	// stop gate records .Wake (first failure) instead of a clean stop.
	f.fail_wake = true
	window_request_close(&w)
	testing.expect_value(t, w.failure, Failure.Wake)
	testing.expect_value(t, w.wake_count, 0)
	testing.expect_value(t, w.stop_count, 1)
	window_loop_end(&w)
	testing.expect_value(t, w.failure, Failure.Wake) // stopped: no Loop_Exited on top
	testing.expect(t, !w.loop_active, "loop marked inactive")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "committed snapshot retained under Wake")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Wake && res.appearance.valid && res.appearance.surface == .Blurred, "result retains committed snapshot under Wake")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
	// The same storage reopens cleanly once the fault clears: the
	// previous .Wake does not leak into the fresh attempt.
	f.fail_wake = false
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

@(test)
backdrop_verify5_timer_failure_transparent_retains_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_acquire = true
	f.fail_slot = .Timer
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Transparent, false), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Timer)
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Transparent && snap.fallback == .None && !snap.transparent_titlebar, "committed Transparent snapshot retained at Timer failure")
	testing.expect_value(t, w.native_state.n_tokens, 5)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Timer && res.appearance.valid && res.appearance.surface == .Transparent && res.appearance.fallback == .None && !res.appearance.transparent_titlebar, "result retains Transparent snapshot under Timer")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}
