#+test
package window

import "core:sync"
import "core:time"

// Keeps the file-level imports used when the hooks are compiled out (imports cannot sit in `when`).
@(private = "file")
Rdu_Import_Anchor :: struct {
	m: sync.Mutex,
	t: time.Tick,
}

// Test adapter for the unattended resident replay (tests/resident_unattended/replay). The
// exported part is under `when WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS`, which only that replay
// turns on, so none of it exists in production, in ordinary `odin test window` or in a
// downstream consumer. The adapter owns no transition logic and no expected value: each step
// scripts one environment fact on the fake backend (a submission, a completion, a clock moved
// back) and then calls the shipped driver procedure for that boundary, exactly as rd_run
// sequences them (rdu_top, rd_boundary, rdu_check, rdu_quarantine, rd_deliver_ended).
// Observed columns come from the window, the fake's ledger and the client probe, not from the
// private decision state, wherever an independent source exists.

@(private)
WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS :: #config(WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS, false)

when WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS {

	Rdu_Observation :: struct {
		ph, epoch, quit, lq, lf, wf, ef, out, timed:                  i64,
		starts, ended, hc, rel, quar, rf, res:                         i64,
	}

	Rdu_Harness :: struct {
		d:         Driver,
		f:         Fake, // stable: d.base points at f.b
		p:         Resident_Probe,
		next:      Resident_Request, // what the next turn callback returns
		ready:     bool,
		ended_n:   int,
		ended_f:   Failure, // the failure the client was told with the latest Ended
		b_closes:  int,
		b_release: int,
	}

	rdu_turn :: proc(event: Resident_Event, user: rawptr) -> Resident_Request {
		h := (^Rdu_Harness)(user)
		if event.phase == .Ended {
			h.ended_n += 1
			h.ended_f = event.result.failure
		}
		return h.next
	}

	rdu_req :: proc(h: ^Rdu_Harness, a: Resident_Action, unattended: bool) -> Resident_Request {
		r := Resident_Request{action = a}
		r.config = Config{title = "resident unattended replay", width = 800, height = 600, unattended = unattended}
		r.hooks = resident_hooks()
		r.user = &h.p
		return r
	}

	rdu_test_reset :: proc(h: ^Rdu_Harness) {
		rdu_test_destroy(h)
		h^ = {}
		fake_init(&h.f)
		rd_init(&h.d, &h.f.b, rdu_turn, h)
		h.d.u = Rdu{on = true, real = false, t0 = time.tick_now()}
		h.ready = true
	}

	// Completes outstanding work and unwinds through the production path, then frees the ledger.
	rdu_test_destroy :: proc(h: ^Rdu_Harness) {
		if !h.ready {
			return
		}
		d := &h.d
		for gpu_outstanding(&d.w.gpu) {
			counter_inc(&d.w.gpu.finished)
		}
		d.w.depth = 0
		if d.u.quarantined {
			// The quarantine gave up release. The test owns the fake, so settle it now that the
			// debt was completed above.
			window_cleanup(&d.w)
		} else {
			rd_observe(d)
			if d.rs.ph == .Starting || d.rs.ph == .Live {
				window_request_close(&d.w)
				rd_observe(d)
			}
			rd_unwind(d)
			if d.rs.ph == .Draining && rd_claim(d) {
				rd_cleanup(d)
			}
		}
		fake_destroy(&h.f)
		h.ready = false
	}

	rdu_fcode :: proc(f: Failure) -> i64 {
		#partial switch f {
		case .None:
			return 0
		case .Stalled:
			return 1
		case .Bad_Config:
			return 2
		case .Drain_Timeout:
			return 3
		case .Init_Rejected:
			return 4
		}
		return 9
	}

	rdu_test_observe :: proc(h: ^Rdu_Harness) -> Rdu_Observation {
		d := &h.d
		b2i :: proc(b: bool) -> i64 {
			return 1 if b else 0
		}
		snap := gpu_stats_snapshot(&d.w.gpu)
		o: Rdu_Observation
		o.ph = i64(d.rs.ph)
		o.epoch = i64(d.rs.epoch)
		o.quit = b2i(d.rs.quit)
		o.lq = b2i(d.u.latch.quit)
		o.lf = rdu_fcode(d.u.latch.fail)
		o.wf = rdu_fcode(d.w.failure)
		o.ef = rdu_fcode(d.ended_res.failure)
		o.out = i64(snap.submitted) - i64(snap.finished)
		o.timed = b2i(d.w.drain_timed_out)
		o.starts = i64(d.rs.starts)
		o.ended = i64(h.ended_n)
		o.hc = i64(h.p.closes - h.b_closes)
		o.rel = i64(h.f.counts[.Release] - h.b_release)
		o.quar = b2i(d.u.quarantined)
		o.rf = rdu_fcode(h.ended_f)
		if d.rs.ph == .Done {
			o.res = rdu_fcode(rdu_result(d).failure)
		}
		return o
	}

	rdu_expire_progress :: proc(d: ^Driver) {
		d.u.last_sub = sync.atomic_load(&d.w.gpu.submitted)
		d.u.progress = time.tick_add(time.tick_now(), -6 * time.Second)
	}

	// One replay input. False: an unknown operation.
	rdu_test_step :: proc(h: ^Rdu_Harness, op: string) -> bool {
		d := &h.d
		turn :: proc(h: ^Rdu_Harness, a: Resident_Action, unattended := true) -> u16 {
			h.next = rdu_req(h, a, unattended)
			return rd_turn_step(&h.d)
		}
		open :: proc(h: ^Rdu_Harness, reject: bool) {
			h.b_closes = h.p.closes
			h.b_release = h.f.counts[.Release]
			h.p.reject_init = reject
			fx := turn(h, .Open)
			if fx & FX_START != 0 {
				rd_startup(&h.d)
				rdu_started(&h.d)
			}
			h.p.reject_init = false
		}
		switch op {
		case "open":
			open(h, false)
		case "open_reject":
			open(h, true)
		case "open_bad":
			turn(h, .Open, false)
		case "submit":
			counter_inc(&d.w.gpu.submitted)
			rd_observe(d)
		case "complete":
			counter_inc(&d.w.gpu.finished)
			rd_observe(d)
		case "close":
			turn(h, .Close)
		case "close_late":
			rdu_expire_progress(d)
			turn(h, .Close)
		case "stall":
			rdu_expire_progress(d)
			turn(h, .Wait)
		case "quit":
			turn(h, .Quit)
		case "stale":
			// A decision taken at another phase: it must be discarded as a Wait.
			d.u.entry_ph = .Live if d.rs.ph == .Idle else .Idle
			d.u.entry_epoch = d.rs.epoch
			h.next = rdu_req(h, .Close if d.rs.ph == .Live else .Open, true)
			rd_apply_turn(d, h.next)
		case "step":
			rd_boundary(d)
			rdu_check(d)
		case "ended":
			h.next = rdu_req(h, .Wait, true)
			rd_deliver_ended(d)
		case "ended_quit":
			h.next = rdu_req(h, .Quit, true)
			rd_deliver_ended(d)
		case "exhaust":
			d.u.turns = RDU_SCOPE_TURNS
			rdu_top(d)
		case "violate":
			rdu_latch(d, .Violate)
		case "timeout":
			d.drain_t0 = time.tick_add(d.drain_t0, -6 * time.Second)
			rd_boundary(d)
			rdu_check(d)
			if d.rs.ph == .Draining && d.rs.timed {
				rdu_quarantine(d)
			}
		case:
			return false
		}
		return true
	}
}
