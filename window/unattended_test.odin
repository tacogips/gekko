#+test
package window

// Windowless tests of Config.unattended: configuration refusals, the application
// singleton decision, scheduling, the release barrier and the fake-backend session. No
// NSApplication, window or GPU is touched. Native behavior is tested by
// tests/unattended_window.

import "base:intrinsics"
import "core:math"
import "core:sync"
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

// A scripted scheduler: handles are addresses in the fake, nothing reaches a run loop.
Timer_Fake :: struct {
	off_main, fail_block, fail_schedule, fail_date: bool,
	blocks, schedules, dates, moves:                int,
	invalidations, timer_drops, block_drops:        int,
	interval, delay:                                f64,
	common:                                         bool,
	owner:                                          ^Service_Timer,
	timer_handle, block_handle, date_handle:        int,
}

@(thread_local)
timer_fake: Timer_Fake

timer_fake_ops := Timer_Ops {
	main_thread = proc() -> bool {return !timer_fake.off_main},
	block = proc(owner: ^Service_Timer) -> ^NS.Block {
		if timer_fake.fail_block {return nil}
		timer_fake.blocks += 1
		timer_fake.owner = owner
		return (^NS.Block)(&timer_fake.block_handle)
	},
	schedule = proc(seconds: f64, block: ^NS.Block, common: bool) -> ^NS.Timer {
		if timer_fake.fail_schedule {return nil}
		timer_fake.schedules += 1
		timer_fake.interval, timer_fake.common = seconds, common
		return (^NS.Timer)(&timer_fake.timer_handle)
	},
	date = proc(delay: f64) -> ^NS.Date {
		if timer_fake.fail_date {return nil}
		timer_fake.dates += 1
		timer_fake.delay = delay
		return (^NS.Date)(&timer_fake.date_handle)
	},
	move = proc(timer: ^NS.Timer, date: ^NS.Date) {timer_fake.moves += 1},
	invalidate = proc(timer: ^NS.Timer) {timer_fake.invalidations += 1},
	drop_timer = proc(timer: ^NS.Timer) {timer_fake.timer_drops += 1},
	drop_block = proc(block: ^NS.Block) {timer_fake.block_drops += 1},
}

Timer_Probe :: struct {
	ticks:            int,
	stop:             bool, // invalidate and try to release from inside the tick
	released_in_tick: Timer_Error,
}

timer_probe_tick :: proc(timer: ^Service_Timer, user: rawptr) {
	p := (^Timer_Probe)(user)
	p.ticks += 1
	if p.stop {
		timer_invalidate(timer)
		p.released_in_tick = timer_release(timer)
	}
}

expect_service_timer :: proc(t: ^testing.T) {
	timer_fake = {}
	timer_ops_seam = &timer_fake_ops
	defer timer_ops_seam = nil
	owner: Service_Timer
	probe: Timer_Probe
	fire :: proc() {service_timer_fire(timer_fake.owner, (^NS.Timer)(&timer_fake.timer_handle))}

	// Refusals acquire nothing.
	testing.expect_value(t, timer_start(nil, 1, timer_probe_tick, &probe), Timer_Error.Invalid_Owner)
	for bad in ([4]f64{0, -1, math.inf_f64(1), math.nan_f64()}) {
		testing.expect_value(t, timer_start(&owner, bad, timer_probe_tick, &probe), Timer_Error.Invalid_Argument)
	}
	testing.expect_value(t, timer_start(&owner, 1, nil, &probe), Timer_Error.Invalid_Argument)
	timer_fake.off_main = true
	testing.expect_value(t, timer_start(&owner, 1, timer_probe_tick, &probe), Timer_Error.Not_Main_Thread)
	testing.expect_value(t, timer_fake.blocks, 0)
	timer_fake.off_main = false
	testing.expect_value(t, timer_set_next(&owner, 1), Timer_Error.Not_Active)
	testing.expect_value(t, timer_release(&owner), Timer_Error.None)

	// Each failed acquisition unwinds and leaves a fresh owner.
	timer_fake.fail_block = true
	testing.expect_value(t, timer_start(&owner, 1, timer_probe_tick, &probe), Timer_Error.Native)
	testing.expect_value(t, timer_fake.schedules, 0)
	timer_fake.fail_block, timer_fake.fail_schedule = false, true
	testing.expect_value(t, timer_start(&owner, 1, timer_probe_tick, &probe), Timer_Error.Native)
	testing.expect_value(t, timer_fake.blocks, 1)
	testing.expect_value(t, timer_fake.block_drops, 1)
	testing.expect(t, owner == {}, "a failed start left state behind")
	testing.expect(t, !timer_active(&owner))
	timer_fake.fail_schedule = false

	// One timer, however often it is started.
	testing.expect_value(t, timer_start(&owner, 0.25, timer_probe_tick, &probe), Timer_Error.None)
	testing.expect_value(t, timer_start(&owner, 0.5, timer_probe_tick, &probe), Timer_Error.Already_Started)
	testing.expect_value(t, timer_fake.schedules, 1)
	testing.expect_value(t, timer_fake.interval, 0.25)
	testing.expect(t, !timer_fake.common)
	testing.expect(t, timer_active(&owner))
	fire()
	testing.expect_value(t, probe.ticks, 1)
	// A copied owner is refused and its callback is ignored.
	copied := owner
	testing.expect_value(t, timer_release(&copied), Timer_Error.Invalid_Owner)
	testing.expect_value(t, timer_start(&copied, 1, timer_probe_tick, &probe), Timer_Error.Invalid_Owner)
	service_timer_fire(&copied, (^NS.Timer)(&timer_fake.timer_handle))
	service_timer_fire(&owner, nil) // not the sender this owner holds
	testing.expect_value(t, probe.ticks, 1)

	// Parking and waking move only the next date: the interval and the timer stay.
	for bad in ([3]f64{-1, math.inf_f64(1), math.nan_f64()}) {
		testing.expect_value(t, timer_set_next(&owner, bad), Timer_Error.Invalid_Argument)
	}
	testing.expect_value(t, timer_set_next(&owner, 1e9), Timer_Error.None)
	testing.expect_value(t, timer_set_next(&owner, 0), Timer_Error.None)
	timer_fake.fail_date = true
	testing.expect_value(t, timer_set_next(&owner, 5), Timer_Error.Native)
	timer_fake.fail_date = false
	testing.expect_value(t, timer_fake.moves, 2) // the failed date moved nothing
	testing.expect_value(t, timer_fake.delay, 0)
	testing.expect_value(t, timer_fake.schedules, 1)
	testing.expect_value(t, timer_fake.interval, 0.25)
	timer_fake.off_main = true
	testing.expect_value(t, timer_set_next(&owner, 1), Timer_Error.Not_Main_Thread)
	testing.expect_value(t, timer_release(&owner), Timer_Error.Not_Main_Thread)
	timer_invalidate(&owner)
	testing.expect(t, !timer_active(&owner))
	timer_fake.off_main = false
	testing.expect(t, timer_active(&owner), "an off-main call changed the owner")

	// Invalidated in the tick: release is refused until the callback unwound.
	probe.stop = true
	fire()
	testing.expect_value(t, probe.ticks, 2)
	testing.expect_value(t, probe.released_in_tick, Timer_Error.Busy)
	testing.expect_value(t, timer_fake.timer_drops, 0)
	testing.expect_value(t, timer_fake.block_drops, 1)
	testing.expect(t, !timer_active(&owner))
	fire() // suppressed
	testing.expect_value(t, probe.ticks, 2)
	testing.expect_value(t, timer_set_next(&owner, 0), Timer_Error.Not_Active)
	testing.expect_value(t, timer_start(&owner, 1, timer_probe_tick, &probe), Timer_Error.Already_Started)
	timer_invalidate(&owner)
	testing.expect_value(t, timer_release(&owner), Timer_Error.None)
	testing.expect_value(t, timer_release(&owner), Timer_Error.None)
	testing.expect_value(t, timer_fake.invalidations, 1)
	testing.expect_value(t, timer_fake.timer_drops, 1)
	testing.expect_value(t, timer_fake.block_drops, 2)
	fire()
	testing.expect_value(t, probe.ticks, 2)

	// The released owner starts again, here in the common modes.
	probe.stop = false
	testing.expect_value(t, timer_start(&owner, 2, timer_probe_tick, &probe, true), Timer_Error.None)
	testing.expect(t, timer_fake.common)
	fire()
	testing.expect_value(t, probe.ticks, 3)
	testing.expect_value(t, timer_release(&owner), Timer_Error.None)
	testing.expect_value(t, timer_fake.timer_drops, 2)
	testing.expect_value(t, timer_fake.block_drops, 3)

	// Without the fake, a thread that is not the main one is refused before any native call.
	timer_ops_seam = nil
	got: Timer_Error
	// lifetime: `got` outlives the worker, which is joined before it is read.
	worker := thread.create_and_start_with_poly_data(&got, proc(out: ^Timer_Error) {
		local: Service_Timer
		out^ = timer_start(&local, 1, timer_probe_tick, nil)
	})
	if testing.expect(t, worker != nil) {
		thread.destroy(worker)
		testing.expect_value(t, got, Timer_Error.Not_Main_Thread)
	}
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
	expect_service_timer(t)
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

// The simulator the Quint replay drives must agree with the real session, on the fake backend,
// about a deferred draw, a completion that arrives after the stop and a cleanup refused for it.
@(test)
unattended_model_matches_fake_session :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p: Probe
	w := new(Window)
	defer free(w)
	h := probe_hooks()
	h.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
		p := (^Probe)(user)
		p.draws += 1
		if p.draws == 1 {window_defer_frame(w)}
		return true
	}
	if !testing.expect(t, window_begin(w, unattended_config(&f), h, &p, &f.b)) {return}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	if !testing.expect(t, window_enter_init(w)) {return}
	m: Model
	model_step(&m, .Request, 0)
	testing.expect_value(t, window_frame_cycle(w), Frame_Outcome.Skipped)
	model_step(&m, .Turn, TURN_DEFER)
	testing.expect_value(t, w.frame_deferral == .Waiting, m.waiting)
	testing.expect_value(t, w.dirty, m.dirty)
	testing.expect_value(t, int(sync.atomic_load(&w.gpu.submitted)), m.commits)

	window_request_display(w)
	model_step(&m, .Request, 0)
	testing.expect_value(t, window_frame_cycle(w), Frame_Outcome.Submitted)
	model_step(&m, .Turn, TURN_COMMIT)
	testing.expect_value(t, int(sync.atomic_load(&w.gpu.submitted)), m.commits)

	// Stop with the submission outstanding: both refuse to clean up.
	window_request_close(w)
	model_step(&m, .Close, 0)
	testing.expect(t, window_unwind_begin(w))
	model_step(&m, .Unwind, 0)
	code, _ := model_step(&m, .Cleanup, 0)
	testing.expect_value(t, window_cleanup(w), code == 1)
	testing.expect_value(t, p.closes, m.closes)

	// The late completion releases both exactly once.
	fake_complete(w, true)
	model_step(&m, .Complete, 0)
	code, _ = model_step(&m, .Cleanup, 0)
	testing.expect_value(t, window_cleanup(w), code == 1)
	testing.expect_value(t, p.closes, m.closes)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, f.counts[.Front], 0)
}
