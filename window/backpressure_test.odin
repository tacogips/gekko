#+test
package window

// Windowless acceptance tests for host-initiated frame deferral (`window.defer_frame`).
// Uses the fake backend only: no NSApplication, no visible windows, no GPU.

import "core:mem"
import "core:testing"
import gm "../metal"

Defer_Action :: enum u8 {
	Submit,
	Defer,
	Defer_Twice,
	Defer_Then_False,
	Defer_Then_Close_True,
	Defer_Then_Close_False,
	Close_Then_Defer_False,
	Defer_And_Invalidate_Before_And_After,
	Defer_And_Geometry_Changed,
	Defer_And_Nested_Frame_Cycle,
	Nested_Pointer_Tries_Defer_Then_Submit,
	Defer_Then_Nested_Pointer_Tries_Defer,
	Invalidate_And_Submit,
}

Defer_Probe :: struct {
	inits, closes, resizes, pointers, scrolls, keys, focuses, draws: int,
	action:               Defer_Action,
	defer_in_init:        bool,
	defer_in_resize:      bool,
	defer_in_pointer:     bool,
	defer_in_scroll:      bool,
	defer_in_key:         bool,
	defer_in_focus:       bool,
	defer_in_close:       bool,
	invalidate_in_ptr:    bool,
	nested_draw_in_ptr:   bool,
	last_init_defer:      bool,
	last_resize_defer:    bool,
	last_pointer_defer:   bool,
	last_scroll_defer:    bool,
	last_key_defer:       bool,
	last_focus_defer:     bool,
	last_close_defer:     bool,
	last_draw_defer_1:    bool,
	last_draw_defer_2:    bool,
	nested_cycle_outcome: Frame_Outcome,
	nested_ptr_outcome:   Frame_Outcome,
	last_frame:           Frame,
	last_metrics:         Metrics,
	last_reason:          Reason,
	seen_seqs:            [8]u32,
	seen_seq_count:       int,
}

dp_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := (^Defer_Probe)(user)
	p.inits += 1
	if p.defer_in_init {
		p.last_init_defer = defer_frame(w)
	}
	return true
}

dp_resize :: proc(w: ^Window, user: rawptr, m: Metrics) {
	p := (^Defer_Probe)(user)
	p.resizes += 1
	p.last_metrics = m
	if p.defer_in_resize {
		p.last_resize_defer = defer_frame(w)
	}
}

dp_pointer :: proc(w: ^Window, user: rawptr, e: Pointer) {
	p := (^Defer_Probe)(user)
	p.pointers += 1
	if p.defer_in_pointer {
		p.last_pointer_defer = defer_frame(w)
	}
	if p.invalidate_in_ptr {
		request_display(w)
	}
	if p.nested_draw_in_ptr {
		p.nested_ptr_outcome = window_frame_cycle(w)
	}
}

dp_scroll :: proc(w: ^Window, user: rawptr, e: Scroll) {
	p := (^Defer_Probe)(user)
	p.scrolls += 1
	if p.defer_in_scroll {
		p.last_scroll_defer = defer_frame(w)
	}
}

dp_key :: proc(w: ^Window, user: rawptr, e: Key) -> bool {
	p := (^Defer_Probe)(user)
	p.keys += 1
	if p.defer_in_key {
		p.last_key_defer = defer_frame(w)
	}
	return true
}

dp_focus :: proc(w: ^Window, user: rawptr, active: bool) {
	p := (^Defer_Probe)(user)
	p.focuses += 1
	if p.defer_in_focus {
		p.last_focus_defer = defer_frame(w)
	}
}

dp_draw :: proc(w: ^Window, user: rawptr, f: Frame) -> bool {
	p := (^Defer_Probe)(user)
	p.draws += 1
	p.last_frame = f
	if p.seen_seq_count < len(p.seen_seqs) {
		p.seen_seqs[p.seen_seq_count] = f.sequence
		p.seen_seq_count += 1
	}
	switch p.action {
	case .Submit:
		return true
	case .Defer:
		p.last_draw_defer_1 = defer_frame(w)
		return true
	case .Defer_Twice:
		p.last_draw_defer_1 = defer_frame(w)
		p.last_draw_defer_2 = defer_frame(w)
		return true
	case .Defer_Then_False:
		p.last_draw_defer_1 = defer_frame(w)
		return false
	case .Defer_Then_Close_True:
		p.last_draw_defer_1 = defer_frame(w)
		request_close(w)
		return true
	case .Defer_Then_Close_False:
		p.last_draw_defer_1 = defer_frame(w)
		request_close(w)
		return false
	case .Close_Then_Defer_False:
		request_close(w)
		p.last_draw_defer_1 = defer_frame(w)
		return false
	case .Defer_And_Invalidate_Before_And_After:
		request_display(w)
		p.last_draw_defer_1 = defer_frame(w)
		request_display(w)
		return true
	case .Defer_And_Geometry_Changed:
		p.last_draw_defer_1 = defer_frame(w)
		window_geometry_changed(w)
		return true
	case .Defer_And_Nested_Frame_Cycle:
		p.nested_cycle_outcome = window_frame_cycle(w)
		p.last_draw_defer_1 = defer_frame(w)
		return true
	case .Nested_Pointer_Tries_Defer_Then_Submit:
		p.defer_in_pointer = true
		p.last_pointer_defer = true // must be overwritten with false
		window_deliver_pointer(w, Pointer{kind = .Move, x = 4, y = 5})
		p.defer_in_pointer = false
		return true
	case .Defer_Then_Nested_Pointer_Tries_Defer:
		p.last_draw_defer_1 = defer_frame(w)
		p.defer_in_pointer = true
		p.last_pointer_defer = true // must be overwritten with false
		window_deliver_pointer(w, Pointer{kind = .Move, x = 4, y = 5})
		p.defer_in_pointer = false
		return true
	case .Invalidate_And_Submit:
		request_display(w)
		return true
	}
	return true
}

dp_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^Defer_Probe)(user)
	p.closes += 1
	p.last_reason = reason
	if p.defer_in_close {
		p.last_close_defer = defer_frame(w)
	}
}

defer_hooks :: proc() -> Hooks {
	return Hooks {
		init    = dp_init,
		resize  = dp_resize,
		pointer = dp_pointer,
		scroll  = dp_scroll,
		key     = dp_key,
		focus   = dp_focus,
		draw    = dp_draw,
		close   = dp_close,
	}
}

go_live_defer :: proc(w: ^Window, f: ^Fake, p: ^Defer_Probe) -> bool {
	if !window_begin(w, test_config(f), defer_hooks(), p, &f.b) {
		return false
	}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

@(test)
defer_twice_then_submit_keeps_candidate_sequence_and_cleans_up :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{action = .Defer}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))
	testing.expect_value(t, f.counts[.Display], 1)

	// Attempt 1: defer.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, w.dirty)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)
	testing.expect_value(t, f.counts[.Frame_Begin], 1)
	testing.expect_value(t, f.counts[.Frame_Abandon], 1)
	testing.expect_value(t, f.counts[.Frame_Attach], 0)
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, f.counts[.Display], 1) // no self-reschedule
	testing.expect_value(t, gpu_snapshot(&w).submitted, u32(0))

	// Unsolicited view draw while Waiting returns Idle before frame acquisition.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	testing.expect_value(t, f.counts[.Frame_Begin], 1)
	testing.expect_value(t, p.draws, 1)

	// Explicit wake 1 -> Attempt 2: defer again.
	request_display(&w)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect_value(t, f.counts[.Display], 2)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, w.dirty)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Frame_Begin], 2)
	testing.expect_value(t, f.counts[.Frame_Abandon], 2)
	testing.expect_value(t, f.counts[.Frame_Attach], 0)
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, f.counts[.Display], 2)
	testing.expect_value(t, gpu_snapshot(&w).submitted, u32(0))

	// Explicit wake 2 -> Attempt 3: submit normally.
	p.action = .Submit
	request_display(&w)
	testing.expect_value(t, f.counts[.Display], 3)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !w.dirty)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect_value(t, f.counts[.Frame_Begin], 3)
	testing.expect_value(t, f.counts[.Frame_Abandon], 2)
	testing.expect_value(t, f.counts[.Frame_Attach], 1)
	testing.expect_value(t, f.counts[.Frame_Commit], 1)

	// Candidate sequence stayed 1 across all three attempts.
	testing.expect_value(t, p.seen_seq_count, 3)
	testing.expect_value(t, p.seen_seqs[0], u32(1))
	testing.expect_value(t, p.seen_seqs[1], u32(1))
	testing.expect_value(t, p.seen_seqs[2], u32(1))

	// Clean Idle after submission.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	testing.expect_value(t, f.counts[.Frame_Begin], 3)

	// Simulate GPU completion and clean shutdown.
	fake_complete(&w, true)
	snap := gpu_snapshot(&w)
	testing.expect(t, snap.settled)
	testing.expect_value(t, snap.submitted, u32(1))
	testing.expect_value(t, snap.completed, u32(1))
	testing.expect(t, finish(&w))
	testing.expect(t, result_ok(window_result(&w)))
	testing.expect_value(t, f.counts[.Release], 5)
	testing.expect_value(t, w.double_release, 0)
}

@(test)
defer_has_zero_per_frame_heap_allocations :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	// Pre-reserve ledger capacity so Fake's own test ledger does not allocate during the cycle.
	reserve(&f.ledger, 64)
	p := Defer_Probe{action = .Defer}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	w.ctx = context
	defer {
		context.allocator = prev_alloc
		w.ctx = prev_alloc_ctx(prev_alloc)
	}

	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	window_health_tick(&w)
	request_display(&w)
	p.action = .Submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)

	testing.expect_value(t, track.total_allocation_count, i64(0))
	testing.expect_value(t, track.total_memory_allocated, i64(0))

	context.allocator = prev_alloc
	w.ctx = context
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

prev_alloc_ctx :: proc(a: mem.Allocator) -> (c: type_of(context)) {
	c = context
	c.allocator = a
	return c
}

@(test)
defer_with_outstanding_work_stays_blocked_after_completion_and_health_ticks :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{action = .Submit}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))

	// Submit frame 1 and leave it outstanding.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, gpu_snapshot(&w).submitted, u32(1))
	testing.expect(t, gpu_outstanding(&w.gpu))

	// Invalidate and defer frame 2.
	p.action = .Defer
	request_display(&w)
	displays_before := f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, p.last_frame.sequence, u32(2))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty)
	testing.expect_value(t, gpu_snapshot(&w).submitted, u32(1))

	// Retiring frame 1 alone must NOT rearm drawing.
	fake_complete(&w, true)
	testing.expect(t, !gpu_outstanding(&w.gpu))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty)

	// Repeated view draws stay Idle without frame acquisition.
	begins := f.counts[.Frame_Begin]
	for _ in 0 ..< 4 {
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	}
	testing.expect_value(t, f.counts[.Frame_Begin], begins)

	// Health ticks must NOT schedule retries while Waiting, and must reset retry_ticks.
	w.native_state.retry_ticks = RETRY_TICKS - 1
	for _ in 0 ..< (RETRY_TICKS * 3) {
		window_health_tick(&w)
		testing.expect_value(t, w.native_state.retry_ticks, 0)
	}
	testing.expect_value(t, f.counts[.Display], displays_before)

	// Ordinary backend Skip retains bounded retry behavior via health ticks.
	request_display(&w)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	f.decision = .Skip
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, w.dirty)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	displays_after_skip := f.counts[.Display]
	for _ in 0 ..< RETRY_TICKS {
		window_health_tick(&w)
	}
	testing.expect_value(t, f.counts[.Display], displays_after_skip + 1)

	// Finally draw and submit frame 2 with candidate sequence 2.
	f.decision = .Draw
	p.action = .Submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.last_frame.sequence, u32(2))
	testing.expect_value(t, gpu_snapshot(&w).submitted, u32(2))

	fake_complete(&w, true)
	testing.expect(t, finish(&w))
	testing.expect(t, result_ok(window_result(&w)))
}

@(test)
gpu_error_polling_and_close_while_waiting_drain_without_phantom_work :: proc(t: ^testing.T) {
	// Part A: asynchronous GPU error discovered by health tick while Waiting.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Submit}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)

		p.action = .Defer
		request_display(&w)
		displays_before := f.counts[.Display]
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)

		// Frame 1 finishes with a GPU error. Health tick must still poll and stop.
		fake_complete(&w, false)
		window_health_tick(&w)
		testing.expect(t, w.stopped)
		testing.expect_value(t, w.failure, Failure.Gpu)
		testing.expect_value(t, f.counts[.Display], displays_before)

		// Drain completes immediately because deferred frame 2 was never submitted.
		testing.expect(t, window_unwind_begin(&w))
		testing.expect(t, window_drain_done(&w))
		testing.expect(t, window_cleanup(&w))
		testing.expect_value(t, w.phase, Phase.Closed)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect(t, !w.dirty)
		res := window_result(&w)
		testing.expect_value(t, res.failure, Failure.Gpu)
		testing.expect_value(t, res.gpu.submitted, u32(1))
		testing.expect_value(t, res.gpu.finished, u32(1))
		testing.expect_value(t, res.gpu.failed, u32(1))
	}

	// Part B: requested close while Waiting with an earlier submission still in flight.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Submit}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect(t, window_loop_begin(&w))
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)

		p.action = .Defer
		request_display(&w)
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)

		request_close(&w)
		testing.expect_value(t, w.phase, Phase.Stopping)
		testing.expect_value(t, w.reason, Reason.Requested)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)

		// Late invalidation and draw attempts while Stopping are ignored.
		displays := f.counts[.Display]
		begins := f.counts[.Frame_Begin]
		request_display(&w)
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
		testing.expect_value(t, f.counts[.Display], displays)
		testing.expect_value(t, f.counts[.Frame_Begin], begins)

		window_loop_end(&w)
		testing.expect(t, window_unwind_begin(&w))
		testing.expect(t, !window_drain_done(&w)) // frame 1 still in flight
		testing.expect(t, !window_cleanup(&w))

		// Completing frame 1 settles draining; deferred frame 2 is not phantom work.
		fake_complete(&w, true)
		testing.expect(t, window_drain_done(&w))
		testing.expect(t, window_cleanup(&w))
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect(t, !w.dirty)
		res := window_result(&w)
		testing.expect(t, result_ok(res))
		testing.expect_value(t, res.gpu.submitted, u32(1))
		testing.expect_value(t, res.gpu.finished, u32(1))
	}
}

@(test)
defer_frame_rejects_invalid_contexts_without_mutation :: proc(t: ^testing.T) {
	// Nil window.
	testing.expect(t, !defer_frame(nil))

	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe {
		action           = .Submit,
		defer_in_init    = true,
		defer_in_resize  = true,
		defer_in_pointer = true,
		defer_in_scroll  = true,
		defer_in_key     = true,
		defer_in_focus   = true,
		defer_in_close   = true,
		last_init_defer    = true,
		last_resize_defer  = true,
		last_pointer_defer = true,
		last_scroll_defer  = true,
		last_key_defer     = true,
		last_focus_defer   = true,
		last_close_defer   = true,
	}
	w: Window
	// New / zeroed window.
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)

	// Starting before init.
	testing.expect(t, window_begin(&w, test_config(&f), defer_hooks(), &p, &f.b))
	testing.expect(t, !defer_frame(&w))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, !defer_frame(&w))

	// Inside init and initial resize during go_live.
	testing.expect(t, window_enter_init(&w))
	testing.expect_value(t, p.inits, 1)
	testing.expect(t, !p.last_init_defer)
	testing.expect_value(t, p.resizes, 1)
	testing.expect(t, !p.last_resize_defer)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)

	// Outside draw while Live.
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)

	// Top-level input and focus hooks.
	testing.expect(t, window_deliver_pointer(&w, Pointer{kind = .Down, x = 1, y = 2}))
	testing.expect(t, !p.last_pointer_defer)
	testing.expect(t, window_deliver_scroll(&w, Scroll{x = 1, y = 2, dy = 1}))
	testing.expect(t, !p.last_scroll_defer)
	_, delivered := window_deliver_key(&w, Key{kind = .Down, key_code = 0})
	testing.expect(t, delivered)
	testing.expect(t, !p.last_key_defer)
	testing.expect(t, window_deliver_focus(&w, true))
	testing.expect(t, !p.last_focus_defer)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	p.defer_in_pointer = false

	// Inside resize during frame resampling (w.in_draw == true, w.draw_depth == 0).
	p.last_resize_defer = true
	f.metrics = Metrics{width = 900, height = 700, scale = 2, pixel_w = 1800, pixel_h = 1400}
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.resizes, 2)
	testing.expect(t, !p.last_resize_defer)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)

	// Nested pointer hook inside draw cannot defer the outer draw.
	request_display(&w)
	p.action = .Nested_Pointer_Tries_Defer_Then_Submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !p.last_pointer_defer)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)

	// Nested pointer hook after outer defer_frame returns false and preserves outer deferral.
	request_display(&w)
	p.action = .Defer_Then_Nested_Pointer_Tries_Defer
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, !p.last_pointer_defer)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)

	// Calling defer_frame outside draw while Live and Waiting rejects without mutating Waiting.
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)

	// Stopping, Draining, close hook, and Closed all reject defer_frame without mutation.
	request_close(&w)
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting) // preserved through stopping
	testing.expect(t, window_unwind_begin(&w))
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting) // preserved through draining

	fake_complete(&w, true)
	fake_complete(&w, true)
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, p.closes, 1)
	testing.expect(t, !p.last_close_defer)
	testing.expect(t, !defer_frame(&w))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
}

@(test)
defer_frame_repeats_nested_entry_invalidation_and_nondeferred_coalescing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))

	// 1. Repeated defer_frame inside the same draw both return true; single abandon.
	p.action = .Defer_Twice
	displays := f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1 && p.last_draw_defer_2)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Frame_Abandon], 1)
	testing.expect_value(t, f.counts[.Frame_Attach], 0)
	testing.expect_value(t, f.counts[.Frame_Commit], 0)
	testing.expect_value(t, f.counts[.Display], displays)

	// 2. request_display before and after defer_frame in the same draw folds into dirty and
	// does NOT reschedule display on dispatch_end or release Waiting.
	request_display(&w)
	p.action = .Defer_And_Invalidate_Before_And_After
	displays = f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, w.dirty)
	testing.expect(t, !w.deferred_display)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Display], displays)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)

	// 3. Geometry change during deferred draw preserves metrics_stale and does not reschedule.
	request_display(&w)
	p.action = .Defer_And_Geometry_Changed
	displays = f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, w.dirty && w.metrics_stale)
	testing.expect(t, !w.deferred_display)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Display], displays)

	// 4. Nested window_frame_cycle inside deferred draw returns Idle and does not reschedule.
	request_display(&w)
	p.action = .Defer_And_Nested_Frame_Cycle
	displays = f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, p.nested_cycle_outcome, Frame_Outcome.Idle)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect(t, w.dirty && !w.deferred_display)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Display], displays)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)

	// 5. Ordinary non-deferred reentrant display coalescing is preserved.
	request_display(&w)
	p.action = .Invalidate_And_Submit
	displays = f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, w.dirty) // invalidation inside draw survived
	testing.expect_value(t, f.counts[.Display], displays + 1) // flushed by dispatch_end
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)

	// Follow-up draw consumes the coalesced dirty request cleanly.
	p.action = .Submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !w.dirty)

	// 6. Real draw nested inside another dispatch (depth > 1) can still defer using draw_depth.
	request_display(&w)
	p.action = .Defer
	p.nested_draw_in_ptr = true
	displays = f.counts[.Display]
	testing.expect(t, window_deliver_pointer(&w, Pointer{kind = .Down, x = 10, y = 10}))
	p.nested_draw_in_ptr = false
	testing.expect_value(t, p.nested_ptr_outcome, Frame_Outcome.Skipped)
	testing.expect(t, p.last_draw_defer_1)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)
	testing.expect_value(t, f.counts[.Display], displays)

	fake_complete(&w, true)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
	testing.expect(t, result_ok(window_result(&w)))
}

@(test)
defer_then_retry_with_changed_metrics_resamples_and_publishes :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{action = .Defer}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))
	testing.expect_value(t, p.resizes, 1)
	testing.expect_value(t, p.last_metrics.revision, u64(1))

	// Defer on initial metrics.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, p.last_frame.sequence, u32(1))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect_value(t, f.counts[.Frame_Abandon], 1)

	// Geometry changes while Waiting: window_geometry_changed clears Waiting and requests display.
	next_m := Metrics{width = 1200, height = 800, scale = 2, pixel_w = 2400, pixel_h = 1600}
	f.metrics = next_m
	window_geometry_changed(&w)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect(t, w.dirty && w.metrics_stale)

	// Retry resamples, publishes resize with revision 2, and draws fresh metrics with sequence 1.
	p.action = .Submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.resizes, 2)
	testing.expect_value(t, p.last_metrics.revision, u64(2))
	testing.expect(t, metrics_same(p.last_frame.metrics, next_m))
	testing.expect_value(t, p.last_frame.sequence, u32(1))
	testing.expect(t, !w.metrics_stale)
	testing.expect_value(t, f.counts[.Frame_Abandon], 2) // 1 from defer + 1 from resample
	testing.expect_value(t, f.counts[.Frame_Commit], 1)

	fake_complete(&w, true)
	testing.expect(t, finish(&w))
	testing.expect(t, result_ok(window_result(&w)))
}

@(test)
defer_combined_with_false_return_and_with_close_preserves_failure_and_stop_semantics :: proc(t: ^testing.T) {
	// Case A: defer_frame returns true, then draw hook returns false -> fatal Draw_Rejected.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Defer_Then_False}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect(t, window_loop_begin(&w))

		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
		testing.expect(t, p.last_draw_defer_1)
		testing.expect_value(t, w.failure, Failure.Draw_Rejected)
		testing.expect_value(t, w.reason, Reason.Failure)
		testing.expect(t, w.stopped)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		testing.expect_value(t, f.counts[.Frame_Abandon], 1)
		testing.expect_value(t, f.counts[.Frame_Attach], 0)
		testing.expect_value(t, f.counts[.Frame_Commit], 0)
		testing.expect_value(t, gpu_snapshot(&w).submitted, u32(0))

		window_loop_end(&w)
		testing.expect(t, finish(&w))
	}

	// Case B: defer_frame returns true, then request_close, then draw returns true -> Abandoned.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Defer_Then_Close_True}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect(t, window_loop_begin(&w))

		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Abandoned)
		testing.expect(t, p.last_draw_defer_1)
		testing.expect_value(t, w.failure, Failure.None)
		testing.expect_value(t, w.reason, Reason.Requested)
		testing.expect(t, w.stopped)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		testing.expect_value(t, f.counts[.Frame_Abandon], 1)
		testing.expect_value(t, f.counts[.Frame_Attach], 0)
		testing.expect_value(t, f.counts[.Frame_Commit], 0)
		testing.expect_value(t, gpu_snapshot(&w).submitted, u32(0))

		window_loop_end(&w)
		testing.expect(t, finish(&w))
		testing.expect(t, result_ok(window_result(&w)))
	}

	// Case C: request_close first, then defer_frame (must return false), then draw returns false.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Close_Then_Defer_False, last_draw_defer_1 = true}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect(t, window_loop_begin(&w))

		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
		testing.expect(t, !p.last_draw_defer_1) // rejected because already stopped
		testing.expect_value(t, w.failure, Failure.Draw_Rejected)
		testing.expect_value(t, w.reason, Reason.Requested) // first stop reason preserved
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		testing.expect_value(t, f.counts[.Frame_Abandon], 1)
		testing.expect_value(t, f.counts[.Frame_Attach], 0)
		testing.expect_value(t, f.counts[.Frame_Commit], 0)

		window_loop_end(&w)
		testing.expect(t, finish(&w))
	}

	// Case D: defer_frame returns true, then request_close, then draw returns false -> Draw_Rejected.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Defer_Probe{action = .Defer_Then_Close_False}
		w: Window
		testing.expect(t, go_live_defer(&w, &f, &p))
		testing.expect(t, window_loop_begin(&w))

		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
		testing.expect(t, p.last_draw_defer_1)
		testing.expect_value(t, w.failure, Failure.Draw_Rejected)
		testing.expect_value(t, w.reason, Reason.Requested)
		testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		testing.expect_value(t, f.counts[.Frame_Abandon], 1)
		testing.expect_value(t, f.counts[.Frame_Attach], 0)
		testing.expect_value(t, f.counts[.Frame_Commit], 0)

		window_loop_end(&w)
		testing.expect(t, finish(&w))
	}
}

@(test)
waiting_wakes_from_nested_dispatch_and_focus_without_spurious_nested_display :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{action = .Defer}
	w: Window
	testing.expect(t, go_live_defer(&w, &f, &p))

	// Enter Waiting.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)

	// 1. request_display inside pointer callback clears Waiting and coalesces to 1 Display at dispatch_end.
	p.invalidate_in_ptr = true
	displays := f.counts[.Display]
	testing.expect(t, window_deliver_pointer(&w, Pointer{kind = .Down, x = 2, y = 3}))
	p.invalidate_in_ptr = false
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect(t, w.dirty && !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], displays + 1)

	// Re-enter Waiting.
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)

	// 2. focus_apply effective change clears Waiting and requests display once.
	displays = f.counts[.Display]
	focus_apply(&w, true, true)
	testing.expect_value(t, p.focuses, 1)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.None)
	testing.expect_value(t, f.counts[.Display], displays + 1)

	// 3. request_display inside pointer BEFORE a nested draw that defers must NOT emit Display on outer dispatch_end.
	p.invalidate_in_ptr = true
	p.nested_draw_in_ptr = true
	p.action = .Defer
	displays = f.counts[.Display]
	testing.expect(t, window_deliver_pointer(&w, Pointer{kind = .Move, x = 5, y = 6}))
	p.invalidate_in_ptr = false
	p.nested_draw_in_ptr = false
	testing.expect_value(t, p.nested_ptr_outcome, Frame_Outcome.Skipped)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty && !w.deferred_display)
	testing.expect_value(t, w.depth, 0)
	testing.expect_value(t, w.draw_depth, 0)
	testing.expect_value(t, f.counts[.Display], displays)

	testing.expect(t, finish(&w))
	testing.expect(t, result_ok(window_result(&w)))
}

@(test)
run_session_end_to_end_defer_retry_and_close_while_waiting :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Defer_Probe{action = .Defer}
	f.user = &p
	f.loop_script = proc(w: ^Window, fake: ^Fake) {
		probe := (^Defer_Probe)(fake.user)
		// Initial dirty draw defers under backpressure.
		if window_frame_cycle(w) != .Skipped {
			return
		}
		// Unsolicited draw stays Idle; health ticks do not schedule retries.
		if window_frame_cycle(w) != .Idle {
			return
		}
		for _ in 0 ..< (RETRY_TICKS * 2) {
			window_health_tick(w)
		}
		// Simulated host completion timer wakes drawing and frame 1 submits.
		probe.action = .Submit
		request_display(w)
		if window_frame_cycle(w) != .Submitted {
			return
		}
		// Frame 2 defers while frame 1 is still in flight; then host closes while Waiting.
		probe.action = .Defer
		request_display(w)
		if window_frame_cycle(w) != .Skipped {
			return
		}
		request_close(w)
		// Retire frame 1 so window_drain_blocking sees settled GPU with zero phantom work.
		fake_complete(w, true)
	}

	res := run_session(test_config(&f), defer_hooks(), &p)
	testing.expect(t, result_ok(res))
	testing.expect_value(t, res.reason, Reason.Requested)
	testing.expect_value(t, res.gpu.submitted, u32(1))
	testing.expect_value(t, res.gpu.finished, u32(1))
	testing.expect_value(t, res.gpu.completed, u32(1))
	testing.expect_value(t, res.gpu.failed, u32(0))
	testing.expect(t, res.gpu.settled)
	testing.expect_value(t, p.inits, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.draws, 3) // defer #1, submit #1, defer #2
	testing.expect_value(t, p.seen_seq_count, 3)
	testing.expect_value(t, p.seen_seqs[0], u32(1))
	testing.expect_value(t, p.seen_seqs[1], u32(1))
	testing.expect_value(t, p.seen_seqs[2], u32(2))
	testing.expect_value(t, f.counts[.Frame_Begin], 3)
	testing.expect_value(t, f.counts[.Frame_Abandon], 2)
	testing.expect_value(t, f.counts[.Frame_Attach], 1)
	testing.expect_value(t, f.counts[.Frame_Commit], 1)
	testing.expect_value(t, f.counts[.Display], 3) // go_live + 2 explicit wakes; zero health-tick retries
	testing.expect_value(t, f.counts[.Release], 5)
}
