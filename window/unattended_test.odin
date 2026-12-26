#+test
package window

// Windowless tests of Config.unattended: configuration refusals, the application
// singleton decision, scheduling, the release barrier and the fake-backend session. No
// NSApplication, window or GPU is touched. Native behavior is tested by
// tests/unattended_window.

import "base:intrinsics"
import "core:testing"
import "core:thread"
import NS "core:sys/darwin/Foundation"

unattended_config :: proc(f: ^Fake) -> Config {
	c := test_config(f)
	c.unattended = true
	return c
}

@(test)
unattended_invalid_combinations_are_bad_config :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	bad := [?]Config{
		{unattended = true, activate = true},
		{unattended = true, nonactivating = true},
		{unattended = true, utility_panel = true},
		{unattended = true, capture_drawable = true},
		{unattended = true, appearance = Backdrop_Request{surface = .Transparent}},
		{unattended = true, appearance = Backdrop_Request{transparent_titlebar = true}},
	}
	for c in bad {
		cfg := c
		cfg.title, cfg.width, cfg.height, cfg.backend = "t", 100, 100, &f.b
		testing.expect_value(t, unattended_config_failure(cfg, false), Failure.Bad_Config)
		w := new(Window)
		defer free(w)
		testing.expect(t, !window_begin(w, cfg, probe_hooks(), nil, &f.b), "invalid combination started")
		testing.expect_value(t, w.failure, Failure.Bad_Config)
		testing.expect_value(t, w.phase, Phase.Closed)
	}
	testing.expect_value(t, f.counts[.Preflight], 0) // nothing was selected or touched
	testing.expect_value(t, len(f.ledger), 0)
	good := Config{unattended = true, width = 10, height = 10}
	testing.expect_value(t, unattended_config_failure(good, false), Failure.None)
	testing.expect_value(t, unattended_config_failure(good, true), Failure.Bad_Config) // caller backend
	flag_off := Config{activate = true, nonactivating = false, capture_drawable = true, utility_panel = false}
	testing.expect_value(t, unattended_config_failure(flag_off, true), Failure.None) // untouched
	testing.expect(t, unattended_refused(good))
	testing.expect(t, !unattended_refused(flag_off))
}

@(test)
unattended_run_rejects_caller_backend_before_appkit :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	res := run(unattended_config(&f), probe_hooks(), nil)
	testing.expect_value(t, res.failure, Failure.Bad_Config)
	testing.expect_value(t, f.counts[.Preflight], 0)
	// the claim was released: a nested attempt is not blocked afterwards
	testing.expect(t, run_claim())
	run_release()
}

@(test)
unattended_text_client_keeps_ordinary_validation :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	c := unattended_config(&f)
	c.key_mode = .Text_Client
	w := new(Window)
	defer free(w)
	testing.expect(t, !window_begin(w, c, probe_hooks(), nil, &f.b), "Text_Client without installer started")
	c.installer = proc(cls: NS.Class) -> bool {return true}
	w2 := new(Window)
	defer free(w2)
	testing.expect(t, window_begin(w2, c, probe_hooks(), nil, &f.b))
}

@(test)
unattended_singleton_decisions :: proc(t: ^testing.T) {
	testing.expect_value(t, unattended_singleton_decide({}), Singleton_Action.Create)
	inert := Singleton_Probe{exists = true, accessory = true}
	testing.expect_value(t, unattended_singleton_decide(inert), Singleton_Action.Reuse)
	for i in 0 ..< 6 {
		p := inert
		switch i {
		case 0:
			p.accessory = false
		case 1:
			p.active = true
		case 2:
			p.key_window = true
		case 3:
			p.visible_window = true
		case 4:
			p.running = true
		case 5:
			p.accessory, p.active, p.key_window, p.visible_window = false, true, true, true
		}
		want := Singleton_Action.Reject_Nested if p.running else Singleton_Action.Reject_Config
		testing.expect_value(t, unattended_singleton_decide(p), want)
	}
}

@(test)
unattended_turn_decisions :: proc(t: ^testing.T) {
	ready := Turn_Input{live = true, pending = true, dirty = true}
	testing.expect_value(t, unattended_turn_decide(ready), Turn_Action.Draw)
	// Each blocker alone forbids drawing.
	blocked := [?]Turn_Input{
		{live = true, pending = true, dirty = true, guarded = true},
		{live = true, pending = true, dirty = true, in_draw = true},
		{live = true, pending = true, dirty = true, nested = true},
		{live = true, pending = true, dirty = true, waiting = true},
	}
	for b in blocked {
		testing.expect_value(t, unattended_turn_decide(b), Turn_Action.Idle)
	}
	testing.expect_value(t, unattended_turn_decide({live = true, dirty = true}), Turn_Action.Idle)
	testing.expect_value(t, unattended_turn_decide({live = true, pending = true}), Turn_Action.Drop)
	testing.expect_value(t, unattended_turn_decide({live = false, pending = true, dirty = true}), Turn_Action.Exit)
	testing.expect_value(t, unattended_turn_decide({live = true, stopped = true, pending = true, dirty = true}), Turn_Action.Exit)
	// A stall wins over a drawable request: repeated requests cannot hide it.
	testing.expect_value(t, unattended_turn_decide({live = true, pending = true, dirty = true, stalled = true}), Turn_Action.Stall)
	testing.expect_value(t, unattended_turn_decide({live = true, stalled = true, stopped = true}), Turn_Action.Exit)
	// No action carries a desktop effect.
	for a in Turn_Action {
		testing.expect_value(t, unattended_turn_effects(a), Turn_Effects{})
	}
}

@(test)
unattended_stall_bound :: proc(t: ^testing.T) {
	testing.expect(t, !unattended_stall_expired(0))
	testing.expect(t, !unattended_stall_expired(UNATTENDED_STALL_NS))
	testing.expect(t, unattended_stall_expired(UNATTENDED_STALL_NS + 1))
	testing.expect_value(t, UNATTENDED_STALL_NS, i64(5_000_000_000))
}

@(test)
unattended_release_barrier :: proc(t: ^testing.T) {
	testing.expect(t, cleanup_allowed(true, false, false))
	testing.expect(t, !cleanup_allowed(false, false, false))
	testing.expect(t, !cleanup_allowed(true, true, false))
	testing.expect(t, !cleanup_allowed(true, false, true))
}

@(test)
unattended_path_selection_is_final :: proc(t: ^testing.T) {
	misses := 0
	p := Present_Path.Unselected
	for _ in 0 ..< UNATTENDED_PROBE_MISSES - 1 {
		p = unattended_select_path(p, false, &misses)
		testing.expect_value(t, p, Present_Path.Unselected)
	}
	p = unattended_select_path(p, false, &misses)
	testing.expect_value(t, p, Present_Path.Offscreen)
	testing.expect_value(t, unattended_select_path(p, true, &misses), Present_Path.Offscreen) // final
	m2 := 2
	testing.expect_value(t, unattended_select_path(.Unselected, true, &m2), Present_Path.Drawable)
	testing.expect_value(t, m2, 0)
	testing.expect_value(t, unattended_select_path(.Drawable, false, &m2), Present_Path.Drawable)
}

@(private = "file")
motion_polls: int

// Delivers the display-options notification to a delegate bound to the fake session, first from a
// worker thread and then from this one. No window or real observer is involved.
@(private = "file")
expect_observer_checks_the_thread_first :: proc(t: ^testing.T, f: ^Fake, w: ^Window) {
	NS.scoped_autoreleasepool()
	cls := window_delegate_class()
	del := intrinsics.objc_send(^NS.Object, intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "alloc"), "init")
	if !testing.expect(t, del != nil) {
		return
	}
	defer del->release()
	slot := slot_for(del, DELEGATE_IVAR)
	if !testing.expect(t, slot != nil) {
		return
	}
	saved, saved_motion, saved_poll := w.native_state, w.motion, f.b.reduce_motion
	slot^ = w
	w.native_state.bound, w.native_state.window_delegate = true, del
	w.motion = {known = true, reduced = false}
	f.b.reduce_motion = proc(b: ^Backend, w: ^Window) -> bool {
		motion_polls += 1
		return true
	}
	motion_polls, motion_lookups = 0, 0
	// lifetime: `del` outlives the worker, which is joined before anything else touches the session.
	worker := thread.create_and_start_with_poly_data(del, proc(d: ^NS.Object) {
		imp_display_options(d, nil, nil)
	})
	if testing.expect(t, worker != nil) {
		thread.destroy(worker)
		testing.expect_value(t, motion_lookups, 0)
		testing.expect_value(t, motion_polls, 0)
	}
	motion_lookups = 0
	imp_display_options(del, nil, nil)
	testing.expect_value(t, motion_lookups, 1)
	testing.expect_value(t, motion_polls, 1)
	testing.expect(t, w.motion.reduced)
	slot^ = nil
	w.native_state, w.motion, f.b.reduce_motion = saved, saved_motion, saved_poll
}

@(test)
unattended_fake_session_never_fronts :: proc(t: ^testing.T) {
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
	testing.expect_value(t, f.counts[.Front], 0)
	testing.expect(t, !request_focus(w))
	testing.expect_value(t, f.counts[.Front], 0)
	testing.expect_value(t, window_frame_cycle(w), Frame_Outcome.Submitted)
	expect_observer_checks_the_thread_first(t, &f, w)
	testing.expect(t, finish(w))
	testing.expect_value(t, f.counts[.Front], 0)
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, w.double_release, 0)
}

@(test)
unattended_model_stop_with_debt_blocks_cleanup :: proc(t: ^testing.T) {
	m: Model
	step :: proc(m: ^Model, op: Model_Op, arg: int = 0) -> int {
		code, fx := model_step(m, op, arg)
		assert(fx == Turn_Effects{})
		return code
	}
	testing.expect_value(t, step(&m, .Turn), 0) // nothing requested
	testing.expect_value(t, step(&m, .Request), 1)
	testing.expect_value(t, step(&m, .Request), 1) // coalesced
	testing.expect_value(t, step(&m, .Turn, TURN_COMMIT), 1)
	testing.expect_value(t, m.commits, 1)
	testing.expect_value(t, step(&m, .Turn), 0) // clean: no second draw
	testing.expect_value(t, step(&m, .Request), 1)
	testing.expect_value(t, step(&m, .Turn, TURN_DEFER), 1)
	testing.expect(t, m.waiting)
	testing.expect_value(t, step(&m, .Turn), 0) // waits for an explicit request
	testing.expect_value(t, step(&m, .Request), 1)
	testing.expect(t, !m.waiting)
	testing.expect_value(t, step(&m, .Turn, TURN_STOP), 1)
	testing.expect_value(t, m.commits, 1) // the abandoned candidate did not commit
	testing.expect_value(t, m.phase, Model_Phase.Stopping)
	testing.expect_value(t, step(&m, .Request), 0) // absorbing stop
	testing.expect_value(t, step(&m, .Turn), 0)
	testing.expect_value(t, step(&m, .Unwind), 1)
	testing.expect_value(t, step(&m, .Cleanup), 0) // debt outstanding
	testing.expect_value(t, m.closes, 0)
	testing.expect_value(t, step(&m, .Complete), 1)
	testing.expect_value(t, step(&m, .Cleanup), 1)
	testing.expect_value(t, step(&m, .Cleanup), 0) // once only
	testing.expect_value(t, m.closes, 1)
	testing.expect_value(t, m.phase, Model_Phase.Closed)
}

@(test)
unattended_model_stall_fails_never_closes_cleanly :: proc(t: ^testing.T) {
	m: Model
	code, _ := model_step(&m, .Idle_Stall, 0)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, m.failure, Failure.Stalled)
	testing.expect_value(t, m.phase, Model_Phase.Stopping)
	code, _ = model_step(&m, .Idle_Stall, 0)
	testing.expect_value(t, code, 0) // already stopped: the first failure stays
}
