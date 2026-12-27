#+test
package window

// Scripted scenarios of the resident driver on the fake backend. `Sc` runs the real `rd_run`;
// its `step` callback runs inside the application's turn (depth zero, as its own pump would)
// and applies environment facts (a native close, a GPU completion, a submitted frame) through
// the same package procedures the native delegates and the Metal handler call.
//
// When the scripted actions are exhausted every turn, Ended included, answers Quit.

import "base:intrinsics"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import gm "../metal"

@(private = "file")
Sc :: struct {
	acts:           []Resident_Action,
	i:              int,
	step:           proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool),
	f:              ^Fake,
	d:              ^Driver,
	reject_init:    bool,
	close_in_init:  bool,
	close_in_close: bool,
	draw_mode:      int, // 0 accept, 1 defer the first frame, 2 request close
	deferred:       bool,
	mode:           int,
	flag:           bool,
	phases:         [dynamic]Resident_Phase,
	results:        [dynamic]Result,
	turns:          [Resident_Phase]int,
	inits:          int,
	closes:         int,
	draws:          int,
	t0:             time.Tick,
	t_end:          time.Tick,
	early:          bool,
	delay:          time.Duration,
}

@(private = "file")
sc_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	sc := (^Sc)(user)
	sc.inits += 1
	if sc.close_in_init {
		request_close(w)
	}
	return !sc.reject_init
}

@(private = "file")
sc_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	sc := (^Sc)(user)
	sc.draws += 1
	switch sc.draw_mode {
	case 1:
		if !sc.deferred {
			sc.deferred = true
			window_defer_frame(w)
		}
	case 2:
		request_close(w)
	}
	return true
}

@(private = "file")
sc_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	sc := (^Sc)(user)
	sc.closes += 1
	if sc.close_in_close {
		request_close(w)
	}
}

@(private = "file")
sc_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	sc := (^Sc)(user)
	append(&sc.phases, ev.phase)
	sc.turns[ev.phase] += 1
	if ev.phase == .Ended {
		append(&sc.results, ev.result)
	}
	act := Resident_Action.Quit
	overridden := false
	if sc.step != nil {
		act, overridden = sc.step(sc, ev)
	}
	if !overridden {
		if sc.i < len(sc.acts) {
			act = sc.acts[sc.i]
			sc.i += 1
		} else {
			act = .Quit
		}
	}
	return Resident_Request {
		action = act,
		config = Config{title = "t", width = 100, height = 100},
		hooks = Hooks{init = sc_init, draw = sc_draw, close = sc_close},
		user = sc,
	}
}

// Runs a scenario. The caller already ran fake_init and scripted the fake.
@(private = "file")
sc_run :: proc(sc: ^Sc, fk: ^Fake) -> (r: Result, rs: Res_State) {
	sc.f = fk
	d: Driver
	sc.d = &d
	rd_init(&d, &fk.b, sc_turn, sc)
	r = rd_run(&d)
	rs = d.rs
	sc.t_end = d.drain_t0
	sc.d = nil
	return
}

@(private = "file")
sc_free :: proc(sc: ^Sc, fk: ^Fake) {
	delete(sc.phases)
	delete(sc.results)
	fake_destroy(fk)
}

// Dirties the session and runs one frame cycle: true when a frame was committed.
@(private = "file")
sc_submit :: proc(sc: ^Sc) -> bool {
	w := &sc.d.w
	w.dirty = true
	return window_frame_cycle(w) == .Submitted
}

// The fake detach finishing every outstanding frame, as an already running GPU would.
@(private = "file")
sc_detach_completes :: proc(b: ^Backend, w: ^Window) {
	fake_note(fake_of(b), .Detach)
	for gpu_outstanding(&w.gpu) {
		fake_complete(w, true)
	}
}

@(private = "file")
sc_expect_phases :: proc(t: ^testing.T, sc: ^Sc, want: []Resident_Phase, loc := #caller_location) {
	testing.expect_value(t, len(sc.phases), len(want), loc)
	for i in 0 ..< min(len(want), len(sc.phases)) {
		testing.expect_value(t, sc.phases[i], want[i], loc)
	}
}

@(private = "file")
sc_past :: proc() -> time.Tick {
	return time.tick_add(time.tick_now(), -6 * time.Second)
}

// ---- a stop observed in the same turn must not drop Quit ---------------------------------

@(test)
resident_step_quit_is_latched_while_stopping :: proc(t: ^testing.T) {
	st := Res_State{ph = .Stopping, begun = true, init_e = true, up = true, stopped = true, reason = .Native_Closed, ncl = true, acq = 5, out = 1}
	n, fx := res_step(st, .Turn_Quit, 0)
	testing.expect(t, n.quit)
	testing.expect_value(t, n.ph, Res_Phase.Stopping)
	testing.expect_value(t, n.reason, Reason.Native_Closed)
	testing.expect_value(t, n.out, 1)
	testing.expect_value(t, fx, u16(0))
	for op in ([?]Res_Op{.Turn_Wait, .Turn_Open, .Turn_Close}) {
		m, mfx := res_step(st, op, 0)
		testing.expect_value(t, m, st) // only Quit is accepted while Stopping
		testing.expect_value(t, mfx, u16(0))
	}
	inside := st
	inside.depth = 1
	k, kfx := res_step(inside, .Turn_Quit, 0)
	testing.expect_value(t, k, inside) // never from inside a callback
	testing.expect_value(t, kfx, u16(0))
}

@(private = "file")
sc_stop_then_quit :: proc(t: ^testing.T, mode: int, outstanding: bool, loc := #caller_location) {
	sc := Sc{acts = []Resident_Action{.Open}, mode = mode, flag = outstanding}
	fk: Fake
	fake_init(&fk)
	fk.b.detach = sc_detach_completes
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Ended {
			return .Wait, true // the reply is ignored: Quit was latched in the Live turn
		}
		if ev.phase != .Live {
			return .Wait, false
		}
		if sc.flag {
			sc_submit(sc)
		}
		switch sc.mode {
		case 0:
			window_native_closed(&sc.d.w)
		case 1:
			request_close(&sc.d.w)
		case 2:
			window_fail(&sc.d.w, .Draw_Rejected, "scripted failure")
		}
		return .Quit, true // the decision of the same turn that saw the stop
	}
	r, rs := sc_run(&sc, &fk)
	// The Ended is delivered, its Wait reply is ignored and the run terminates: no Idle after.
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Ended}, loc)
	testing.expect_value(t, rs.ph, Res_Phase.Done, loc)
	testing.expect(t, rs.quit, "quit latched", loc = loc)
	testing.expect_value(t, rs.ended, 1, loc)
	testing.expect_value(t, rs.retires, 1, loc)
	reasons := [3]Reason{.Native_Closed, .Requested, .Failure}
	testing.expect_value(t, r.reason, reasons[mode], loc)
	testing.expect_value(t, r.failure, Failure.Draw_Rejected if mode == 2 else Failure.None, loc)
	if outstanding {
		testing.expect_value(t, r.gpu.submitted, u32(1), loc)
		testing.expect_value(t, r.gpu.finished, u32(1), loc)
	}
	testing.expect_value(t, fk.counts[.Close_Native], 0 if mode == 0 else 1, loc)
	testing.expect_value(t, fk.counts[.Detach], 1, loc)
	testing.expect_value(t, sc.closes, 1, loc)
	testing.expect_value(t, fk.counts[.Release], 5, loc)
}

@(test)
resident_quit_after_same_turn_stop :: proc(t: ^testing.T) {
	for mode in 0 ..< 3 {
		sc_stop_then_quit(t, mode, false)
		sc_stop_then_quit(t, mode, true)
	}
}

// ---- startup failures --------------------------------------------------------------------

@(test)
resident_each_slot_failure_rolls_back_in_reverse :: proc(t: ^testing.T) {
	want_failure := [Slot]Failure {
		.Renderer  = .Renderer,
		.Block     = .Block,
		.View      = .View,
		.Delegates = .Delegate,
		.Timer     = .Timer,
	}
	for slot in Slot {
		sc := Sc{acts = []Resident_Action{.Open, .Quit}}
		fk: Fake
		fake_init(&fk)
		fk.fail_acquire = true
		fk.fail_slot = slot
		r, rs := sc_run(&sc, &fk)
		sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Ended})
		testing.expect_value(t, r.failure, want_failure[slot])
		testing.expect_value(t, r.reason, Reason.Failure)
		acq, rel: [dynamic]Slot
		for e in fk.ledger {
			#partial switch e.op {
			case .Acquire:
				append(&acq, e.slot)
			case .Release:
				append(&rel, e.slot)
			}
		}
		testing.expect_value(t, len(acq), int(slot))
		testing.expect_value(t, len(rel), len(acq))
		for i in 0 ..< min(len(acq), len(rel)) {
			testing.expect_value(t, rel[i], acq[len(acq) - 1 - i]) // exact reverse order
		}
		delete(acq)
		delete(rel)
		// The host never entered init: no host close. A native close only if a view existed.
		testing.expect_value(t, sc.inits, 0)
		testing.expect_value(t, sc.closes, 0)
		testing.expect_value(t, fk.counts[.Close_Native], 1 if slot > .View else 0)
		testing.expect_value(t, rs.ph, Res_Phase.Done)
		testing.expect_value(t, rs.ended, 1)
		sc_free(&sc, &fk)
	}
}

@(test)
resident_init_front_and_metrics_failures :: proc(t: ^testing.T) {
	for mode in 0 ..< 4 {
		sc := Sc{acts = []Resident_Action{.Open, .Wait, .Open, .Quit}, reject_init = mode == 0}
		fk: Fake
		fake_init(&fk)
		switch mode {
		case 1:
			fk.fail_front = true
		case 2:
			fk.fail_sample = true
		case 3:
			fk.metrics = {} // invalid metrics
		}
		sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
			if ev.phase == .Ended && len(sc.results) == 1 { // retry with a fresh host
				sc.reject_init = false
				sc.f.fail_front = false
				sc.f.fail_sample = false
				sc.f.metrics = DEFAULT_METRICS
			}
			return .Wait, false
		}
		r, rs := sc_run(&sc, &fk)
		want := [4]Failure{.Init_Rejected, .Front, .Metrics, .Metrics}
		testing.expect_value(t, len(sc.results), 2)
		if len(sc.results) == 2 {
			testing.expect_value(t, sc.results[0].failure, want[mode])
			testing.expect_value(t, sc.results[0].reason, Reason.Failure)
			testing.expect_value(t, sc.results[1].failure, Failure.None)
		}
		// The host close pairs with init entry even on rejection: one per attempt.
		testing.expect_value(t, sc.inits, 2)
		testing.expect_value(t, sc.closes, 2)
		testing.expect_value(t, fk.counts[.Release], 10)
		testing.expect_value(t, rs.epoch, u64(2))
		testing.expect_value(t, r.reason, Reason.Requested)
		testing.expect_value(t, sc.turns[.Live], 1) // the failed attempt was never reported Live
		sc_free(&sc, &fk)
	}
}

// ---- close during each callback -----------------------------------------------------------

@(test)
resident_close_during_init :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open, .Quit}, close_in_init = true}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	r, _ := sc_run(&sc, &fk)
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Ended})
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, fk.counts[.Front], 0) // stopped during init: never fronted
	testing.expect_value(t, sc.closes, 1)
}

@(test)
resident_close_during_front :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open, .Quit}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	fk.front_script = proc(w: ^Window, fake: ^Fake) {
		request_close(w)
	}
	r, _ := sc_run(&sc, &fk)
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Ended}) // Live was suppressed
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, fk.counts[.Front], 1)
	testing.expect_value(t, fk.counts[.Sample], 0)
	testing.expect_value(t, sc.closes, 1)
}

@(test)
resident_close_during_draw_abandons_the_frame :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}, draw_mode = 2}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Live {
			sc.early = sc_submit(sc)
			return .Wait, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	testing.expect(t, !sc.early, "no frame was committed")
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Ended})
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, r.gpu.submitted, u32(0))
	testing.expect_value(t, fk.counts[.Frame_Commit], 0)
	testing.expect_value(t, fk.counts[.Frame_Abandon], 1)
	testing.expect_value(t, sc.draws, 1)
	testing.expect(t, result_ok(r))
}

@(test)
resident_close_during_close_hook_is_a_noop :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open, .Close, .Quit}, close_in_close = true}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	r, rs := sc_run(&sc, &fk)
	testing.expect_value(t, sc.closes, 1)
	testing.expect_value(t, len(sc.results), 1)
	testing.expect_value(t, rs.ended, 1)
	testing.expect_value(t, fk.counts[.Release], 5)
	testing.expect_value(t, fk.counts[.Close_Native], 1)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect(t, result_ok(r))
}

@(test)
resident_close_during_update :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open, .Wait}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	fk.update_script = proc(w: ^Window, fake: ^Fake) {
		request_close(w)
	}
	r, _ := sc_run(&sc, &fk)
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Ended})
	testing.expect_value(t, fk.counts[.Update], 1)
	testing.expect_value(t, r.reason, Reason.Requested)
}

@(test)
resident_update_is_suppressed_after_a_close_in_the_pump :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Live {
			window_native_closed(&sc.d.w)
			return .Wait, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Ended})
	testing.expect_value(t, fk.counts[.Update], 0)
	testing.expect_value(t, r.reason, Reason.Native_Closed)
}

@(test)
resident_requested_then_native_close_keeps_first_reason :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Live {
			request_close(&sc.d.w)
			window_native_closed(&sc.d.w) // the native close of the same window arrives later
			return .Wait, true
		}
		return .Wait, false
	}
	r, rs := sc_run(&sc, &fk)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, fk.counts[.Close_Native], 0) // the native signal suppresses a second close
	testing.expect_value(t, rs.ended, 1)
	testing.expect_value(t, sc.closes, 1)
}

// ---- completion and shutdown --------------------------------------------------------------

@(test)
resident_multi_frame_drain_holds_every_resource :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		#partial switch ev.phase {
		case .Live:
			for _ in 0 ..< 3 {
				if !sc_submit(sc) {
					sc.early = true
				}
			}
			return .Close, true
		case .Draining:
			if sc.f.counts[.Release] != 0 || sc.f.counts[.Close_Native] != 0 {
				sc.early = true // released before the last frame finished
			}
			fake_complete(&sc.d.w, true)
			return .Wait, true
		}
		return .Wait, false
	}
	r, rs := sc_run(&sc, &fk)
	testing.expect(t, !sc.early, "every frame committed and nothing released early")
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Draining, .Draining, .Draining, .Ended})
	testing.expect_value(t, r.gpu.submitted, u32(3))
	testing.expect_value(t, r.gpu.finished, u32(3))
	testing.expect_value(t, r.gpu.completed, u32(3))
	testing.expect(t, r.gpu.settled)
	testing.expect(t, result_ok(r))
	testing.expect_value(t, fk.counts[.Detach], 1)
	testing.expect_value(t, rs.ended, 1)
	testing.expect_value(t, fk.counts[.Run_Loop], 0)
	testing.expect_value(t, fk.counts[.Loop_Stop], 0)
	testing.expect_value(t, fk.counts[.Loop_Wake], 0)
}

@(test)
resident_async_gpu_error_while_clean_stops_the_session :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Live {
			if sc.turns[.Live] == 1 {
				sc_submit(sc)
			} else {
				fake_complete(&sc.d.w, false) // the frame failed after commit; nothing is drawing
			}
			return .Wait, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Live, .Ended})
	testing.expect_value(t, r.failure, Failure.Gpu)
	testing.expect_value(t, r.reason, Reason.Failure)
	testing.expect_value(t, r.gpu.failed, u32(1))
	testing.expect_value(t, r.gpu.finished, u32(1))
}

@(test)
resident_failed_completion_after_close_is_reported :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		#partial switch ev.phase {
		case .Live:
			sc_submit(sc)
			return .Close, true
		case .Draining:
			fake_complete(&sc.d.w, false)
			return .Wait, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	testing.expect_value(t, r.failure, Failure.Gpu)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, r.gpu.failed, u32(1))
	testing.expect(t, !result_ok(r))
}

@(test)
resident_drain_timeout_then_completion :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		#partial switch ev.phase {
		case .Live:
			sc_submit(sc)
			return .Close, true
		case .Draining:
			if sc.turns[.Draining] == 1 {
				sc.d.drain_t0 = sc_past() // the deadline has passed with work outstanding
			} else {
				// The timeout latched, but nothing was released: only completion authorizes that.
				sc.early = !sc.d.w.drain_timed_out || sc.f.counts[.Release] != 0 || sc.f.counts[.Close_Native] != 0
				fake_complete(&sc.d.w, true)
			}
			return .Wait, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	testing.expect(t, !sc.early, "timeout latched and resources retained until completion")
	sc_expect_phases(t, &sc, []Resident_Phase{.Idle, .Live, .Draining, .Draining, .Ended})
	testing.expect_value(t, r.failure, Failure.Drain_Timeout)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, r.gpu.finished, u32(1))
	testing.expect(t, !result_ok(r))
}

@(test)
resident_drain_timeout_keeps_the_earlier_error :: proc(t: ^testing.T) {
	for published in 0 ..< 2 {
		sc := Sc{acts = []Resident_Action{.Open}, mode = published}
		fk: Fake
		fake_init(&fk)
		sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
			#partial switch ev.phase {
			case .Live:
				sc_submit(sc)
				sc_submit(sc)
				if sc.mode == 0 {
					window_fail(&sc.d.w, .Draw_Rejected, "earlier error")
					return .Wait, true
				}
				return .Close, true
			case .Draining:
				if sc.turns[.Draining] == 1 {
					sc.d.drain_t0 = sc_past()
					if sc.mode == 1 {
						fake_complete(&sc.d.w, false) // a published error wins over the timeout
					}
				} else {
					fake_complete(&sc.d.w, true)
					sc.flag = sc.d.w.drain_timed_out
				}
				return .Wait, true
			}
			return .Wait, false
		}
		r, _ := sc_run(&sc, &fk)
		testing.expect_value(t, r.failure, Failure.Draw_Rejected if published == 0 else Failure.Gpu)
		testing.expect(t, sc.flag, "the timeout latched too")
		testing.expect_value(t, r.gpu.finished, u32(2))
		testing.expect_value(t, len(sc.results), 1)
		sc_free(&sc, &fk)
	}
}

@(private = "file")
Completer :: struct {
	w:         ^Window,
	th:        ^thread.Thread,
	latched:   sync.Sema, // posted by the owner after window_drain_timeout
	completed: sync.Sema, // posted by the completion thread after fake_complete
	budget:    time.Duration, // watchdog only: never the expected path
	watchdog:  bool, // written by the completion thread; read after the join
	hooked:    bool, // set before the thread exists; false: the watchdog is what completes
	refuse:    bool, // set before the run: the launch at detach answers nil
	no_thread: bool, // owner thread: the completion thread could not be created
	launch_failures: int, // owner thread
	fallbacks: int, // owner thread: synchronous settlements by detach itself
	settled:   bool, // owner thread: nothing was outstanding once detach returned
	pending:   bool, // owner thread: a frame was outstanding when the launch was tried
	stranded:  bool, // owner thread: a refused launch left the frame for the drain to find
	joins:     int, // owner thread
	stuck:     bool, // owner thread: the watchdog completion never arrived
	flag_seen: bool, // owner thread: drain_timed_out as the handoff saw it
	posts:     int, // owner thread
}

// Plays the Metal completion thread: finishes the outstanding frame only after the owner handed
// over, once window_drain_timeout had run. The watchdog only unsticks a broken run and records
// that it did, so the test fails on it instead of mistaking it for the timeout.
@(private = "file")
sc_completer :: proc(cm: ^Completer) {
	if !sync.sema_wait_with_timeout(&cm.latched, cm.budget) {
		cm.watchdog = true
	}
	fake_complete(cm.w, true)
	sync.sema_post(&cm.completed)
}

@(private = "file")
sc_drain_latched :: proc(w: ^Window) {
	cm := (^Completer)(fake_of(w.b).user)
	cm.flag_seen = w.drain_timed_out
	cm.posts += 1
	sync.sema_post(&cm.latched)
}

// A quit during the drain, with completion held until the handoff. `delay` holds the one
// draining turn back. Without a hook the watchdog is what completes, and that turn waits for it
// before the deadline is backdated, so the timeout cannot win however late the thread runs.
@(private = "file")
sc_quit_mid_drain :: proc(t: ^testing.T, sc: ^Sc, comp: ^Completer, hooked: bool, delay: time.Duration) -> (r: Result, rs: Res_State) {
	sc.acts = []Resident_Action{.Open}
	defer sc.acts = nil // the literal lives in this frame
	fk: Fake
	fake_init(&fk)
	defer fake_destroy(&fk)
	comp.hooked = hooked
	fk.user = comp
	drain_latched_hook = sc_drain_latched if hooked else nil
	defer drain_latched_hook = nil
	fk.b.detach = proc(b: ^Backend, w: ^Window) {
		fake_note(fake_of(b), .Detach)
		cm := (^Completer)(fake_of(b).user)
		cm.w = w
		// lifetime: comp and the driver's window outlive the thread, which is joined below.
		cm.pending = gpu_outstanding(&w.gpu)
		cm.th = nil if cm.refuse else thread.create_and_start_with_poly_data(cm, sc_completer)
		if cm.th == nil {
			cm.no_thread = true
			cm.launch_failures += 1
			cm.fallbacks += 1
			fake_complete(w, true) // nobody else can: settle it, or the drain never ends
			cm.settled = !gpu_outstanding(&w.gpu)
		}
	}
	sc.delay = delay
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		#partial switch ev.phase {
		case .Live:
			sc_submit(sc)
			return .Close, true
		case .Draining:
			time.sleep(sc.delay) // a late turn
			sc.early = !gpu_outstanding(&sc.d.w.gpu)
			cm := (^Completer)(sc.f.user)
			// Guard of the refused launch: a missing fallback is recorded, then settled here so
			// that the drain cannot strand.
			if cm.refuse && gpu_outstanding(&sc.d.w.gpu) {
				cm.stranded = true
				fake_complete(&sc.d.w, true)
			}
			if !cm.hooked && cm.th != nil {
				cm.stuck = !sync.sema_wait_with_timeout(&cm.completed, 60 * time.Second)
			}
			sc.d.drain_t0 = sc_past()
			sc.t0 = sc.d.drain_t0
			return .Quit, true
		}
		return .Wait, false
	}
	r, rs = sc_run(sc, &fk)
	sc.f = nil // fk ends here
	if comp.th != nil {
		thread.join(comp.th)
		comp.joins += 1
		thread.destroy(comp.th)
	}
	testing.expect(t, comp.no_thread == comp.refuse, "the completion thread could not be created")
	testing.expect(t, !comp.stuck, "fixture failure: the watchdog never completed the frame")
	return
}

@(test)
resident_quit_mid_drain_reuses_the_clock :: proc(t: ^testing.T) {
	comp := Completer{budget = 60 * time.Second}
	sc: Sc
	r, rs := sc_quit_mid_drain(t, &sc, &comp, true, 50 * time.Millisecond)
	defer delete(sc.phases)
	defer delete(sc.results)
	testing.expect(t, !comp.watchdog, "the watchdog completed the frame: the handoff never came")
	testing.expect(t, comp.flag_seen, "the timeout reported without latching drain_timed_out")
	testing.expect_value(t, comp.posts, 1)
	testing.expect(t, !sc.early, "completion was held across the delayed turn")
	testing.expect_value(t, sc.turns[.Draining], 1) // no application turn after the quit
	testing.expect(t, sc.t0 == sc.t_end, "the drain clock was reused, never restarted")
	testing.expect_value(t, r.failure, Failure.Drain_Timeout)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect_value(t, rs.ended, 1)
	testing.expect_value(t, len(sc.results), 1)
	testing.expect_value(t, r.gpu.finished, u32(1))
}

// The watchdog on its own: with no handoff it completes, and says so.
@(test)
resident_quit_watchdog_is_reported :: proc(t: ^testing.T) {
	comp := Completer{budget = 10 * time.Millisecond}
	sc: Sc
	r, _ := sc_quit_mid_drain(t, &sc, &comp, false, 0)
	defer delete(sc.phases)
	defer delete(sc.results)
	testing.expect(t, comp.watchdog)
	testing.expect_value(t, comp.posts, 0)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, r.gpu.finished, u32(1))
}

// The launch itself is refused with one frame outstanding: detach settles it, once and at once,
// there is no thread to join and the drain ends without a timeout.
@(test)
resident_quit_refused_completer_settles_once :: proc(t: ^testing.T) {
	comp := Completer{budget = 60 * time.Second, refuse = true}
	sc: Sc
	r, rs := sc_quit_mid_drain(t, &sc, &comp, false, 0)
	defer delete(sc.phases)
	defer delete(sc.results)
	testing.expect(t, comp.pending, "no frame was outstanding at the refused launch")
	testing.expect_value(t, comp.launch_failures, 1)
	testing.expect_value(t, comp.fallbacks, 1)
	testing.expect(t, comp.settled, "detach returned with the frame outstanding")
	testing.expect(t, !comp.stranded, "the refused launch left the frame to the drain")
	testing.expect_value(t, comp.joins, 0)
	testing.expect(t, comp.th == nil && !comp.watchdog)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, r.gpu.submitted, u32(1))
	testing.expect_value(t, r.gpu.finished, u32(1))
	testing.expect_value(t, rs.ended, 1)
	testing.expect_value(t, len(sc.results), 1)
}

@(test)
resident_host_deferred_draw_submits_nothing :: proc(t: ^testing.T) {
	sc := Sc{acts = []Resident_Action{.Open}, draw_mode = 1}
	fk: Fake
	fake_init(&fk)
	defer sc_free(&sc, &fk)
	sc.step = proc(sc: ^Sc, ev: Resident_Event) -> (Resident_Action, bool) {
		if ev.phase == .Live {
			sc.early = sc_submit(sc) // a deferred frame is not a submission
			sc.flag = sc.d.w.frame_deferral == .Waiting
			return .Close, true
		}
		return .Wait, false
	}
	r, _ := sc_run(&sc, &fk)
	testing.expect(t, !sc.early)
	testing.expect(t, sc.flag, "the host deferral is waiting")
	testing.expect_value(t, fk.counts[.Frame_Abandon], 1)
	testing.expect_value(t, fk.counts[.Frame_Commit], 0)
	testing.expect_value(t, r.gpu.submitted, u32(0))
	testing.expect(t, result_ok(r))
}

// ---- run guard and entry refusals ---------------------------------------------------------

@(private = "file")
sc_dummy_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	return Resident_Request{action = .Quit}
}

@(test)
resident_and_ordinary_run_exclude_each_other :: proc(t: ^testing.T) {
	fk: Fake
	fake_init(&fk)
	defer fake_destroy(&fk)
	cfg := Config{title = "t", width = 100, height = 100, backend = &fk.b}
	// A held guard refuses both entries before anything else happens.
	testing.expect(t, run_claim())
	testing.expect_value(t, run_resident(sc_dummy_turn, nil).failure, Failure.Nested_Run)
	testing.expect_value(t, run(cfg, Hooks{}, nil).failure, Failure.Nested_Run)
	testing.expect_value(t, fk.counts[.Preflight], 0)
	run_release()
	testing.expect(t, run_claim()) // a refused entry owns nothing
	run_release()
}

@(private = "file")
Nest :: struct {
	f:        ^Fake,
	resident: Result,
	ordinary: Result,
}

@(private = "file")
nest_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	n := (^Nest)(user)
	n.resident = run_resident(sc_dummy_turn, nil)
	n.ordinary = run(Config{title = "t", width = 100, height = 100, backend = &n.f.b}, Hooks{}, nil)
	return true
}

@(private = "file")
nest_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	return true
}

@(private = "file")
nest_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {}

@(test)
resident_entry_inside_an_ordinary_run_is_refused :: proc(t: ^testing.T) {
	fk: Fake
	fake_init(&fk)
	defer fake_destroy(&fk)
	fk.loop_script = proc(w: ^Window, fake: ^Fake) {
		request_close(w)
	}
	n := Nest{f = &fk}
	hooks := Hooks{init = nest_init, draw = nest_draw, close = nest_close}
	r := run(Config{title = "t", width = 100, height = 100, backend = &fk.b}, hooks, &n)
	testing.expect_value(t, n.resident.failure, Failure.Nested_Run)
	testing.expect_value(t, n.ordinary.failure, Failure.Nested_Run)
	testing.expect_value(t, fk.counts[.Preflight], 1) // only the outer run reached the backend
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect(t, run_claim()) // released by the outer run
	run_release()
}

@(private = "file")
Off_Main :: struct {
	nil_turn: bool,
	result:   Result,
}

@(private = "file")
sc_off_main :: proc(o: ^Off_Main) {
	if o.nil_turn {
		o.result = run_resident(nil, nil)
	} else {
		o.result = run_resident(sc_dummy_turn, nil)
	}
}

@(test)
resident_entry_off_the_main_thread_is_refused :: proc(t: ^testing.T) {
	for nil_turn in ([?]bool{false, true}) { // the thread check comes before the turn check
		o := Off_Main{nil_turn = nil_turn}
		th := thread.create_and_start_with_poly_data(&o, sc_off_main)
		testing.expect(t, th != nil)
		if th == nil {
			return
		}
		thread.join(th)
		thread.destroy(th)
		testing.expect_value(t, o.result.failure, Failure.Not_Main_Thread)
		testing.expect(t, run_claim()) // the claim was released
		run_release()
	}
	// On the main thread (when the harness runs there) a nil turn is a configuration error.
	if bool(NS.Thread.isMainThreadStatic()) {
		testing.expect_value(t, run_resident(nil, nil).failure, Failure.Bad_Config)
		testing.expect(t, run_claim())
		run_release()
	}
}

// ---- stale native senders ------------------------------------------------------------------

@(test)
resident_health_tick_ignores_old_timers_and_unbound_storage :: proc(t: ^testing.T) {
	fk: Fake
	fake_init(&fk)
	defer fake_destroy(&fk)
	w: Window
	w.b = &fk.b
	w.phase = .Live
	w.callbacks = true
	gpu_record(&w.gpu, false, "late failure") // polling it would fail the session
	cur := (^NS.Timer)(rawptr(uintptr(0x1000)))
	old := (^NS.Timer)(rawptr(uintptr(0x2000)))
	w.native_state.timer = cur
	ak_health_tick(&w, cur) // not bound: torn down or reused storage
	testing.expect_value(t, w.failure, Failure.None)
	w.native_state.bound = true
	ak_health_tick(&w, old) // an old timer
	ak_health_tick(&w, nil)
	testing.expect_value(t, w.failure, Failure.None)
	testing.expect(t, !w.stopped)
	ak_health_tick(&w, cur) // the owned timer polls
	testing.expect_value(t, w.failure, Failure.Gpu)
	testing.expect(t, w.stopped)
}

@(private = "file")
sc_new_delegate :: proc() -> ^NS.Object {
	cls := window_delegate_class()
	if cls == nil {
		return nil
	}
	return intrinsics.objc_send(^NS.Object, intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "alloc"), "init")
}

@(test)
resident_delegate_window_requires_the_bound_owner :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	testing.expect(t, delegate_window(nil) == nil)
	other_object := NS.Object.alloc()->init() // no session slot
	defer other_object->release()
	testing.expect(t, delegate_window(other_object) == nil)

	del := sc_new_delegate()
	testing.expect(t, del != nil)
	if del == nil {
		return
	}
	defer del->release()
	other := NS.Object.alloc()->init()
	defer other->release()
	w: Window
	slot := slot_for(del, DELEGATE_IVAR)
	testing.expect(t, slot != nil)
	if slot == nil {
		return
	}
	slot^ = &w
	testing.expect(t, delegate_window(del) == nil) // not bound
	w.native_state.bound = true
	testing.expect(t, delegate_window(del) == nil) // the storage owns no delegate
	w.native_state.window_delegate = other
	testing.expect(t, delegate_window(del) == nil) // reused storage now owned by another delegate
	w.native_state.window_delegate = del
	testing.expect(t, delegate_window(del) == &w)
	slot^ = nil
	testing.expect(t, delegate_window(del) == nil)
}

@(private = "file")
sc_note :: proc(name: ^NS.String, obj: ^NS.Object) -> ^NS.Notification {
	return intrinsics.objc_send(^NS.Notification, (^NS.Notification)(intrinsics.objc_find_class("NSNotification")), "notificationWithName:object:", name, obj)
}

@(test)
resident_notifications_must_name_the_owned_window :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	fk: Fake
	fake_init(&fk)
	defer fake_destroy(&fk)
	del := sc_new_delegate()
	testing.expect(t, del != nil)
	if del == nil {
		return
	}
	defer del->release()
	mine := NS.Object.alloc()->init()
	defer mine->release()
	theirs := NS.Object.alloc()->init()
	defer theirs->release()
	name := NS.MakeConstantString("GekkoResidentTest")
	mine_note := sc_note(name, mine)
	theirs_note := sc_note(name, theirs)

	w: Window
	w.b = &fk.b
	w.phase = .Live
	w.callbacks = true
	w.native_state.window = (^AK.Window)(rawptr(mine))
	w.native_state.window_delegate = del
	slot := slot_for(del, DELEGATE_IVAR)
	testing.expect(t, slot != nil)
	if slot == nil {
		return
	}
	slot^ = &w
	defer {slot^ = nil}

	testing.expect(t, !note_is_window(&w, nil))
	testing.expect(t, note_is_window(&w, mine_note))
	testing.expect(t, !note_is_window(&w, theirs_note))

	w.native_state.bound = true
	imp_will_close(del, nil, nil)
	imp_will_close(del, nil, theirs_note) // the right delegate, a wrong notification object
	testing.expect(t, !w.native_closed && !w.stopped)
	w.native_state.bound = false // storage no longer bound: an old sender
	imp_will_close(del, nil, mine_note)
	testing.expect(t, !w.native_closed && !w.stopped)
	w.native_state.bound = true
	imp_will_close(del, nil, mine_note)
	testing.expect(t, w.native_closed && w.stopped)
	testing.expect_value(t, w.reason, Reason.Native_Closed)
}
