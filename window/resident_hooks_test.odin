#+test
package window

// Test adapter for the resident replay. The exported part is under
// `when WINDOW_RESIDENT_TEST_HOOKS`, which only tests/resident_window/replay turns on, so
// none of it exists in production, in ordinary `odin test window`, or in a downstream
// consumer. The adapter owns no transition logic and no expected value. Each step scripts
// one environment fact on the fake backend (a close request, a completion, a failing slot),
// then calls the production driver procedure for that boundary and copies what the real
// session and the independent fake counters show.

import gm "../metal"

@(private)
WINDOW_RESIDENT_TEST_HOOKS :: #config(WINDOW_RESIDENT_TEST_HOOKS, false)

// Package-private hook state and procedures: present in every test build, never exported.
@(private)
Resident_Probe :: struct {
	inits, closes, draws: int,
	reject_init:          bool,
	close_in_init:        bool,
	front_mode:           int,
}

@(private)
resident_probe_of :: proc(user: rawptr) -> ^Resident_Probe {
	return (^Resident_Probe)(user)
}

@(private)
resident_h_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := resident_probe_of(user)
	p.inits += 1
	if p.close_in_init {
		request_close(w)
	}
	return !p.reject_init
}

@(private)
resident_h_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	resident_probe_of(user).draws += 1
	return true
}

@(private)
resident_h_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	resident_probe_of(user).closes += 1
}

@(private)
resident_hooks :: proc() -> Hooks {
	return Hooks{init = resident_h_init, draw = resident_h_draw, close = resident_h_close}
}

when WINDOW_RESIDENT_TEST_HOOKS {
	// Every compared column as an integer. Window-derived columns come from the real session
	// and the fake's ledger, not from the driver's private bookkeeping, wherever one exists.
	Resident_Observation :: struct {
		ph, ehi, elo, quit, xf, starts, retires, begun, init_e, up:  i64,
		acq, rel, stopped, reason, err, ncl, det, out, depth, timed: i64,
		hc, nc, ended, upd, end_r, end_e, fx:                         i64,
		pph, pquit, preason, perr, pstarts, pretires, pended, pupd:  i64,
		pehi, pelo:                                                   i64,
	}

	Resident_Harness :: struct {
		d:          Driver,
		f:          Fake, // stable: d.base points at f.b
		p:          Resident_Probe,
		ready:      bool,
		next:       Resident_Request, // what the next turn callback returns
		turns:      [Resident_Phase]int,
		ended_n:    int,
		ended_base: int,
		b_detach:   int,
		b_native:   int,
		b_release:  int,
		b_acquire:  int,
		b_inits:    int,
		b_closes:   int,
		prev:       Resident_Observation,
	}

	// Runs inside the fake's front, as a reentrant native call.
	resident_front_script :: proc(w: ^Window, f: ^Fake) {
		h := (^Resident_Harness)(f.user)
		switch h.p.front_mode {
		case 2:
			request_close(w)
		case 3, 4, 5:
			// The startup guard now refuses any frame during front, so the product can no
			// longer commit here. The lifecycle model still has rows with a submission
			// at this point; account for one directly so those rows stay replayable.
			w.dirty = true
			window_frame_cycle(w) // refused with Idle while the startup guard is held
			counter_inc(&w.gpu.submitted)
			if h.p.front_mode == 3 {
				request_close(w)
			} else if h.p.front_mode == 4 {
				f.fail_front = true
			}
		}
	}

	resident_turn :: proc(event: Resident_Event, user: rawptr) -> Resident_Request {
		h := (^Resident_Harness)(user)
		h.turns[event.phase] += 1
		if event.phase == .Ended {
			h.ended_n += 1
		}
		return h.next
	}

	// A payload is always supplied; the driver must ignore it unless it admits an open.
	resident_request :: proc(h: ^Resident_Harness, action: Resident_Action, override: bool) -> Resident_Request {
		r := Resident_Request{action = action}
		r.config = Config{title = "resident replay", width = 800, height = 600}
		r.hooks = resident_hooks()
		r.user = &h.p
		if override {
			r.config.backend = &h.f.b
		}
		return r
	}

	// fixture 0: the zero state. fixture 1: Idle at max(u64) - 1 with no resources and
	// consistent history (one earlier attempt, retired and delivered).
	resident_test_reset :: proc(h: ^Resident_Harness, fixture: int) -> bool {
		if fixture < 0 || fixture > 1 {
			return false
		}
		resident_test_destroy(h)
		h^ = {}
		fake_init(&h.f)
		h.f.user = h
		h.f.front_script = resident_front_script
		rd_init(&h.d, &h.f.b, resident_turn, h)
		if fixture == 1 {
			h.d.rs.epoch = max(u64) - 1
			h.d.rs.starts = 1
			h.d.rs.retires = 1
			h.d.rs.ended = 1
			h.d.rs.end_r = .Requested
			h.d.ended_res.reason = .Requested
			h.ended_base = 1
		}
		h.ready = true
		h.prev = resident_test_observe(h)
		return true
	}

	// Completes outstanding work and unwinds through the production path so even a truncated
	// trace releases everything, then frees the fake's ledger.
	resident_test_destroy :: proc(h: ^Resident_Harness) {
		if !h.ready {
			return
		}
		d := &h.d
		for gpu_outstanding(&d.w.gpu) {
			fake_complete(&d.w, true)
		}
		d.w.depth = 0
		rd_observe(d)
		if d.rs.ph == .Starting || d.rs.ph == .Live {
			window_request_close(&d.w)
			rd_observe(d)
		}
		rd_unwind(d)
		if d.rs.ph == .Draining && rd_claim(d) {
			rd_cleanup(d)
		}
		fake_destroy(&h.f)
		h.ready = false
	}

	resident_test_observe :: proc(h: ^Resident_Harness) -> Resident_Observation {
		d := &h.d
		w := &d.w
		s := &d.rs
		o: Resident_Observation
		b2i :: proc(b: bool) -> i64 {
			return 1 if b else 0
		}
		// Per-attempt columns of a reserved attempt that has not begun are zero: there is no
		// window of this attempt yet. The Window still holds the previous one.
		fresh := s.ph == .Starting && !s.begun
		o.ph = i64(s.ph)
		o.ehi = i64(s.epoch >> 32)
		o.elo = i64(s.epoch & 0xFFFFFFFF)
		o.quit = b2i(s.quit)
		o.xf = b2i(s.xf)
		o.starts = i64(s.starts)
		o.retires = i64(s.retires)
		o.begun = b2i(s.begun)
		o.up = b2i(s.up)
		o.ended = i64(h.ended_n + h.ended_base)
		o.upd = i64(h.f.counts[.Update])
		o.end_r = i64(res_reason_code(d.ended_res.reason))
		o.end_e = b2i(d.ended_res.failure != .None)
		o.fx = i64(d.fx)
		if !fresh {
			snap := gpu_stats_snapshot(&w.gpu)
			o.init_e = i64(h.p.inits - h.b_inits)
			o.acq = i64(h.f.counts[.Acquire] - h.b_acquire)
			o.rel = i64(h.f.counts[.Release] - h.b_release)
			o.stopped = b2i(w.stopped)
			o.reason = i64(res_reason_code(w.reason))
			o.err = b2i(w.failure != .None)
			o.ncl = b2i(w.native_closed)
			o.det = i64(h.f.counts[.Detach] - h.b_detach)
			o.out = i64(snap.submitted) - i64(snap.finished)
			o.depth = 1 if w.depth > 0 else 0
			o.timed = b2i(w.drain_timed_out)
			o.hc = i64(h.p.closes - h.b_closes)
			o.nc = i64(h.f.counts[.Close_Native] - h.b_native)
		}
		// The previous-step columns are the observation taken before the step.
		o.pph = h.prev.ph
		o.pquit = h.prev.quit
		o.preason = h.prev.reason
		o.perr = h.prev.err
		o.pstarts = h.prev.starts
		o.pretires = h.prev.retires
		o.pended = h.prev.ended
		o.pupd = h.prev.upd
		o.pehi = h.prev.ehi
		o.pelo = h.prev.elo
		return o
	}

	// Per-attempt baselines are taken when the production driver reserves an attempt.
	resident_rebase :: proc(h: ^Resident_Harness) {
		h.b_detach = h.f.counts[.Detach]
		h.b_native = h.f.counts[.Close_Native]
		h.b_release = h.f.counts[.Release]
		h.b_acquire = h.f.counts[.Acquire]
		h.b_inits = h.p.inits
		h.b_closes = h.p.closes
	}

	resident_turn_op :: proc(h: ^Resident_Harness, action: Resident_Action, override: bool) {
		h.next = resident_request(h, action, override)
		before := h.d.rs.starts
		if h.d.w.depth > 0 || h.d.rs.ph == .Stopping {
			// A stop during the pump leaves a pending reply from the Live turn.
			// Apply it directly, without dispatching a new turn after the stop.
			rd_apply_turn(&h.d, h.next)
		} else {
			rd_turn_step(&h.d)
		}
		if h.d.rs.starts > before {
			resident_rebase(h)
		}
	}

	// The reply a trace code names, by the driver's own encoding.
	resident_reply_of_code :: proc(code: int) -> (Resident_Action, bool) {
		for a in Resident_Action {
			if res_reply_code(a) == code {
				return a, true
			}
		}
		return .Wait, false
	}

	// Executes one replay input with the production driver. False: an unknown operation or an
	// argument outside the operation's domain.
	resident_test_step :: proc(h: ^Resident_Harness, op: string, arg: int) -> bool {
		if !h.ready {
			return false
		}
		d := &h.d
		w := &d.w
		f := &h.f
		h.prev = resident_test_observe(h)
		d.fx = 0
		switch op {
		case "turn_wait":
			resident_turn_op(h, .Wait, false)
		case "turn_open":
			if arg < 0 || arg > 1 {
				return false
			}
			resident_turn_op(h, .Open, arg == 1)
		case "turn_close":
			resident_turn_op(h, .Close, false)
		case "turn_quit":
			resident_turn_op(h, .Quit, false)
		case "begin":
			if arg < 0 || arg > 1 {
				return false
			}
			if arg == 1 {
				f.preflight_fail = .Nested_Run
			}
			rd_begin(d)
			f.preflight_fail = .None
		case "acquire":
			if arg < 0 || arg > 1 {
				return false
			}
			if arg == 1 {
				f.fail_acquire = true
				f.fail_slot = Slot(card(w.acquired))
			}
			rd_acquire(d)
			f.fail_acquire = false
		case "init_enter":
			if arg < 0 || arg > 2 {
				return false
			}
			h.p.reject_init = arg == 1
			h.p.close_in_init = arg == 2
			rd_init_enter(d)
			h.p.reject_init, h.p.close_in_init = false, false
		case "go_live":
			if arg < 0 || arg > 6 {
				return false
			}
			f.fail_front = arg == 1
			f.fail_sample = arg == 6
			h.p.front_mode = arg if arg >= 2 && arg <= 5 else 0
			rd_go_live(d)
			f.fail_front, f.fail_sample = false, false
			h.p.front_mode = 0
		case "req_close":
			request_close(w)
			rd_observe(d)
		case "native_close":
			if arg < 0 || arg > 1 {
				return false
			}
			// Once detached there is no delegate to forward a native callback.
			if arg == 0 && res_in_session(&d.rs) && !d.rs.det {
				window_native_closed(w)
				rd_observe(d)
			} else {
				rd_step(d, .Native, arg) // stale generation or no attached delegate
			}
		case "submit":
			w.dirty = true
			window_frame_cycle(w)
			rd_observe(d)
		case "finish":
			if arg < 0 || arg > 1 {
				return false
			}
			// A synthetic Metal callback needs an actual outstanding command buffer.
			// Still exercise the decision procedure for an inapplicable completion.
			snap := gpu_stats_snapshot(&w.gpu)
			if res_in_session(&d.rs) && snap.finished < snap.submitted {
				fake_complete(w, arg == 0)
				rd_observe(d)
			} else {
				rd_step(d, .Finish, 0)
			}
		case "detach":
			rd_unwind(d)
		case "drain_timeout":
			rd_deadline(d)
		case "retire":
			rd_claim(d)
		case "cleanup":
			rd_cleanup(d)
		case "ended_reply":
			action, known := resident_reply_of_code(arg)
			if !known {
				return false
			}
			h.next = resident_request(h, action, action == .Open)
			rd_deliver_ended(d)
		case "enter_cb":
			if res_in_session(&d.rs) && w.depth == 0 {
				w.depth = 1
			}
			rd_sync_depth(d)
		case "leave_cb":
			if w.depth == 1 {
				w.depth = 0
			}
			rd_sync_depth(d)
		case:
			return false
		}
		return true
	}
}
