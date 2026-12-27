#+build darwin
package window

// Finite unattended resident sessions (impl-plans/gekko-quiet-resident/design.md).
//
// `run_resident_unattended` is `run_resident` for a finite client that must open, retire and
// reopen ordinary UI without ever showing, ordering, activating or keying a window and without
// a status item. It reuses the resident driver (res_step and the rd_* boundaries), the real
// unattended backend and one `ak_unattended_turn` opportunity per eligible owner update. The
// client's turn callback is its nonactivating data pump; the driver owns scheduling, supplies
// no timer and never pumps an event loop.
//
// The decisions private to this mode are `rdu_decide` and `rdu_scope_expired`: allocation free,
// total, and replayed by tests/resident_unattended against the Lean contract and Quint model.
//
// Terminal exception: when the five-second drain deadline passes with GPU work still
// outstanding after a recheck, the attempt is quarantined. The heap-allocated driver (and with
// it the Window, whose Gpu_Stats the Metal completion handlers point at) and every native
// resource it references are intentionally never closed, released or freed, the process-wide
// run claim stays held so no later session is admitted, and one failed Ended carrying the
// outstanding counts is delivered before the scope returns. Late completions then land in
// live process-owned memory. A timeout never counts as completion.

import "base:runtime"
import "core:sync"
import "core:time"
import NS "core:sys/darwin/Foundation"

// The whole finite scope: wall clock and turn callbacks, whichever comes first.
RDU_SCOPE_NS :: i64(30_000_000_000)
RDU_SCOPE_TURNS :: 100_000

// ---- decisions ---------------------------------------------------------------------------

// Coarse phase the decision needs; the driver's Res_Phase maps onto it.
Rdu_Class :: enum u8 {
	Idle,
	Live,
	Draining, // Starting, Stopping, Draining and Retiring: no admission, nothing to stop
	Ended,
}

Rdu_Op :: enum u8 {
	Exhaust, // the scope bound was reached
	Violate, // a process, window, owner or forbidden-call contract was broken
	Stall, // the Live attempt exceeded its progress budget
	Close_Gate, // the client asked to close a Live attempt; flag: the stall budget is spent
	Quarantine, // the drain deadline passed with debt that persisted after a recheck
	Final, // the Result is formed; wf is the attempt's own first failure
}

Rdu_Fx_Bit :: enum u8 {
	Return_Failed, // Idle: leave the scope with a failed Result
	Stop_Failed, // Live: stop the attempt with Reason.Failure and the failure in `out`
	Accept_Close, // the clean close may be applied
}

Rdu_Fx :: bit_set[Rdu_Fx_Bit;u8]

// The failure latch of the whole scope. `fail` is the first scope failure, `quit` a sticky
// terminal request: after it nothing is admitted and no client Idle turn happens.
Rdu_Latch :: struct {
	fail: Failure,
	quit: bool,
}

@(private)
rdu_scope_expired :: proc(elapsed_ns: i64, turns: int) -> bool {
	return elapsed_ns >= RDU_SCOPE_NS || turns >= RDU_SCOPE_TURNS
}

// Exhaustion is never a clean quit: it latches Failure.Stalled (Bad_Config for a violation,
// Drain_Timeout for quarantine) without overwriting an earlier failure. `out` is the failure
// to apply to a Live stop, or the Result failure for Final.
@(private)
rdu_decide :: proc(l: Rdu_Latch, op: Rdu_Op, c: Rdu_Class, flag: bool, wf: Failure) -> (n: Rdu_Latch, fx: Rdu_Fx, out: Failure) {
	n = l
	switch op {
	case .Exhaust, .Violate:
		f := Failure.Stalled if op == .Exhaust else Failure.Bad_Config
		if n.fail == .None {
			n.fail = f
		}
		n.quit = true
		out = n.fail
		#partial switch c {
		case .Idle:
			fx += {.Return_Failed}
		case .Live:
			fx += {.Stop_Failed}
		}
	case .Stall:
		out = .Stalled
		if c == .Live {
			fx += {.Stop_Failed}
		}
	case .Close_Gate:
		out = .Stalled
		if c == .Live && !n.quit && n.fail == .None {
			if flag {
				fx += {.Stop_Failed} // a late clean Close never outranks the expired budget
			} else {
				fx += {.Accept_Close}
			}
		}
	case .Quarantine:
		if n.fail == .None {
			n.fail = .Drain_Timeout
		}
		n.quit = true
		out = n.fail
	case .Final:
		out = wf if wf != .None else n.fail
	}
	return
}

// ---- driver state --------------------------------------------------------------------------

// Per-scope state of the unattended mode, embedded in Driver. Tests may move the clocks
// (t0, progress, Driver.drain_t0) and counters (turns) to reach a bound without waiting.
Rdu :: struct {
	on:          bool, // the unattended entry owns this driver
	real:        bool, // process and window probes are meaningful (false for fake backends)
	latch:       Rdu_Latch,
	quarantined: bool,
	t0:          time.Tick, // scope start
	turns:       int, // client turn callbacks (Ended included)
	forb0:       u32, // forbidden-call counter at entry
	tag:         u64, // epoch of the bound attempt
	entry_ph:    Res_Phase, // phase and epoch of the turn being decided
	entry_epoch: u64,
	last_sub:    u32, // submissions seen by the progress clock of this attempt
	progress:    time.Tick, // last submission, or attempt start
	refused:     Unattended_Process_Facts, // the first refused reading of the scope
	refusal:     bool, // `refused` is set
	test:        Rdu_Test,
}

when ODIN_TEST {
	Rdu_Test :: struct {
		phase: Res_Phase,
		epoch: u64,
		remaining: int, // matching checks until the scripted refusal
	}
} else {
	Rdu_Test :: struct {}
}

rdu_class :: proc(d: ^Driver) -> Rdu_Class {
	#partial switch d.rs.ph {
	case .Idle, .Done:
		return .Idle
	case .Live:
		return .Live
	case .Ended:
		return .Ended
	}
	return .Draining
}

// Applies one latch decision and its effects through the driver's own steps.
rdu_latch :: proc(d: ^Driver, op: Rdu_Op) {
	n, fx, out := rdu_decide(d.u.latch, op, rdu_class(d), false, .None)
	d.u.latch = n
	if .Stop_Failed in fx {
		msg := "unattended resident scope failed"
		buf: [DIAG_CAPACITY]u8 // window_fail copies the message
		if op == .Violate && d.u.refusal {
			msg = unattended_facts_text(buf[:], d.u.refused)
		}
		window_fail(&d.w, out, msg)
		rd_observe(d)
	}
	if n.quit {
		rd_step(d, .Turn_Quit, 0) // identity unless Idle, Live, Stopping or Draining at depth zero
	}
}

// True while a session owns a real native window: bound, never released.
rdu_bound :: proc(d: ^Driver) -> bool {
	#partial switch d.rs.ph {
	case .Live, .Stopping, .Draining:
		return .View in d.w.acquired && .View not_in d.w.released
	}
	return false
}

// Process inertia, forbidden calls since entry, and for a bound session: a real owned
// window, matching owner, backend, hooks and attempt tag, and no key, main or visible state.
// Missing observations fail closed.
rdu_verify :: proc(d: ^Driver) -> bool {
	if !d.u.real {
		when ODIN_TEST {
			if d.u.test.remaining > 0 && d.rs.ph == d.u.test.phase && d.rs.epoch == d.u.test.epoch {
				d.u.test.remaining -= 1
				if d.u.test.remaining == 0 {
					facts := Unattended_Process_Facts{exists = true, policy = -1}
					if !unattended_facts_inert(facts) {
						if !d.u.refusal {
							d.u.refused, d.u.refusal = facts, true
						}
						return false
					}
				}
			}
		}
		return true
	}
	if unattended_forbidden_count() != d.u.forb0 {
		return false
	}
	facts := unattended_process_facts()
	if !unattended_facts_inert(facts) {
		if !d.u.refusal {
			d.u.refused, d.u.refusal = facts, true
		}
		return false
	}
	if !rdu_bound(d) {
		return true
	}
	w := &d.w
	if w.native_state.window == nil || w.native_state.view == nil || w.b != &d.be || !w.config.unattended ||
	   w.hooks.unattended_service != nil || w.user != d.req.user || d.u.tag != d.rs.epoch ||
	   d.be.front != ak_unattended_front || d.be.preflight != ak_unattended_preflight {
		return false
	}
	st := unattended_window_state(w)
	return !st.key && !st.main && !st.visible
}

rdu_check :: proc(d: ^Driver) {
	if d.u.on && !d.u.latch.quit && !rdu_verify(d) {
		rdu_latch(d, .Violate)
	}
}

// A scope that failed on a refused reading says what that reading saw.
rdu_describe :: proc(d: ^Driver, r: ^Result) {
	if d.u.refusal && r.failure == .Bad_Config && r.diag_len == 0 {
		r.diag_len = len(unattended_facts_text(r.diag[:], d.u.refused))
	}
}

// Loop top: contract, then scope bound.
rdu_top :: proc(d: ^Driver) {
	if !d.u.on || d.u.latch.quit {
		return
	}
	rdu_check(d)
	if d.u.latch.quit {
		return
	}
	if rdu_scope_expired(i64(time.tick_since(d.u.t0)), d.u.turns) {
		rdu_latch(d, .Exhaust)
	}
}

// Renews the progress origin only on new submissions.
rdu_stalled :: proc(d: ^Driver) -> bool {
	sub := sync.atomic_load(&d.w.gpu.submitted)
	if sub != d.u.last_sub {
		d.u.last_sub = sub
		d.u.progress = time.tick_now()
	}
	return unattended_stall_expired(i64(time.tick_since(d.u.progress)))
}

// A new attempt starts with fresh progress accounting.
rdu_started :: proc(d: ^Driver) {
	rdu_check(d)
	if d.rs.ph == .Live {
		d.u.last_sub = sync.atomic_load(&d.w.gpu.submitted)
		d.u.progress = time.tick_now()
	}
}

// Admission of an Open in this mode: the config must carry the explicit mode and be fully
// supported; a supplied service hook would be silently lost, so it is refused too.
rdu_config_refused :: proc(req: Resident_Request) -> bool {
	return !req.config.unattended || unattended_config_failure(req.config, false) != .None || req.config.backend != nil ||
		req.hooks.unattended_service != nil
}

// The nonactivating update: exactly one turn opportunity of the real unattended loop.
rdu_pump :: proc(d: ^Driver) {
	w := &d.w
	if !deliverable(w) || callback_active(w) {
		return
	}
	NS.scoped_autoreleasepool()
	ak_unattended_turn(w, &d.u.last_sub, &d.u.progress)
	rd_observe(d)
	rdu_check(d)
}

// Quarantine: the deadline passed, the barrier was rechecked and debt remains.
rdu_quarantine :: proc(d: ^Driver) -> bool {
	rd_observe(d)
	rd_sync_depth(d)
	if d.rs.ph != .Draining || !d.rs.timed || d.rs.out == 0 || d.rs.depth != 0 {
		return false
	}
	if rd_step(d, .Quarantine, 0) & FX_ENDED == 0 {
		return false
	}
	d.ended_res = window_result(&d.w)
	d.u.quarantined = true
	d.u.latch, _, _ = rdu_decide(d.u.latch, .Quarantine, .Draining, false, .None)
	return true
}

// One Ended; the latched scope forces the terminal reply and patches the first failure.
rdu_deliver_ended :: proc(d: ^Driver) {
	rd_sync_depth(d)
	if d.rs.ph != .Ended || d.rs.depth != 0 {
		return
	}
	rdu_check(d)
	_, _, out := rdu_decide(d.u.latch, .Final, .Ended, false, d.ended_res.failure)
	d.ended_res.failure = out
	rdu_describe(d, &d.ended_res)
	ev := Resident_Event{phase = .Ended, attempt = d.rs.epoch, result = d.ended_res}
	req: Resident_Request
	{
		NS.scoped_autoreleasepool()
		req = d.turn(ev, d.user)
	}
	d.req = {}
	reply := int(req.action)
	if d.u.latch.quit {
		reply = int(Resident_Action.Quit)
	}
	rd_step(d, .Ended_Reply, reply)
	if d.rs.ph == .Done {
		d.ret_ended = true
	}
	rdu_check(d)
}

rdu_result :: proc(d: ^Driver) -> Result {
	rdu_check(d)
	r: Result
	if d.rs.xf {
		return Result{failure = .Bad_Config}
	}
	if d.ret_ended {
		r = d.ended_res
	}
	_, _, out := rdu_decide(d.u.latch, .Final, .Ended, false, r.failure)
	r.failure = out
	rdu_describe(d, &r)
	return r
}

// ---- entry -----------------------------------------------------------------------------------

// Runs a finite resident scope without ever showing a window. Same turn, user and Result
// contract as run_resident, with these differences:
//   * every admitted Open must set Config.unattended and nothing the mode refuses
//     (activation, backend, capture, panel, nonactivating, appearance, an unattended_service
//     hook); the attempt then ends with Bad_Config and one Ended
//   * a fresh process gets an inert accessory application; an eligible one is reused; any
//     other state is rejected unchanged
//   * each Live turn gives the real unattended loop one opportunity to draw. The client's
//     turn is its data pump and must neither block nor touch the desktop
//   * the scope is bounded to 30 seconds or 100,000 turns; exhaustion fails with
//     Failure.Stalled and never returns as a clean quit
// Main thread only. Ordinary run, run_retained and run_resident keep refusing
// Config.unattended.
run_resident_unattended :: proc(
	turn: proc(event: Resident_Event, user: rawptr) -> Resident_Request,
	user: rawptr,
) -> Result {
	if !run_claim() {
		return Result{failure = .Nested_Run}
	}
	if !bool(NS.Thread.isMainThreadStatic()) {
		run_release()
		return Result{failure = .Not_Main_Thread}
	}
	if turn == nil {
		run_release()
		return Result{failure = .Bad_Config}
	}
	if f := ak_unattended_preflight(&unattended_backend); f != .None {
		run_release()
		return Result{failure = f}
	}
	// Entering a scope stays as strict as choosing the singleton, whatever an observation accepts.
	facts := unattended_process_facts()
	if unattended_singleton_decide(unattended_singleton_probe(facts)) != .Reuse {
		run_release()
		refused := Result{failure = .Bad_Config}
		refused.diag_len = len(unattended_facts_text(refused.diag[:], facts))
		return refused
	}
	d := new(Driver, runtime.heap_allocator())
	if d == nil {
		run_release()
		return Result{failure = .Allocation}
	}
	rd_init(d, &unattended_backend, turn, user)
	d.u = Rdu{on = true, real = true, forb0 = unattended_forbidden_count(), t0 = time.tick_now()}
	r := rd_run(d)
	if d.u.quarantined {
		return r // driver and claim are retained on purpose (see the header)
	}
	free(d, runtime.heap_allocator())
	run_release()
	return r
}
