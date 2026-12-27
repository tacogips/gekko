#+build darwin
#+test
package main

// The stall decision under injected frame times on the fake backend: no window, no timer.

import "core:testing"
import gm "../../../metal"
import "../../../window"

@(private = "file")
Rig :: struct {
	f:     window.Fake,
	w:     window.Window,
	stall: Stall,
	now:   i64,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig) -> bool {
	window.fake_init(&r.f)
	hooks := window.Hooks{
		init = proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {return true},
		draw = proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {return true},
		close = proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {},
		frame_tick = proc(w: ^window.Window, user: rawptr, t: window.Frame_Tick) -> bool {
			stall_observe(&(^Rig)(user).stall, t)
			return true
		},
	}
	if !window.window_begin(&r.w, {title = "stall", width = 800, height = 600, backend = &r.f.b}, hooks, r, &r.f.b) {
		return testing.expect(t, false, "begin")
	}
	for r.w.acquired != window.SLOTS_ALL && window.window_acquire_next(&r.w) {}
	return testing.expect(t, window.window_enter_init(&r.w) && window.frame_clock_start(&r.w), "start")
}

@(private = "file")
rig_close :: proc(t: ^testing.T, r: ^Rig) {
	window.request_close(&r.w)
	testing.expect(t, window.window_unwind_begin(&r.w) && window.window_cleanup(&r.w))
	window.fake_destroy(&r.f)
}

@(private = "file")
tick :: proc(t: ^testing.T, r: ^Rig, after, interval: i64) {
	r.now += after
	testing.expect(t, window.fake_frame(&r.w, &r.f, r.f.clock_id, r.now, interval))
}

@(private = "file")
STALL_US :: i64(500_000)

// The stall counts whatever the refresh rate, also with a second delay, and needs a later tick.
@(test)
stall_is_judged_at_every_refresh_rate :: proc(t: ^testing.T) {
	Rate :: struct {interval: i64, missed: int}
	for rate in ([?]Rate{{50_000, 9}, {16_667, 29}, {8_333, 59}}) {
		for extra in ([2]bool{false, true}) {
			r: Rig
			if !rig_open(t, &r) {return}
			tick(t, &r, 1_000, rate.interval)
			tick(t, &r, rate.interval, rate.interval)
			stall_arm(&r.stall)
			tick(t, &r, STALL_US, rate.interval)
			if extra {tick(t, &r, STALL_US, rate.interval)}
			tick(t, &r, rate.interval, rate.interval)
			testing.expectf(t, stall_ok(&r.stall), "interval %d extra %v: %v", rate.interval, extra, r.stall)
			testing.expect_value(t, stall_missed(&r.stall), rate.missed)
			testing.expect_value(t, stall_delta(&r.stall), window.MAX_STEP_US)
			rig_close(t, &r)
		}
	}
}

@(test)
stall_needs_a_gap_and_a_recovery :: proc(t: ^testing.T) {
	for recovery in ([2]bool{false, true}) {
		r: Rig
		if !rig_open(t, &r) {return}
		tick(t, &r, 1_000, 16_667)
		stall_arm(&r.stall)
		if recovery {
			// Ticks arrive, but none of them carries a gap.
			tick(t, &r, 16_667, 16_667)
			tick(t, &r, 16_667, 16_667)
		} else {
			// The gap arrives and then nothing.
			tick(t, &r, STALL_US, 16_667)
		}
		testing.expectf(t, !stall_ok(&r.stall), "recovery %v: %v", recovery, r.stall)
		rig_close(t, &r)
	}
}
