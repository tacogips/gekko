#+test
package window

// Audit session tests from the test step: combinations the earlier
// suites sampled only singly — front failure and init rejection on
// every surface with reopen on the same Window storage, native close
// on every plan, allocation failure on the transparent-requested
// fallback (solid) plan at every slot, a tracking failure on that
// fallback candidate, successful-close release order, and falling
// visibility samples while Waiting. Fake backend only; helpers in
// backdrop_window_test.odin, backdrop_counterexample_window_test.odin
// and backdrop_gap_window_test.odin.

import "core:testing"
import bd "backdrop"

@(test)
backdrop_audit_front_failure_every_surface_and_reopen :: proc(t: ^testing.T) {
	for surf in ([3]Surface{.Opaque, .Transparent, .Blurred}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_front = true
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, surf, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, !window_enter_init(&w), "front failure refuses entry")
		testing.expect_value(t, w.failure, Failure.Front)
		testing.expect(t, w.init_entered && w.init_ok, "init succeeded before fronting")
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == surf, "committed snapshot survives front failure")
		cx_expect_tokens(t, &w, surf)
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, f.counts[.Close_Native], 1)
		testing.expect_value(t, w.double_release, 0)
		res := window_result(&w)
		testing.expect(t, res.failure == .Front && res.appearance.valid && res.appearance.surface == surf, "result retains committed snapshot")
		// The same storage reopens cleanly once fronting works: no
		// sticky failure, plan or token leakage.
		f.fail_front = false
		p = {}
		testing.expect(t, b_go_live(&w, &f, &p, surf))
		snap = current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == surf && snap.fallback == .None, "reopen publishes fresh snapshot")
		testing.expect_value(t, w.native_state.n_tokens, bd.setup_count(surf))
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
	}
}

@(test)
backdrop_audit_init_rejection_every_surface :: proc(t: ^testing.T) {
	for surf in ([3]Surface{.Opaque, .Transparent, .Blurred}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := BProbe{}
		w: Window
		hooks := Hooks{init = gap_reject_init, draw = b_draw, close = b_close}
		testing.expect(t, window_begin(&w, b_config(&f, surf, true), hooks, &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, !window_enter_init(&w), "rejected init refuses entry")
		testing.expect_value(t, w.failure, Failure.Init_Rejected)
		testing.expect(t, w.init_entered && !w.init_ok, "init entered and rejected")
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == surf, "committed snapshot survives init rejection")
		cx_expect_tokens(t, &w, surf)
		testing.expect(t, finish(&w))
		testing.expect_value(t, p.closes, 1)
		testing.expect(t, p.close_snap.valid && p.close_snap.surface == surf, "close hook sees the committed snapshot")
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, w.double_release, 0)
		res := window_result(&w)
		testing.expect(t, res.failure == .Init_Rejected && res.appearance.valid && res.appearance.surface == surf)
	}
}

@(test)
backdrop_audit_native_close_every_plan :: proc(t: ^testing.T) {
	for surf in ([3]Surface{.Opaque, .Transparent, .Blurred}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, surf))
		testing.expect(t, current_appearance(&w).valid)
		window_native_closed(&w)
		window_native_closed(&w) // duplicate is a no-op
		testing.expect(t, w.native_closed && w.stopped, "first native close latches the stop gate")
		testing.expect_value(t, w.stop_count, 0)
		testing.expect_value(t, f.counts[.Loop_Stop], 0)
		testing.expect(t, current_appearance(&w).valid, "live snapshot survives until cleanup")
		testing.expect(t, finish(&w))
		testing.expect_value(t, p.closes, 1)
		testing.expect(t, p.close_snap.valid && p.close_snap.surface == surf, "close hook sees the snapshot")
		testing.expect_value(t, f.counts[.Close_Native], 0) // already closed natively
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, w.double_release, 0)
		res := window_result(&w)
		testing.expect(t, res.appearance.valid && res.appearance.surface == surf, "result retains the verified snapshot")
		testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
	}
}

@(test)
backdrop_audit_transparent_fallback_allocation_failure_every_slot :: proc(t: ^testing.T) {
	// A transparent request under reduced transparency resolves to
	// the solid plan: allocation failure at every slot releases
	// exactly the acquired prefix, publishes only after .Delegates,
	// and retains the reduced fallback when the failure is later.
	slots := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	failures := [5]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	closes := [5]int{0, 0, 0, 1, 1}
	published := [5]bool{false, false, false, false, true}
	for idx in 0 ..< 5 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced = true
		f.fail_acquire = true
		f.fail_slot = slots[idx]
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Transparent, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, failures[idx])
		testing.expect(t, !w.init_entered, "init never entered on acquisition failure")
		prefix: Slots
		for j in 0 ..< idx {prefix += {slots[j]}}
		testing.expect_value(t, w.acquired, prefix)
		if idx >= 3 {
			cand := w.native_state.candidate
			testing.expect(t, cand.valid && cand.surface == .Opaque && cand.fallback == .Reduced_Transparency && !cand.transparent_titlebar, "fallback candidate resolved privately")
			cx_expect_tokens(t, &w, .Opaque)
		} else {
			testing.expect_value(t, w.native_state.n_tokens, 0)
		}
		testing.expect_value(t, current_appearance(&w).valid, published[idx])
		testing.expect_value(t, w.last_appearance.valid, published[idx])
		releases_before := f.counts[.Release]
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.released, prefix)
		testing.expect_value(t, w.double_release, 0)
		testing.expect_value(t, f.counts[.Release] - releases_before, idx)
		testing.expect_value(t, f.counts[.Close_Native], closes[idx])
		testing.expect_value(t, w.native_state.n_tokens, 0)
		cx_expect_release_prefix(t, &f, prefix)
		res := window_result(&w)
		testing.expect_value(t, res.failure, failures[idx])
		testing.expect_value(t, res.appearance.valid, published[idx])
		if published[idx] {
			testing.expect(t, res.appearance.surface == .Opaque && res.appearance.fallback == .Reduced_Transparency && !res.appearance.transparent_titlebar, "committed fallback retained in result")
		}
		ledger_n := len(f.ledger)
		testing.expect(t, window_cleanup(&w))
		testing.expect(t, finish(&w))
		testing.expect_value(t, len(f.ledger), ledger_n)
		testing.expect_value(t, w.double_release, 0)
	}
}

@(test)
backdrop_audit_tracking_failure_transparent_fallback_private :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.reduced = true
	f.fail_tracking = true
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Transparent, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Delegate)
	cand := w.native_state.candidate
	testing.expect(t, cand.valid && cand.surface == .Opaque && cand.fallback == .Reduced_Transparency && !cand.transparent_titlebar, "fallback candidate resolved privately")
	cx_expect_tokens(t, &w, .Opaque)
	testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid, "tracking failure never publishes the fallback")
	testing.expect(t, finish(&w))
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, p.closes, 0)
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect(t, !window_result(&w).appearance.valid)
}

@(test)
backdrop_audit_successful_close_release_order :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	cx_expect_tokens(t, &w, .Blurred)
	testing.expect(t, finish(&w))
	order, n := release_order(&f)
	testing.expect_value(t, n, 5)
	want := [5]Slot{.Timer, .Delegates, .View, .Block, .Renderer}
	for i in 0 ..< 5 {
		testing.expect_value(t, order[i], want[i])
	}
	testing.expect_value(t, w.double_release, 0)
	testing.expect_value(t, w.native_state.n_tokens, 0)
}

@(test)
backdrop_audit_falling_visibility_while_waiting_silent :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	testing.expect(t, w.native_state.vis_seeded && w.native_state.vis_cached)
	w.dirty = false
	w.metrics_stale = false
	w.frame_deferral = .Waiting
	before := f.counts[.Display]
	// Falling while Waiting: cached bit updates, nothing schedules.
	window_visibility_sampled(&w, false)
	testing.expect(t, w.native_state.vis_seeded && !w.native_state.vis_cached, "falling sample recorded")
	testing.expect(t, !w.dirty && !w.metrics_stale, "falling sample schedules nothing")
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, false) // duplicate falling
	testing.expect(t, !w.dirty && !w.metrics_stale)
	testing.expect_value(t, f.counts[.Display], before)
	// Rising while Waiting: stale and dirty only, no display request.
	window_visibility_sampled(&w, true)
	testing.expect(t, w.metrics_stale && w.dirty, "rising edge marks stale and dirty")
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect(t, finish(&w))
}
