#+build darwin
#+test
package window

// The teardown ledger of the three ways a window is finalized (ordinary `window_cleanup`, also
// used by the resident driver, the retained rollback and the retained final cleanup): a
// still-open native window is closed once, the acquired prefix is released in reverse order
// with no double release, and the window is left Closed with no pending frame state.

import "core:mem"
import "core:testing"
import gm "../metal"

@(private = "file")
SLOT_ORDER := [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer}

// The native close and release entries of a ledger must be exactly those of a session that
// acquired the first `acquired` slots.
@(private = "file")
expect_teardown :: proc(t: ^testing.T, f: ^Fake, acquired: int, label: string) {
	want: [6]Ledger_Entry
	n := 0
	if acquired >= 3 {
		want[n] = {op = .Close_Native}
		n += 1
	}
	for i := acquired - 1; i >= 0; i -= 1 {
		want[n] = {op = .Release, slot = SLOT_ORDER[i]}
		n += 1
	}
	got: [16]Ledger_Entry
	m := 0
	for e in f.ledger {
		if (e.op == .Release || e.op == .Close_Native) && m < len(got) {
			got[m] = e
			m += 1
		}
	}
	testing.expectf(t, m == n, "%s: %d teardown entries, want %d: %v", label, m, n, got[:m])
	for i in 0 ..< min(m, n) {
		same := got[i].op == want[i].op && (got[i].op != .Release || got[i].slot == want[i].slot)
		testing.expectf(t, same, "%s: entry %d is %v, want %v", label, i, got[i], want[i])
	}
}

@(private = "file")
expect_closed :: proc(t: ^testing.T, w: ^Window, label: string) {
	testing.expectf(t, w.phase == .Closed && !w.dirty && !w.deferred_display && w.draw_depth == 0 &&
	                w.frame_deferral == .None && !w.callbacks && w.double_release == 0,
	                "%s: phase %v dirty %v deferred %v depth %d deferral %v callbacks %v doubles %d",
	                label, w.phase, w.dirty, w.deferred_display, w.draw_depth, w.frame_deferral, w.callbacks, w.double_release)
}

@(private = "file")
fin_draw :: proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
	return true
}

@(private = "file")
fin_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	return true
}

@(private = "file")
fin_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	(^int)(user)^ += 1
}

@(private = "file")
fin_close_script :: proc(w: ^Window, f: ^Fake) {
	request_close(w)
}

@(test)
finalize_ordinary_slot_failures :: proc(t: ^testing.T) {
	// i == 5 refuses nothing.
	for i in 0 ..= len(SLOT_ORDER) {
		f: Fake
		fake_init(&f)
		f.loop_script = fin_close_script
		if i < len(SLOT_ORDER) {
			f.fail_acquire = true
			f.fail_slot = SLOT_ORDER[i]
		}
		closes := 0
		w: Window
		if testing.expect(t, window_begin(&w, {title = "f", width = 10, height = 10},
		                  Hooks{init = fin_init, draw = fin_draw, close = fin_close}, &closes, &f.b)) {
			window_run_session(&w)
			expect_teardown(t, &f, i, "ordinary")
			expect_closed(t, &w, "ordinary")
			testing.expect_value(t, closes, 1 if i == len(SLOT_ORDER) else 0)
		}
		fake_destroy(&f)
	}
}

@(private = "file")
Fin_Resident :: struct {
	turns:    int,
	inits:    int,
	closes:   int,
	ended:    int,
	late:     bool, // submit a frame and complete it only while draining
	d:        ^Driver,
}

@(private = "file")
fin_r_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	(^Fin_Resident)(user).inits += 1
	return true
}

@(private = "file")
fin_r_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	(^Fin_Resident)(user).closes += 1
}

@(private = "file")
fin_turn :: proc(ev: Resident_Event, user: rawptr) -> Resident_Request {
	s := (^Fin_Resident)(user)
	s.turns += 1
	req := Resident_Request {
		action = .Wait,
		config = {title = "f", width = 10, height = 10},
		hooks  = Hooks{init = fin_r_init, draw = fin_draw, close = fin_r_close},
		user   = s,
	}
	if ev.phase == .Ended {
		s.ended += 1
		req.action = .Quit
		return req
	}
	switch {
	case s.turns == 1:
		req.action = .Open
	case ev.phase == .Live:
		if s.late {
			window_request_display(&s.d.w)
			window_frame_cycle(&s.d.w)
		}
		req.action = .Close
	case ev.phase == .Draining && s.late:
		fake_complete(&s.d.w, true)
	case s.turns > 50:
		req.action = .Quit
	}
	return req
}

@(test)
finalize_resident_slot_failures :: proc(t: ^testing.T) {
	// i == 5 refuses nothing; the last round also completes a submission late.
	for i in 0 ..= len(SLOT_ORDER) + 1 {
		f: Fake
		fake_init(&f)
		acquired := min(i, len(SLOT_ORDER))
		if i < len(SLOT_ORDER) {
			f.fail_acquire = true
			f.fail_slot = SLOT_ORDER[i]
		}
		s := Fin_Resident{late = i > len(SLOT_ORDER)}
		d: Driver
		s.d = &d // lifetime: d outlives the run that calls the turn
		rd_init(&d, &f.b, fin_turn, &s)
		rd_run(&d)
		expect_teardown(t, &f, acquired, "resident")
		expect_closed(t, &d.w, "resident")
		testing.expect_value(t, s.ended, 1)
		testing.expect_value(t, s.closes, 1 if acquired == len(SLOT_ORDER) else 0)
		if s.late {
			testing.expect_value(t, f.counts[.Frame_Commit], 1)
		}
		fake_destroy(&f)
	}
}

// Copies the retained owner's window as it is freed, the only moment its final state is visible.
@(private = "file")
Owner_Spy :: struct {
	inner: mem.Allocator,
	owner: ^Retained_Owner,
	seen:  Window,
	freed: bool,
}

@(private = "file")
owner_spy_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Owner_Spy)(data)
	if mode == .Free && old != nil && old == rawptr(s.owner) && !s.freed {
		s.seen = s.owner.w
		s.freed = true
	}
	out, err := s.inner.procedure(s.inner.data, mode, size, alignment, old, old_size, loc)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == size_of(Retained_Owner) && err == nil {
		s.owner = (^Retained_Owner)(raw_data(out))
	}
	return out, err
}

@(private = "file")
fin_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {}

@(private = "file")
fin_reconcile :: proc(user: rawptr, renderer: ^gm.Renderer, snap: Gpu_Snapshot) -> bool {
	return true
}

@(private = "file")
fin_release :: proc(user: rawptr, renderer: ^gm.Renderer) {}

@(private = "file")
Fin_Retained :: struct {
	closes: int,
	win:    ^Window,
}

@(private = "file")
fin_t_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	(^Fin_Retained)(user).win = w
	return true
}

@(private = "file")
fin_t_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	(^Fin_Retained)(user).closes += 1
}

@(private = "file")
fin_frame_script :: proc(w: ^Window, f: ^Fake) {
	window_request_display(w)
	window_frame_cycle(w)
	request_close(w)
}

@(test)
finalize_retained_slot_failures :: proc(t: ^testing.T) {
	// i == 5 refuses nothing; the last round leaves a submission to complete after Pending.
	for i in 0 ..= len(SLOT_ORDER) + 1 {
		f: Fake
		fake_init(&f)
		late := i > len(SLOT_ORDER)
		f.loop_script = fin_frame_script if late else fin_close_script
		acquired := min(i, len(SLOT_ORDER))
		if i < len(SLOT_ORDER) {
			f.fail_acquire = true
			f.fail_slot = SLOT_ORDER[i]
		}
		p: Fin_Retained
		spy := Owner_Spy{inner = context.allocator}
		context.allocator = {owner_spy_proc, &spy} // lifetime: spy outlives the owner, freed below
		rep := run_retained(
			{title = "f", width = 10, height = 10, backend = &f.b},
			Retained_Hooks{
				live = Hooks{init = fin_t_init, draw = fin_draw, close = fin_t_close},
				disposition = fin_disposition,
				reconcile = fin_reconcile,
				release = fin_release,
			},
			&p,
			0,
		)
		if late && testing.expect_value(t, rep.status, Retirement_Status.Pending) {
			testing.expect_value(t, f.counts[.Release] + f.counts[.Close_Native], 0)
			fake_complete(p.win, true)
			rep = retirement_progress(rep.owner)
		}
		context.allocator = spy.inner
		testing.expect_value(t, rep.status, Retirement_Status.Done)
		expect_teardown(t, &f, acquired, "retained")
		if testing.expect(t, spy.freed, "the owner was freed") {
			expect_closed(t, &spy.seen, "retained")
		}
		testing.expect_value(t, p.closes, 1 if acquired == len(SLOT_ORDER) else 0)
		fake_destroy(&f)
	}
}
