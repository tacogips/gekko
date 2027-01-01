#+test
package window

// Startup portion of the reviewed geometry design plus the Startup teardown hold, on the
// fake backend with reentrant callouts. Model phases 0..2 are `front`, `sample` and the
// initial `resize`; the startup frame guard is held for exactly that span.
// Nothing here uses Metal or a window; the replay of the Quint traces is in
// geometry_startup_replay_test.odin.

import "core:sync"
import "core:testing"
import gm "../metal"

// ---- existing front-reentrancy tests (kept) -----------------------------------------

Geometry_Front_Probe :: struct {
	outcome: Frame_Outcome,
	frames, draws: int,
	dirty: bool,
}

geometry_front_probe :: proc(w: ^Window, f: ^Fake) {
	p := (^Geometry_Front_Probe)(f.user)
	w.dirty = true
	p.outcome = window_frame_cycle(w)
	p.frames = f.counts[.Frame_Begin]
	p.draws = ((^Probe)(w.user)).draws
	p.dirty = w.dirty
}

@(test)
geometry_startup_front_defers_nested_frame :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	front: Geometry_Front_Probe
	f.user = &front
	f.front_script = geometry_front_probe
	p: Probe
	w: Window
	started := go_live(&w, &f, &p)
	testing.expect(t, started)
	testing.expect_value(t, front.outcome, Frame_Outcome.Idle)
	testing.expect_value(t, front.frames, 0)
	testing.expect_value(t, front.draws, 0)
	testing.expect(t, front.dirty, "nested startup frame must preserve dirty work")
	for gpu_outstanding(&w.gpu) {
		fake_complete(&w, true)
	}
	testing.expect(t, finish(&w))
}

Geometry_Invalidation_Probe :: struct {
	stale, dirty, deferred: bool,
	outcome: Frame_Outcome,
	frames, displays: int,
}

geometry_front_invalidation_probe :: proc(w: ^Window, f: ^Fake) {
	p := (^Geometry_Invalidation_Probe)(f.user)
	window_geometry_changed(w)
	p.outcome = window_frame_cycle(w)
	p.stale = w.metrics_stale
	p.dirty = w.dirty
	p.deferred = w.deferred_display
	p.frames = f.counts[.Frame_Begin]
	p.displays = f.counts[.Display]
}

@(test)
geometry_startup_front_invalidation_defers_nested_frame :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	front: Geometry_Invalidation_Probe
	f.user = &front
	f.front_script = geometry_front_invalidation_probe
	p: Probe
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, front.outcome, Frame_Outcome.Idle)
	testing.expect(t, front.stale && front.dirty && front.deferred)
	testing.expect_value(t, front.frames, 0)
	testing.expect_value(t, front.displays, 0)
	testing.expect_value(t, f.counts[.Display], 1)
	for gpu_outstanding(&w.gpu) {
		fake_complete(&w, true)
	}
	testing.expect(t, finish(&w))
}

// ---- scripted startup callouts ----------------------------------------------------------

// Operations a callout performs, in this fixed order: request, notify, frame, stop,
// native close, teardown attempts.
Su_Op :: enum u8 {
	Request,
	Notify,
	Frame,
	Stop,
	Native_Close,
	Teardown,
	Resident,
}

Su_Probe :: struct {
	ops:          [3]bit_set[Su_Op], // slot 0 front, 1 sample, 2 initial resize
	ran:          [3]bool,
	outcome:      [3]Frame_Outcome,
	effects:      [3]int, // frame/drawable/borrow/submit/release/teardown effects seen at the end of the slot
	unwind:       [3]bool,
	cleanup:      [3]bool,
	active:       [3]bool,
	rs_depth:     [3]int,
	turn_calls:   [3]int,
	resizes:      int,
	draws:        int,
	closes:       int,
	quiesces:     int,
	turns:        int,
	drv:          ^Driver,
	f:            ^Fake,
	borrow_base:  int, // renderer borrows made by init, before the first callout
	base_set:     bool,
}

// Everything that must not happen before ready: acquisitions, borrows, abandons, attaches,
// commits, submits and any release or detach of the borrowed owner.
su_effects :: proc(f: ^Fake, w: ^Window, p: ^Su_Probe) -> int {
	n := f.counts[.Frame_Begin] + f.counts[.Frame_Attach] + f.counts[.Frame_Commit]
	n += f.counts[.Frame_Abandon] + f.counts[.Release] + f.counts[.Detach]
	n += f.counts[.Close_Native] + (f.borrows - p.borrow_base) + int(sync.atomic_load(&w.gpu.submitted))
	return n
}

su_callout :: proc(w: ^Window, f: ^Fake, slot: int) {
	p := (^Su_Probe)(f.user)
	ops := p.ops[slot]
	if !p.base_set {
		p.base_set = true
		p.borrow_base = f.borrows // init borrows the renderer legitimately, before ready
	}
	p.ran[slot] = true
	if .Request in ops {
		window_request_display(w)
	}
	if .Notify in ops {
		window_geometry_changed(w)
	}
	if .Frame in ops {
		w.dirty = true
		p.outcome[slot] = window_frame_cycle(w)
	}
	if .Stop in ops {
		window_request_close(w)
	}
	if .Native_Close in ops {
		window_native_closed(w)
	}
	if .Teardown in ops {
		p.unwind[slot] = window_unwind_begin(w)
		p.cleanup[slot] = window_cleanup(w)
		p.active[slot] = callback_active(w)
	}
	if .Resident in ops && p.drv != nil {
		d := p.drv
		before := p.turns
		rd_observe(d)
		rd_sync_depth(d)
		p.rs_depth[slot] = d.rs.depth
		rd_unwind(d)
		rd_turn_step(d)
		p.turn_calls[slot] = p.turns - before
	}
	p.effects[slot] = su_effects(f, w, p)
}

su_front :: proc(w: ^Window, f: ^Fake) {
	su_callout(w, f, 0)
}

su_sample :: proc(w: ^Window, f: ^Fake) {
	su_callout(w, f, 1)
}

su_resize :: proc(w: ^Window, user: rawptr, m: Metrics) {
	p := (^Su_Probe)(user)
	p.resizes += 1
	su_callout(w, p.f, 2)
}

su_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	(^Su_Probe)(user).draws += 1
	return true
}

su_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	(^Su_Probe)(user).closes += 1
}

su_quiesce :: proc(user: rawptr, reason: Reason) {
	(^Su_Probe)(user).quiesces += 1
}

// init and close are a pair (config_valid), so the probe supplies both.
su_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	return true
}

su_hooks :: proc() -> Hooks {
	return Hooks{init = su_init, resize = su_resize, draw = su_draw, close = su_close, quiesce = su_quiesce}
}

su_setup :: proc(f: ^Fake, p: ^Su_Probe) {
	fake_init(f)
	f.user = p
	p.f = f
	f.front_script = su_front
	f.sample_script = su_sample
}

// Starts a session up to and including window_go_live. Returns the go_live result.
su_start :: proc(w: ^Window, f: ^Fake, p: ^Su_Probe, capture := false) -> bool {
	cfg := test_config(f)
	cfg.capture_drawable = capture
	if !window_begin(w, cfg, su_hooks(), p, &f.b) {
		return false
	}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

su_drain_and_finish :: proc(w: ^Window) -> bool {
	for gpu_outstanding(&w.gpu) {
		fake_complete(w, true)
	}
	return finish(w)
}

// 1. Frame, display request and invalidation from each callout: no frame work before ready,
// one display after startup, the work itself is not lost.
@(test)
geometry_startup_reentry_each_callout :: proc(t: ^testing.T) {
	for slot in 0 ..< 3 {
		f: Fake
		p: Su_Probe
		w: Window
		su_setup(&f, &p)
		p.ops[slot] = {.Request, .Notify, .Frame}
		testing.expectf(t, su_start(&w, &f, &p), "slot %d: startup must succeed", slot)
		testing.expectf(t, p.ran[slot], "slot %d: callout must run", slot)
		testing.expect_value(t, p.outcome[slot], Frame_Outcome.Idle)
		for s in 0 ..< 3 {
			testing.expect_value(t, p.effects[s], 0)
		}
		testing.expect_value(t, p.draws, 0)
		testing.expect_value(t, f.counts[.Display], 1)
		testing.expect(t, !w.startup_frame_guard)
		testing.expect(t, w.dirty)
		testing.expect_value(t, w.failure, Failure.None)
		switch slot {
		case 1:
			testing.expect_value(t, w.revision, u64(0))
			testing.expect_value(t, p.resizes, 0)
			testing.expect(t, w.metrics_stale, "dropped sample leaves metrics stale")
		case 2:
			testing.expect_value(t, w.revision, u64(1))
			testing.expect(t, w.metrics_stale, "invalidation during initial resize stays stale")
		case:
			testing.expect_value(t, w.revision, u64(1))
		}
		// The deferred work is real: the next ordinary frame draws and publishes.
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
		testing.expect_value(t, w.revision, u64(1))
		testing.expect(t, su_drain_and_finish(&w))
		fake_destroy(&f)
	}
}

// 1b. The readback guard (capture_drawable && !loop_ever) stays in place.
@(test)
geometry_startup_capture_drawable_stays_blocked :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	p.ops[1] = {.Request, .Frame}
	testing.expect(t, su_start(&w, &f, &p, capture = true))
	testing.expect_value(t, f.counts[.Frame_Begin], 0)
	testing.expect(t, !w.loop_ever)
	w.dirty = true
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	testing.expect_value(t, f.counts[.Frame_Begin], 0)
	testing.expect_value(t, f.borrows, 1) // init's borrow only
}

su_front_coalesce :: proc(win: ^Window, fk: ^Fake) {
	window_request_display(win) // dirty and deliverable: health retries would fire unguarded
	for _ in 0 ..< RETRY_TICKS + 1 {
		window_health_tick(win)
	}
	if dispatch_begin(win) {
		window_request_display(win)
		dispatch_end(win)
	}
	window_request_display(win)
	(^Su_Probe)(fk.user).effects[0] = fk.counts[.Display]
}

su_front_nested_go_live :: proc(win: ^Window, fk: ^Fake) {
	(^Su_Probe)(fk.user).ran[0] = window_go_live(win) // nested: refused
}

// Nested requests, a dispatch_end flush and health ticks inside startup are coalesced.
@(test)
geometry_startup_health_tick_and_dispatch_end_are_held :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	f.front_script = su_front_coalesce
	testing.expect(t, su_start(&w, &f, &p))
	testing.expect_value(t, p.effects[0], 0) // nothing displayed inside the guard
	testing.expect_value(t, f.counts[.Display], 1) // exactly one afterwards
	testing.expect_value(t, w.depth, 0)
	testing.expect(t, su_drain_and_finish(&w))
}

// 2. Stop from each callout, by close request and by native close: nothing is published,
// nothing fails, no display, and the borrowed owner is untouched until the callout returns.
@(test)
geometry_startup_stop_from_each_callout :: proc(t: ^testing.T) {
	for slot in 0 ..< 3 {
		for native in 0 ..< 2 {
			f: Fake
			p: Su_Probe
			w: Window
			su_setup(&f, &p)
			p.ops[slot] = {.Teardown}
			if native == 1 {
				p.ops[slot] += {.Native_Close}
			} else {
				p.ops[slot] += {.Stop}
			}
			if slot == 1 {
				f.fail_sample = true // an invalid result after a stop is ignored, not a failure
			}
			started := su_start(&w, &f, &p)
			testing.expectf(t, !started, "slot %d native %d: a stopped startup is not live", slot, native)
			testing.expect_value(t, w.failure, Failure.None)
			testing.expect_value(t, w.revision, u64(1 if slot == 2 else 0))
			testing.expect_value(t, f.counts[.Display], 0)
			testing.expect_value(t, f.counts[.Sample], 1 if slot >= 1 else 0)
			testing.expect_value(t, p.resizes, 1 if slot == 2 else 0)
			testing.expect(t, !w.dirty)
			testing.expect(t, !w.startup_frame_guard)
			// Held while the callout was on the stack.
			testing.expect(t, !p.unwind[slot])
			testing.expect(t, !p.cleanup[slot])
			testing.expect(t, p.active[slot])
			testing.expect_value(t, p.effects[slot], 0)
			// After return, teardown completes exactly once.
			testing.expect_value(t, f.counts[.Detach], 0)
			testing.expect(t, window_unwind_begin(&w))
			testing.expect_value(t, f.counts[.Detach], 1)
			testing.expect(t, window_cleanup(&w))
			testing.expect_value(t, f.counts[.Release], 5)
			testing.expect_value(t, w.double_release, 0)
			testing.expect_value(t, p.closes, 1)
			testing.expect_value(t, p.quiesces, 1)
			testing.expect_value(t, f.counts[.Close_Native], 0 if native == 1 else 1)
			testing.expect(t, window_cleanup(&w)) // idempotent, releases nothing more
			testing.expect_value(t, f.counts[.Release], 5)
			fake_destroy(&f)
		}
	}
}

// 3. A valid sample raced by an invalidation is dropped; no failure, work stays dirty.
@(test)
geometry_startup_raced_sample_is_dropped :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	p.ops[1] = {.Notify}
	testing.expect(t, su_start(&w, &f, &p))
	testing.expect_value(t, w.revision, u64(0))
	testing.expect(t, !w.metrics_valid)
	testing.expect(t, w.dirty && w.metrics_stale)
	testing.expect_value(t, p.resizes, 0)
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect_value(t, f.counts[.Display], 1)
	testing.expect_value(t, w.startup_invalidations, u32(1))
	testing.expect(t, su_drain_and_finish(&w))
}

// An invalid live sample still fails cleanly with nothing published.
@(test)
geometry_startup_invalid_sample_fails_cleanly :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	f.fail_sample = true
	testing.expect(t, !su_start(&w, &f, &p))
	testing.expect_value(t, w.failure, Failure.Metrics)
	testing.expect_value(t, w.revision, u64(0))
	testing.expect_value(t, f.counts[.Display], 0)
	testing.expect_value(t, f.counts[.Frame_Begin], 0)
	testing.expect(t, !w.startup_frame_guard)
}

// Entry preconditions: a second go_live, or one at depth, touches nothing.
@(test)
geometry_startup_go_live_is_guarded_against_reentry :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	f.front_script = su_front_nested_go_live
	testing.expect(t, su_start(&w, &f, &p))
	testing.expect(t, !p.ran[0])
	testing.expect_value(t, f.counts[.Front], 1)
	testing.expect_value(t, f.counts[.Sample], 1)
	testing.expect(t, !window_go_live(&w)) // not Starting any more
	testing.expect_value(t, f.counts[.Front], 1)
	testing.expect(t, su_drain_and_finish(&w))
}

// ---- focused negative-control tests ------------------------------------------------------
// One finite test per control in tests/geometry_startup/check.py. Each establishes exactly one
// invariant with a message `CONTROL <id>: field=value ...` and returns on the first violation,
// before any GPU drain, resident turn or other cleanup that could wait on a broken session.
// They use only the fake backend's immediate callouts: no resident driver, no retained entry.

@(test)
geometry_startup_control_frame_cycle_guard :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	p.ops[0] = {.Request, .Notify, .Frame}
	started := su_start(&w, &f, &p)
	if !testing.expectf(t, p.outcome[0] == .Idle && p.effects[0] == 0 && p.draws == 0,
		"CONTROL frame-cycle-guard: outcome=%v effects=%d draws=%d (frame work entered from front before ready)",
		p.outcome[0], p.effects[0], p.draws) {
		return
	}
	if !testing.expectf(t, started && w.dirty && f.counts[.Display] == 1,
		"CONTROL frame-cycle-guard: started=%v dirty=%v displays=%d", started, w.dirty, f.counts[.Display]) {
		return
	}
	testing.expect(t, su_drain_and_finish(&w))
}

@(test)
geometry_startup_control_callback_active_guard :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	p.ops[0] = {.Teardown, .Stop}
	started := su_start(&w, &f, &p)
	if !testing.expectf(t, !p.unwind[0] && !p.cleanup[0] && p.active[0] && p.effects[0] == 0,
		"CONTROL callback-active-guard: unwind=%v cleanup=%v active=%v effects=%d (teardown ran inside a startup callout)",
		p.unwind[0], p.cleanup[0], p.active[0], p.effects[0]) {
		return
	}
	if !testing.expectf(t, !started && f.counts[.Detach] == 0 && f.counts[.Release] == 0,
		"CONTROL callback-active-guard: started=%v detach=%d release=%d", started, f.counts[.Detach], f.counts[.Release]) {
		return
	}
	testing.expect(t, window_unwind_begin(&w))
	testing.expect(t, window_cleanup(&w))
}

@(test)
geometry_startup_control_publish_raced_sample :: proc(t: ^testing.T) {
	f: Fake
	p: Su_Probe
	w: Window
	su_setup(&f, &p)
	defer fake_destroy(&f)
	p.ops[1] = {.Notify}
	started := su_start(&w, &f, &p)
	if !testing.expectf(t, w.revision == 0 && !w.metrics_valid && p.resizes == 0,
		"CONTROL publish-raced-sample: revision=%d metrics_valid=%v resizes=%d (stale sample published after invalidation)",
		w.revision, w.metrics_valid, p.resizes) {
		return
	}
	if !testing.expectf(t, started && w.dirty && w.failure == .None,
		"CONTROL publish-raced-sample: started=%v dirty=%v failure=%v", started, w.dirty, w.failure) {
		return
	}
	testing.expect(t, su_drain_and_finish(&w))
}

// 4a. Resident entry: the driver sees the callout as active, and the turn and the detach
// are held until it returns; teardown then releases once.
Su_Resident :: struct {
	p: Su_Probe,
	f: Fake,
	opened: bool,
	ended: int,
	result: Result,
}

su_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	r := (^Su_Resident)(user)
	r.p.turns += 1
	if ev.phase == .Ended {
		r.ended += 1
		r.result = ev.result
	}
	if !r.opened && ev.phase == .Idle {
		r.opened = true
		return Resident_Request{action = .Open, config = Config{title = "t", width = 100, height = 100}, hooks = su_hooks(), user = &r.p}
	}
	return Resident_Request{action = .Quit}
}

@(test)
geometry_startup_resident_entry_holds_teardown :: proc(t: ^testing.T) {
	for slot in 0 ..< 3 {
		r: Su_Resident
		su_setup(&r.f, &r.p)
		defer fake_destroy(&r.f)
		d: Driver
		rd_init(&d, &r.f.b, su_turn, &r)
		r.p.drv = &d
		r.p.ops[slot] = {.Request, .Notify, .Frame, .Stop, .Resident}
		rd_run(&d)
		testing.expect_value(t, r.p.rs_depth[slot], 1) // the startup callout counts as a callback
		testing.expect_value(t, r.p.turn_calls[slot], 0)
		testing.expect_value(t, r.p.effects[slot], 0)
		testing.expect_value(t, r.p.outcome[slot], Frame_Outcome.Idle)
		testing.expect(t, !d.bad)
		testing.expect_value(t, r.ended, 1)
		testing.expect_value(t, r.result.reason, Reason.Requested)
		testing.expect_value(t, r.f.counts[.Detach], 1)
		testing.expect_value(t, r.f.counts[.Release], 5)
		testing.expect_value(t, r.f.counts[.Display], 0)
		testing.expect_value(t, d.w.double_release, 0)
	}
}

// 4b. Retained entry: same hold through run_retained.
@(test)
geometry_startup_retained_entry_holds_teardown :: proc(t: ^testing.T) {
	for slot in 0 ..< 2 {
		for stop in 0 ..< 2 {
			fk: Fake
			rp: Ret_Probe
			cfg, hooks := ret_setup(&fk, &rp)
			sp: Su_Probe
			fk.user = &sp
			sp.f = &fk
			fk.front_script = su_front
			fk.sample_script = su_sample
			sp.ops[slot] = {.Request, .Notify, .Frame, .Teardown}
			if stop == 1 {
				sp.ops[slot] += {.Stop}
			}
			rep := run_retained(cfg, hooks, &rp, 1_000_000)
			testing.expect_value(t, rep.status, Retirement_Status.Done)
			testing.expect(t, sp.ran[slot])
			testing.expect_value(t, sp.effects[slot], 0)
			testing.expect_value(t, sp.outcome[slot], Frame_Outcome.Idle)
			testing.expect(t, !sp.unwind[slot])
			testing.expect(t, !sp.cleanup[slot])
			testing.expect(t, sp.active[slot])
			testing.expect_value(t, fk.counts[.Detach], 1)
			testing.expect_value(t, fk.counts[.Release], 5)
			testing.expect_value(t, rp.closes, 1)
			testing.expect_value(t, rp.releases, 1)
			if stop == 1 {
				testing.expect_value(t, fk.counts[.Display], 0)
				testing.expect_value(t, fk.counts[.Frame_Begin], 0)
			}
			fake_destroy(&fk)
		}
	}
}
