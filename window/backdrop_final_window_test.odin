#+test
package window

// Final test-step session additions: allocation failure at every slot
// for a transparent request under unsupported material (the success
// path is covered by the token-plan tests; the failure path with the
// five-token plan recorded is not), reopening the same Window storage
// with the same blurred request after a downgraded life (sticky
// downgrade must not leak across opens), and layer replacement on a
// published initial-fallback snapshot. Fake backend only; the fake
// publishes explicitly in .Delegates and never implies native
// publication.

import "core:testing"

@(test)
backdrop_final_transparent_unsupported_allocation_failure_every_slot :: proc(t: ^testing.T) {
	slots := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	failures := [5]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	closes := [5]int{0, 0, 0, 1, 1}
	published := [5]bool{false, false, false, false, true}
	// Success path first: unsupported material does not affect a
	// transparent request, which publishes with no fallback reason.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.material_supported = false
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Transparent && snap.fallback == .None && snap.transparent_titlebar, "transparent ignores unsupported material")
		testing.expect_value(t, w.native_state.n_tokens, 5)
		testing.expect(t, finish(&w))
	}
	for idx in 0 ..< 5 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.material_supported = false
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
			testing.expect(t, cand.valid && cand.surface == .Transparent && cand.fallback == .None && cand.transparent_titlebar, "transparent candidate resolved privately")
			cx_expect_tokens(t, &w, .Transparent)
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
			testing.expect(t, res.appearance.surface == .Transparent && res.appearance.fallback == .None && res.appearance.transparent_titlebar, "committed transparent snapshot retained in result")
		}
		ledger_n := len(f.ledger)
		testing.expect(t, window_cleanup(&w))
		testing.expect(t, finish(&w))
		testing.expect_value(t, len(f.ledger), ledger_n)
		testing.expect_value(t, w.double_release, 0)
	}
}

@(test)
backdrop_final_reopen_blurred_after_downgrade_life :: proc(t: ^testing.T) {
	// Life one: blurred, live-downgraded under reduced transparency.
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	testing.expect(t, window_apply_appearance_refresh(&w, true), "life one downgrades")
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar, "life one snapshot downgraded")
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.native_state.n_tokens, 0)
	// Life two: the same blurred request on the same storage opens
	// transmitting again; the earlier sticky downgrade is gone, and
	// a fresh reduced sample downgrades (and sticks) anew.
	p = {}
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	snap = current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Blurred && snap.fallback == .None && snap.transparent_titlebar, "reopen publishes blurred again")
	testing.expect_value(t, w.native_state.n_tokens, 7)
	before := f.counts[.Display]
	testing.expect(t, !window_apply_appearance_refresh(&w, false), "not reduced after reopen changes nothing")
	testing.expect_value(t, f.counts[.Display], before)
	testing.expect_value(t, current_appearance(&w), snap)
	testing.expect(t, window_apply_appearance_refresh(&w, true), "fresh reduced sample downgrades again")
	testing.expect_value(t, f.counts[.Display], before + 1)
	down := current_appearance(&w)
	testing.expect(t, down.valid && down.surface == .Opaque && down.fallback == .Reduced_Transparency && !down.transparent_titlebar, "second downgrade snapshot")
	testing.expect(t, !window_apply_appearance_refresh(&w, true), "second downgrade sticks")
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Opaque && res.appearance.fallback == .Reduced_Transparency, "result reports the downgraded snapshot")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}

@(test)
backdrop_final_layer_replaced_on_published_fallback :: proc(t: ^testing.T) {
	// A published initial fallback (solid plan) is bit-identical after
	// a layer replacement and after a reduced sample; replacement
	// schedules exactly one display and a repeated reduced sample
	// schedules none.
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.reduced = true
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	snap0 := current_appearance(&w)
	testing.expect(t, snap0.valid && snap0.surface == .Opaque && snap0.fallback == .Reduced_Transparency && !snap0.transparent_titlebar, "fallback snapshot published")
	testing.expect_value(t, w.native_state.n_tokens, 3)
	before := f.counts[.Display]
	window_layer_replaced(&w)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect_value(t, current_appearance(&w), snap0)
	testing.expect(t, !window_apply_appearance_refresh(&w, true), "solid fallback ignores reduced sample")
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect_value(t, current_appearance(&w), snap0)
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect_value(t, res.appearance, snap0)
	testing.expect_value(t, w.native_state.n_tokens, 0)
}
