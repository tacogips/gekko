#+test
package window

import "core:mem"
import "core:testing"
import gm "../metal"

Side_Probe :: struct {
	draws, closes, ended, presses, moves, finished: int,
	resize: Metrics,
	focus: bool,
	entry: Side_Entry,
	reject, consume: bool,
	widths: [3]f64,
	result: Result,
	order: ^Side_Order, // lifetime: owned by the test through both close hooks
}

Side_Order :: struct {
	calls: [5]int,
	n: int,
}

side_record :: proc(p: ^Side_Probe, event: int) {
	if o := p.order; o != nil && o.n < len(o.calls) {
		o.calls[o.n] = event
		o.n += 1
	}
}

side_probe_hooks :: proc() -> Hooks {
	return {
		init = proc(w: ^Window, user: rawptr, n: Native, r: ^gm.Renderer) -> bool {return true},
		draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {
			p := (^Side_Probe)(user)
			p.draws += 1
			return !p.reject
		},
		resize = proc(w: ^Window, user: rawptr, m: Metrics) { (^Side_Probe)(user).resize = m },
		key = proc(w: ^Window, user: rawptr, e: Key) -> bool {
			p := (^Side_Probe)(user)
			p.presses += 1
			return p.consume
		},
		focus = proc(w: ^Window, user: rawptr, active: bool) {
			p := (^Side_Probe)(user)
			p.focus, p.entry = active, side_entry(w)
		},
		quiesce = proc(user: rawptr, reason: Reason) {
			p := (^Side_Probe)(user)
			side_record(p, 4 if p.focus else 1)
		},
		close = proc(w: ^Window, user: rawptr, n: Native, reason: Reason) {
			p := (^Side_Probe)(user)
			p.closes += 1
			side_record(p, 5 if p.focus else 2)
		},
	}
}

side_test_start :: proc(w: ^Window, f: ^Fake, h: Hooks, user: rawptr) -> bool {
	f.metrics = {width = 1000, height = 700, scale = 2, pixel_w = 2000, pixel_h = 1400}
	f.complete_on_commit = 1
	if !window_begin(w, {width = 1000, height = 700}, h, user, &f.b) do return false
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

side_test_config :: proc(f: ^Fake) -> Side_Config {
	f.complete_on_commit = 1
	return {
		width = 320, min_width = 240, content_min = 400, divider = 6, backend = &f.b,
		moved = proc(w: ^Window, user: rawptr, width: f64, done: bool) {
			p := (^Side_Probe)(user)
			if p.moves < len(p.widths) do p.widths[p.moves] = width
			p.moves += 1
			if done do p.finished += 1
		},
		closed = proc(user: rawptr, r: Result) {
			p := (^Side_Probe)(user)
			p.result = r
			p.ended += 1
			side_record(p, 3)
		},
	}
}

side_test_end :: proc(w: ^Window) {
	window_stop(w, .Requested)
	window_replace_end(w)
	window_side_end(w)
	window_unwind_begin(w)
	window_cleanup(w)
}

@(test)
side_layout_table :: proc(t: ^testing.T) {
	c := Side_Config{width = 320, min_width = 240, content_min = 400, divider = 6}
	right := side_layout(1000, 700, c)
	testing.expect_value(t, right, Side_Layout{{0, 0, 674, 700}, {674, 0, 6, 700}, {680, 0, 320, 700}, true})
	c.edge = .Left
	testing.expect_value(t, side_layout(1000, 700, c), Side_Layout{{326, 0, 674, 700}, {320, 0, 6, 700}, {0, 0, 320, 700}, true})
	c.edge = .Right
	for row in ([3][2]f64{{700, 294}, {600, 240}, {400, 197}}) {
		testing.expect(t, side_layout(row[0], 700, c).side.w == row[1], "narrow layout")
	}
	c.overlay = true
	testing.expect_value(t, side_layout(500, 700, c), Side_Layout{{0, 0, 500, 700}, {174, 0, 6, 700}, {180, 0, 320, 700}, true})
	testing.expect(t, !side_layout(7, 700, c).fits)
	c.overlay = false
	testing.expect_value(t, side_layout(1000, 700, c), right)
}

@(test)
side_drag :: proc(t: ^testing.T) {
	w: Window
	hf, sf: Fake
	fake_init(&hf)
	fake_init(&sf)
	defer fake_destroy(&hf)
	defer fake_destroy(&sf)
	hp, sp: Side_Probe
	if !testing.expect(t, side_test_start(&w, &hf, side_probe_hooks(), &hp)) do return
	defer side_test_end(&w)
	_, err, _ := side_open(&w, side_test_config(&sf), side_probe_hooks(), &sp)
	if !testing.expect_value(t, err, Side_Error.None) do return
	side_drag_event(&w, .Down, 677)
	side_drag_event(&w, .Drag, 577)
	side_drag_event(&w, .Drag, 300)
	testing.expect_value(t, sp.finished, 0)
	side_drag_event(&w, .Up, 990)
	side_drag_event(&w, .Up, 980)
	testing.expect_value(t, sp.widths, [3]f64{420, 594, 240})
	testing.expect_value(t, sp.moves, 3)
	testing.expect_value(t, sp.finished, 1)
}

@(test)
side_session :: proc(t: ^testing.T) {
	w: Window
	hf, sf: Fake
	fake_init(&hf)
	fake_init(&sf)
	defer fake_destroy(&hf)
	defer fake_destroy(&sf)
	hp, sp: Side_Probe
	if !testing.expect(t, side_test_start(&w, &hf, side_probe_hooks(), &hp)) do return
	defer side_test_end(&w)
	p, err, _ := side_open(&w, side_test_config(&sf), side_probe_hooks(), &sp)
	if !testing.expect_value(t, err, Side_Error.None) do return
	testing.expect(t, side_of(p) == p)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, window_frame_cycle(p), Frame_Outcome.Submitted)
	testing.expect_value(t, hp.draws, 1)
	testing.expect_value(t, sp.draws, 1)
	testing.expect_value(t, hp.resize.width, 674.0)
	testing.expect_value(t, sp.resize.width, 320.0)
	testing.expect_value(t, window_result(&w).gpu.submitted, u32(1))
	testing.expect_value(t, window_result(p).gpu.submitted, u32(1))
	sp.reject = true
	window_request_display(p)
	testing.expect_value(t, window_frame_cycle(p), Frame_Outcome.Failed)
	window_health_tick(&w)
	window_health_tick(&w)
	testing.expect(t, deliverable(&w) && side_of(&w) == nil)
	testing.expect_value(t, sp.closes, 1)
	testing.expect_value(t, sp.ended, 1)
	testing.expect_value(t, sp.result.failure, Failure.Draw_Rejected)
}

@(test)
side_ends_first :: proc(t: ^testing.T) {
	w: Window
	hf, sf: Fake
	fake_init(&hf)
	fake_init(&sf)
	defer fake_destroy(&hf)
	defer fake_destroy(&sf)
	o: Side_Order
	hp := Side_Probe{order = &o, focus = true}
	sp := Side_Probe{order = &o}
	if !testing.expect(t, side_test_start(&w, &hf, side_probe_hooks(), &hp)) do return
	p, err, _ := side_open(&w, side_test_config(&sf), side_probe_hooks(), &sp)
	if !testing.expect_value(t, err, Side_Error.None) {
		side_test_end(&w)
		return
	}
	sf.complete_on_commit = 0
	testing.expect_value(t, window_frame_cycle(p), Frame_Outcome.Submitted)
	hf.loop_script = proc(w: ^Window, f: ^Fake) {
		p := side_of(w)
		window_stop(w, .Requested)
		window_health_tick(w)
		fake_complete(p, true)
	}
	// The sessions already started above. Exercise the production run's loop and teardown.
	window_run_session(&w)
	testing.expect(t, o.calls == [5]int{1, 2, 3, 4, 5}, "side closes before content")
	if side_of(&w) != nil do window_side_end(&w) // reclaim test storage even under the mutation
}

@(test)
side_keyboard :: proc(t: ^testing.T) {
	w: Window
	hf, sf: Fake
	fake_init(&hf)
	fake_init(&sf)
	defer fake_destroy(&hf)
	defer fake_destroy(&sf)
	hp, sp: Side_Probe
	if !testing.expect(t, side_test_start(&w, &hf, side_probe_hooks(), &hp)) do return
	defer side_test_end(&w)
	p, err, _ := side_open(&w, side_test_config(&sf), side_probe_hooks(), &sp)
	if !testing.expect_value(t, err, Side_Error.None) do return
	used, _ := window_deliver_key(&w, {kind = .Down, key_code = 48})
	testing.expect(t, used && sp.focus && sp.entry == .Forward)
	used, _ = window_deliver_key(p, {kind = .Down, key_code = 48, modifiers = {.Shift}})
	testing.expect(t, used && hp.focus && hp.entry == .Backward)
	hp.consume = true
	used, _ = window_deliver_key(&w, {kind = .Down, key_code = 48})
	testing.expect(t, used && hp.focus && !sp.focus)
	hp.consume = false
	testing.expect(t, side_focus(&w, .Side))
	testing.expect(t, side_show(p, false))
	used, _ = window_deliver_key(&w, {kind = .Down, key_code = 48})
	testing.expect(t, !used && hp.focus && !sp.focus)
}

@(test)
side_refusals :: proc(t: ^testing.T) {
	w: Window
	hf, sf: Fake
	fake_init(&hf)
	fake_init(&sf)
	defer fake_destroy(&hf)
	defer fake_destroy(&sf)
	hp, sp: Side_Probe
	h := side_probe_hooks()
	c := side_test_config(&sf)
	_, err, _ := side_open(&w, c, h, &sp)
	testing.expect_value(t, err, Side_Error.Not_Live if side_native_main() else Side_Error.Not_Main_Thread)
	if !testing.expect(t, side_test_start(&w, &hf, h, &hp)) do return
	defer side_test_end(&w)
	w.resident = true
	_, err, _ = side_open(&w, c, h, &sp)
	testing.expect_value(t, err, Side_Error.Unsupported)
	w.resident = false
	w.in_resize = true
	_, err, _ = side_open(&w, c, h, &sp)
	testing.expect_value(t, err, Side_Error.Busy)
	w.in_resize = false
	_, err, _ = side_open(&w, {width = -1}, h, &sp)
	testing.expect_value(t, err, Side_Error.Bad_Config)
	allocator := context.allocator
	context.allocator = mem.nil_allocator()
	_, err, _ = side_open(&w, c, h, &sp)
	context.allocator = allocator
	testing.expect_value(t, err, Side_Error.Failed)
	sf.fail_acquire = true
	for slot in Slot {
		sf.fail_slot = slot
		_, err, _ = side_open(&w, c, h, &sp)
		testing.expect_value(t, err, Side_Error.Failed)
		testing.expect(t, side_of(&w) == nil && deliverable(&w))
	}
	sf.fail_acquire = false
	_, err, _ = side_open(&w, c, h, &sp)
	testing.expect_value(t, err, Side_Error.None)
	_, err, _ = side_open(&w, c, h, &sp)
	testing.expect_value(t, err, Side_Error.Already_Open)
	testing.expect_value(t, hp.closes, 0)
}
