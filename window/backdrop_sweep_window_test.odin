#+test
package window

// Sweep session tests from the test step: config validity over
// every surface code, publication under combined capability
// samples (reduced transparency and unsupported material at once,
// where reduced must win, and opaque ignoring both), retention of
// the reduced-reason fallback after a late acquisition failure
// under combined samples, and Waiting/unpublished no-ops. Fake
// backend only; helpers in backdrop_window_test.odin.

import "core:testing"

@(test)
backdrop_sweep_config_valid_surface_codes :: proc(t: ^testing.T) {
	// config_valid accepts exactly the three defined surface codes
	// (every other byte value is Bad_Config before acquisition).
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	for code_i in 0 ..= 255 {
		cfg := b_config(&f, Surface(u8(code_i)), true)
		testing.expect_value(t, config_valid(cfg, b_hooks()), code_i < 3)
	}
}

Sweep_Case :: struct {
	req:          Surface,
	reduced:      bool,
	supported:    bool,
	want_surface: Surface,
	want_fb:      Backdrop_Fallback,
	want_title:   bool,
	want_tokens:  int,
}

@(test)
backdrop_sweep_combined_capabilities_publication :: proc(t: ^testing.T) {
	cases := [4]Sweep_Case {
		{.Blurred, true, false, .Opaque, .Reduced_Transparency, false, 3},
		{.Transparent, true, false, .Opaque, .Reduced_Transparency, false, 3},
		{.Opaque, true, false, .Opaque, .None, true, 3},
		{.Opaque, false, false, .Opaque, .None, true, 3},
	}
	for cs in cases {
		f: Fake
		fake_init(&f)
		f.reduced = cs.reduced
		f.material_supported = cs.supported
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, cs.req))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == cs.want_surface && snap.fallback == cs.want_fb && snap.transparent_titlebar == cs.want_title, "combined-capability snapshot")
		testing.expect_value(t, w.native_state.plan_surface, cs.want_surface)
		testing.expect_value(t, w.native_state.n_tokens, cs.want_tokens)
		testing.expect(t, finish(&w))
		testing.expect_value(t, window_result(&w).appearance, snap)
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, w.double_release, 0)
		fake_destroy(&f)
	}
	// A late (.Timer) acquisition failure under combined samples
	// retains the reduced-transparency fallback (reduced wins over
	// unsupported), not the unsupported reason.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced = true
		f.material_supported = false
		f.fail_acquire = true
		f.fail_slot = .Timer
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, Failure.Timer)
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar, "committed combined fallback retained live")
		testing.expect_value(t, w.native_state.n_tokens, 3)
		testing.expect(t, finish(&w))
		res := window_result(&w)
		testing.expect_value(t, res.appearance, snap)
		testing.expect_value(t, res.failure, Failure.Timer)
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect_value(t, w.double_release, 0)
		testing.expect_value(t, f.counts[.Close_Native], 1)
	}
}

@(test)
backdrop_sweep_waiting_unpublished_and_nil_seed :: proc(t: ^testing.T) {
	// Nil seeding is a no-op, like the other nil appearance helpers.
	window_seed_visibility(nil, true)
	window_seed_visibility(nil, false)
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	// Acquire through .View only: candidate private, nothing published.
	for _ in 0 ..< 3 {testing.expect(t, window_acquire_next(&w))}
	testing.expect(t, !current_appearance(&w).valid)
	// While Waiting and unpublished, layer replacement, refresh and
	// a rising visibility sample schedule nothing (not even dirty).
	w.frame_deferral = .Waiting
	w.dirty = false
	w.metrics_stale = false
	before := f.counts[.Display]
	window_layer_replaced(&w)
	testing.expect(t, !w.dirty && !w.metrics_stale && !w.deferred_display, "waiting unpublished layer replacement silent")
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, !window_apply_appearance_refresh(&w, true), "waiting unpublished refresh is a no-op")
	testing.expect(t, !w.dirty && !w.metrics_stale, "waiting unpublished refresh silent")
	window_visibility_sampled(&w, true)
	testing.expect(t, w.native_state.vis_seeded && w.native_state.vis_cached, "rising sample only caches the bit")
	testing.expect(t, !w.dirty && !w.metrics_stale && !w.deferred_display, "waiting unpublished rising sample silent")
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Display], before)
	// The session is still in Starting with a partial prefix: latch the
	// stop gate first (Starting -> Stopping) so the shared finish helper
	// can unwind; finish alone only closes a Live session.
	window_request_close(&w)
	testing.expect_value(t, w.phase, Phase.Stopping)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.phase, Phase.Closed)
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, f.counts[.Release], 3)
	testing.expect(t, !window_result(&w).appearance.valid)
}

@(test)
backdrop_sweep_starting_partial_prefix_teardown :: proc(t: ^testing.T) {
	// Regression for the attempt-7 verify failure: a Starting session
	// with a partial prefix and no latched failure must refuse cleanup
	// until the stop gate is latched; finish alone (which closes only a
	// Live session) leaves it untouched, then unwinds normally.
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for _ in 0 ..< 3 {testing.expect(t, window_acquire_next(&w))}
	testing.expect_value(t, w.phase, Phase.Starting)
	testing.expect(t, !w.stopped && !current_appearance(&w).valid)
	testing.expect(t, !finish(&w), "cleanup refuses a Starting session")
	testing.expect_value(t, w.phase, Phase.Starting)
	testing.expect_value(t, f.counts[.Release], 0)
	testing.expect_value(t, f.counts[.Close_Native], 0)
	window_request_close(&w)
	testing.expect(t, finish(&w))
	testing.expect_value(t, w.phase, Phase.Closed)
	testing.expect_value(t, w.native_state.n_tokens, 0)
	testing.expect_value(t, w.double_release, 0)
	testing.expect_value(t, f.counts[.Close_Native], 1)
	testing.expect_value(t, f.counts[.Release], 3)
	res := window_result(&w)
	testing.expect(t, !res.appearance.valid)
	testing.expect_value(t, res.failure, Failure.None)
}
