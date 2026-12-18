#+test
package window

// Counterexample session tests for composited backgrounds: allocation
// failure on the opaque/transparent plans (the blurred plan is covered
// in backdrop_independent_window_test.odin), preflight failure for
// every Failure kind, exact token stacks per plan and fallback plan,
// plan-token retention across a live downgrade, and a full
// surface-cycle reuse of one Window storage. Fake backend only; the
// fake publishes explicitly in .Delegates and never implies native
// publication.

import "core:testing"
import bd "backdrop"

cx_expect_tokens :: proc(t: ^testing.T, w: ^Window, surf: Surface) {
	testing.expect_value(t, w.native_state.plan_surface, surf)
	testing.expect_value(t, w.native_state.n_tokens, bd.setup_count(surf))
	for i in 0 ..< w.native_state.n_tokens {
		want, ok := bd.setup_token(surf, i)
		testing.expect(t, ok && w.native_state.tokens[i] == want, "recorded token stack matches plan")
	}
}

cx_expect_release_prefix :: proc(t: ^testing.T, f: ^Fake, prefix: Slots) {
	order, n := release_order(f)
	rev := [5]Slot{.Timer, .Delegates, .View, .Block, .Renderer}
	want_n := 0
	for s in rev {
		if s in prefix {
			testing.expect(t, want_n < n && order[want_n] == s, "release in reverse slot order")
			want_n += 1
		}
	}
	testing.expect_value(t, n, want_n)
}

@(test)
backdrop_allocation_failure_transmitting_plans_balanced :: proc(t: ^testing.T) {
	slots := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}
	failures := [5]Failure{.Renderer, .Block, .View, .Delegate, .Timer}
	closes := [5]int{0, 0, 0, 1, 1}
	published := [5]bool{false, false, false, false, true}
	for surf in ([2]Surface{.Opaque, .Transparent}) {
		for idx in 0 ..< 5 {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			f.fail_acquire = true
			f.fail_slot = slots[idx]
			p := BProbe{}
			w: Window
			testing.expect(t, window_begin(&w, b_config(&f, surf, true), b_hooks(), &p, &f.b))
			for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
			testing.expect_value(t, w.failure, failures[idx])
			prefix: Slots
			for j in 0 ..< idx {prefix += {slots[j]}}
			testing.expect_value(t, w.acquired, prefix)
			if idx >= 3 {
				testing.expect_value(t, w.native_state.candidate.surface, surf)
				cx_expect_tokens(t, &w, surf)
			} else {
				testing.expect_value(t, w.native_state.n_tokens, 0)
			}
			testing.expect_value(t, current_appearance(&w).valid, published[idx])
			testing.expect(t, finish(&w))
			testing.expect_value(t, w.released, prefix)
			testing.expect_value(t, w.double_release, 0)
			testing.expect_value(t, f.counts[.Close_Native], closes[idx])
			testing.expect_value(t, w.native_state.n_tokens, 0)
			cx_expect_release_prefix(t, &f, prefix)
			res := window_result(&w)
			testing.expect_value(t, res.failure, failures[idx])
			testing.expect_value(t, res.appearance.valid, published[idx])
			if published[idx] {
				testing.expect_value(t, res.appearance.surface, surf)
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
backdrop_preflight_every_failure_kind_acquires_nothing :: proc(t: ^testing.T) {
	for kind in Failure {
		if kind == .None {continue}
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.preflight_fail = kind
		p := BProbe{}
		w: Window
		testing.expect(t, !window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		testing.expect_value(t, w.failure, kind)
		testing.expect_value(t, w.acquired, Slots{})
		testing.expect_value(t, f.counts[.Acquire], 0)
		testing.expect(t, finish(&w))
		testing.expect_value(t, f.counts[.Close_Native], 0)
		testing.expect_value(t, f.counts[.Release], 0)
		res := window_result(&w)
		testing.expect_value(t, res.failure, kind)
		testing.expect(t, !res.appearance.valid && !current_appearance(&w).valid)
	}
}

@(test)
backdrop_token_plans_and_fallback_plans_recorded :: proc(t: ^testing.T) {
	// (reduced, supported) sampled at .View decides both the published
	// snapshot and the recorded ownership plan. Initial fallbacks use
	// the solid plan; transparent ignores material support.
	cases := [6]struct {
		req: Surface, reduced: bool, supported: bool, plan: Surface, snap: Surface, fb: Backdrop_Fallback, title: bool,
	}{
		{.Opaque, true, false, .Opaque, .Opaque, .None, true},
		{.Transparent, false, false, .Transparent, .Transparent, .None, true},
		{.Transparent, true, true, .Opaque, .Opaque, .Reduced_Transparency, false},
		{.Blurred, true, true, .Opaque, .Opaque, .Reduced_Transparency, false},
		{.Blurred, false, false, .Opaque, .Opaque, .Unsupported_Material, false},
		{.Blurred, false, true, .Blurred, .Blurred, .None, true},
	}
	for cs in cases {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced = cs.reduced
		f.material_supported = cs.supported
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, cs.req))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == cs.snap && snap.fallback == cs.fb && snap.transparent_titlebar == cs.title, "snapshot matches sampled capabilities")
		testing.expect_value(t, w.native_state.candidate.surface, cs.snap)
		cx_expect_tokens(t, &w, cs.plan)
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
		res := window_result(&w)
		testing.expect(t, res.appearance.valid && res.appearance.surface == cs.snap && res.appearance.fallback == cs.fb)
	}
}

@(test)
backdrop_live_downgrade_keeps_token_plan :: proc(t: ^testing.T) {
	// A live downgrade publishes solid but keeps the original ownership
	// plan and every recorded token until cleanup drains the stack.
	for surf in ([2]Surface{.Transparent, .Blurred}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, surf))
		saved: [7]bd.Token
		saved_n := w.native_state.n_tokens
		for i in 0 ..< saved_n {saved[i] = w.native_state.tokens[i]}
		testing.expect(t, window_apply_appearance_refresh(&w, true))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar)
		testing.expect_value(t, w.native_state.n_tokens, saved_n)
		testing.expect_value(t, w.native_state.plan_surface, surf)
		for i in 0 ..< saved_n {
			testing.expect_value(t, w.native_state.tokens[i], saved[i])
		}
		// Sticky: clearing the setting never restores surface or plan.
		testing.expect(t, !window_apply_appearance_refresh(&w, false))
		testing.expect_value(t, current_appearance(&w).surface, Surface.Opaque)
		cx_expect_tokens(t, &w, surf)
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
		res := window_result(&w)
		testing.expect(t, res.appearance.valid && res.appearance.surface == .Opaque && res.appearance.fallback == .Reduced_Transparency)
	}
}

@(test)
backdrop_reuse_cycle_token_counts :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	cycle := [5]Surface{.Opaque, .Transparent, .Blurred, .Opaque, .Transparent}
	counts := [5]int{3, 5, 7, 3, 5}
	for i in 0 ..< 5 {
		p := BProbe{}
		testing.expect(t, b_go_live(&w, &f, &p, cycle[i]))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == cycle[i] && snap.fallback == .None, "fresh snapshot each life")
		cx_expect_tokens(t, &w, cycle[i])
		testing.expect_value(t, w.native_state.n_tokens, counts[i])
		testing.expect(t, finish(&w))
		testing.expect_value(t, w.native_state.n_tokens, 0)
	}
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Transparent)
}

@(test)
backdrop_fallback_timer_failure_retains_fallback_snapshot :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.reduced = true
	f.fail_acquire = true
	f.fail_slot = .Timer
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Timer)
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar, "committed fallback retained")
	cx_expect_tokens(t, &w, .Opaque)
	testing.expect(t, finish(&w))
	testing.expect_value(t, f.counts[.Close_Native], 1)
	res := window_result(&w)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Opaque && res.appearance.fallback == .Reduced_Transparency && !res.appearance.transparent_titlebar)
}
