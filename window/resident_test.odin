#+test
package window

// Windowless tests of the resident driver through the real `rd_run` loop on the fake
// backend: no native window, no application, no GPU. The replay in tests/resident_window
// compares the same production step function with the Lean and Quint models.

import "core:testing"
import gm "../metal"

@(private = "file")
Rt :: struct {
	acts:         []Resident_Action,
	i:            int,
	override:     bool, // the open requests carry a backend
	refuse_first: bool, // preflight refuses until the first Ended is delivered
	phases:       [dynamic]Resident_Phase,
	results:      [dynamic]Result,
	inits:        int,
	closes:       int,
	f:            ^Fake,
}

@(private = "file")
rt_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	(^Rt)(user).inits += 1
	return true
}

@(private = "file")
rt_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	return true
}

@(private = "file")
rt_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	(^Rt)(user).closes += 1
}

@(private = "file")
rt_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	s := (^Rt)(user)
	append(&s.phases, ev.phase)
	if ev.phase == .Ended {
		append(&s.results, ev.result)
		s.f.preflight_fail = .None
	}
	act := Resident_Action.Quit
	if s.i < len(s.acts) {
		act = s.acts[s.i]
		s.i += 1
	}
	r := Resident_Request {
		action = act,
		config = Config{title = "t", width = 100, height = 100},
		hooks  = Hooks{init = rt_init, draw = rt_draw, close = rt_close},
		user   = s,
	}
	if s.override {
		r.config.backend = &s.f.b
	}
	return r
}

@(private = "file")
rt_run :: proc(s: ^Rt, f: ^Fake, epoch: u64 = 0) -> (r: Result, rs: Res_State) {
	fake_init(f)
	s.f = f
	if s.refuse_first {
		f.preflight_fail = .Nested_Run
	}
	d: Driver
	rd_init(&d, &f.b, rt_turn, s)
	d.rs.epoch = epoch
	r = rd_run(&d)
	rs = d.rs
	return
}

@(private = "file")
rt_free :: proc(s: ^Rt, f: ^Fake) {
	delete(s.phases)
	delete(s.results)
	fake_destroy(f)
}

@(test)
resident_open_close_reopen_quit :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Open, .Close, .Wait, .Open, .Quit}}
	f: Fake
	defer rt_free(&s, &f)
	r, rs := rt_run(&s, &f)
	want := [?]Resident_Phase{.Idle, .Live, .Ended, .Idle, .Live, .Ended}
	testing.expect_value(t, len(s.phases), len(want))
	for i in 0 ..< min(len(want), len(s.phases)) {
		testing.expect_value(t, s.phases[i], want[i])
	}
	testing.expect_value(t, rs.ph, Res_Phase.Done)
	testing.expect_value(t, rs.starts, 2)
	testing.expect_value(t, rs.retires, 2)
	testing.expect_value(t, rs.ended, 2)
	testing.expect_value(t, rs.epoch, u64(2))
	testing.expect_value(t, f.counts[.Preflight], 2)
	testing.expect_value(t, f.counts[.Acquire], 10)
	testing.expect_value(t, f.counts[.Release], 10)
	testing.expect_value(t, f.counts[.Detach], 2)
	testing.expect_value(t, f.counts[.Close_Native], 2)
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, f.counts[.Prepare_Loop], 0)
	testing.expect_value(t, s.inits, 2)
	testing.expect_value(t, s.closes, 2)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, r.reason, Reason.Requested)
	testing.expect(t, result_ok(r))
	testing.expect_value(t, len(s.results), 2)
}

@(test)
resident_idle_quit_is_empty_success :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Quit}}
	f: Fake
	defer rt_free(&s, &f)
	r, rs := rt_run(&s, &f)
	testing.expect_value(t, rs.ph, Res_Phase.Done)
	testing.expect_value(t, len(s.phases), 1)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, f.counts[.Preflight], 0)
	testing.expect_value(t, f.counts[.Acquire], 0)
	testing.expect_value(t, len(s.results), 0)
}

@(test)
resident_live_wait_updates_the_owner :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Open, .Wait, .Open, .Close, .Quit}}
	f: Fake
	defer rt_free(&s, &f)
	_, rs := rt_run(&s, &f)
	// Live + Wait and Live + Open each refresh once and never reopen or restart.
	testing.expect_value(t, rs.starts, 1)
	testing.expect_value(t, f.counts[.Update], 2)
	testing.expect_value(t, f.counts[.Front], 1)
	testing.expect_value(t, f.counts[.Preflight], 1)
}

@(test)
resident_backend_override_is_refused_before_begin :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Open, .Quit}, override = true}
	f: Fake
	defer rt_free(&s, &f)
	r, rs := rt_run(&s, &f)
	testing.expect_value(t, f.counts[.Preflight], 0)
	testing.expect_value(t, rs.epoch, u64(1))
	testing.expect_value(t, rs.starts, 0)
	testing.expect_value(t, len(s.results), 1)
	if len(s.results) == 1 {
		testing.expect_value(t, s.results[0].failure, Failure.Bad_Config)
		testing.expect_value(t, s.results[0].reason, Reason.None)
	}
	// Quit from that Ended returns the Ended's own result.
	testing.expect_value(t, r.failure, Failure.Bad_Config)
}

@(test)
resident_refused_begin_retries :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Open, .Wait, .Open, .Close, .Quit}, refuse_first = true}
	f: Fake
	defer rt_free(&s, &f)
	r, rs := rt_run(&s, &f)
	testing.expect_value(t, len(s.results), 2)
	if len(s.results) == 2 {
		testing.expect_value(t, s.results[0].failure, Failure.Nested_Run)
		testing.expect_value(t, s.results[1].failure, Failure.None)
	}
	testing.expect_value(t, f.counts[.Preflight], 2)
	testing.expect_value(t, f.counts[.Acquire], 5) // the refused attempt acquired nothing
	testing.expect_value(t, rs.epoch, u64(2))
	testing.expect_value(t, r.failure, Failure.None)
}

@(test)
resident_serial_exhaustion_fails_without_ended :: proc(t: ^testing.T) {
	s := Rt{acts = []Resident_Action{.Wait, .Close, .Open}}
	f: Fake
	defer rt_free(&s, &f)
	r, rs := rt_run(&s, &f, max(u64))
	testing.expect_value(t, r.failure, Failure.Bad_Config)
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, rs.epoch, max(u64)) // no wrap
	testing.expect_value(t, len(s.results), 0)
	testing.expect_value(t, f.counts[.Preflight], 0)
}

@(test)
resident_step_is_total_and_done_is_absorbing :: proc(t: ^testing.T) {
	st := Res_State{ph = .Done}
	for op in Res_Op {
		for a in 0 ..= 3 {
			n, fx := res_step(st, op, a)
			testing.expect_value(t, n, st)
			testing.expect_value(t, fx, u16(0))
		}
	}
}

@(test)
resident_quit_dominates_open :: proc(t: ^testing.T) {
	st := Res_State{ph = .Draining, det = true, out = 1}
	st, _ = res_step(st, .Turn_Quit, 0)
	testing.expect(t, st.quit)
	n, fx := res_step(st, .Turn_Open, 0)
	testing.expect_value(t, n, st)
	testing.expect_value(t, fx, u16(0))
	// Idle + Quit ends without any session.
	idle, ifx := res_step(Res_State{}, .Turn_Quit, 0)
	testing.expect_value(t, idle.ph, Res_Phase.Done)
	testing.expect(t, ifx & FX_EXIT != 0)
}

@(test)
resident_retire_needs_no_outstanding_work :: proc(t: ^testing.T) {
	st := Res_State{ph = .Draining, det = true, out = 1}
	n, fx := res_step(st, .Retire, 0)
	testing.expect_value(t, n, st) // outstanding work blocks the claim
	testing.expect_value(t, fx, u16(0))
	st.out = 0
	n, fx = res_step(st, .Retire, 0)
	testing.expect_value(t, n.ph, Res_Phase.Retiring)
	testing.expect(t, fx & FX_CLEANUP != 0)
}

@(test)
resident_stale_native_event_is_ignored :: proc(t: ^testing.T) {
	st := Res_State{ph = .Live, begun = true, init_e = true, up = true, acq = 5}
	n, fx := res_step(st, .Native, 1)
	testing.expect_value(t, n, st)
	testing.expect_value(t, fx, u16(0))
	n, _ = res_step(st, .Native, 0)
	testing.expect(t, n.ncl)
	testing.expect_value(t, n.ph, Res_Phase.Stopping)
	testing.expect_value(t, n.reason, Reason.Native_Closed)
}
