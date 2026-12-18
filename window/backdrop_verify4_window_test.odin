#+test
package window

// Fourth-round window tests from the test step: the loop-exit
// failure path retaining the committed snapshot (the remaining
// go-live/loop failure not covered for backdrop snapshots), and a
// repeated window_loop_begin as a failure-free no-op. Fake backend
// only; helpers in backdrop_window_test.odin.

import "core:testing"

@(test)
backdrop_verify4_loop_exit_retains_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect(t, window_loop_begin(&w))
	// The loop returns with no recorded stop: Loop_Exited latches,
	// but the committed snapshot is retained live and in the result.
	window_loop_end(&w)
	testing.expect_value(t, w.failure, Failure.Loop_Exited)
	testing.expect(t, !w.loop_active, "loop marked inactive")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "committed snapshot survives loop exit")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Loop_Exited && res.appearance.valid && res.appearance.surface == .Blurred, "result retains committed snapshot under Loop_Exited")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}

@(test)
backdrop_verify4_second_loop_begin_is_noop_no_failure :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	testing.expect(t, window_loop_begin(&w))
	testing.expect(t, w.loop_active && w.wake_ready, "loop active after first begin")
	// A second begin while the loop is active refuses without
	// recording a failure or disturbing the loop or snapshot.
	testing.expect(t, !window_loop_begin(&w), "second loop begin refuses")
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect(t, w.loop_active && w.wake_ready, "loop still active after refused begin")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Transparent, "snapshot untouched by refused begin")
	// Recorded stop first, so the loop ending afterwards is clean
	// (no Loop_Exited) and the close unwinds balanced.
	window_request_close(&w)
	testing.expect_value(t, w.stop_count, 1)
	window_loop_end(&w)
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .None && res.appearance.valid && res.appearance.surface == .Transparent, "clean close retains snapshot with no failure")
}
