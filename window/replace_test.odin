#+test
package window

import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import gm "../metal"

Replace_Probe :: struct {
	log: [24]int,
	n: int,
	stop: int,
	reject: bool,
	refusal: Replace_Refusal,
	refused, old_close, new_close, draws, pointers, keys, pinches: int,
	buttons: [Mouse_Button]int,
	sequence: u32,
	new_focus: bool,
}

replace_note :: proc(p: ^Replace_Probe, stage: int, w: ^Window = nil) {
	if p.n < len(p.log) {
		p.log[p.n] = stage
		p.n += 1
	}
	if p.stop == stage && w != nil do window_stop(w, .Requested)
}

Replace_User :: struct {
	probe: ^Replace_Probe, // lifetime: test owns it through close or refusal
	w: ^Window, // lifetime: test owns the session through close
	new_content: bool,
}

replace_test_hooks :: proc() -> Hooks {
	return {
		init = proc(w: ^Window, user: rawptr, n: Native, r: ^gm.Renderer) -> bool {
			u := (^Replace_User)(user)
			if u.new_content do replace_note(u.probe, 4, w)
			return true
		},
		resize = proc(w: ^Window, user: rawptr, m: Metrics) {
			u := (^Replace_User)(user)
			if u.new_content do replace_note(u.probe, 5, w)
		},
		draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {
			u := (^Replace_User)(user)
			u.probe.draws += 1
			u.probe.sequence = f.sequence
			if u.new_content do replace_note(u.probe, 7)
			return true
		},
		focus = proc(w: ^Window, user: rawptr, active: bool) {
			u := (^Replace_User)(user)
			if u.new_content {
				u.probe.new_focus = active
				replace_note(u.probe, 6)
			}
		},
		quiesce = proc(user: rawptr, reason: Reason) {
			u := (^Replace_User)(user)
			if reason == .Replaced do replace_note(u.probe, 2, u.w)
		},
		close = proc(w: ^Window, user: rawptr, n: Native, reason: Reason) {
			u := (^Replace_User)(user)
			if u.new_content {u.probe.new_close += 1} else {u.probe.old_close += 1}
			if reason == .Replaced do replace_note(u.probe, 3, w)
		},
		pointer = proc(w: ^Window, user: rawptr, e: Pointer) {(^Replace_User)(user).probe.pointers += 1},
		button = proc(w: ^Window, user: rawptr, e: Button_Event) {
			(^Replace_User)(user).probe.buttons[e.button] += 1
		},
		pinch = proc(w: ^Window, user: rawptr, e: Pinch) {(^Replace_User)(user).probe.pinches += 1},
		key = proc(w: ^Window, user: rawptr, e: Key) -> bool {
			(^Replace_User)(user).probe.keys += 1
			return false
		},
	}
}

replace_test_request :: proc(u: ^Replace_User) -> Replacement {
	return {
		hooks = replace_test_hooks(), user = u,
		prepare = proc(w: ^Window, user: rawptr, r: ^gm.Renderer) -> bool {
			p := (^Replace_User)(user).probe
			replace_note(p, 1, w)
			return !p.reject
		},
		refused = proc(w: ^Window, user: rawptr, why: Replace_Refusal) {
			p := (^Replace_User)(user).probe
			p.refused += 1
			p.refusal = why
		},
	}
}

@(test)
replace_order :: proc(t: ^testing.T) {
	w: Window
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p: Replace_Probe
	old, next := Replace_User{&p, &w, false}, Replace_User{&p, &w, true}
	if !testing.expect(t, side_test_start(&w, &f, replace_test_hooks(), &old)) do return
	defer side_test_end(&w)
	f.complete_on_commit = 0
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, replace_content(&w, replace_test_request(&next)), Replace_Error.None)
	window_request_display(&w)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
	window_health_tick(&w)
	testing.expect(t, p.n == 0 && replace_pending(&w), "replacement waits for outstanding work")
	fake_complete(&w, true)
	f.complete_on_commit = 1
	window_health_tick(&w)
	testing.expect_value(t, p.n, 7)
	testing.expect(t, p.log[0] == 1 && p.log[1] == 2 && p.log[2] == 3 &&
		p.log[3] == 4 && p.log[4] == 5 && p.log[5] == 6 && p.log[6] == 7)
	testing.expect(t, p.new_focus && p.refused == 0 && p.old_close == 1)
	testing.expect_value(t, p.sequence, u32(2))
}

@(test)
replace_refused_keeps_old :: proc(t: ^testing.T) {
	for wanted in Replace_Refusal {
		w: Window
		f: Fake
		fake_init(&f)
		p: Replace_Probe
		old, next := Replace_User{&p, &w, false}, Replace_User{&p, &w, true}
		if !testing.expect(t, side_test_start(&w, &f, replace_test_hooks(), &old)) {
			fake_destroy(&f)
			return
		}
		r := replace_test_request(&next)
		switch wanted {
		case .Rejected:
			p.reject = true
		case .Timed_Out:
			f.modal = true
		case .Stopped:
			p.stop = 1
		case .View:
			r.installer = proc(cls: NS.Class) -> bool {return true}
			f.fail_tracking = true
		case .Close_Hook:
			r.hooks.close_request = proc(w: ^Window, user: rawptr, q: Close_Request) -> Close_Answer {return .Refuse}
			f.foreign_delegate = true
		}
		metrics, focus := w.metrics, w.native_state.focus
		testing.expect_value(t, replace_content(&w, r), Replace_Error.None)
		if wanted == .Timed_Out do w.replace.since = time.tick_add(time.tick_now(), -time.Duration(DRAIN_DEADLINE_NS + 1))
		window_health_tick(&w)
		testing.expect_value(t, p.refused, 1)
		testing.expect_value(t, p.refusal, wanted)
		testing.expect(t, w.user == rawptr(&old) && !replace_pending(&w) && p.new_close == 0)
		testing.expect(t, p.old_close == 0, "refusal precedes old close")
		testing.expect_value(t, w.metrics, metrics)
		testing.expect_value(t, w.native_state.focus, focus)
		if wanted != .Stopped {
			testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
			testing.expect_value(t, p.draws, 1)
		}
		side_test_end(&w)
		testing.expect_value(t, p.old_close, 1)
		fake_destroy(&f)
	}
}

@(test)
replace_stop_points :: proc(t: ^testing.T) {
	for stage in 1 ..= 5 {
		w: Window
		f: Fake
		fake_init(&f)
		p := Replace_Probe{stop = stage}
		old, next := Replace_User{&p, &w, false}, Replace_User{&p, &w, true}
		if !testing.expect(t, side_test_start(&w, &f, replace_test_hooks(), &old)) {
			fake_destroy(&f)
			return
		}
		testing.expect_value(t, replace_content(&w, replace_test_request(&next)), Replace_Error.None)
		window_health_tick(&w)
		testing.expect(t, w.stopped)
		testing.expect_value(t, p.refused, 1 if stage <= 3 else 0)
		if stage <= 3 do testing.expect_value(t, p.refusal, Replace_Refusal.Stopped)
		side_test_end(&w)
		testing.expect_value(t, p.old_close, 1)
		testing.expect_value(t, p.new_close, 1 if stage >= 4 else 0)
		fake_destroy(&f)
	}
}

@(test)
replace_held_input :: proc(t: ^testing.T) {
	w: Window
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	a, b: Replace_Probe
	old, next := Replace_User{&a, &w, false}, Replace_User{&b, &w, true}
	if !testing.expect(t, side_test_start(&w, &f, replace_test_hooks(), &old)) do return
	defer side_test_end(&w)
	window_deliver_pointer(&w, {kind = .Down})
	testing.expect(t, set_cursor(&w, Cursor.Text))
	testing.expect_value(t, current_cursor(&w), Cursor.Text)
	for button in Mouse_Button do window_deliver_button(&w, {button, {kind = .Down}})
	window_deliver_key(&w, {kind = .Down, key_code = 9})
	testing.expect(t, window_deliver_pinch(&w, {phase = .Began}))
	testing.expect_value(t, a.pinches, 1)
	testing.expect_value(t, replace_content(&w, replace_test_request(&next)), Replace_Error.None)
	window_health_tick(&w)
	testing.expect_value(t, current_cursor(&w), Cursor.Arrow)
	window_deliver_pointer(&w, {kind = .Drag})
	window_deliver_pointer(&w, {kind = .Up})
	for button in Mouse_Button {
		window_deliver_button(&w, {button, {kind = .Drag}})
		window_deliver_button(&w, {button, {kind = .Up}})
	}
	window_deliver_key(&w, {kind = .Down, key_code = 9, is_repeat = true})
	window_deliver_key(&w, {kind = .Up, key_code = 9})
	testing.expect(t, b.pointers == 0 && b.keys == 0, "held input ignored by replacement")
	testing.expect_value(t, b.buttons, [Mouse_Button]int{})
	for phase in ([?]Pinch_Phase{.Changed, .Ended, .Cancelled}) {
		window_deliver_pinch(&w, {phase = phase})
	}
	testing.expect(t, b.pinches == 0, "held pinch ignored by replacement")
	for phase in ([?]Pinch_Phase{.None, .Began, .Changed, .Ended}) {
		testing.expect(t, window_deliver_pinch(&w, {phase = phase}))
	}
	testing.expect(t, !window_deliver_pinch(&w, {phase = .Changed}))
	testing.expect_value(t, b.pinches, 4)
	window_deliver_button(&w, {.Secondary, {kind = .Down}})
	window_deliver_button(&w, {.Middle, {kind = .Drag}})
	window_deliver_button(&w, {.Secondary, {kind = .Up}})
	window_deliver_button(&w, {.Middle, {kind = .Down}})
	window_deliver_button(&w, {.Middle, {kind = .Up}})
	testing.expect_value(t, b.buttons, [Mouse_Button]int{.Secondary = 2, .Middle = 2})
	testing.expect_value(t, current_cursor(&w), Cursor.Arrow)
	window_deliver_pointer(&w, {kind = .Down})
	window_deliver_pointer(&w, {kind = .Up})
	window_deliver_key(&w, {kind = .Down, key_code = 9})
	window_deliver_key(&w, {kind = .Up, key_code = 9})
	testing.expect(t, b.pointers == 2 && b.keys == 2 && a.pointers == 1 && a.keys == 1)
}

@(test)
replace_twice_and_side :: proc(t: ^testing.T) {
	w: Window
	f, sf: Fake
	fake_init(&f)
	fake_init(&sf)
	defer fake_destroy(&f)
	defer fake_destroy(&sf)
	a, b, c: Replace_Probe
	old, next := Replace_User{&a, &w, false}, Replace_User{&b, &w, true}
	if !testing.expect(t, side_test_start(&w, &f, replace_test_hooks(), &old)) do return
	defer side_test_end(&w)
	sp: Side_Probe
	p, err, _ := side_open(&w, side_test_config(&sf), side_probe_hooks(), &sp)
	if !testing.expect_value(t, err, Side_Error.None) do return
	testing.expect_value(t, replace_content(&w, replace_test_request(&next)), Replace_Error.None)
	testing.expect_value(t, replace_content(&w, replace_test_request(&old)), Replace_Error.Busy)
	window_health_tick(&w)
	testing.expect(t, w.user == rawptr(&next) && side_of(&w) == p)
	testing.expect_value(t, replace_content(&w, replace_test_request(&old)), Replace_Error.None)
	window_health_tick(&w)
	testing.expect(t, w.user == rawptr(&old) && side_of(&w) == p && sp.closes == 0 && sp.draws == 0)
	w.side.config.closed = nil // the replacement uses a different user type
	side_next := Replace_User{&c, p, true}
	testing.expect_value(t, replace_content(p, replace_test_request(&side_next)), Replace_Error.None)
	window_health_tick(p)
	testing.expect(t, p.user == rawptr(&side_next) && sp.closes == 1 && side_of(&w) == p)
}
