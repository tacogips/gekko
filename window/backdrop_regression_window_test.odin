#+test
package window

// Regression and remaining-gap session tests from the test step:
// allocation failure at every slot on the initial-fallback (solid)
// plans for both fallback reasons, the direct publication gate and
// nil-window helpers, unseeded visibility sampling at the window
// level, and a native close after publication. Fake backend only;
// helpers in backdrop_window_test.odin and
// backdrop_counterexample_window_test.odin.

import "core:testing"

@(test)
backdrop_fallback_allocation_failure_every_slot_balanced :: proc(t: ^testing.T) {
	slots := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	failures := [5]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	closes := [5]int{0, 0, 0, 1, 1}
	published := [5]bool{false, false, false, false, true}
	// Both initial-fallback reasons: a blurred request that resolves
	// solid at .View uses the solid ownership plan, and its fallback
	// reason must survive in the candidate (and in the result when
	// the failure lands after publication).
	for mode in 0 ..< 2 {
		want_fb := Backdrop_Fallback.Reduced_Transparency if mode == 0 else Backdrop_Fallback.Unsupported_Material
		for idx in 0 ..< 5 {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			if mode == 0 {
				f.reduced = true
			} else {
				f.material_supported = false
			}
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
			if idx >= 3 {
				cand := w.native_state.candidate
				testing.expect(t, cand.valid && cand.surface == .Opaque && cand.fallback == want_fb && !cand.transparent_titlebar, "fallback candidate resolved privately")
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
				testing.expect(t, res.appearance.surface == .Opaque && res.appearance.fallback == want_fb && !res.appearance.transparent_titlebar, "committed fallback retained in result")
			}
			// Repeated cleanup emits nothing further.
			ledger_n := len(f.ledger)
			testing.expect(t, window_cleanup(&w))
			testing.expect(t, finish(&w))
			testing.expect_value(t, len(f.ledger), ledger_n)
			testing.expect_value(t, w.double_release, 0)
		}
	}
}

@(test)
backdrop_publish_gate_direct_and_nil_helpers :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	live0 := current_appearance(&w)
	testing.expect(t, live0.valid && live0.surface == .Blurred)
	// A failed gate leaves both snapshots untouched, whatever the
	// candidate: short prefix, incomplete delegates, empty prefix.
	other := Appearance{valid = true, surface = .Opaque, transparent_titlebar = false}
	testing.expect(t, !window_publish_appearance(&w, other, 2, true), "short prefix rejected")
	testing.expect(t, !window_publish_appearance(&w, other, 3, false), "incomplete delegates rejected")
	testing.expect(t, !window_publish_appearance(&w, live0, 0, true), "empty prefix rejected")
	testing.expect(t, !window_publish_appearance(&w, live0, 8, true), "overlong prefix rejected")
	testing.expect(t, current_appearance(&w) == live0, "live snapshot untouched by failed gates")
	testing.expect(t, w.last_appearance == live0, "last snapshot untouched by failed gates")
	// A passing gate moves both snapshots together.
	testing.expect(t, window_publish_appearance(&w, other, 3, true), "full solid prefix publishes")
	testing.expect(t, current_appearance(&w) == other && w.last_appearance == other, "both snapshots move together")
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect(t, res.appearance == other, "result reports the last published snapshot")
	// Nil-window helpers are no-ops returning the invalid zero value.
	testing.expect(t, current_appearance(nil) == Appearance{}, "nil live snapshot invalid")
	testing.expect(t, !window_apply_appearance_refresh(nil, true), "nil refresh is a no-op")
	window_layer_replaced(nil)
	window_visibility_sampled(nil, true)
	testing.expect(t, current_appearance(nil) == Appearance{}, "nil helpers change nothing")
}

@(test)
backdrop_unseeded_visibility_at_window_level :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	// Simulate a fresh sampler whose cached bit is stale-true: only
	// the unseeded rule (now decides) may run on the first sample.
	w.native_state.vis_seeded = false
	w.native_state.vis_cached = true
	w.metrics_stale = false
	w.dirty = false
	before := f.counts[.Display]
	window_visibility_sampled(&w, false)
	testing.expect(t, w.native_state.vis_seeded && !w.native_state.vis_cached, "first sample seeds the cache")
	testing.expect(t, !w.metrics_stale && !w.dirty, "unseeded falling sample schedules nothing")
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, false)
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, true)
	testing.expect(t, w.metrics_stale, "seeded rising edge marks metrics stale once")
	testing.expect_value(t, f.counts[.Display], before + 1)
	window_visibility_sampled(&w, true)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, finish(&w))
}

@(test)
backdrop_native_close_retains_result_appearance :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	testing.expect(t, current_appearance(&w).valid)
	window_native_closed(&w)
	window_native_closed(&w) // duplicate is a no-op
	testing.expect(t, w.native_closed && w.stopped, "first native close latches the stop gate")
	testing.expect_value(t, w.stop_count, 0) // no loop was entered, so no loop stop is counted
	testing.expect_value(t, f.counts[.Loop_Stop], 0)
	testing.expect(t, current_appearance(&w).valid, "live snapshot survives until cleanup")
	testing.expect(t, finish(&w))
	testing.expect_value(t, p.closes, 1)
	testing.expect(t, p.close_snap.valid && p.close_snap.surface == .Transparent, "close hook sees the snapshot")
	testing.expect_value(t, f.counts[.Close_Native], 0) // already closed natively
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Transparent, "result retains the verified snapshot")
	testing.expect(t, !current_appearance(&w).valid, "live snapshot cleared by cleanup")
}
