#+test
package window

// Failure injection and repeated teardown of Config.unattended on the fake backend: an
// acquisition failure at any slot releases exactly the acquired prefix, never orders or
// fronts anything, and a second teardown is a no-op.

import "core:testing"

@(test)
unattended_acquisition_failure_never_fronts_and_releases_prefix :: proc(t: ^testing.T) {
	slots := [4]Slot{.Renderer, .Block, .View, .Delegates}
	for idx in 0 ..< 4 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_acquire = true
		f.fail_slot = slots[idx]
		p: Probe
		w := new(Window)
		defer free(w)
		testing.expect(t, window_begin(w, unattended_config(&f), probe_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
		testing.expect(t, w.failure != Failure.None, "injected failure was masked")
		testing.expect(t, !w.init_entered, "init entered after acquisition failure")
		prefix: Slots
		for j in 0 ..< idx {prefix += {slots[j]}}
		testing.expect_value(t, w.acquired, prefix)
		testing.expect(t, finish(w))
		testing.expect_value(t, w.released, prefix)
		testing.expect_value(t, w.double_release, 0)
		testing.expect_value(t, f.counts[.Front], 0)
		testing.expect_value(t, f.counts[.Run_Loop], 0)
		testing.expect_value(t, f.counts[.Loop_Wake], 0)
	}
}

@(test)
unattended_repeated_teardown_is_idempotent :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.complete_on_commit = 1
	p: Probe
	w := new(Window)
	defer free(w)
	testing.expect(t, window_begin(w, unattended_config(&f), probe_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	testing.expect(t, window_enter_init(w))
	testing.expect_value(t, window_frame_cycle(w), Frame_Outcome.Submitted)
	testing.expect(t, finish(w))
	releases := f.counts[.Release]
	closes := p.closes
	window_unwind_begin(w)
	_ = window_cleanup(w)
	testing.expect_value(t, f.counts[.Release], releases)
	testing.expect_value(t, p.closes, closes)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, w.double_release, 0)
	testing.expect_value(t, f.counts[.Front], 0)
}
