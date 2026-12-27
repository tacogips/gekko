#+build darwin
package window

// Retained window retirement: bounded return from `run_retained` with an
// opaque checked owner, owner-thread progress after the loop returns, host
// reconciliation and dependent release with a valid renderer, and final
// destruction only after release returns. See window/retirement/design.md.
//
// Caller contract (summary): the caller keeps `user`, its allocator (durable,
// supporting free), `config.title`, an injected backend and all callback code
// pinned and alive until Done, keeps worker callback contexts alive through
// their last access, and makes hooks nonblocking; a hook that never returns
// cannot be interrupted. The budget bounds only this library's voluntary
// drain wait, never a blocked native call or a nonreturning hook.

import "base:runtime"
import "core:mem"
import "core:sync"
import "core:time"
import gm "../metal"
import NS "core:sys/darwin/Foundation"
import retdec "./retirement"

Retirement :: distinct u64

Retirement_Status :: enum u8 {
	Invalid,
	Pending,
	Done,
	Wrong_Thread,
	Busy,
	Stale,
}

Retirement_Report :: struct {
	status:    Retirement_Status,
	owner:     Retirement,
	result:    Result,
	timed_out: bool,
}

// `disposition` is called exactly once per actual draw, after commit (true)
// or after abandon on every noncommit exit (false). `reconcile` is called
// once per owner turn at zero GPU debt (and once per progress turn at
// positive debt, consent ignored there); true means release can finish
// synchronously. `release` destroys renderer-dependent host objects with a
// still-valid renderer and returns.
Retained_Hooks :: struct {
	live:         Hooks,
	disposition:  proc(user: rawptr, sequence: u32, committed: bool),
	reconcile:    proc(user: rawptr, renderer: ^gm.Renderer, snapshot: Gpu_Snapshot) -> bool,
	release:      proc(user: rawptr, renderer: ^gm.Renderer),
}

@(private)
RET_SLOTS :: 5000
@(private)
RET_SLEEP_CAP_NS :: i64(1_000_000)

// Private retained owner. One allocation per attempt, stable address, freed
// only on Done with the caller's original allocator.
@(private)
Retained_Owner :: struct {
	gen:          u64,
	busy:         bool,
	w:            Window,
	hooks:        Retained_Hooks,
	user:         rawptr,
	ctx:          runtime.Context,
	alloc:        mem.Allocator,
	cfg:          Config,
	be:           ^Backend,
	budget:       i64,
	state:        retdec.State,
	started:      bool,
	submitted:    u32,
	quarantined:  bool,
	tick0:        time.Tick,
	slots_left:   int,
	elapsed_seen: bool,
	last_elapsed: i64,
	// Injected monotonic clock/sleeper for tests; nil is the production tick.
	clock:        proc(owner: ^Retained_Owner) -> i64,
	sleeper:      proc(owner: ^Retained_Owner, ns: i64),
}

@(private = "package")
g_ret_owner: ^Retained_Owner

@(private = "package")
g_ret_next: u64 // last issued generation; never reused, even on rollback

@(private)
ret_main_thread :: proc() -> bool {
	return bool(NS.Thread.isMainThreadStatic())
}

@(private)
ret_failure_report :: proc(f: Failure, msg: string) -> Retirement_Report {
	r := Result{failure = f}
	n := min(len(msg), len(r.diag))
	copy(r.diag[:n], msg[:n])
	r.diag_len = n
	return Retirement_Report{status = .Done, owner = 0, result = r, timed_out = false}
}

@(private)
ret_call_error :: proc(s: Retirement_Status) -> Retirement_Report {
	return Retirement_Report{status = s, owner = 0, result = {}, timed_out = false}
}

@(private)
ret_hooks_valid :: proc(h: Retained_Hooks) -> bool {
	return h.disposition != nil && h.reconcile != nil && h.release != nil &&
		h.live.init != nil && h.live.draw != nil && h.live.close != nil
}

// Opt-in retained session. Returns Pending with a nonzero checked owner when
// the bounded drain expires or the host defers at zero debt; the caller then
// drives `retirement_progress` on the main thread. Done ends every borrow.
run_retained :: proc(config: Config, hooks: Retained_Hooks, user: rawptr, budget_ns: i64) -> Retirement_Report {
	return ret_run_retained(config, hooks, user, budget_ns, nil, nil)
}

// Production entry with an injectable clock/sleeper (elapsed nanoseconds
// since the stop tick) for tests. Nil procedures select production behavior.
@(private)
ret_run_retained :: proc(
	config: Config,
	hooks: Retained_Hooks,
	user: rawptr,
	budget_ns: i64,
	clock: proc(owner: ^Retained_Owner) -> i64,
	sleeper: proc(owner: ^Retained_Owner, ns: i64),
) -> Retirement_Report {
	if !ret_main_thread() {
		return ret_call_error(.Wrong_Thread)
	}
	if !run_claim() {
		return ret_failure_report(.Nested_Run, "a window session is already running")
	}
	// The process guard is held across the whole pending gap and released
	// only after the owner is freed on Done (see below and
	// `retirement_progress`); early Done returns release it here.
	if unattended_refused(config) || config.capture_drawable || config.nonactivating || budget_ns < 0 || budget_ns > DRAIN_DEADLINE_NS || !ret_hooks_valid(hooks) {
		run_release()
		return ret_failure_report(.Bad_Config, "invalid retained retirement configuration")
	}
	if g_ret_next == max(u64) {
		run_release()
		return ret_failure_report(.Bad_Config, "retirement generation exhausted")
	}
	g_ret_next += 1
	gen := g_ret_next
	raw, aerr := mem.alloc(size_of(Retained_Owner), align_of(Retained_Owner), context.allocator)
	if aerr != nil || raw == nil {
		run_release()
		return ret_failure_report(.Allocation, "retirement owner allocation failed")
	}
	o := (^Retained_Owner)(raw)
	o^ = {}
	o.gen = gen
	o.busy = true
	o.hooks = hooks
	o.user = user
	o.ctx = context
	o.alloc = context.allocator
	o.cfg = config
	o.budget = budget_ns
	o.slots_left = RET_SLOTS
	o.clock = clock
	o.sleeper = sleeper
	if o.cfg.backend == nil {
		o.cfg.backend = &retained_backend
	}
	o.be = o.cfg.backend
	g_ret_owner = o
	pool := NS.AutoreleasePool.alloc()->init()
	report, done := ret_initial_turn(o)
	pool->drain()
	if done {
		ret_free_owner(o)
		run_release() // last, after the owner is freed
	} else {
		o.busy = false // the gap between turns is not busy
	}
	return report
}

// One bounded owner-thread turn. Call errors carry zero payload and leave
// any existing owner untouched; the caller keeps its original handle.
retirement_progress :: proc(owner: Retirement) -> Retirement_Report {
	if !ret_main_thread() {
		return ret_call_error(.Wrong_Thread)
	}
	if owner == 0 || g_ret_owner == nil || g_ret_owner.gen != u64(owner) {
		return ret_call_error(.Stale)
	}
	if g_ret_owner.busy {
		return ret_call_error(.Busy)
	}
	o := g_ret_owner
	o.busy = true
	pool := NS.AutoreleasePool.alloc()->init()
	report, done := ret_progress_turn(o)
	pool->drain()
	if done {
		ret_free_owner(o)
		run_release() // last, after the owner is freed
	} else {
		o.busy = false
	}
	return report
}

@(private)
ret_free_owner :: proc(o: ^Retained_Owner) {
	g_ret_owner = nil
	context = o.ctx
	mem.free(rawptr(o), o.alloc)
}

// ---- initial turn -------------------------------------------------------------

@(private)
ret_initial_turn :: proc(o: ^Retained_Owner) -> (Retirement_Report, bool) {
	w := &o.w
	if !window_begin(w, o.cfg, o.hooks.live, o.user, o.be) {
		return Retirement_Report{status = .Done, result = window_result(w)}, true
	}
	w.is_retained = true
	w.hooks.disposition = o.hooks.disposition
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {
	}
	if w.phase == .Starting && !w.stopped && w.acquired == SLOTS_ALL {
		window_enter_init(w)
	}
	if w.phase == .Live && !w.stopped {
		if window_loop_begin(w) {
			w.b.run_loop(w.b, w)
			window_loop_end(w)
			// The wake event is a borrowed autorelease; drop it now that the
			// loop and every command/drawable field of the cycle are done.
			w.native_state.wake_event = nil
			w.wake_ready = false
		}
	}
	if w.phase == .Starting || w.phase == .Live {
		window_stop(w, .Failure) // defensive: never leave a live phase behind
	}
	if !w.init_entered {
		ret_rollback(o)
		return Retirement_Report{status = .Done, result = window_result(w)}, true
	}
	// Full retained protocol from here, even for rejected init or front,
	// metrics, wake and loop failures.
	if w.stop_tick_set {
		o.tick0 = w.stop_tick
	} else {
		o.tick0 = time.tick_now()
	}
	w.native_state.wake_event = nil
	w.wake_ready = false
	if !window_unwind_begin(w) {
		o.quarantined = true
		if w.failure == .None {
			window_fail(w, .Submission, "retained detach refused")
		}
		return ret_pending_report(o), false
	}
	w.dirty = false
	w.deferred_display = false
	w.frame_deferral = .None
	// One-shot close notification (the host revocation point), recorded
	// before the call, with the still-owned native objects.
	if w.close_calls == 0 {
		w.close_calls = 1
		if w.hooks.close != nil {
			native := w.b.native(w.b, w)
			w.depth += 1
			call_close(w, w.ctx, native, w.reason)
			w.depth -= 1
		}
	}
	o.submitted = sync.atomic_load(&w.gpu.submitted)
	o.state = retdec.start(o.submitted)
	o.started = true
	return ret_initial_loop(o)
}

// Pre-init-entry rollback: detach, close any acquired open native window,
// release the recorded prefix in reverse. No host retirement calls.
@(private)
ret_rollback :: proc(o: ^Retained_Owner) {
	w := &o.w
	w.native_state.wake_event = nil
	w.wake_ready = false
	if w.phase == .Starting || w.phase == .Live {
		window_stop(w, .Failure)
	}
	if w.phase == .Stopping {
		window_unwind_begin(w)
	}
	if .View in w.acquired && !w.native_closed {
		w.native_closed = true
		w.b.close_native(w.b, w)
	}
	for slot in ([?]Slot{.Timer, .Delegates, .View, .Block, .Renderer}) {
		release_slot(w, slot)
	}
	w.dirty = false
	w.deferred_display = false
	w.draw_depth = 0
	w.frame_deferral = .None
	w.callbacks = false
	w.phase = .Closed
}

// ---- observations ---------------------------------------------------------------

@(private)
Ret_Obs :: struct {
	snap:      Gpu_Snapshot,
	remaining: u32,
	impossible: bool,
}

// Latches a published GPU failure onto the owner itself (never a transient
// synthesized result): poll first so published text wins, then a bare
// failed count observed before its text lands. The `failed` argument is the
// count from a snapshot already taken (its acquire load on `finished`
// happened first); zero means read the live counter here.
@(private)
ret_latch_gpu :: proc(o: ^Retained_Owner, failed: u32 = 0) {
	w := &o.w
	window_poll(w)
	if w.failure == .None && (failed > 0 || sync.atomic_load(&w.gpu.failed) > 0) {
		// The failed increment is published after the diagnostic text, so a
		// second poll can still claim the text before falling back to the
		// generic message.
		window_poll(w)
		if w.failure == .None {
			window_fail(w, .Gpu, "GPU command buffer failed")
		}
	}
}

@(private)
ret_observe :: proc(o: ^Retained_Owner) -> Ret_Obs {
	w := &o.w
	// Acquire `finished` BEFORE polling published errors: a callback that
	// released `finished` has already released its diagnostic text and its
	// `failed` increment, so observing the finished count first makes both
	// visible here, including on the discharging sample.
	snap := gpu_stats_snapshot(&w.gpu)
	ret_latch_gpu(o, snap.failed)
	obs := Ret_Obs{snap = snap}
	sub := o.submitted
	if snap.submitted != sub || snap.finished > sub {
		obs.impossible = true
		return obs
	}
	obs.remaining = sub - snap.finished
	if snap.completed > sub || snap.failed > sub - snap.completed {
		obs.impossible = true
	} else if snap.finished == sub && snap.failed != sub - snap.completed {
		obs.impossible = true
	} else if obs.remaining > o.state.debt {
		obs.impossible = true // stale or regressing sample
	}
	return obs
}

@(private)
ret_elapsed :: proc(o: ^Retained_Owner) -> i64 {
	if o.clock != nil {
		return o.clock(o)
	}
	return i64(time.tick_since(o.tick0))
}

@(private)
ret_sleep :: proc(o: ^Retained_Owner, ns: i64) {
	if o.sleeper != nil {
		o.sleeper(o, ns)
		return
	}
	time.sleep(time.Duration(ns))
}

// Applies one decision event, stores the next state before any effect acts,
// and latches the sticky drain timeout when expiry first lands.
@(private)
ret_apply :: proc(o: ^Retained_Owner, e: retdec.Event) -> retdec.Effect {
	was_timed := o.state.timed
	next, fx := retdec.step(o.state, e)
	o.state = next
	if next.timed && !was_timed {
		o.w.drain_timed_out = true
		if o.w.failure == .None {
			window_fail(&o.w, .Drain_Timeout, "timed out waiting for in-flight GPU work")
		}
	}
	return fx
}

// Builds a report result from owner state only: latch any published GPU
// failure first, then let `window_result` snapshot. If that snapshot still
// synthesizes a `.Gpu` failure the owner did not latch (a callback landed
// between the latch and the snapshot), latch it onto the owner and rebuild,
// so a report never carries a transient failure that disappears next turn.
// The latch must run while the phase is not yet Closed; `window_poll` is a
// no-op then, so callers latch before final cleanup (see `ret_feed`).
@(private)
ret_snapshot_result :: proc(o: ^Retained_Owner) -> Result {
	ret_latch_gpu(o)
	r := window_result(&o.w)
	if r.failure == .Gpu && o.w.failure == .None {
		ret_latch_gpu(o, r.gpu.failed)
		r = window_result(&o.w)
	}
	return r
}

@(private)
ret_pending_report :: proc(o: ^Retained_Owner) -> Retirement_Report {
	return Retirement_Report{
		status = .Pending,
		owner = Retirement(o.gen),
		result = ret_snapshot_result(o),
		timed_out = o.state.timed || o.w.drain_timed_out,
	}
}

@(private)
ret_quarantine_report :: proc(o: ^Retained_Owner) -> Retirement_Report {
	if !o.quarantined {
		o.quarantined = true
		if o.w.failure == .None {
			window_fail(&o.w, .Submission, "impossible GPU completion counts")
		}
	}
	return ret_pending_report(o)
}

// ---- sample loops ---------------------------------------------------------------

@(private)
ret_initial_loop :: proc(o: ^Retained_Owner) -> (Retirement_Report, bool) {
	for {
		obs := ret_observe(o)
		if obs.impossible {
			return ret_quarantine_report(o), false
		}
		elapsed := ret_elapsed(o)
		anomalous := elapsed < 0 || (o.elapsed_seen && elapsed < o.last_elapsed)
		o.elapsed_seen = true
		o.last_elapsed = elapsed
		expired := anomalous || elapsed >= o.budget || o.slots_left <= 0
		if obs.remaining == 0 {
			ready := ret_reconcile(o, obs.snap)
			return ret_feed(o, retdec.sample(0, expired, ready))
		}
		if expired {
			ret_apply(o, retdec.sample(obs.remaining, true, false))
			return ret_pending_report(o), false
		}
		ret_apply(o, retdec.sample(obs.remaining, false, false))
		d := retdec.delay(o.budget, elapsed, u32(max(o.slots_left, 0)))
		if d <= 0 {
			ret_apply(o, retdec.sample(obs.remaining, true, false))
			return ret_pending_report(o), false
		}
		o.slots_left -= 1
		ret_sleep(o, d)
	}
}

@(private)
ret_progress_turn :: proc(o: ^Retained_Owner) -> (Retirement_Report, bool) {
	if o.quarantined {
		return ret_quarantine_report(o), false
	}
	obs := ret_observe(o)
	if obs.impossible {
		return ret_quarantine_report(o), false
	}
	if obs.remaining == 0 {
		ready := ret_reconcile(o, obs.snap)
		return ret_feed(o, retdec.sample(0, false, ready))
	}
	// Partial work: reconcile once, ignore consent until a fresh zero-debt
	// call, and never expire on a progress turn.
	ready := ret_reconcile(o, obs.snap)
	ret_apply(o, retdec.sample(obs.remaining, false, ready))
	return ret_pending_report(o), false
}

// Feeds a sample whose effect may be Release. Hold returns Pending; Release
// runs the host release exactly once, then feeds Returned for Destroy.
@(private)
ret_feed :: proc(o: ^Retained_Owner, e: retdec.Event) -> (Retirement_Report, bool) {
	fx := ret_apply(o, e)
	if fx == .Release {
		ret_release_hook(o)
		if fx2 := ret_apply(o, retdec.returned()); fx2 == .Destroy {
			// Latch any published GPU failure before cleanup marks the
			// window Closed (after which polling is a no-op), so the Done
			// result keeps the failure and its diagnostic text.
			ret_latch_gpu(o)
			res := ret_snapshot_result(o)
			ret_final_cleanup(o)
			return Retirement_Report{
				status = .Done,
				owner = 0,
				result = res,
				timed_out = o.state.timed || o.w.drain_timed_out,
			}, true
		}
	}
	return ret_pending_report(o), false
}

// ---- host calls -----------------------------------------------------------------

@(private)
ret_reconcile :: proc(o: ^Retained_Owner, snap: Gpu_Snapshot) -> bool {
	renderer := o.w.b.renderer(o.w.b, &o.w)
	context = o.ctx
	o.w.depth += 1
	ready := o.hooks.reconcile(o.user, renderer, snap)
	o.w.depth -= 1
	return ready
}

@(private)
ret_release_hook :: proc(o: ^Retained_Owner) {
	renderer := o.w.b.renderer(o.w.b, &o.w)
	context = o.ctx
	o.w.depth += 1
	o.hooks.release(o.user, renderer)
	o.w.depth -= 1
}

// Only after Destroy: the close hook already fired at detach, so close a
// still-open native window once, then release slots in reverse order. The
// final Result is copied by the caller before the owner is freed.
@(private)
ret_final_cleanup :: proc(o: ^Retained_Owner) {
	w := &o.w
	if .View in w.acquired && !w.native_closed {
		w.native_closed = true
		w.b.close_native(w.b, w)
	}
	for slot in ([?]Slot{.Timer, .Delegates, .View, .Block, .Renderer}) {
		release_slot(w, slot)
	}
	w.dirty = false
	w.deferred_display = false
	w.draw_depth = 0
	w.frame_deferral = .None
	w.callbacks = false
	w.phase = .Closed
}
