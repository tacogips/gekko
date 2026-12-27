#+test
package window

// Windowless tests of the unattended resident entry (resident_unattended.odin): pure
// decisions, refusals, and the scope driver on the fake backend. No AppKit, window or GPU.

import "core:strings"
import "core:testing"
import "core:time"

@(test)
rdu_decide_exhaustion_is_never_clean :: proc(t: ^testing.T) {
	for c in Rdu_Class {
		n, fx, out := rdu_decide({}, .Exhaust, c, false, .None)
		testing.expect(t, n.quit && n.fail == .Stalled && out == .Stalled)
		testing.expect_value(t, .Return_Failed in fx, c == .Idle)
		testing.expect_value(t, .Stop_Failed in fx, c == .Live)
		testing.expect(t, .Accept_Close not_in fx)
		// An earlier failure is never overwritten, from any class.
		n2, _, out2 := rdu_decide({fail = .Gpu}, .Exhaust, c, false, .None)
		testing.expect(t, n2.fail == .Gpu && n2.quit && out2 == .Gpu)
		// Final reports the attempt's own first failure, else the latch.
		_, _, f1 := rdu_decide(n, .Final, .Ended, false, .Init_Rejected)
		_, _, f2 := rdu_decide(n, .Final, .Ended, false, .None)
		testing.expect(t, f1 == .Init_Rejected && f2 == .Stalled)
	}
	_, _, clean := rdu_decide({}, .Final, .Ended, false, .None)
	testing.expect_value(t, clean, Failure.None)
}

@(test)
rdu_decide_violation_and_quarantine_latch :: proc(t: ^testing.T) {
	n, fx, out := rdu_decide({}, .Violate, .Live, false, .None)
	testing.expect(t, n.quit && n.fail == .Bad_Config && out == .Bad_Config && .Stop_Failed in fx)
	n, fx, out = rdu_decide({fail = .Stalled, quit = true}, .Violate, .Idle, false, .None)
	testing.expect(t, n.fail == .Stalled && .Return_Failed in fx)
	n, fx, out = rdu_decide({}, .Quarantine, .Draining, false, .None)
	testing.expect(t, n.quit && n.fail == .Drain_Timeout && fx == {})
}

@(test)
rdu_close_gate_stall_dominates :: proc(t: ^testing.T) {
	_, fx, _ := rdu_decide({}, .Close_Gate, .Live, false, .None)
	testing.expect(t, fx == {.Accept_Close})
	_, fx2, out := rdu_decide({}, .Close_Gate, .Live, true, .None)
	testing.expect(t, fx2 == {.Stop_Failed} && out == .Stalled)
	for c in Rdu_Class {
		if c != .Live {
			_, fx, _ = rdu_decide({}, .Close_Gate, c, false, .None)
			testing.expect(t, fx == {})
		}
	}
	_, fx, _ = rdu_decide({quit = true, fail = .Stalled}, .Close_Gate, .Live, false, .None)
	testing.expect(t, fx == {})
}

@(test)
rdu_scope_bound_edges :: proc(t: ^testing.T) {
	testing.expect(t, !rdu_scope_expired(RDU_SCOPE_NS - 1, RDU_SCOPE_TURNS - 1))
	testing.expect(t, rdu_scope_expired(RDU_SCOPE_NS, 0))
	testing.expect(t, rdu_scope_expired(0, RDU_SCOPE_TURNS))
	testing.expect(t, rdu_scope_expired(RDU_SCOPE_NS + 1, 0))
	testing.expect(t, rdu_scope_expired(0, RDU_SCOPE_TURNS + 1))
}

@(test)
rdu_config_refusals :: proc(t: ^testing.T) {
	ok := Resident_Request{action = .Open, config = Config{title = "x", width = 1, height = 1, unattended = true}}
	testing.expect(t, !rdu_config_refused(ok))
	bad := ok
	bad.config.unattended = false
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	bad.config.activate = true
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	bad.config.nonactivating = true
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	bad.config.utility_panel = true
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	bad.config.capture_drawable = true
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	be: Backend
	bad.config.backend = &be
	testing.expect(t, rdu_config_refused(bad))
	bad = ok
	bad.hooks.unattended_service = proc(w: ^Window, user: rawptr) {}
	testing.expect(t, rdu_config_refused(bad))
	// Ordinary resident scopes keep refusing the mode.
	testing.expect(t, unattended_refused(ok.config))
}

rdu_noop_turn :: proc(event: Resident_Event, user: rawptr) -> Resident_Request {
	return {}
}

@(test)
rdu_entry_rejections_hold_no_claim :: proc(t: ^testing.T) {
	testing.expect(t, run_claim())
	r := run_resident_unattended(rdu_noop_turn, nil)
	testing.expect_value(t, r.failure, Failure.Nested_Run)
	run_release()
	// nil turn: rejected before AppKit (off the main thread first, else Bad_Config)
	r = run_resident_unattended(nil, nil)
	testing.expect(t, r.failure == .Bad_Config || r.failure == .Not_Main_Thread)
	testing.expect(t, run_claim()) // nothing was left held
	run_release()
}

// ---- scope driver on the fake backend --------------------------------------------------------

Rdu_Scn :: struct {
	d:       Driver,
	f:       Fake,
	p:       Resident_Probe,
	script:  proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request,
	turns:   [Resident_Phase]int,
	ended:   int,
	ended_r: Result,
	first_ended_failure: Failure,
	ended_epoch: u64,
	step:    int,
	cfg:     Config,
}

rdu_scn_turn :: proc(event: Resident_Event, user: rawptr) -> Resident_Request {
	s := (^Rdu_Scn)(user)
	s.turns[event.phase] += 1
	if event.phase == .Ended {
		if s.ended == 0 {
			s.first_ended_failure = event.result.failure
		}
		s.ended += 1
		s.ended_r = event.result
		s.ended_epoch = event.attempt
	}
	return s.script(s, event)
}

rdu_scn_open :: proc(s: ^Rdu_Scn) -> Resident_Request {
	r := Resident_Request{action = .Open, config = s.cfg, hooks = resident_hooks(), user = &s.p}
	return r
}

rdu_scn_run :: proc(s: ^Rdu_Scn, script: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request) -> Result {
	s.script = script
	s.cfg = Config{title = "rdu", width = 800, height = 600, unattended = true}
	fake_init(&s.f)
	rd_init(&s.d, &s.f.b, rdu_scn_turn, s)
	s.d.u = Rdu{on = true, real = false, t0 = time.tick_now()}
	return rd_run(&s.d)
}

@(test)
rdu_reopen_refusal_retires_each_admitted_attempt :: proc(t: ^testing.T) {
	schedules := [?]struct{phase: Res_Phase, epoch: u64, checks, attempts: int, last_failure: Failure} {
		{.Idle, 1, 1, 1, .None},
		// rdu_started, rdu_top, then the check after rd_boundary.
		{.Live, 2, 3, 2, .Bad_Config},
	}
	for schedule in schedules {
		s: Rdu_Scn
		fake_init(&s.f)
		defer fake_destroy(&s.f)
		s.cfg = Config{title = "rdu", width = 800, height = 600, unattended = true}
		s.script = proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
			#partial switch ev.phase {
			case .Idle:
				// A missing refusal must fail the assertions instead of reopening forever.
				if ev.attempt == 2 {return {action = .Quit}}
				return rdu_scn_open(s)
			case .Live:
				return {action = .Close}
			}
			return {}
		}
		rd_init(&s.d, &s.f.b, rdu_scn_turn, &s)
		s.d.u = Rdu{
			on = true,
			t0 = time.tick_now(),
			test = {phase = schedule.phase, epoch = schedule.epoch, remaining = schedule.checks},
		}
		r := rd_run(&s.d)

		testing.expect_value(t, s.ended, schedule.attempts)
		testing.expect_value(t, s.p.closes, schedule.attempts)
		testing.expect_value(t, s.p.inits, schedule.attempts)
		testing.expect_value(t, s.d.rs.starts, schedule.attempts)
		testing.expect_value(t, s.turns[.Idle], schedule.attempts)
		testing.expect_value(t, s.turns[.Live], 1)
		testing.expect_value(t, s.first_ended_failure, Failure.None)
		testing.expect_value(t, s.ended_epoch, u64(schedule.attempts))
		testing.expect_value(t, s.ended_r.failure, schedule.last_failure)
		testing.expect_value(t, s.d.u.test.remaining, 0)
		testing.expect(t, s.d.u.refusal && s.d.u.refused.exists && s.d.u.refused.policy == -1)
		testing.expect(t, s.d.u.latch.quit && s.d.u.latch.fail == .Bad_Config)
		testing.expect_value(t, r.failure, Failure.Bad_Config)
		testing.expect(t, strings.contains(result_diag(&r), "exists=true policy=-1"))
		if schedule.last_failure != .None {
			testing.expect_value(t, result_diag(&s.ended_r), result_diag(&r))
		}
		testing.expect(t, s.d.rs.ph == .Done && !s.d.bad && !s.d.rs.xf && !s.d.u.quarantined)
		testing.expect(t, s.d.w.phase == .Closed)
	}
}

@(test)
rdu_idle_exhaustion_returns_failed_without_native_effects :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		if s.step == 0 {
			s.d.u.turns = RDU_SCOPE_TURNS // this turn (already counted) is the last one allowed
		}
		s.step += 1
		return {} // Wait
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Stalled)
	testing.expect_value(t, s.step, 1)
	testing.expect_value(t, s.ended, 0)
	testing.expect_value(t, s.f.counts[.Preflight], 0)
	testing.expect_value(t, s.f.counts[.Acquire], 0)
	testing.expect(t, s.d.u.latch.quit && s.d.rs.ph == .Done)
}

@(test)
rdu_live_exhaustion_drains_and_ends_once_failed :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			s.d.u.t0 = time.tick_add(s.d.u.t0, time.Duration(-(RDU_SCOPE_NS + 1))) // the bound passes with the window opening
			return rdu_scn_open(s)
		case .Ended:
			return {action = .Open} // a latched scope ignores any reply
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Stalled)
	testing.expect_value(t, s.ended, 1)
	testing.expect_value(t, s.ended_r.failure, Failure.Stalled)
	testing.expect_value(t, s.ended_r.reason, Reason.Failure)
	testing.expect_value(t, s.p.inits, 1)
	testing.expect_value(t, s.p.closes, 1)
	testing.expect_value(t, s.f.counts[.Release], 5)
	testing.expect_value(t, s.f.counts[.Detach], 1)
	testing.expect_value(t, s.turns[.Idle], 1)
	testing.expect_value(t, s.d.rs.starts, 1)
}

@(test)
rdu_turn_bound_exhausts_live_scope :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			return rdu_scn_open(s)
		case .Live:
			if s.turns[.Live] == 1 {
				s.d.u.turns = RDU_SCOPE_TURNS
			}
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Stalled)
	testing.expect_value(t, s.ended, 1)
	testing.expect_value(t, s.p.closes, 1)
	testing.expect(t, s.turns[.Live] <= 2)
}

@(test)
rdu_refused_config_ends_once_with_bad_config :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			r := rdu_scn_open(s)
			r.config.unattended = false
			return r
		case .Ended:
			return {action = .Quit}
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Bad_Config)
	testing.expect_value(t, s.ended, 1)
	testing.expect_value(t, s.f.counts[.Preflight], 0) // never fell through to a backend
	testing.expect_value(t, s.d.rs.epoch, 1)
}

@(test)
rdu_quarantine_retains_everything_and_ends_failed :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			return rdu_scn_open(s)
		case .Live:
			counter_inc(&s.d.w.gpu.submitted) // a real debt that never completes
			return {action = .Close}
		case .Draining:
			s.d.drain_t0 = time.tick_add(s.d.drain_t0, -6 * time.Second)
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Drain_Timeout)
	testing.expect_value(t, s.ended, 1)
	testing.expect_value(t, s.ended_r.gpu.submitted - s.ended_r.gpu.finished, u32(1))
	testing.expect(t, s.d.u.quarantined)
	testing.expect_value(t, s.p.closes, 0) // no host close, no release while debt exists
	testing.expect_value(t, s.f.counts[.Release], 0)
	testing.expect_value(t, s.f.counts[.Close_Native], 0)
	// The test owns the fake: settle the debt, then release.
	counter_inc(&s.d.w.gpu.finished)
	window_cleanup(&s.d.w)
}

@(test)
rdu_late_clean_close_after_stall_fails_stalled :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			return rdu_scn_open(s)
		case .Live:
			s.d.u.last_sub = 0
			s.d.u.progress = time.tick_add(time.tick_now(), -6 * time.Second)
			return {action = .Close}
		case .Ended:
			return {action = .Quit}
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.Stalled)
	testing.expect_value(t, s.ended_r.failure, Failure.Stalled)
	testing.expect_value(t, s.p.closes, 1)
}

@(test)
rdu_reopen_after_init_rejection_is_clean :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			if s.step == 0 {
				s.step = 1
				s.p.reject_init = true
				return rdu_scn_open(s)
			}
			if s.step == 1 {
				s.step = 2
				s.p.reject_init = false
				return rdu_scn_open(s)
			}
			return {action = .Quit}
		case .Live:
			return {action = .Close}
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, s.ended, 2)
	testing.expect_value(t, s.p.inits, 2)
	testing.expect_value(t, s.p.closes, 2)
	testing.expect_value(t, s.d.rs.starts, 2)
	testing.expect_value(t, s.d.rs.epoch, 2)
}

@(test)
rdu_refused_facts_reach_the_result :: proc(t: ^testing.T) {
	violate :: proc(s: ^Rdu_Scn) {
		if s.step < 2 { // step 2: a violation that no reading explains
			s.d.u.refused = {exists = true, policy = 2}
			s.d.u.refusal = true
		}
		rdu_latch(&s.d, .Violate)
	}
	for step in 0 ..< 3 { // Idle, Live, Live without a refused reading
		s: Rdu_Scn
		defer fake_destroy(&s.f)
		s.step = step
		script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
			#partial switch ev.phase {
			case .Idle:
				if s.step == 0 {
					violate(s)
					return {}
				}
				return rdu_scn_open(s)
			case .Live:
				if !s.d.u.latch.quit {
					violate(s)
				}
			}
			return {}
		}
		r := rdu_scn_run(&s, script)
		testing.expect_value(t, r.failure, Failure.Bad_Config)
		testing.expect_value(t, s.ended, 0 if step == 0 else 1)
		text := result_diag(&r)
		if step == 2 {
			testing.expect_value(t, text, "unattended resident scope failed")
		} else {
			testing.expect(t, strings.contains(text, "policy=2 "), text)
		}
		if step == 1 {
			testing.expect(t, strings.contains(result_diag(&s.ended_r), "policy=2 "), result_diag(&s.ended_r))
		}
	}
}

// ---- ordering across clean reopen cycles ----------------------------------------------------

Rdu_Trace :: struct {
	scn:    Rdu_Scn,
	phases: [64]Resident_Phase,
	epochs: [64]u64,
	n:      int,
}

rdu_trace_turn :: proc(event: Resident_Event, user: rawptr) -> Resident_Request {
	tr := (^Rdu_Trace)(user)
	if tr.n < len(tr.phases) {
		tr.phases[tr.n] = event.phase
		tr.epochs[tr.n] = event.attempt
		tr.n += 1
	}
	return rdu_scn_turn(event, &tr.scn)
}

@(test)
rdu_two_clean_cycles_are_ordered_with_distinct_epochs :: proc(t: ^testing.T) {
	tr: Rdu_Trace
	s := &tr.scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			if s.step < 2 {
				s.step += 1
				return rdu_scn_open(s)
			}
			return {action = .Quit}
		case .Live:
			return {action = .Close}
		}
		return {}
	}
	s.script = script
	s.cfg = Config{title = "rdu", width = 800, height = 600, unattended = true}
	fake_init(&s.f)
	rd_init(&s.d, &s.f.b, rdu_trace_turn, &tr)
	s.d.u = Rdu{on = true, real = false, t0 = time.tick_now()}
	r := rd_run(&s.d)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, s.ended, 2)
	// One Ended per admitted attempt, strictly increasing epochs, and a Live turn only
	// between an Idle open and its Ended.
	ended, live := 0, 0
	open := false
	last := u64(0)
	for i in 0 ..< tr.n {
		switch tr.phases[i] {
		case .Idle:
			testing.expect(t, !open)
			open = i + 1 < tr.n && tr.phases[i + 1] != .Idle
		case .Live:
			testing.expect(t, open)
			live += 1
		case .Draining:
			testing.expect(t, open)
		case .Ended:
			testing.expect(t, open)
			testing.expect(t, tr.epochs[i] > last)
			last = tr.epochs[i]
			open = false
			ended += 1
		}
	}
	testing.expect_value(t, ended, 2)
	testing.expect(t, live >= 2)
	testing.expect_value(t, s.d.rs.epoch, u64(2))
	testing.expect_value(t, s.p.inits, 2)
	testing.expect_value(t, s.p.closes, 2)
}

@(test)
rdu_open_during_live_does_not_start_a_second_attempt :: proc(t: ^testing.T) {
	s: Rdu_Scn
	defer fake_destroy(&s.f)
	script :: proc(s: ^Rdu_Scn, ev: Resident_Event) -> Resident_Request {
		#partial switch ev.phase {
		case .Idle:
			if s.step == 0 {
				s.step = 1
				return rdu_scn_open(s)
			}
			return {action = .Quit}
		case .Live:
			if s.turns[.Live] == 1 {
				return rdu_scn_open(s) // not admissible while an attempt is Live
			}
			return {action = .Close}
		}
		return {}
	}
	r := rdu_scn_run(&s, script)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, s.ended, 1)
	testing.expect_value(t, s.p.inits, 1)
	testing.expect_value(t, s.d.rs.starts, 1)
	testing.expect_value(t, s.d.rs.epoch, u64(1))
}
