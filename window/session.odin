package window

// Lifecycle decisions and resource bookkeeping. Every procedure here is platform
// independent: native effects go through `Backend`, so windowless tests and the Quint
// replay drive exactly the code the AppKit path runs.

import "base:runtime"
import "core:sync"
import "core:time"
import bd "backdrop"
import gm "../metal"

MAX_TITLE_BYTES :: 4096

// ---- start ------------------------------------------------------------------

config_valid :: proc(c: Config, h: Hooks) -> bool {
	if c.utility_panel && (c.activate || c.nonactivating) {
		return false
	}
	if !finite(c.width) || !finite(c.height) || !(c.width > 0) || !(c.height > 0) {
		return false
	}
	if c.width > 1.0e6 || c.height > 1.0e6 || len(c.title) > MAX_TITLE_BYTES {
		return false
	}
	if !finite(c.min_width) || !finite(c.min_height) || c.min_width < 0 || c.min_height < 0 {
		return false
	}
	if c.min_width > c.width || c.min_height > c.height {
		return false
	}
	if c.key_mode == .Text_Client && c.installer == nil {
		return false
	}
	if !bd.surface_valid(c.appearance.surface) {
		return false
	}
	if h.draw == nil {
		return false
	}
	if unattended_config_failure(c, false) != .None {
		return false
	}
	// init and close are a pair.
	if (h.init == nil) != (h.close == nil) {
		return false
	}
	return true
}

// Validates and moves New to Starting. On failure nothing was acquired and the window
// is Closed with its first failure recorded.
window_begin :: proc(w: ^Window, config: Config, hooks: Hooks, user: rawptr, b: ^Backend) -> bool {
	close_unregister(w) // compares addresses only: safe on uninitialized storage
	w^ = {}
	w.capture.gpu = &w.gpu
	w.config = config
	w.hooks = hooks
	w.user = user
	w.b = b
	w.ctx = context
	w.phase = .New
	if b == nil || !config_valid(config, hooks) || !close_backend_ok(b, hooks) || !visibility_backend_ok(b, config, hooks) ||
	   !clock_backend_ok(b, config, hooks) || !motion_backend_ok(b, config, hooks) || !full_screen_backend_ok(b, config, hooks) {
		w.failure = .Bad_Config
		w.phase = .Closed
		return false
	}
	pf := b.preflight(b)
	if pf == .None && b.fake do pf = preflight_policy(b, config.nonactivating)
	if pf != .None {
		w.failure = pf
		w.phase = .Closed
		return false
	}
	w.phase = .Starting
	return true
}

// Acquires the next slot in order. A failure latches the stop gate; the acquired
// prefix is unwound later by `window_cleanup`.
window_acquire_next :: proc(w: ^Window) -> bool {
	if w.phase != .Starting || w.stopped {
		return false
	}
	if w.acquired == SLOTS_ALL {
		return false
	}
	slot: Slot
	for s in Slot { // declaration order is the acquisition order
		if s not_in w.acquired {
			slot = s
			break
		}
	}
	if !w.b.acquire(w.b, w, slot) {
		failure := Failure.Renderer
		switch slot {
		case .Renderer:
			failure = .Renderer
		case .Block:
			failure = .Block
		case .View:
			failure = .View
		case .Delegates:
			failure = .Delegate
		case .Timer:
			failure = .Timer
		}
		window_fail(w, failure, "resource acquisition failed")
		return false
	}
	w.acquired += {slot}
	return true
}

// Enters host init (after complete acquisition). Entry is recorded first so a close
// or failure during init still pairs with the close hook. On success dispatch is
// enabled and the window fronted.
window_enter_init :: proc(w: ^Window) -> bool {
	if !window_init_hook(w) {
		return false
	}
	return window_go_live(w)
}

// The init half of `window_enter_init`: entry is recorded and the host hook runs. True means
// accepted and not stopped; dispatch is still disabled. The resident driver calls this and
// `window_go_live` separately so it can observe between them.
window_init_hook :: proc(w: ^Window) -> bool {
	if w.phase != .Starting || w.stopped || w.acquired != SLOTS_ALL || w.init_entered {
		return false
	}
	w.init_entered = true
	window_motion_seed(w)
	if w.hooks.init != nil {
		native := w.b.native(w.b, w)
		renderer := w.b.renderer(w.b, w)
		ctx := w.ctx
		w.depth += 1
		ok := call_init(w, ctx, native, renderer)
		w.depth -= 1
		if !ok {
			window_fail(w, .Init_Rejected, "init hook rejected startup")
			return false
		}
	}
	if w.stopped {
		return false // invalidated or closed during init
	}
	w.init_ok = true
	return true
}

call_init :: proc(w: ^Window, ctx: runtime.Context, native: Native, renderer: ^gm.Renderer) -> bool {
	context = ctx
	return w.hooks.init(w, w.user, native, renderer)
}

// Enables dispatch, fronts the window, publishes the first metrics and requests display.
// The startup frame guard is held for the whole span (model phases front, sample and
// initial resize): no frame, drawable, renderer borrow, submit or release happens before
// ready, nested display requests collapse into one flushed after the guard lifts, and
// teardown is held (see callback_active).
window_go_live :: proc(w: ^Window) -> bool {
	if w.phase != .Starting || !w.init_ok || w.stopped || w.depth != 0 || w.startup_frame_guard {
		return false
	}
	w.startup_frame_guard = true // before callbacks/phase so dispatch is never enabled unguarded
	defer {
		w.startup_frame_guard = false
		if w.deferred_display && w.depth == 0 {
			w.deferred_display = false
			if deliverable(w) {
				w.b.display(w.b, w)
			}
		}
	}
	w.callbacks = true
	w.phase = .Live
	if !close_register(w) {
		window_fail(w, .Bad_Config, "too many windows with a close_request hook")
		return false
	}
	if !w.config.unattended && !w.b.front(w.b, w) && !w.stopped {
		window_fail(w, .Front, "fronting the window failed")
		return false
	}
	if w.stopped {
		return false
	}
	inv0 := w.startup_invalidations
	m, ok := w.b.sample(w.b, w)
	// A stop inside sample ends startup with nothing published, whatever the result was.
	if w.stopped {
		return false
	}
	if !ok || !metrics_valid(m) {
		window_fail(w, .Metrics, "initial metrics are invalid")
		return false
	}
	if w.startup_invalidations != inv0 {
		// Raced by an invalidation: the sample is stale. Publish nothing; dirty and the
		// display below resample through the normal path.
		w.dirty = true
		window_request_display(w)
		return true
	}
	window_publish_metrics(w, side_fake_metrics(w, m))
	if w.stopped {
		return false
	}
	w.dirty = true
	window_request_display(w)
	return true
}

// True while code that borrows the session is on the stack: a dispatch callback (depth)
// or any startup callout (startup_frame_guard). Teardown waits for it to return.
callback_active :: proc(w: ^Window) -> bool {
	return w.depth > 0 || w.startup_frame_guard || w.replace.text_dispatch
}

// ---- loop -------------------------------------------------------------------

// Prepares the wake event and marks the loop active. False means do not run.
window_loop_begin :: proc(w: ^Window) -> bool {
	if w.phase != .Live || w.stopped || w.loop_active {
		return false
	}
	if !w.b.prepare_loop(w.b, w) {
		window_fail(w, .Wake, "wake event creation failed")
		return false
	}
	w.wake_ready = true
	w.loop_active = true
	w.loop_ever = true
	return true
}

// The loop returned. Without a recorded stop that is a failure.
window_loop_end :: proc(w: ^Window) {
	w.loop_active = false
	if !w.stopped {
		window_fail(w, .Loop_Exited, "application loop returned without a recorded stop")
	}
}

// ---- stop gate --------------------------------------------------------------

// Single irreversible stop gate shared by requested close, native close and failures.
window_stop :: proc(w: ^Window, reason: Reason) {
	if w.stopped || w.phase == .New || w.phase == .Closed {
		return
	}
	w.stopped = true
	w.reason = reason
	close_unregister(w) // never asked again; an open request and a waiting quit die here
	if !w.stop_tick_set { // monotonic origin for the retained drain budget
		w.stop_tick = time.tick_now()
		w.stop_tick_set = true
	}
	if w.phase == .Starting || w.phase == .Live {
		w.phase = .Stopping
	}
	w.callbacks = false
	window_frame_clock_end(w) // before native teardown: no tick after stop
	window_full_screen_end(w)
	window_cursor_end(w)
	window_side_stop(w)
	w.b.quiesce(w.b, w)
	if w.loop_active {
		w.stop_count += 1
		w.b.loop_stop(w.b, w)
		if w.wake_ready && w.wake_count == 0 {
			if w.b.loop_wake(w.b, w) {
				w.wake_count += 1
			} else if w.failure == .None {
				w.failure = .Wake
			}
		}
	}
}

// Records the first failure (and bounded diagnostic) and latches the stop gate.
window_fail :: proc(w: ^Window, f: Failure, msg: string) {
	if w.failure == .None {
		w.failure = f
		if w.diag_len == 0 { // a backend may already have stored a native error text
			n := min(len(msg), len(w.diag))
			copy(w.diag[:n], msg[:n])
			w.diag_len = n
		}
	}
	window_stop(w, .Failure)
}

window_request_close :: proc(w: ^Window) {
	window_stop(w, .Requested)
}

// windowWillClose: record native closure separately, then stop.
window_native_closed :: proc(w: ^Window) {
	w.native_closed = true
	window_stop(w, .Native_Closed)
}

// Health tick: reports an asynchronous GPU failure once, even when nothing is drawing.
window_poll :: proc(w: ^Window) {
	if w.phase == .New || w.phase == .Closed {
		return
	}
	if sync.atomic_load(&w.gpu.err_state) == 2 && w.failure == .None {
		buf: [DIAG_CAPACITY]u8
		n := gpu_error_text(&w.gpu, buf[:])
		msg := string(buf[:n])
		window_fail(w, .Gpu, msg if n > 0 else "GPU command buffer failed")
	}
}

// ---- appearance ---------------------------------------------------------------

// Main-thread value snapshot of the verified appearance, from installation
// through close (including paint callbacks). Nil or unpublished windows
// return the invalid zero value.
current_appearance :: proc(w: ^Window) -> Appearance {
	if w == nil {return {}}
	return w.appearance
}

// Publishes a candidate only when the full ownership prefix is held and the
// .Delegates slot completed; both snapshots move together.
window_publish_appearance :: proc(w: ^Window, candidate: Appearance, held_count: int, delegates_ok: bool) -> bool {
	pub, ok := bd.snapshot(candidate, held_count, delegates_ok)
	if !ok {return false}
	w.appearance = pub
	w.last_appearance = pub
	return true
}

// Schedules display for an actual appearance change. While the host is
// deferring (.Waiting) this only marks dirty: .Waiting is preserved,
// deferred_display stays clear and neither geometry nor display requests
// fire; the next explicit request wakes the host under the existing rules.
window_appearance_invalidate :: proc(w: ^Window) {
	if w.frame_deferral == .Waiting {
		w.dirty = true
		return
	}
	if w.in_draw {
		// Fold into the current eligible draw (ak_frame_begin rechecks
		// before encoding): no deferred extra frame after this draw.
		return
	}
	window_request_display(w)
}

// Publishes an already-verified appearance to both snapshots without
// scheduling. The Darwin recheck verifies the target first and calls
// window_appearance_invalidate once, so simultaneous downgrade, layer
// replacement and visibility changes coalesce into one request; a failed
// verification leaves both snapshots at the last verified result.
window_publish_verified_appearance :: proc(w: ^Window, next: Appearance) -> bool {
	if w == nil || !w.appearance.valid || !next.valid {return false}
	if next == w.appearance {return false}
	w.appearance = next
	w.last_appearance = next
	return true
}

// Applies the sticky refresh decision for a freshly sampled reduced-
// transparency setting. Native backing is supplied by the Darwin helper
// before this publishes a downgrade. Returns whether anything changed;
// unchanged ticks add no invalidation.
window_apply_appearance_refresh :: proc(w: ^Window, reduced: bool) -> bool {
	if w == nil || !w.appearance.valid {return false}
	next := bd.refresh(w.appearance, reduced)
	if next == w.appearance {return false}
	w.appearance = next
	w.last_appearance = next
	window_appearance_invalidate(w)
	return true
}

// A replacement layer was revalidated and re-flagged by the backend.
window_layer_replaced :: proc(w: ^Window) {
	if w == nil || !w.appearance.valid {return}
	window_appearance_invalidate(w)
}

// One visibility sample (isVisible && Visible occlusion bit), shared by
// windowDidChangeOcclusionState: and the health tick. The cached bit is
// updated before any scheduling so repeats coalesce; a rising edge marks
// metrics stale for the next draw. Falling edges schedule nothing.
window_visibility_sampled :: proc(w: ^Window, now_visible: bool) {
	if w == nil {return}
	ns := &w.native_state
	edge := bd.visibility_transition(ns.vis_seeded, ns.vis_cached, now_visible)
	ns.vis_seeded = true
	ns.vis_cached = now_visible
	if edge == .Rising && w.appearance.valid {
		w.metrics_stale = true
		window_appearance_invalidate(w)
	}
}

window_seed_visibility :: proc(w: ^Window, now_visible: bool) {
	if w == nil {return}
	w.native_state.vis_seeded = true
	w.native_state.vis_cached = now_visible
}

// Periodic health check shared by ak_health_tick and windowless tests.
// Always polls asynchronous GPU failures, retries ordinary dirty drawable misses at
// bounded frequency, and never retries while host deferral is Waiting.
window_health_tick :: proc(w: ^Window) {
	if w == nil || w.phase == .Closed || w.phase == .New {
		return
	}
	window_poll(w)
	if w.text_subviews do focus_sync(w)
	window_side_pump(w)
	window_replace_step(w)
	window_full_screen_step(w)
	if dirty_draw_eligible(w) && !w.in_draw && !replace_pending(w) && w.depth == 0 && !w.startup_frame_guard {
		w.native_state.retry_ticks += 1
		if w.native_state.retry_ticks >= RETRY_TICKS {
			w.native_state.retry_ticks = 0
			w.b.display(w.b, w)
		}
	} else {
		w.native_state.retry_ticks = 0
	}
}

// ---- dispatch ---------------------------------------------------------------

deliverable :: proc(w: ^Window) -> bool {
	return w.callbacks && w.phase == .Live && !w.stopped
}

// Dirty work is eligible for drawing or bounded health retries only while Live and not
// waiting on a host-initiated deferral wakeup.
dirty_draw_eligible :: proc(w: ^Window) -> bool {
	return deliverable(w) && w.dirty && w.frame_deferral != .Waiting
}

// Requests a transient skip for the active draw callback. Accepts only when deliverable,
// in draw and at the exact dispatch depth recorded around call_draw.
window_defer_frame :: proc(w: ^Window) -> bool {
	if w == nil || !deliverable(w) || !w.in_draw || w.draw_depth <= 0 || w.depth != w.draw_depth {
		return false
	}
	w.frame_deferral = .Requested
	return true
}

dispatch_begin :: proc(w: ^Window) -> bool {
	if !deliverable(w) {
		return false
	}
	w.depth += 1
	return true
}

dispatch_end :: proc(w: ^Window) {
	w.depth -= 1
	if w.depth == 0 && w.deferred_display && !w.startup_frame_guard {
		w.deferred_display = false
		if deliverable(w) {
			w.b.display(w.b, w)
		}
	}
}

// Coalesced display request. Nested requests are deferred until dispatch returns.
// A deliverable request clears Waiting even when already dirty so host-deferred frames
// resume on the next display cycle.
window_request_display :: proc(w: ^Window) {
	if !deliverable(w) {
		return
	}
	if w.frame_deferral == .Waiting {
		w.frame_deferral = .None
	}
	w.dirty = true
	if w.startup_frame_guard || w.in_draw || w.depth > 0 {
		w.deferred_display = true
		return
	}
	w.b.display(w.b, w)
}

// Marks metrics stale (scale, screen or size notification) and invalidates.
window_geometry_changed :: proc(w: ^Window) {
	if !deliverable(w) {
		return
	}
	w.metrics_stale = true
	w.startup_invalidations += 1
	window_request_display(w)
}

window_publish_metrics :: proc(w: ^Window, m: Metrics) -> bool {
	if w.metrics_valid && metrics_same(w.metrics, m) {
		w.metrics_stale = false
		return false
	}
	w.revision += 1
	next := m
	next.revision = w.revision
	w.metrics = next
	w.metrics_valid = true
	w.metrics_stale = false
	if w.hooks.resize != nil {
		was_resizing := w.in_resize
		w.in_resize = true
		w.depth += 1
		call_resize(w, w.ctx, next)
		w.depth -= 1
		w.in_resize = was_resizing
	}
	return true
}

call_resize :: proc(w: ^Window, ctx: runtime.Context, m: Metrics) {
	context = ctx
	w.hooks.resize(w, w.user, m)
}

// ---- host event delivery ----------------------------------------------------

window_deliver_pointer :: proc(w: ^Window, e: Pointer) -> bool {
	if !dispatch_begin(w) {
		return false
	}
	defer dispatch_end(w)
	window_cursor_track(w, e.kind, e.x, e.y)
	if !replace_pointer_allowed(w, e.kind) do return false
	if w.hooks.pointer != nil {
		context = w.ctx
		w.hooks.pointer(w, w.user, e)
	}
	window_cursor_sync(w)
	return true
}

window_deliver_scroll :: proc(w: ^Window, e: Scroll) -> bool {
	if !dispatch_begin(w) {
		return false
	}
	defer dispatch_end(w)
	if w.hooks.scroll != nil {
		context = w.ctx
		w.hooks.scroll(w, w.user, e)
	}
	return true
}

// Returns whether the host consumed the key. Unhandled keys are forwarded by the caller.
window_deliver_key :: proc(w: ^Window, e: Key) -> (consumed, delivered: bool) {
	if !dispatch_begin(w) {
		return false, false
	}
	defer dispatch_end(w)
	if !replace_key_allowed(w, e) do return true, true
	if w.hooks.key != nil {
		context = w.ctx
		consumed = w.hooks.key(w, w.user, e)
	}
	return consumed || side_tab(w, e), true
}

window_deliver_focus :: proc(w: ^Window, active: bool) -> bool {
	if !dispatch_begin(w) {
		return false
	}
	defer dispatch_end(w)
	if w.hooks.focus != nil {
		context = w.ctx
		w.hooks.focus(w, w.user, active)
	}
	return true
}

// ---- frame cycle ------------------------------------------------------------

Frame_Outcome :: enum u8 {
	Idle, // nothing to do (stopped, clean, nested)
	Skipped, // transient skip, dirty retained
	Submitted,
	Failed,
	Abandoned, // host stopped the session during the cycle
}

// One draw cycle. The consumed request is cleared before calling out, so an
// invalidation inside the draw survives. A stop inside draw or resize prevents the
// commit. Nothing is submitted unless the host drew successfully.
window_frame_cycle :: proc(w: ^Window) -> Frame_Outcome {
	if !deliverable(w) || w.startup_frame_guard || (w.config.capture_drawable && !w.loop_ever) {
		return .Idle
	}
	if replace_pending(w) || w.side.host != nil && !side_visible(w.side.host) {
		return .Idle
	}
	if w.in_draw {
		w.deferred_display = true
		return .Idle
	}
	if !dirty_draw_eligible(w) {
		return .Idle // never redraw clean or while host-deferred
	}
	w.in_draw = true
	w.depth += 1
	defer {
		w.in_draw = false
		dispatch_end(w)
	}

	f: Frame
	f.renderer = w.b.renderer(w.b, w)
	decision := Frame_Decision.Skip
	settled := false
	for _ in 0 ..< MAX_RESAMPLES {
		f = {}
		f.renderer = w.b.renderer(w.b, w)
		decision = w.b.frame_begin(w.b, w, &f)
		if decision != .Draw {
			settled = true
			break
		}
		f.metrics = side_fake_metrics(w, f.metrics)
		if !metrics_valid(f.metrics) {
			w.b.frame_abandon(w.b, w)
			decision = .Skip
			settled = true
			break
		}
		if w.metrics_valid && metrics_same(w.metrics, f.metrics) {
			// A valid drawable confirms the published tuple even after a
			// same-size notification. Clear before draw so later geometry
			// changes survive without a duplicate resize or revision bump.
			w.metrics_stale = false
			settled = true
			break
		}
		// Geometry changed since the last publication: publish, tell the host, resample
		// because the callback may itself have changed geometry.
		w.b.frame_abandon(w.b, w)
		window_publish_metrics(w, f.metrics)
		if w.stopped {
			return .Abandoned
		}
	}
	if !settled {
		decision = .Skip // geometry still moving; retry on a later cycle
	}
	switch decision {
	case .Skip:
		return .Skipped
	case .Fail:
		w.b.frame_abandon(w.b, w)
		window_fail(w, .Frame_Contract, "frame contract violated")
		return .Failed
	case .Draw:
	}

	if sync.atomic_load(&w.gpu.submitted) == max(u32) {
		w.b.frame_abandon(w.b, w)
		window_fail(w, .Submission, "submission counter saturated")
		return .Failed
	}
	w.dirty = false // consumed before calling out
	f.metrics = w.metrics
	f.sequence = sync.atomic_load(&w.gpu.submitted) + 1
	w.draw_depth = w.depth
	ok := call_draw(w, w.ctx, f)
	w.draw_depth = 0
	requested := w.frame_deferral == .Requested
	w.frame_deferral = .None
	if !ok {
		w.b.frame_abandon(w.b, w)
		window_fail(w, .Draw_Rejected, "draw hook rejected the frame")
		window_disposition(w, f.sequence, false)
		return .Failed
	}
	if w.stopped {
		w.b.frame_abandon(w.b, w)
		window_disposition(w, f.sequence, false)
		return .Abandoned
	}
	if requested {
		// Fold any same-cycle invalidation into dirty and drop the queued display bit
		// so dispatch_end does not immediately reschedule the deferred attempt.
		w.dirty = true
		w.deferred_display = false
		w.frame_deferral = .Waiting
		w.b.frame_abandon(w.b, w)
		window_disposition(w, f.sequence, false)
		return .Skipped
	}
	if !w.b.frame_attach(w.b, w) {
		w.b.frame_abandon(w.b, w)
		window_fail(w, .Command_Buffer, "command buffer was not presentable")
		window_disposition(w, f.sequence, false)
		return .Failed
	}
	if w.stopped {
		w.b.frame_abandon(w.b, w)
		window_disposition(w, f.sequence, false)
		return .Abandoned
	}
	if !counter_inc(&w.gpu.submitted) {
		w.b.frame_abandon(w.b, w)
		window_fail(w, .Submission, "submission counter saturated")
		window_disposition(w, f.sequence, false)
		return .Failed
	}
	w.b.frame_commit(w.b, w)
	window_disposition(w, f.sequence, true)
	return .Submitted
}

// Exactly one disposition per actual draw call, delivered after the outcome
// is recorded while dispatch depth and in_draw protection are still active
// and draw_depth is zero. Optional for ordinary windows.
// The candidate sequence repeats after an abandon; hosts pair by draw order.
window_disposition :: proc(w: ^Window, sequence: u32, committed: bool) {
	w.frame_completion = nil
	d := w.hooks.disposition
	if d == nil {
		return
	}
	context = w.ctx
	d(w.user, sequence, committed)
}

call_draw :: proc(w: ^Window, ctx: runtime.Context, f: Frame) -> bool {
	context = ctx
	return w.hooks.draw(w, w.user, f)
}

// ---- drain and cleanup ------------------------------------------------------

// Stopping -> Draining: native input is disconnected and submission is frozen.
window_unwind_begin :: proc(w: ^Window) -> bool {
	if w.phase != .Stopping || w.loop_active || callback_active(w) {
		return false
	}
	w.b.detach(w.b, w)
	// Commit before notifying so even a nested attempt cannot repeat the
	// transition. Hold depth while user code runs to bar early cleanup.
	w.phase = .Draining
	if w.init_entered && w.hooks.quiesce != nil {
		context = w.ctx
		w.depth += 1
		w.hooks.quiesce(w.user, w.reason)
		w.depth -= 1
	}
	return true
}

window_drain_done :: proc(w: ^Window) -> bool {
	return !gpu_outstanding(&w.gpu)
}

when ODIN_TEST {
	// Test seam on the owner thread: the last step of window_drain_timeout.
	@(private, thread_local)
	drain_latched_hook: proc(w: ^Window)
}

// At the drain deadline: sticky failure; resources stay retained until completion.
window_drain_timeout :: proc(w: ^Window) {
	if w.phase != .Draining || !gpu_outstanding(&w.gpu) {
		return
	}
	w.drain_timed_out = true
	if w.failure == .None {
		w.failure = .Drain_Timeout
		msg := "timed out waiting for in-flight GPU work"
		copy(w.diag[:], msg)
		w.diag_len = len(msg)
	}
	when ODIN_TEST {
		if drain_latched_hook != nil {
			drain_latched_hook(w)
		}
	}
}

// Draining -> Closed after every committed handler finished. Refused while work is
// outstanding or a callback is active. Idempotent after Closed.
window_cleanup :: proc(w: ^Window) -> bool {
	if w.is_retained {
		return false // retained sessions retire only through the owner driver
	}
	if w.phase == .Closed {
		return true
	}
	if !cleanup_allowed(w.phase == .Draining, callback_active(w), gpu_outstanding(&w.gpu)) {
		return false
	}
	window_poll(w) // errors are checked again after the barrier
	// Host close with renderer and view still valid.
	if w.init_entered && w.close_calls == 0 {
		w.close_calls = 1
		if w.hooks.close != nil {
			native := w.b.native(w.b, w)
			w.depth += 1
			call_close(w, w.ctx, native, w.reason)
			w.depth -= 1
		}
	}
	// The close hook has seen the live snapshot; clear only it before the
	// views disconnect. last_appearance survives for window_result.
	w.appearance = {}
	window_finalize(w)
	return true
}

// The common end of every teardown: close a still-open native window once, release the acquired
// prefix in reverse order and leave the window Closed. The caller owns every precondition (drain
// barrier, host close hook, release consent) and must not call it with work outstanding.
@(private)
window_finalize :: proc(w: ^Window) {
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

call_close :: proc(w: ^Window, ctx: runtime.Context, native: Native, reason: Reason) {
	context = ctx
	w.hooks.close(w, w.user, native, reason)
}

// The renderer release of a drained window, shared by the AppKit and fake backends. A fence that
// cannot be established falls back to releasing without one, which the drain barrier covers, and
// is recorded as the run's failure when the config asks (never over an earlier one).
// lifetime: `r` is owned by the backend of `w` and is Empty on return.
@(private)
window_release_renderer :: proc(w: ^Window, r: ^gm.Renderer) {
	if !gm.renderer_destroy_checked(r) {
		gm.renderer_release_drained(r)
		if w.config.report_release_failure {
			window_fail(w, .Gpu, "renderer teardown fence failed")
		}
	}
}

release_slot :: proc(w: ^Window, slot: Slot) {
	if slot not_in w.acquired {
		return
	}
	if slot in w.released {
		w.double_release += 1
		return
	}
	w.released += {slot}
	w.b.release(w.b, w, slot)
}

window_result :: proc(w: ^Window) -> Result {
	r: Result
	r.failure = w.failure
	r.reason = w.reason
	r.gpu = gpu_stats_snapshot(&w.gpu)
	r.diag_len = w.diag_len
	copy(r.diag[:], w.diag[:w.diag_len])
	r.appearance = w.last_appearance
	if r.failure == .None && r.gpu.failed > 0 {
		r.failure = .Gpu
	}
	return r
}

// Runs the whole startup sequence with the loop supplied by the backend. `run_loop`
// blocks until the loop returns. Used by `run` and by windowless tests.
window_run_session :: proc(w: ^Window) {
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	if w.phase == .Starting && !w.stopped && w.acquired == SLOTS_ALL {
		window_enter_init(w)
	}
	if w.phase == .Live && !w.stopped {
		if window_loop_begin(w) {
			w.b.run_loop(w.b, w)
			window_loop_end(w)
		}
	}
	if w.phase == .Starting || w.phase == .Live {
		window_stop(w, .Failure) // defensive: never leave a live phase behind
	}
	window_replace_end(w)
	window_side_end(w)
	window_unwind_begin(w)
	if w.phase == .Draining {
		if w.config.capture_drawable {
			window_drain_pump(w)
		} else {
			window_drain_blocking(w)
		}
		window_cleanup(w)
	}
}

// Waits for finished = submitted. At the deadline the failure is recorded and draining
// continues (the library never destroys GPU-dependent state with work outstanding).
@(private)
drain_deadline_expired :: proc(elapsed: time.Duration) -> bool {
	return i64(elapsed) > DRAIN_DEADLINE_NS
}

window_drain_blocking :: proc(w: ^Window) {
	start := time.tick_now()
	for !window_drain_done(w) {
		if !w.drain_timed_out && drain_deadline_expired(time.tick_since(start)) {
			window_drain_timeout(w)
		}
		time.sleep(time.Millisecond)
	}
}

// The health timer stops and wakes each owned loop entry when debt settles or
// the deadline needs recording. The barrier is checked again after every return.
window_drain_pump :: proc(w: ^Window) {
	w.drain_tick = time.tick_now()
	for !window_drain_done(w) {
		if !w.drain_timed_out && i64(time.tick_since(w.drain_tick)) > DRAIN_DEADLINE_NS {
			window_drain_timeout(w)
		}
		if window_drain_done(w) {
			break
		}
		w.drain_pump_armed = true
		w.b.run_loop(w.b, w)
		w.drain_pump_armed = false
		if w.b.drain_returned != nil {w.b.drain_returned(w.b, w)}
		if !window_drain_done(w) && !w.drain_timed_out && i64(time.tick_since(w.drain_tick)) > DRAIN_DEADLINE_NS {
			window_drain_timeout(w)
		}
	}
}
