#+test
#+private
package window

import "core:testing"
import gm "../metal"

Full_Screen_Probe :: struct {
	heard: [8]Full_Screen_Change,
	n: int,
	init_answer, nested_answer: Full_Screen_Answer,
	init_state, close_state: Full_Screen,
	close_count: int,
	in_hook: proc(w: ^Window, p: ^Full_Screen_Probe),
}

full_screen_test_hooks :: proc() -> Hooks {
	return {
		init = proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
			// lifetime: the test keeps its probe through cleanup.
			p := (^Full_Screen_Probe)(user)
			p.init_state = full_screen(w)
			p.init_answer = request_full_screen(w, .Enter)
			return true
		},
		draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {return true},
		close = proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
			// lifetime: the test keeps its probe through cleanup.
			p := (^Full_Screen_Probe)(user)
			p.close_state = full_screen(w)
			p.close_count += 1
		},
		full_screen = proc(w: ^Window, user: rawptr, change: Full_Screen_Change) {
			// lifetime: the test keeps its probe through cleanup.
			p := (^Full_Screen_Probe)(user)
			if p.n < len(p.heard) do p.heard[p.n] = change
			p.n += 1
			if p.in_hook != nil do p.in_hook(w, p)
		},
	}
}

full_screen_start :: proc(w: ^Window, f: ^Fake, p: ^Full_Screen_Probe, h: Hooks, cfg := Config{}) -> bool {
	c := cfg
	c.width, c.height = 1000, 700
	if !window_begin(w, c, h, p, &f.b) do return false
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

full_screen_set_state :: proc(w: ^Window, state: Full_Screen) {
	switch state {
	case .No: window_full_screen_event(w, .Did_Leave)
	case .Entering: window_full_screen_event(w, .Will_Enter)
	case .Yes: window_full_screen_event(w, .Did_Enter)
	case .Leaving: window_full_screen_event(w, .Will_Leave)
	}
}

@(test)
full_screen_answers :: proc(t: ^testing.T) {
	answers := [Full_Screen][Full_Screen_Request]Full_Screen_Answer{
		.No = {.Enter = .Accepted, .Leave = .Already, .Toggle = .Accepted},
		.Entering = {.Enter = .Busy, .Leave = .Busy, .Toggle = .Busy},
		.Yes = {.Enter = .Already, .Leave = .Accepted, .Toggle = .Accepted},
		.Leaving = {.Enter = .Busy, .Leave = .Busy, .Toggle = .Busy},
	}
	for state in Full_Screen {
		for want in Full_Screen_Request {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			w: Window
			p: Full_Screen_Probe
			if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
			defer side_test_end(&w)
			full_screen_set_state(&w, state)
			testing.expect_value(t, full_screen(&w), state)
			testing.expect(t, request_full_screen(&w, want) == answers[state][want], "request follows the state table")
			if answers[state][want] == .Accepted {
				for again in Full_Screen_Request {
					testing.expect_value(t, request_full_screen(&w, again), Full_Screen_Answer.Busy)
				}
			}
			testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
		}
	}
}

@(test)
full_screen_unavailable :: proc(t: ^testing.T) {
	testing.expect_value(t, request_full_screen(nil, .Enter), Full_Screen_Answer.Unavailable)
	for c, i in ([?]Config{{}, {unattended = true}, {nonactivating = true}, {utility_panel = true}, {}}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.full_screen_facts.can = i != 0
		h := full_screen_test_hooks()
		if i == 4 {
			f.b.full_screen, f.b.toggle_full_screen, h.full_screen = nil, nil, nil
		}
		w: Window
		p: Full_Screen_Probe
		if !testing.expect(t, full_screen_start(&w, &f, &p, h, c)) do return
		testing.expect_value(t, p.init_answer, Full_Screen_Answer.Unavailable)
		testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Unavailable)
		request_close(&w)
		testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Unavailable)
		testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
		testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Unavailable)
		testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
	}
}

@(test)
full_screen_journey :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	p: Full_Screen_Probe
	if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
	defer side_test_end(&w)
	testing.expect_value(t, request_full_screen(&w, .Toggle), Full_Screen_Answer.Accepted)
	testing.expect_value(t, full_screen(&w), Full_Screen.No)
	window_health_tick(&w)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 1)
	window_full_screen_event(&w, .Will_Enter)
	window_full_screen_event(&w, .Did_Enter)
	f.full_screen_facts = {full = true, can = false}
	testing.expect_value(t, request_full_screen(&w, .Leave), Full_Screen_Answer.Accepted)
	window_health_tick(&w)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 2)
	window_full_screen_event(&w, .Will_Leave)
	window_full_screen_event(&w, .Did_Leave)
	for e in ([?]Full_Screen_Event{.Will_Enter, .Did_Enter, .Will_Leave, .Did_Leave}) {
		window_full_screen_event(&w, e)
	}
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 2)
	testing.expect_value(t, p.n, 8)
	testing.expect_value(t, p.heard, [8]Full_Screen_Change{
		{.Entering, false}, {.Yes, false}, {.Leaving, false}, {.No, false},
		{.Entering, false}, {.Yes, false}, {.Leaving, false}, {.No, false},
	})
}

@(test)
full_screen_failures :: proc(t: ^testing.T) {
	for leave in ([2]bool{false, true}) {
		for will in ([2]bool{false, true}) {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			w: Window
			p: Full_Screen_Probe
			if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
			defer side_test_end(&w)
			if leave do window_full_screen_event(&w, .Did_Enter)
			f.full_screen_facts.full = leave
			testing.expect_value(t, request_full_screen(&w, .Toggle), Full_Screen_Answer.Accepted)
			window_health_tick(&w)
			if will do window_full_screen_event(&w, .Will_Leave if leave else .Will_Enter)
			before := p.n
			event: Full_Screen_Event = .Leave_Failed if leave else .Enter_Failed
			window_full_screen_event(&w, event)
			window_full_screen_event(&w, event) // a duplicate cannot report another failure
			testing.expect_value(t, p.n, before + 1)
			testing.expect_value(t, p.heard[before], Full_Screen_Change{.Yes if leave else .No, true})
			testing.expect_value(t, w.full.ask, Full_Screen_Ask.None)
			testing.expect_value(t, request_full_screen(&w, .Toggle), Full_Screen_Answer.Accepted)
		}
	}
	for i in 0..<3 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		w: Window
		p: Full_Screen_Probe
		if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
		defer side_test_end(&w)
		testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Accepted)
		switch i {
		case 0: f.full_screen_facts.can = false
		case 1: f.full_screen_facts.full = true
		case 2: window_full_screen_event(&w, .Will_Leave)
		}
		window_health_tick(&w)
		testing.expect(t, f.counts[.Toggle_Full_Screen] == 0, "refused request never toggles")
		testing.expect_value(t, p.n, 1)
		testing.expect(t, p.heard[0] == Full_Screen_Change{.Leaving if i == 2 else .No, true},
			"refused or contradictory request reports failure")
		testing.expect_value(t, w.full.ask, Full_Screen_Ask.None)
		if i == 2 do window_full_screen_event(&w, .Did_Leave)
		f.full_screen_facts = {can = true}
		testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Accepted)
	}
}

@(test)
full_screen_silent :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	p: Full_Screen_Probe
	if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
	defer side_test_end(&w)
	testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Accepted)
	window_health_tick(&w)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 1)
	for _ in 0..<29 {
		window_health_tick(&w)
		testing.expect_value(t, p.n, 0)
	}
	window_health_tick(&w)
	testing.expect(t, p.n == 1 && p.heard[0] == Full_Screen_Change{.No, true}, "thirtieth tick reports failure")
	window_full_screen_event(&w, .Will_Enter)
	testing.expect(t, p.n == 2 && p.heard[1] == Full_Screen_Change{.Entering, false})
}

@(test)
full_screen_nested :: proc(t: ^testing.T) {
	for source in 0..<3 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.complete_on_commit = 1
		w: Window
		p: Full_Screen_Probe
		h := full_screen_test_hooks()
		ask :: proc(w: ^Window, p: ^Full_Screen_Probe) {
			p.nested_answer = request_full_screen(w, .Toggle)
			window_health_tick(w)
		}
		switch source {
		case 0: h.key = proc(w: ^Window, user: rawptr, k: Key) -> bool {ask(w, (^Full_Screen_Probe)(user)); return true}
		case 1: h.draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {ask(w, (^Full_Screen_Probe)(user)); return true}
		case 2:
			p.in_hook = ask
			f.full_screen_facts.full = true
		}
		if !testing.expect(t, full_screen_start(&w, &f, &p, h)) do return
		defer side_test_end(&w)
		switch source {
		case 0: window_deliver_key(&w, {kind = .Down})
		case 1: testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
		case 2: window_full_screen_event(&w, .Did_Enter)
		}
		testing.expect_value(t, p.nested_answer, Full_Screen_Answer.Accepted)
		testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
		w.replace.text_dispatch = true
		window_health_tick(&w)
		w.replace.text_dispatch = false
		testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
		window_health_tick(&w)
		testing.expect_value(t, f.counts[.Toggle_Full_Screen], 1)
	}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	p: Full_Screen_Probe
	h := full_screen_test_hooks()
	h.key = proc(w: ^Window, user: rawptr, k: Key) -> bool {
		window_full_screen_event(w, .Will_Enter)
		window_full_screen_event(w, .Enter_Failed)
		return true
	}
	if !testing.expect(t, full_screen_start(&w, &f, &p, h)) do return
	defer side_test_end(&w)
	window_deliver_key(&w, {kind = .Down})
	testing.expect_value(t, p.n, 0)
	window_health_tick(&w)
	testing.expect(t, p.n == 1 && p.heard[0] == Full_Screen_Change{.No, true})
}

@(test)
full_screen_stop :: proc(t: ^testing.T) {
	for scenario in 0..<7 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		w: Window
		p: Full_Screen_Probe
		if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
		if scenario < 4 {
			full_screen_set_state(&w, Full_Screen(scenario))
		} else {
			testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Accepted)
			if scenario == 6 {
				f.toggle_script = proc(w: ^Window, f: ^Fake) {window_full_screen_event(w, .Will_Enter)}
				p.in_hook = proc(w: ^Window, p: ^Full_Screen_Probe) {request_close(w)}
			}
			if scenario >= 5 do window_health_tick(&w)
		}
		if scenario == 6 do testing.expect(t, w.stopped && w.depth == 0 && p.n == 1)
		last := full_screen(&w)
		before, toggles := p.n, f.counts[.Toggle_Full_Screen]
		request_close(&w)
		testing.expect(t, w.full.ask == .None && !w.full.sent && w.full.ticks == 0,
			"stop clears the open request")
		for e in Full_Screen_Event do window_full_screen_event(&w, e)
		window_health_tick(&w)
		testing.expect_value(t, p.n, before)
		testing.expect_value(t, f.counts[.Toggle_Full_Screen], toggles)
		testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
		testing.expect(t, p.close_count == 1 && p.close_state == last)
		testing.expect_value(t, full_screen(&w), Full_Screen.No)
	}
}

@(test)
full_screen_side_and_content :: proc(t: ^testing.T) {
	f, pane_fake: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	fake_init(&pane_fake)
	defer fake_destroy(&pane_fake)
	f.complete_on_commit = 1
	w: Window
	old, next: Full_Screen_Probe
	h := full_screen_test_hooks()
	if !testing.expect(t, full_screen_start(&w, &f, &old, h)) do return
	defer side_test_end(&w)
	cfg := Side_Config{width = 320, min_width = 240, content_min = 400, divider = 6, backend = &pane_fake.b}
	_, bad, _ := side_open(&w, cfg, h, nil)
	testing.expect_value(t, bad, Side_Error.Bad_Config)
	ph := h
	ph.full_screen = nil
	ph.key = proc(pane: ^Window, user: rawptr, k: Key) -> bool {
		window_health_tick(side_host(pane))
		return true
	}
	pane_probe: Full_Screen_Probe
	pane, side_err, _ := side_open(&w, cfg, ph, &pane_probe)
	if !testing.expect(t, side_err == .None && pane != nil) do return
	refused :: proc(w: ^Window, user: rawptr, reason: Replace_Refusal) {}
	testing.expect_value(t, replace_content(pane, {hooks = h, refused = refused}), Replace_Error.Bad_Hooks)
	window_full_screen_event(&w, .Did_Enter)
	testing.expect_value(t, full_screen(pane), Full_Screen.Yes)
	// The old content has an undelivered failure. The new leave request survives.
	if !testing.expect(t, dispatch_begin(&w)) do return
	window_full_screen_event(&w, .Will_Leave)
	window_full_screen_event(&w, .Leave_Failed)
	dispatch_end(&w)
	f.full_screen_facts.full = true
	testing.expect_value(t, request_full_screen(pane, .Leave), Full_Screen_Answer.Accepted)
	testing.expect(t, w.full.failed)
	// The pane's key hook runs a health tick while its dispatch is still active.
	_, delivered := window_deliver_key(pane, {kind = .Down})
	testing.expect(t, delivered)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
	testing.expect_value(t, replace_content(&w, {hooks = h, user = &next, refused = refused}), Replace_Error.None)
	window_health_tick(&w)
	testing.expect_value(t, old.n, 1)
	testing.expect_value(t, next.init_state, Full_Screen.Yes)
	testing.expect_value(t, next.n, 0)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 1)
	window_full_screen_event(&w, .Will_Leave)
	window_full_screen_event(&w, .Did_Leave)
	testing.expect(t, next.n == 2 && next.heard[0] == Full_Screen_Change{.Leaving, false} &&
		next.heard[1] == Full_Screen_Change{.No, false})
}

@(test)
full_screen_config :: proc(t: ^testing.T) {
	for unattended in ([2]bool{false, true}) {
		for missing_facts in ([2]bool{false, true}) {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			if missing_facts {f.b.full_screen = nil} else {f.b.toggle_full_screen = nil}
			w: Window
			p: Full_Screen_Probe
			ok := full_screen_start(&w, &f, &p, full_screen_test_hooks(), {unattended = unattended})
			testing.expect_value(t, ok, unattended)
			if ok {
				side_test_end(&w)
			} else {
				testing.expect_value(t, w.failure, Failure.Bad_Config)
			}
		}
	}
}

@(test)
full_screen_unused :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	p: Full_Screen_Probe
	h := full_screen_test_hooks()
	h.full_screen = nil
	if !testing.expect(t, full_screen_start(&w, &f, &p, h)) do return
	defer side_test_end(&w)
	window_full_screen_event(&w, .Did_Enter)
	for _ in 0..<100 do window_health_tick(&w)
	testing.expect_value(t, full_screen(&w), Full_Screen.Yes)
	testing.expect_value(t, f.full_screen_samples, 0)
	testing.expect_value(t, f.counts[.Toggle_Full_Screen], 0)
}
