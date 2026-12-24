#+test
package window

// Close requests on the fake backend: the decisions of close_request.odin through the
// production session. The registry is thread local, so every window that sets the hook is
// stopped before its test returns.

import "core:testing"
import "core:thread"
import gm "../metal"

@(private = "file")
Cr :: struct {
	answer:        Close_Answer, // what the hook returns
	asks:          int,
	closes:        int,
	reason:        Reason,
	id:            Close_Id, // of the latest request
	source:        Close_Source,
	// Observed inside the hook.
	user_index:    int,
	depth:         int,
	cleanup_in:    bool,
	ask_in_init:   bool,
	init_answer:   bool,
}

@(private = "file")
cr_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	s := (^Cr)(user)
	if s.ask_in_init {
		s.init_answer = window_close_requested(w)
	}
	return true
}

@(private = "file")
cr_draw :: proc(w: ^Window, user: rawptr, f: Frame) -> bool {return true}

@(private = "file")
cr_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	s := (^Cr)(user)
	s.closes += 1
	s.reason = reason
}

@(private = "file")
cr_key :: proc(w: ^Window, user: rawptr, k: Key) -> bool {
	perform_close(w)
	return true
}

@(private = "file")
cr_request :: proc(w: ^Window, user: rawptr, request: Close_Request) -> Close_Answer {
	s := (^Cr)(user)
	s.asks += 1
	s.id, s.source = request.id, request.source
	s.user_index = context.user_index
	s.depth = w.depth
	s.cleanup_in = window_cleanup(w)
	return s.answer
}

@(private = "file")
cr_hooks :: proc(asking := true) -> Hooks {
	h := Hooks{init = cr_init, draw = cr_draw, close = cr_close}
	if asking {
		h.close_request = cr_request
	}
	return h
}

@(private = "file")
cr_config :: proc(f: ^Fake) -> Config {
	return {title = "t", width = 800, height = 600, backend = &f.b}
}

// Begins, acquires and goes Live without a loop.
@(private = "file")
cr_open :: proc(w: ^Window, f: ^Fake, s: ^Cr, asking := true) -> bool {
	if !window_begin(w, cr_config(f), cr_hooks(asking), s, &f.b) {
		return false
	}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

@(private = "file")
cr_retire :: proc(t: ^testing.T, w: ^Window) {
	request_close(w)
	window_unwind_begin(w)
	testing.expect(t, window_cleanup(w))
}

// One whole session through window_run_session with a scripted loop.
@(private = "file")
cr_session :: proc(s: ^Cr, f: ^Fake, asking: bool, script: proc(w: ^Window, f: ^Fake)) -> Result {
	w: Window
	f.loop_script = script
	f.user = s
	if window_begin(&w, cr_config(f), cr_hooks(asking), s, &f.b) {
		window_run_session(&w)
	}
	return window_result(&w)
}

@(test)
close_request_absent_matches_native_close :: proc(t: ^testing.T) {
	sa, sb: Cr
	fa, fb: Fake
	fake_init(&fa)
	fake_init(&fb)
	defer fake_destroy(&fa)
	defer fake_destroy(&fb)
	ra := cr_session(&sa, &fa, false, proc(w: ^Window, f: ^Fake) {
		perform_close(w)
	})
	rb := cr_session(&sb, &fb, false, proc(w: ^Window, f: ^Fake) {
		window_native_closed(w)
	})
	testing.expect_value(t, ra.reason, Reason.Native_Closed)
	testing.expect_value(t, rb.reason, Reason.Native_Closed)
	testing.expect_value(t, ra.failure, Failure.None)
	testing.expect_value(t, sa.closes, 1)
	testing.expect_value(t, sa.asks, 0)
	testing.expect_value(t, fa.counts[.Close_Now], 1)
	testing.expect_value(t, len(fa.ledger), len(fb.ledger) + 1)
	j := 0
	for e in fa.ledger {
		if e.op == .Close_Now {continue}
		if j < len(fb.ledger) {
			testing.expect_value(t, e, fb.ledger[j])
		}
		j += 1
	}
	testing.expect_value(t, j, len(fb.ledger))

	w: Window
	s: Cr
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	testing.expect(t, cr_open(&w, &f, &s, false))
	request_quit(&w)
	testing.expect_value(t, f.exits, 1)
	testing.expect_value(t, s.asks, 0)
	cr_retire(t, &w)
}

@(test)
close_request_answers :: proc(t: ^testing.T) {
	for answer in Close_Answer {
		w: Window
		s := Cr{answer = answer}
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		testing.expect(t, cr_open(&w, &f, &s))
		closed := perform_close(&w)
		testing.expect_value(t, s.asks, 1)
		testing.expect_value(t, s.source, Close_Source.Window)
		testing.expect_value(t, closed, answer == .Allow)
		testing.expect_value(t, f.counts[.Close_Now], 1 if answer == .Allow else 0)
		testing.expect_value(t, w.stopped, answer == .Allow)
		if answer == .Allow {
			testing.expect_value(t, w.reason, Reason.Native_Closed)
		}
		if answer == .Defer {
			id := s.id
			testing.expect(t, !perform_close(&w)) // a repeat does not stack
			testing.expect_value(t, s.asks, 1)
			testing.expect(t, complete_close(id, false))
			testing.expect(t, !w.stopped)
			testing.expect(t, !complete_close(id, true))
			perform_close(&w)
			testing.expect(t, s.id != id)
			testing.expect(t, complete_close(s.id, true))
			testing.expect_value(t, w.reason, Reason.Native_Closed)
			testing.expect_value(t, f.counts[.Close_Now], 1)
		}
		cr_retire(t, &w)
		testing.expect_value(t, s.closes, 1)
	}
}

@(test)
close_request_not_asked_before_live :: proc(t: ^testing.T) {
	w: Window
	s: Cr
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.front_script = proc(w: ^Window, f: ^Fake) {
		window_close_requested(w)
	}
	testing.expect(t, cr_open(&w, &f, &s))
	testing.expect_value(t, s.asks, 1)
	cr_retire(t, &w)

	early := Cr{ask_in_init = true}
	f.front_script = nil
	testing.expect(t, cr_open(&w, &f, &early))
	testing.expect(t, early.init_answer)
	testing.expect_value(t, early.asks, 0)
	cr_retire(t, &w)
}

@(test)
close_request_modal :: proc(t: ^testing.T) {
	w: Window
	s := Cr{answer = .Defer}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	testing.expect(t, cr_open(&w, &f, &s))
	f.modal = true
	testing.expect(t, !perform_close(&w))
	request_quit(&w)
	testing.expect_value(t, s.asks, 0)
	testing.expect_value(t, f.exits, 0)
	testing.expect(t, !w.stopped)
	f.modal = false
	perform_close(&w)
	testing.expect_value(t, s.asks, 1)
	cr_retire(t, &w)
}

@(test)
close_request_late_after_teardown :: proc(t: ^testing.T) {
	teardowns := [?]proc(w: ^Window) {
		request_close,
		window_native_closed,
		proc(w: ^Window) {window_fail(w, .Gpu, "injected")},
	}
	for teardown in teardowns {
		w: Window
		s := Cr{answer = .Defer}
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		testing.expect(t, cr_open(&w, &f, &s))
		perform_close(&w)
		old := s.id
		teardown(&w)
		testing.expect(t, w.stopped)
		testing.expect(t, !complete_close(old, true))
		testing.expect_value(t, f.counts[.Close_Now], 0)
		cr_retire(t, &w)
		testing.expect(t, !complete_close(old, true))

		testing.expect(t, cr_open(&w, &f, &s))
		perform_close(&w)
		testing.expect(t, s.id != old)
		testing.expect(t, !complete_close(old, true))
		testing.expect(t, !w.stopped)
		cr_retire(t, &w)
	}
}

@(private = "file")
Other :: struct {
	id:       Close_Id,
	accepted: bool,
}

@(test)
close_request_wrong_thread :: proc(t: ^testing.T) {
	w: Window
	s := Cr{answer = .Defer}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	testing.expect(t, cr_open(&w, &f, &s))
	perform_close(&w)
	o := Other{id = s.id}
	th := thread.create_and_start_with_data(&o, proc(data: rawptr) {
		o := (^Other)(data)
		o.accepted = complete_close(o.id, true)
	})
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, !o.accepted)
	testing.expect(t, !w.stopped)
	testing.expect(t, complete_close(s.id, true))
	testing.expect(t, w.stopped)
	cr_retire(t, &w)
}

@(test)
close_request_bad_backend :: proc(t: ^testing.T) {
	for missing in 0 ..< 3 {
		w: Window
		s: Cr
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		switch missing {
		case 0:
			f.b.modal_busy = nil
		case 1:
			f.b.close_now = nil
		case 2:
			f.b.terminate = nil
		}
		testing.expect(t, !cr_open(&w, &f, &s))
		testing.expect_value(t, w.failure, Failure.Bad_Config)
		testing.expect_value(t, f.counts[.Preflight], 0)
		testing.expect_value(t, f.counts[.Acquire], 0)
		// Without the hook an older custom backend keeps working.
		testing.expect(t, cr_open(&w, &f, &s, false))
		cr_retire(t, &w)
	}
}

@(test)
close_request_foreign_delegate :: proc(t: ^testing.T) {
	s: Cr
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.foreign_delegate = true
	r := cr_session(&s, &f, true, nil)
	testing.expect_value(t, r.failure, Failure.Delegate)
	testing.expect_value(t, f.counts[.Acquire], 3)
	testing.expect_value(t, f.counts[.Release], 3)
	for slot in ([?]Slot{.Renderer, .Block, .View}) {
		n := 0
		for e in f.ledger {
			if e.op == .Release && e.slot == slot {n += 1}
		}
		testing.expect_value(t, n, 1)
	}

	g: Fake
	fake_init(&g)
	defer fake_destroy(&g)
	g.foreign_delegate = true
	ok := cr_session(&s, &g, false, proc(w: ^Window, f: ^Fake) {
		request_close(w)
	})
	testing.expect_value(t, ok.failure, Failure.None)
}

@(test)
close_request_capacity :: proc(t: ^testing.T) {
	windows := new([MAX_CLOSE_WINDOWS + 1]Window)
	defer free(windows)
	fakes := new([MAX_CLOSE_WINDOWS + 1]Fake)
	defer free(fakes)
	for &f in fakes {
		fake_init(&f)
	}
	defer for &f in fakes {
		fake_destroy(&f)
	}
	s: Cr
	for i in 0 ..< MAX_CLOSE_WINDOWS {
		testing.expect(t, cr_open(&windows[i], &fakes[i], &s))
	}
	last := &windows[MAX_CLOSE_WINDOWS]
	testing.expect(t, !cr_open(last, &fakes[MAX_CLOSE_WINDOWS], &s))
	testing.expect_value(t, last.failure, Failure.Bad_Config)
	cr_retire(t, last)
	cr_retire(t, &windows[3])
	testing.expect(t, cr_open(last, &fakes[MAX_CLOSE_WINDOWS], &s))
	for i in 0 ..= MAX_CLOSE_WINDOWS {
		if i != 3 {
			cr_retire(t, &windows[i])
		}
	}
}

@(test)
close_request_context_and_depth :: proc(t: ^testing.T) {
	w: Window
	s: Cr
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	{
		context.user_index = 41
		testing.expect(t, cr_open(&w, &f, &s))
	}
	context.user_index = 7
	perform_close(&w)
	testing.expect_value(t, s.asks, 1)
	testing.expect_value(t, s.user_index, 41)
	testing.expect_value(t, s.depth, 1)
	testing.expect(t, !s.cleanup_in)
	testing.expect_value(t, w.depth, 0)
	cr_retire(t, &w)
}

@(test)
close_request_from_key_hook :: proc(t: ^testing.T) {
	w: Window
	s := Cr{answer = .Allow}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	h := cr_hooks()
	h.key = cr_key
	testing.expect(t, window_begin(&w, cr_config(&f), h, &s, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, window_enter_init(&w))
	consumed, delivered := window_deliver_key(&w, {})
	testing.expect(t, consumed && delivered)
	testing.expect(t, w.stopped)
	testing.expect_value(t, w.reason, Reason.Native_Closed)
	testing.expect_value(t, w.depth, 0)
	cr_retire(t, &w)
	testing.expect_value(t, s.closes, 1)
}

@(private = "file")
Driven :: struct {
	using cr: Cr,
	f:        ^Fake,
	step:     int,
	turns:    int,
	result:   Result,
}

// Refuse, then allow, from a point where the application would handle its own Command-W.
@(private = "file")
refuse_then_allow :: proc(t: ^testing.T, w: ^Window, s: ^Driven) {
	switch s.step {
	case 0:
		s.answer = .Refuse
		testing.expect(t, !perform_close(w))
		testing.expect(t, !w.stopped)
	case 1:
		s.answer = .Allow
		testing.expect(t, perform_close(w))
	}
	s.step += 1
}

@(private = "file")
Retained_Case :: struct {
	using d: Driven,
	t:       ^testing.T,
}

@(private = "file")
close_request_retained :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	s := Retained_Case{t = t}
	f.user = &s
	f.loop_script = proc(w: ^Window, f: ^Fake) {
		s := (^Retained_Case)(f.user)
		refuse_then_allow(s.t, w, s)
		refuse_then_allow(s.t, w, s)
	}
	hooks := Retained_Hooks {
		live = cr_hooks(),
		disposition = proc(user: rawptr, sequence: u32, committed: bool) {},
		reconcile = proc(user: rawptr, renderer: ^gm.Renderer, snapshot: Gpu_Snapshot) -> bool {return true},
		release = proc(user: rawptr, renderer: ^gm.Renderer) {},
	}
	// `s` starts with its Cr, which is what the live hooks read.
	rep := run_retained(cr_config(&f), hooks, &s, DRAIN_DEADLINE_NS)
	testing.expect_value(t, rep.status, Retirement_Status.Done)
	testing.expect_value(t, rep.result.reason, Reason.Native_Closed)
	testing.expect_value(t, s.asks, 2)
	testing.expect_value(t, s.closes, 1)
}

@(private = "file")
close_request_resident :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	s := Retained_Case{t = t}
	f.user = &s
	f.update_script = proc(w: ^Window, f: ^Fake) {
		s := (^Retained_Case)(f.user)
		refuse_then_allow(s.t, w, s)
	}
	turn := proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
		s := (^Retained_Case)(user)
		act := Resident_Action.Wait
		if s.turns == 0 {
			act = .Open
		}
		s.turns += 1
		if ev.phase == .Ended {
			s.result = ev.result
			act = .Quit
		} else if s.turns > 8 {
			act = .Quit // bound a broken run
		}
		return {action = act, config = {title = "t", width = 100, height = 100}, hooks = cr_hooks(), user = s}
	}
	d: Driver
	rd_init(&d, &f.b, turn, &s)
	rd_run(&d)
	testing.expect_value(t, s.result.reason, Reason.Native_Closed)
	testing.expect_value(t, s.asks, 2)
	testing.expect_value(t, s.closes, 1)
}

@(test)
close_request_retained_and_resident :: proc(t: ^testing.T) {
	close_request_retained(t)
	close_request_resident(t)
}
