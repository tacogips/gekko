#+build darwin
#+private
package window

// Private part of the resident lifecycle (see resident.odin for the public surface).
//
//   * `res_step` is the decision function: allocation free, total, state plus one input gives
//     the next state and a set of effects. Admission, the serial, quit dominance, stale
//     rejection, the stop gate, drain, retirement and the Ended replies are decided only
//     here, by production and by the Lean/Quint replay alike.
//   * The driver procedures each perform one native effect, or read one observation from
//     the real session, and feed what they saw to `res_step`.
//
// Main thread only. Nothing here pumps an event loop.

import "core:sync"
import "core:time"
import NS "core:sys/darwin/Foundation"

// ---- decision function ------------------------------------------------------------------

Res_Phase :: enum u8 {
	Idle,
	Starting, // reserved and starting; dispatch may be enabled but Live is not reported
	Live,
	Stopping, // the stop gate latched; callbacks are off but input is not yet detached
	Draining, // detached; waiting for submitted work
	Retiring, // cleanup is claimed; no admission until Ended
	Ended,
	Done, // absorbing
}

Res_Op :: enum u8 {
	Turn_Wait,
	Turn_Open, // a == 1: the request carried a backend override
	Turn_Close,
	Turn_Quit,
	Begin, // a == 1: window_begin refused
	Acquire, // a == 1: the slot failed
	Init_Enter,
	Go_Live,
	Stop, // a: res_reason_code of the observed reason
	Fail,
	Native, // a == 1: an event of an old generation
	Submit,
	Finish,
	Detach,
	Drain, // the deadline passed with work outstanding
	Retire, // claims cleanup
	Cleanup,
	Ended_Reply, // a: res_reply_code of the reply
	Enter_Cb,
	Leave_Cb,
	Quarantine, // unattended scope only: the drain deadline passed and debt persisted after a recheck
}

FX_START :: 1 // call window_begin and acquire
FX_STOP :: 2 // the stop gate must be latched on the window
FX_DETACH :: 4
FX_CLEANUP :: 8
FX_ENDED :: 16
FX_UPDATE :: 32
FX_EXIT :: 64
FX_REFUSE :: 128 // Ended without a session: the open carried a backend

RES_SLOTS :: len(Slot)
RES_VIEW_SLOT_COUNT :: int(Slot.View) + 1 // acquired slots that include the view

// Numeric codes of the Lean and Quint models and their replays. They are fixed by those
// contracts and do not follow enum declaration order.
res_reason_code :: proc(r: Reason) -> int {
	switch r {
	case .None:
		return 0
	case .Requested:
		return 1
	case .Native_Closed:
		return 2
	case .Failure:
		return 3
	case .Replaced:
		return 4
	}
	return 0
}

// Replacement ends a content hook lifecycle. It cannot stop a resident session.
res_reason_of_code :: proc(code: int) -> (Reason, bool) {
	for r in Reason {
		if r != .None && r != .Replaced && res_reason_code(r) == code {
			return r, true
		}
	}
	return .None, false
}

res_reply_code :: proc(a: Resident_Action) -> int {
	switch a {
	case .Wait:
		return 0
	case .Open:
		return 1
	case .Close:
		return 2
	case .Quit:
		return 3
	}
	return 0
}

// Private bookkeeping of the driver. Counts are unbounded here; the models bound them.
Res_State :: struct {
	ph:      Res_Phase,
	epoch:   u64, // the latest admitted open, including refused ones
	quit:    bool,
	xf:      bool, // driver failure: serial exhausted
	starts:  int, // attempts that reserved a session
	retires: int, // attempts whose retirement was claimed
	begun:   bool, // window_begin accepted
	init_e:  bool, // the init hook was entered
	up:      bool, // startup observed live
	stopped: bool,
	reason:  Reason, // first stop reason
	err:     bool, // a failure was recorded
	ncl:     bool, // native close signalled or issued
	det:     bool, // detached
	acq:     int, // slots acquired
	rel:     int, // slots released
	out:     int, // submitted minus finished
	depth:   int, // 0 or 1: a callback is on the stack
	timed:   bool,
	hc:      int, // host close hook calls
	nc:      int, // native close calls
	ended:   int, // Ended notifications delivered
	upd:     int, // owner updates
	end_r:   Reason, // the reason of the latest Ended result
	end_e:   bool, // its failure flag
}

res_stop_gate :: proc(s: ^Res_State, reason: Reason, fx: ^u16) {
	s.stopped = true
	s.reason = reason
	s.ph = .Stopping
	fx^ |= FX_STOP
}

res_reserve :: proc(s: ^Res_State) {
	s.starts += 1
	s.ph = .Starting
	s.begun, s.init_e, s.up, s.stopped = false, false, false, false
	s.reason = .None
	s.err, s.ncl, s.det, s.timed = false, false, false, false
	s.acq, s.rel, s.out = 0, 0, 0
	s.hc, s.nc = 0, 0
}

res_in_session :: proc(s: ^Res_State) -> bool {
	return s.ph == .Live || s.ph == .Stopping || s.ph == .Draining || (s.ph == .Starting && s.begun)
}

// The only decision procedure. Total: an input that does not apply is the identity.
res_step :: proc(s0: Res_State, op: Res_Op, a: int) -> (s: Res_State, fx: u16) {
	s = s0
	if s.ph == .Done {
		return
	}
	switch op {
	case .Turn_Wait, .Turn_Open, .Turn_Close, .Turn_Quit:
		if s.depth != 0 || !(s.ph == .Idle || s.ph == .Live || s.ph == .Draining || (op == .Turn_Quit && s.ph == .Stopping)) {
			// (A stop observed in the same turn must not drop a Quit: it is accepted while Stopping.)
			return
		}
		if op == .Turn_Quit {
			s.quit = true // sticky, latched before looking at visibility
			if s.ph == .Idle {
				s.ph = .Done
				fx |= FX_EXIT
			} else if s.ph == .Live {
				res_stop_gate(&s, .Requested, &fx)
			}
			return
		}
		if s.quit {
			return
		}
		#partial switch s.ph {
		case .Idle:
			if op == .Turn_Open {
				if s.epoch == max(u64) {
					s.ph = .Done
					s.xf = true
					fx |= FX_EXIT
					return
				}
				s.epoch += 1
				if a == 1 {
					s.ph = .Ended
					s.end_r = .None
					s.end_e = true
					fx |= FX_ENDED | FX_REFUSE
					return
				}
				res_reserve(&s)
				fx |= FX_START
			}
		case .Live:
			if op == .Turn_Close {
				res_stop_gate(&s, .Requested, &fx)
			} else {
				s.upd += 1
				fx |= FX_UPDATE
			}
		}

	case .Begin:
		if s.depth != 0 || s.ph != .Starting || s.begun {
			return
		}
		if a == 1 {
			s.ph = .Ended
			s.retires += 1
			s.end_r = .None
			s.end_e = true
			s.err = true
			fx |= FX_ENDED
		} else {
			s.begun = true
		}

	case .Acquire:
		if s.ph != .Starting || !s.begun || s.stopped || s.init_e || s.acq >= RES_SLOTS {
			return
		}
		if a == 0 {
			s.acq += 1
		} else {
			s.err = true
			res_stop_gate(&s, .Failure, &fx)
		}

	case .Init_Enter:
		if s.ph == .Starting && s.begun && !s.stopped && s.acq == RES_SLOTS && !s.init_e {
			s.init_e = true
		}

	case .Go_Live:
		if s.ph == .Starting && s.init_e && !s.stopped && !s.up {
			s.ph = .Live
			s.up = true
		}

	case .Stop:
		reason, known := res_reason_of_code(a)
		if known && ((s.ph == .Starting && s.begun) || s.ph == .Live) && !s.stopped {
			res_stop_gate(&s, reason, &fx)
		}

	case .Fail:
		if res_in_session(&s) {
			s.err = true
		}

	case .Native:
		if a == 1 || !res_in_session(&s) || s.ncl || s.det {
			return
		}
		s.ncl = true
		if (s.ph == .Starting || s.ph == .Live) && !s.stopped {
			res_stop_gate(&s, .Native_Closed, &fx)
		}

	case .Submit:
		// Submission freezes at the stop gate. Startup may submit once dispatch is enabled.
		if !s.stopped && (s.ph == .Live || (s.ph == .Starting && s.init_e)) {
			s.out += 1
		}

	case .Finish:
		if s.out > 0 && res_in_session(&s) {
			s.out -= 1
		}

	case .Detach:
		if s.depth == 0 && s.ph == .Stopping {
			s.det = true
			s.ph = .Draining
			fx |= FX_DETACH
		}

	case .Drain:
		// A deadline records a failure; it never authorizes release.
		if s.ph == .Draining && s.out > 0 && !s.timed {
			s.timed = true
			s.err = true
		}

	case .Retire:
		if s.depth == 0 && s.ph == .Draining && s.det && s.out == 0 {
			s.ph = .Retiring
			s.retires += 1
			fx |= FX_CLEANUP
		}

	case .Cleanup:
		if s.depth == 0 && s.ph == .Retiring {
			if s.init_e {
				s.hc = 1 // host close pairs with init entry, even on rejection
			}
			if s.acq >= RES_VIEW_SLOT_COUNT && !s.ncl {
				s.ncl = true
				s.nc = 1 // never a second native close after a native signal
			}
			s.rel = s.acq
			s.ph = .Ended
			s.end_r = s.reason
			s.end_e = s.err
			fx |= FX_ENDED
		}

	case .Ended_Reply:
		if s.depth == 0 && s.ph == .Ended {
			s.ended += 1 // exactly one delivery per Ended
			if a == res_reply_code(.Quit) {
				s.quit = true
			}
			if s.quit {
				s.ph = .Done
				fx |= FX_EXIT
			} else {
				s.ph = .Idle // the payload of Wait, Open and Close is ignored
			}
		}

	case .Enter_Cb:
		if s.depth == 0 && res_in_session(&s) {
			s.depth = 1
		}

	case .Leave_Cb:
		if s.depth == 1 {
			s.depth = 0
		}

	case .Quarantine:
		// Terminal exception: Ended without release. Only after a recorded timeout with
		// debt, detached, at depth zero. Never reachable by ordinary resident scopes.
		if s.depth == 0 && s.ph == .Draining && s.det && s.timed && s.out > 0 {
			s.ph = .Ended
			s.retires += 1
			s.end_r = s.reason
			s.end_e = true
			fx |= FX_ENDED
		}
	}
	return
}

// ---- driver -----------------------------------------------------------------------------

// All driver state. Lives in the scope of `run_resident` (or a test), never on the heap, so
// the Window and Backend copy have stable addresses from the first acquisition through
// cleanup.
Driver :: struct {
	rs:        Res_State,
	w:         Window, // one attempt at a time; reset by window_begin
	be:        Backend, // stable copy that w.b points at
	base:      ^Backend, // the source of the copy
	turn:      proc(event: Resident_Event, user: rawptr) -> Resident_Request,
	user:      rawptr,
	req:       Resident_Request, // the admitted open; borrowed until Ended
	ended_res: Result,
	seen_sub:  u32,
	seen_fin:  u32,
	drain_t0:  time.Tick,
	fx:        u16, // effects since the last reset (observation for tests)
	ret_ended: bool,
	bad:       bool, // an internal contradiction; unreachable by construction
	u:         Rdu, // unattended resident scope (resident_unattended.odin); zero for run_resident
}

rd_init :: proc(d: ^Driver, base: ^Backend, turn: proc(event: Resident_Event, user: rawptr) -> Resident_Request, user: rawptr) {
	d.base = base
	d.turn = turn
	d.user = user
}

// Applies one input through the decision function and records its effects.
rd_step :: proc(d: ^Driver, op: Res_Op, a: int) -> u16 {
	next, fx := res_step(d.rs, op, a)
	d.rs = next
	d.fx |= fx
	return fx
}

rd_sync_depth :: proc(d: ^Driver) {
	d.rs.depth = 1 if callback_active(&d.w) else 0
}

rd_public_phase :: proc(ph: Res_Phase) -> Resident_Phase {
	#partial switch ph {
	case .Idle:
		return .Idle
	case .Live:
		return .Live
	case .Ended:
		return .Ended
	}
	return .Draining
}

// Reads the real session and feeds every new fact, in a fixed order, to the decision
// function: submissions, the stop reason, a failure, a native close, completions.
rd_observe :: proc(d: ^Driver) {
	if !res_in_session(&d.rs) {
		return
	}
	w := &d.w
	rd_sync_depth(d)
	window_poll(w)
	sub := sync.atomic_load(&w.gpu.submitted)
	fin := sync.atomic_load(&w.gpu.finished)
	for d.seen_sub < sub {
		rd_step(d, .Submit, 0)
		d.seen_sub += 1
	}
	if w.stopped && !d.rs.stopped {
		rd_step(d, .Stop, res_reason_code(w.reason))
	}
	if w.failure != .None && !d.rs.err {
		rd_step(d, .Fail, 0)
	}
	if w.native_closed && !d.rs.ncl {
		rd_step(d, .Native, 0)
	}
	for d.seen_fin < fin {
		rd_step(d, .Finish, 0)
		d.seen_fin += 1
	}
}

// ---- startup (one native effect per procedure) ------------------------------------------

rd_begin :: proc(d: ^Driver) -> bool {
	rd_sync_depth(d)
	if d.rs.ph != .Starting || d.rs.begun || d.rs.depth != 0 {
		return false
	}
	NS.scoped_autoreleasepool()
	d.be = d.base^
	d.seen_sub, d.seen_fin = 0, 0
	ok := window_begin(&d.w, d.req.config, d.req.hooks, d.req.user, &d.be)
	if ok {
		d.w.resident = true
		rd_step(d, .Begin, 0)
	} else {
		// The window is already Closed: no detach and no cleanup, only the Ended.
		d.ended_res = window_result(&d.w)
		rd_step(d, .Begin, 1)
	}
	return ok
}

rd_acquire :: proc(d: ^Driver) -> bool {
	s := &d.rs
	if s.ph != .Starting || !s.begun || s.stopped || s.init_e || d.w.acquired == SLOTS_ALL {
		return false
	}
	NS.scoped_autoreleasepool()
	ok := window_acquire_next(&d.w)
	rd_step(d, .Acquire, 0 if ok else 1)
	rd_observe(d)
	return ok
}

// Pairs the host close with init entry (recorded before the hook runs).
rd_init_enter :: proc(d: ^Driver) -> bool {
	s := &d.rs
	if s.ph != .Starting || !s.begun || s.stopped || s.acq != RES_SLOTS || s.init_e {
		return false
	}
	NS.scoped_autoreleasepool()
	rd_step(d, .Init_Enter, 0)
	window_init_hook(&d.w)
	rd_observe(d)
	return true
}

// Enables dispatch, fronts, samples. Live is reported only if the session survived all of it,
// including a stop inside the first display request despite a true return.
rd_go_live :: proc(d: ^Driver) -> bool {
	s := &d.rs
	w := &d.w
	if s.ph != .Starting || !s.init_e || s.stopped || s.up || !w.init_ok {
		return false
	}
	NS.scoped_autoreleasepool()
	ok := window_go_live(w)
	rd_observe(d)
	live := ok && w.phase == .Live && !w.stopped
	if live {
		rd_step(d, .Go_Live, 0)
	} else if !w.stopped {
		window_stop(w, .Failure) // never leave a live phase behind
		rd_observe(d)
	}
	return live
}

rd_startup :: proc(d: ^Driver) {
	if !rd_begin(d) {
		return
	}
	for rd_acquire(d) {
	}
	if rd_init_enter(d) {
		rd_go_live(d)
	}
}

// ---- shutdown ---------------------------------------------------------------------------

// Stopping -> Draining at depth zero, outside native delivery. Starts the drain clock.
rd_unwind :: proc(d: ^Driver) {
	rd_sync_depth(d)
	if d.rs.ph != .Stopping || d.rs.depth != 0 {
		return
	}
	NS.scoped_autoreleasepool()
	fx := rd_step(d, .Detach, 0)
	if fx & FX_DETACH != 0 {
		if !window_unwind_begin(&d.w) {
			d.bad = true
		}
		d.drain_t0 = time.tick_now()
	}
}

rd_expired :: proc(d: ^Driver) -> bool {
	return d.rs.ph == .Draining && drain_deadline_expired(time.tick_since(d.drain_t0))
}

// Claims retirement: only with the detach done, no callback and nothing outstanding.
rd_claim :: proc(d: ^Driver) -> bool {
	rd_observe(d)
	rd_sync_depth(d)
	if d.rs.ph != .Draining {
		return false
	}
	fx := rd_step(d, .Retire, 0)
	return fx & FX_CLEANUP != 0
}

// The claimed cleanup: host close, native close, release in reverse order, then the Ended
// is owed. Never reached without the claim.
rd_cleanup :: proc(d: ^Driver) {
	rd_sync_depth(d)
	if d.rs.ph != .Retiring || d.rs.depth != 0 {
		return
	}
	NS.scoped_autoreleasepool()
	if !window_cleanup(&d.w) {
		d.bad = true
		return
	}
	d.ended_res = window_result(&d.w)
	rd_step(d, .Cleanup, 0)
}

// The drain deadline: polls a published GPU error first so that error wins, then latches
// the timeout once. The resources stay retained.
rd_deadline :: proc(d: ^Driver) {
	rd_observe(d)
	if d.rs.ph == .Draining && d.rs.out > 0 && !d.rs.timed {
		window_drain_timeout(&d.w)
		rd_step(d, .Drain, 0)
		rd_observe(d)
	}
}

// One bounded drain servicing.
rd_drain :: proc(d: ^Driver, expired: bool) {
	rd_observe(d)
	if d.rs.ph != .Draining {
		return
	}
	if expired {
		rd_deadline(d)
	}
	if rd_claim(d) {
		rd_cleanup(d)
	}
}

// Brings the session to rest at an application boundary.
rd_boundary :: proc(d: ^Driver) {
	rd_observe(d)
	rd_unwind(d)
	if d.rs.ph == .Draining {
		rd_drain(d, rd_expired(d))
	}
}

// ---- turns ------------------------------------------------------------------------------

// Applies one decision made at some earlier entry snapshot. The real session is reconciled
// first, so a close that happened inside the caller's pump wins over a stale Live decision.
rd_apply_turn :: proc(d: ^Driver, req: Resident_Request) -> u16 {
	rd_observe(d)
	rd_sync_depth(d)
	op: Res_Op
	a := 0
	req := req
	if d.u.on && req.action != .Quit && (d.rs.ph != d.u.entry_ph || d.rs.epoch != d.u.entry_epoch) {
		req.action = .Wait // stale: decided at another phase or epoch (a Quit stays sticky)
	}
	if d.u.on && req.action == .Close && d.rs.ph == .Live {
		// A late clean Close never outranks an expired progress budget.
		n, cfx, out := rdu_decide(d.u.latch, .Close_Gate, .Live, rdu_stalled(d), .None)
		d.u.latch = n
		if .Stop_Failed in cfx {
			window_fail(&d.w, out, "no commit within the unattended stall bound")
			rd_observe(d)
		}
	}
	switch req.action {
	case .Wait:
		op = .Turn_Wait
	case .Open:
		op = .Turn_Open
		if d.u.on {
			if rdu_config_refused(req) {
				a = 1
			}
		} else if unattended_refused(req.config) || req.config.backend != nil || req.config.capture_drawable || req.config.nonactivating {
			a = 1
		}
	case .Close:
		op = .Turn_Close
	case .Quit:
		op = .Turn_Quit
	}
	fx := rd_step(d, op, a)
	if fx & FX_START != 0 {
		d.req = req
		d.u.tag = d.rs.epoch
	}
	if fx & FX_REFUSE != 0 {
		d.ended_res = Result{failure = .Bad_Config}
	}
	if fx & FX_STOP != 0 {
		NS.scoped_autoreleasepool()
		window_request_close(&d.w)
		rd_observe(d)
	}
	if fx & FX_UPDATE != 0 {
		// At depth zero, outside dispatch: let AppKit apply deferred display state.
		if d.u.on {
			rdu_pump(d)
		} else {
			NS.scoped_autoreleasepool()
			if d.be.update != nil && deliverable(&d.w) {
				d.be.update(&d.be, &d.w)
				rd_observe(d)
			}
		}
	}
	return fx
}

// Calls the application's turn for an Idle, Live or Draining boundary and applies its
// decision. The decision is associated with this entry snapshot.
rd_turn_step :: proc(d: ^Driver) -> u16 {
	ph := d.rs.ph
	if !(ph == .Idle || ph == .Live || ph == .Draining) || callback_active(&d.w) {
		return 0
	}
	ev := Resident_Event{phase = rd_public_phase(ph), attempt = d.rs.epoch}
	if d.u.on {
		d.u.turns += 1
		d.u.entry_ph, d.u.entry_epoch = ph, d.rs.epoch
	}
	req: Resident_Request
	{
		NS.scoped_autoreleasepool()
		req = d.turn(ev, d.user)
	}
	rdu_check(d)
	return rd_apply_turn(d, req)
}

// Delivers one Ended after the old session was released, then applies the reply.
rd_deliver_ended :: proc(d: ^Driver) {
	rd_sync_depth(d)
	if d.rs.ph != .Ended || d.rs.depth != 0 {
		return
	}
	if d.u.on {
		rdu_deliver_ended(d)
		return
	}
	ev := Resident_Event{phase = .Ended, attempt = d.rs.epoch, result = d.ended_res}
	req: Resident_Request
	{
		NS.scoped_autoreleasepool()
		req = d.turn(ev, d.user)
	}
	d.req = {} // the borrow of the open ends with its Ended
	rd_step(d, .Ended_Reply, res_reply_code(req.action))
	if d.rs.ph == .Done {
		d.ret_ended = true
	}
}

rd_result :: proc(d: ^Driver) -> Result {
	if d.u.on {
		return rdu_result(d)
	}
	if d.rs.xf {
		return Result{failure = .Bad_Config}
	}
	if d.ret_ended {
		return d.ended_res
	}
	return Result{}
}

// The resident scope. After quit nothing more is asked of the application: the remaining
// drain uses sleeping waits and the same clock, then the final Ended is delivered.
rd_run :: proc(d: ^Driver) -> Result {
	for d.rs.ph != .Done {
		if d.bad {
			d.rs.ph = .Done
			d.rs.xf = true
			break
		}
		rdu_top(d)
		if d.rs.ph == .Done {
			break
		}
		rd_boundary(d)
		was_live := d.rs.ph == .Live
		rdu_check(d)
		if was_live && d.rs.ph == .Stopping && d.u.latch.quit {
			continue // unwind the newly stopped attempt at the next boundary
		}
		if d.u.on && d.rs.ph == .Draining && d.rs.timed && rdu_quarantine(d) {
			continue
		}
		#partial switch d.rs.ph {
		case .Done:
		case .Ended:
			rd_deliver_ended(d)
		case .Idle, .Live, .Draining:
			if d.rs.quit {
				if d.rs.ph != .Draining {
					d.bad = true
				} else {
					time.sleep(time.Millisecond)
				}
				continue
			}
			fx := rd_turn_step(d)
			if fx & FX_START != 0 {
				rd_startup(d)
				if d.u.on {
					rdu_started(d)
				}
			} else if d.u.on && d.rs.ph != .Live {
				time.sleep(time.Millisecond) // brief sleeping wait: no spin and no timer
			}
		case:
			d.bad = true // Starting, Stopping or Retiring cannot persist across a boundary
		}
	}
	return rd_result(d)
}
