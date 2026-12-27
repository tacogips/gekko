#+test
package window

// The resident decision's view of the acquisition order, the stop reasons and the Ended
// replies, checked against the real session on the fake backend: every acquired prefix,
// every reason, and all four replies on both resident paths.

import "core:testing"
import "core:time"

// What the real session does after `n` acquisitions and a stop: native closes and releases.
@(private = "file")
real_prefix :: proc(t: ^testing.T, n: int) -> (closes, releases: int) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	if !testing.expect(t, window_begin(&w, test_config(&f), probe_hooks(), &Probe{}, &f.b)) {return}
	for _ in 0 ..< n {testing.expect(t, window_acquire_next(&w))}
	window_request_close(&w) // Starting windows stop too
	testing.expect(t, finish(&w))
	return f.counts[.Close_Native], f.counts[.Release]
}

@(test)
resident_decision_follows_the_acquisition_order :: proc(t: ^testing.T) {
	for n in 0 ..= len(Slot) {
		st, _ := res_step(Res_State{}, .Turn_Open, 0)
		st, _ = res_step(st, .Begin, 0)
		for _ in 0 ..< n {st, _ = res_step(st, .Acquire, 0)}
		testing.expect_value(t, st.acq, n)
		// The init hook is admitted only after the whole order.
		entered, _ := res_step(st, .Init_Enter, 0)
		testing.expectf(t, entered.init_e == (n == len(Slot)), "init after %d slots", n)
		st, _ = res_step(st, .Stop, 1)
		st, _ = res_step(st, .Detach, 0)
		st, _ = res_step(st, .Retire, 0)
		st, _ = res_step(st, .Cleanup, 0)
		closes, releases := real_prefix(t, n)
		testing.expectf(t, st.nc == closes, "prefix %d: decided %d native closes, session %d", n, st.nc, closes)
		testing.expectf(t, st.rel == releases, "prefix %d: decided %d releases, session %d", n, st.rel, releases)
	}
}

@(test)
resident_stop_reason_codes_are_stable :: proc(t: ^testing.T) {
	want := [3]Reason{.Requested, .Native_Closed, .Failure}
	for reason, i in want {
		st, _ := res_step(Res_State{}, .Turn_Open, 0)
		st, _ = res_step(st, .Begin, 0)
		st, _ = res_step(st, .Stop, i + 1)
		testing.expect_value(t, int(st.reason), int(reason))
		// The first stop wins.
		later, _ := res_step(st, .Stop, 1 + (i + 1) % 3)
		testing.expect_value(t, int(later.reason), int(reason))
	}
	for bad in ([?]int{0, 4, -1}) {
		st, _ := res_step(Res_State{}, .Turn_Open, 0)
		st, _ = res_step(st, .Begin, 0)
		st, _ = res_step(st, .Stop, bad)
		testing.expect(t, !st.stopped)
	}
}

@(private = "file")
Reply :: struct {
	reply:       Resident_Action,
	step:        int,
	idle_after:  int,
	ended:       bool,
}

@(private = "file")
reply_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	s := (^Reply)(user)
	hooks := Hooks{draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {return true}}
	if ev.phase == .Ended {
		s.ended = true
		return {action = s.reply, config = Config{title = "r", width = 8, height = 8}, hooks = hooks}
	}
	if s.ended {
		s.idle_after += 1
		return {action = .Quit}
	}
	s.step += 1
	action := Resident_Action.Open if ev.phase == .Idle else Resident_Action.Close
	return {action = action, config = Config{title = "r", width = 8, height = 8}, hooks = hooks}
}

// Only Quit ends the scope; the other three replies are followed by one more idle turn.
@(test)
resident_ended_replies_on_both_paths :: proc(t: ^testing.T) {
	for reply in Resident_Action {
		for unattended in ([?]bool{false, true}) {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			s := Reply{reply = reply}
			d: Driver
			// The unattended entry admits only requests that carry the mode.
			turn := proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
				r := reply_turn(ev, user)
				r.config.unattended = true
				return r
			}
			rd_init(&d, &f.b, turn if unattended else reply_turn, &s)
			if unattended {d.u = Rdu{on = true, t0 = time.tick_now()}}
			rd_run(&d)
			testing.expectf(t, s.ended, "%v unattended=%v: no Ended", reply, unattended)
			testing.expectf(t, s.idle_after == (0 if reply == .Quit else 1), "%v unattended=%v: %d idle turns after Ended", reply, unattended, s.idle_after)
		}
	}
}

when WINDOW_RESIDENT_TEST_HOOKS {
	// The trace codes are fixed by the models: each must decode to the action it names, whatever
	// the declaration order of Resident_Action, and only Open carries the backend override.
	@(test)
	resident_ended_reply_decodes_by_code :: proc(t: ^testing.T) {
		expected := [4]Resident_Action{.Wait, .Open, .Close, .Quit} // indexed by trace code
		h := new(Resident_Harness)
		if !testing.expect(t, h != nil) {return}
		defer free(h)
		for want, code in expected {
			testing.expect(t, resident_test_reset(h, 0))
			defer resident_test_destroy(h)
			testing.expect(t, resident_test_step(h, "turn_open", 1))
			testing.expect_value(t, h.d.rs.ph, Res_Phase.Ended)
			ended := h.d.rs.ended
			testing.expectf(t, resident_test_step(h, "ended_reply", code), "code %d refused", code)
			testing.expectf(t, h.next.action == want, "code %d decoded to %v, want %v", code, h.next.action, want)
			testing.expect_value(t, h.next.config.backend != nil, want == .Open)
			testing.expect_value(t, h.d.rs.ended, ended + 1)
			testing.expect_value(t, h.d.rs.ph, Res_Phase.Done if want == .Quit else Res_Phase.Idle)
		}
		for bad in ([?]int{-1, 4}) {
			testing.expect(t, resident_test_reset(h, 0))
			defer resident_test_destroy(h)
			testing.expect(t, resident_test_step(h, "turn_open", 1))
			ended, delivered := h.d.rs.ended, h.ended_n
			testing.expectf(t, !resident_test_step(h, "ended_reply", bad), "code %d accepted", bad)
			testing.expect_value(t, h.d.rs.ended, ended)
			testing.expect_value(t, h.ended_n, delivered)
			testing.expect_value(t, h.d.rs.ph, Res_Phase.Ended)
		}
	}
}
