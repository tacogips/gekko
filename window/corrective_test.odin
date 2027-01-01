#+test
package window

// Corrective-pass tests: lifetime, callback gating and reentrancy during fronting.

import "core:sync"
import "core:testing"

close_in_front :: proc(w: ^Window, f: ^Fake) {
	request_close(w)
}

@(test)
close_requested_during_front_is_clean_not_a_front_failure :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.front_script = close_in_front
	f.fail_front = true // the native call reports failure after the host asked to close
	p := Probe{}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect_value(t, res.failure, Failure.None)
	testing.expect_value(t, res.reason, Reason.Requested)
	testing.expect_value(t, f.counts[.Sample], 0)
	testing.expect_value(t, f.counts[.Display], 0)
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, f.counts[.Release], 5)
}

@(test)
front_failure_without_close_still_fails :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_front = true
	p := Probe{}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect_value(t, res.failure, Failure.Front)
	testing.expect_value(t, p.closes, 1)
}

@(test)
saturated_submission_counter_never_calls_the_draw_hook :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	sync.atomic_store(&w.gpu.submitted, max(u32))
	sync.atomic_store(&w.gpu.finished, max(u32))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
	testing.expect_value(t, w.failure, Failure.Submission)
	testing.expect_value(t, p.draws, 0)
	testing.expect(t, w.stopped)
	testing.expect(t, finish(&w))
}

@(test)
focus_while_gated_neither_delivers_nor_latches :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	request_close(&w) // stop gate closes dispatch
	before := w.native_state.focus
	focus_apply(&w, true, true)
	testing.expect_value(t, w.native_state.focus, before)
	testing.expect_value(t, p.focuses, 0)
	testing.expect(t, finish(&w))
}
