#+test
package window

// Gap-closing session tests: front and init-hook failures after the
// .Delegates commit retain the verified snapshot, tracking failure on
// the opaque/transparent plans never publishes, a .View allocation
// failure on a fallback candidate publishes and closes nothing, and
// repeated cleanup after a successful close emits nothing while the
// result snapshot survives. Fake backend only (helpers in
// backdrop_window_test.odin).

import "core:testing"
import gm "../metal"

gap_reject_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	return false
}

@(test)
backdrop_front_failure_retains_committed_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_front = true
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, !window_enter_init(&w), "front failure refuses entry")
	testing.expect_value(t, w.failure, Failure.Front)
	testing.expect(t, w.init_entered && w.init_ok, "init succeeded before fronting")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred, "committed snapshot survives front failure")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Front && res.appearance.valid && res.appearance.surface == .Blurred, "result retains committed snapshot")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}

@(test)
backdrop_init_rejection_retains_committed_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	hooks := Hooks{init = gap_reject_init, draw = b_draw, close = b_close}
	testing.expect(t, window_begin(&w, b_config(&f, .Transparent, true), hooks, &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, !window_enter_init(&w), "rejected init refuses entry")
	testing.expect_value(t, w.failure, Failure.Init_Rejected)
	testing.expect(t, w.init_entered && !w.init_ok, "init entered and rejected")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Transparent, "committed snapshot survives init rejection")
	testing.expect(t, finish(&w))
	testing.expect_value(t, p.closes, 1)
	testing.expect(t, p.close_snap.valid && p.close_snap.surface == .Transparent, "close hook still sees the snapshot")
	testing.expect_value(t, w.native_state.n_tokens, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .Init_Rejected && res.appearance.valid && res.appearance.surface == .Transparent)
}

@(test)
backdrop_tracking_failure_opaque_and_transparent_plans :: proc(t: ^testing.T) {
	for case_i in 0 ..< 2 {
		surf := Surface.Opaque if case_i == 0 else Surface.Transparent
		want_tokens := 3 if case_i == 0 else 5
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_tracking = true
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, surf, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, Failure.Delegate)
		testing.expect_value(t, w.native_state.n_tokens, want_tokens)
		testing.expect_value(t, w.native_state.candidate.surface, surf)
		testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid, "tracking failure never publishes on any plan")
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, f.counts[.Close_Native], 1)
		testing.expect_value(t, p.closes, 0)
		res := window_result(&w)
		testing.expect(t, res.failure == .Delegate && !res.appearance.valid)
	}
}

@(test)
backdrop_view_failure_fallback_candidate_acquires_nothing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.reduced = true
	f.fail_acquire = true
	f.fail_slot = .View
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.View)
	testing.expect_value(t, w.acquired, Slots{.Renderer, .Block})
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.released, Slots{.Renderer, .Block})
	testing.expect_value(t, f.counts[.Close_Native], 0)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.failure == .View && !res.appearance.valid)
}

@(test)
backdrop_repeated_cleanup_after_success_emits_nothing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect(t, finish(&w))
	ledger_n := len(f.ledger)
	releases := f.counts[.Release]
	closes := f.counts[.Close_Native]
	testing.expect(t, window_cleanup(&w))
	testing.expect(t, finish(&w))
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, len(f.ledger), ledger_n)
	testing.expect_value(t, f.counts[.Release], releases)
	testing.expect_value(t, f.counts[.Close_Native], closes)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Blurred, "result snapshot survives repeated cleanup")
	testing.expect(t, !current_appearance(&w).valid)
}
