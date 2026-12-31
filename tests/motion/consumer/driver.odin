#+build darwin
package main

// Scripted runs of the example on a window that never activates the application. Native
// scripting stays in this file. Exit 0 with a final "PASS name" line (or, with one display,
// "SKIP move: one display") only when every check held.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:time"
import "../../../window"
import screen "../../screen_diagnostics"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"

Id :: ^NS.Object

Script :: struct {
	name:          string,
	turn:          int,
	step:          int, // of the frames scenario
	since:         int, // the turn that step began
	failed:        int,
	timer:         ^NS.Timer,
	done:          bool,
	closed:        bool,
	skipped:       bool,
	keep:          bool, // the tick hook asks for the next frame
	ticks:         int,
	mark:          int,
	stop_at:       int, // stop inside this tick
	close_at:      int, // request_close inside this tick
	last:          window.Frame_Tick,
	await_first:   bool,
	first_delta:   i64, // of the first tick after await_first was set
	first_time:    i64,
	held_time:     i64,
	stall:         Stall, // stall.odin
	set_calls:     int,
	set_value:     bool,
	before:        bool,
	started_at:    time.Tick,
	link:          Id,
	link_time:     f64,
}

@(private = "file")
expect :: proc(a: ^App, ok: bool, what: string, args: ..any) {
	if !ok {
		a.script.failed += 1
		fmt.printf("CHECK FAILED %s turn %d: ", a.script.name, a.script.turn)
		fmt.printfln(what, ..args)
	}
}

@(private = "file")
application :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
}

@(private = "file")
native :: proc(a: ^App) -> Id {
	return Id(window.native_window(a.w))
}

@(private = "file")
close_now :: proc(a: ^App) {
	a.script.done = true
	window.request_close(a.w)
}

// Called from the tick hook. True asks for another frame.
script_tick :: proc(a: ^App, t: window.Frame_Tick) -> bool {
	s := &a.script
	if s.name == "" {return false}
	expect(a, !s.closed, "tick after close")
	expect(a, bool(NS.Thread.isMainThreadStatic()), "tick off the main thread")
	expect(a, window.current_visibility(a.w) == .Visible, "tick while %v", window.current_visibility(a.w))
	expect(a, t.time_us >= s.last.time_us || s.ticks == s.mark && t.time_us == 0, "time went back: %d after %d", t.time_us, s.last.time_us)
	s.ticks += 1
	s.last = t
	if s.await_first {
		s.await_first = false
		s.first_delta, s.first_time = t.delta_us, t.time_us
	}
	stall_observe(&s.stall, t)
	if s.ticks == s.stop_at {window.frame_clock_stop(a.w)}
	if s.ticks == s.close_at {
		s.done = true
		window.request_close(a.w)
	}
	return s.keep
}

script_setting :: proc(a: ^App, reduced: bool) {
	a.script.set_calls += 1
	a.script.set_value = reduced
	if a.script.name != "" {
		expect(a, window.reduced_motion(a.w) == reduced, "reduced_motion disagrees with the hook")
	}
}

script_closed :: proc(a: ^App) {
	a.script.closed = true
	a.script.mark = a.script.ticks
}

// ---- frames -------------------------------------------------------------------------

@(private = "file")
start_clock :: proc(a: ^App) {
	expect(a, window.frame_clock_start(a.w), "frame_clock_start refused")
}

// Each wait of the frames scenario ends at the event it waits for, or fails after this many
// turns of 50 ms. No count of ticks per turn is assumed: a loaded machine serves fewer.
@(private = "file")
WAIT_TURNS :: 100

@(private = "file")
advance :: proc(a: ^App) {
	a.script.step += 1
	a.script.since = a.script.turn
}

@(private = "file")
waited :: proc(a: ^App) -> int {
	return a.script.turn - a.script.since
}

// True once `done`. After WAIT_TURNS it fails the scenario and closes the window.
@(private = "file")
reached :: proc(a: ^App, done: bool, what: string, args: ..any) -> bool {
	if done {return true}
	if waited(a) >= WAIT_TURNS {
		expect(a, false, what, ..args)
		fmt.printfln("visibility=%v frame_clock_phase=%v", window.current_visibility(a.w), window.frame_clock_phase(a.w))
		screen.report_cover(window.native_window(a.w), screen.screen_locked())
		close_now(a)
	}
	return false
}

@(private = "file")
frames_turn :: proc(a: ^App) {
	s := &a.script
	switch s.step {
	case 0:
		if !reached(a, window.current_visibility(a.w) == .Visible, "window did not become visible before starting the frame clock") {return}
		s.keep = true
		s.started_at = time.tick_now()
		start_clock(a)
		advance(a)
	case 1:
		if !reached(a, s.ticks >= 3, "only %d ticks", s.ticks) {return}
		wall := i64(time.duration_microseconds(time.tick_since(s.started_at)))
		fmt.printfln("ran: %d ticks, clock %d us, wall %d us", s.ticks, s.last.time_us, wall)
		expect(a, s.last.time_us <= wall + 50_000, "clock %d us against wall %d us", s.last.time_us, wall)
		s.stop_at = s.ticks + 3
		advance(a)
	case 2:
		if !reached(a, window.frame_clock_phase(a.w) == .Stopped, "no stop inside a tick: %d ticks, stop at %d", s.ticks, s.stop_at) {return}
		expect(a, s.ticks == s.stop_at, "ticks after the stop inside a tick: %d, stopped at %d", s.ticks, s.stop_at)
		s.mark = s.ticks
		s.stop_at = 0
		advance(a)
	case 3:
		if waited(a) < 10 {return}
		expect(a, s.ticks == s.mark, "tick while stopped")
		s.last = {}
		start_clock(a)
		advance(a)
	case 4:
		if !reached(a, s.ticks > s.mark, "no tick after the restart") {return}
		window.frame_clock_pause(a.w)
		s.mark, s.held_time = s.ticks, s.last.time_us
		advance(a)
	case 5:
		if waited(a) < 10 {return}
		expect(a, s.ticks == s.mark, "tick while paused")
		s.await_first = true
		start_clock(a)
		advance(a)
	case 6:
		if !reached(a, !s.await_first, "no tick after the pause") {return}
		expect(a, s.first_delta == 0 && s.first_time == s.held_time, "after pause: delta %d, time %d, held %d", s.first_delta, s.first_time, s.held_time)
		stall_arm(&s.stall)
		time.sleep(500 * time.Millisecond)
		advance(a)
	case 7:
		if !reached(a, stall_ok(&s.stall), "after the stall: %v", s.stall) {return}
		fmt.printfln("stall: missed %d, delta %d", stall_missed(&s.stall), stall_delta(&s.stall))
		s.close_at = s.ticks + 2
		advance(a)
	case 8:
		// The tick that closes sets done, so this turn runs only while it has not happened.
		reached(a, false, "request_close inside a tick did not close")
	}
}

// ---- hidden -------------------------------------------------------------------------

@(private = "file")
hold :: proc(a: ^App) {
	a.script.mark, a.script.held_time = a.script.ticks, a.script.last.time_us
}

@(private = "file")
still :: proc(a: ^App, what: string) {
	expect(a, a.script.ticks == a.script.mark, "ticks while %s: %d", what, a.script.ticks - a.script.mark)
	a.script.await_first = true
}

@(private = "file")
resumed :: proc(a: ^App, what: string) {
	s := &a.script
	expect(a, s.ticks > s.mark, "no tick after %s", what)
	expect(a, !s.await_first && s.first_delta == 0 && s.first_time == s.held_time, "after %s: delta %d, time %d, held %d", what, s.first_delta, s.first_time, s.held_time)
}

// Ticks must stop within one turn: the mark is taken at the turn after the action.
@(private = "file")
hidden_turn :: proc(a: ^App) {
	s := &a.script
	nobody: Id
	switch s.turn {
	case 5:
		s.keep = true
		start_clock(a)
	case 15:
		expect(a, s.ticks > 0, "no ticks before hiding")
		intrinsics.objc_send(nil, native(a), "orderOut:", nobody)
	case 16:
		hold(a)
	case 26:
		still(a, "ordered out")
		intrinsics.objc_send(nil, native(a), "orderFrontRegardless")
	case 40:
		resumed(a, "order front")
		intrinsics.objc_send(nil, native(a), "miniaturize:", nobody)
	case 60:
		// The animation into the Dock keeps the window visible for a while.
		hold(a)
	case 70:
		still(a, "miniaturized")
		intrinsics.objc_send(nil, native(a), "deminiaturize:", nobody)
	case 100:
		resumed(a, "deminiaturize")
		close_now(a)
	}
}

// ---- idle ---------------------------------------------------------------------------

@(private = "file")
timestamp :: proc(link: Id) -> f64 {
	return intrinsics.objc_send(f64, link, "timestamp")
}

@(private = "file")
idle_turn :: proc(a: ^App) {
	s := &a.script
	switch s.turn {
	case 5:
		s.keep = true
		start_clock(a)
	case 10:
		s.link = a.w.native_state.clock_link
		expect(a, s.link != nil, "no link while running")
		if s.link == nil {
			close_now(a)
			return
		}
		s.link->retain()
		s.link_time = timestamp(s.link)
	case 14:
		expect(a, timestamp(s.link) > s.link_time, "the running link did not advance")
		window.frame_clock_stop(a.w)
	case 16:
		s.link_time = timestamp(s.link)
	case 18:
		expect(a, timestamp(s.link) == s.link_time, "the link advanced 0.1 s after stop")
	case 24:
		expect(a, timestamp(s.link) == s.link_time, "the link advanced 0.4 s after stop")
		s.link->release()
		close_now(a)
	}
}

// ---- move ---------------------------------------------------------------------------

@(private = "file")
screens :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSScreen")), "screens")
}

@(private = "file")
screen_index :: proc(a: ^App) -> int {
	screen := intrinsics.objc_send(Id, native(a), "screen")
	return int(intrinsics.objc_send(NS.UInteger, screens(), "indexOfObject:", screen))
}

@(private = "file")
move_to :: proc(a: ^App, index: int) {
	target := intrinsics.objc_send(Id, screens(), "objectAtIndex:", NS.UInteger(index))
	f := intrinsics.objc_send(NS.Rect, target, "frame")
	intrinsics.objc_send(nil, native(a), "setFrameOrigin:", NS.Point{f.origin.x + 100, f.origin.y + 100})
	a.script.mark = a.script.ticks
}

@(private = "file")
move_turn :: proc(a: ^App) {
	s := &a.script
	@(static) home: int
	switch s.turn {
	case 5:
		if int(intrinsics.objc_send(NS.UInteger, screens(), "count")) < 2 {
			s.skipped = true
			close_now(a)
			return
		}
		s.keep = true
		start_clock(a)
	case 15:
		home = screen_index(a)
		move_to(a, 0 if home != 0 else 1)
	case 35:
		expect(a, screen_index(a) != home, "the window did not move")
		expect(a, s.ticks - s.mark > 5, "ticks after the move: %d", s.ticks - s.mark)
		move_to(a, home)
	case 55:
		expect(a, screen_index(a) == home, "the window did not move back")
		expect(a, s.ticks - s.mark > 5, "ticks after the move back: %d", s.ticks - s.mark)
		close_now(a)
	}
}

// ---- setting ------------------------------------------------------------------------

// The workspace notification, posted to this process's own center. The system setting is
// never written.
@(private = "file")
post_options_changed :: proc() {
	workspace := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSWorkspace")), "sharedWorkspace")
	center := intrinsics.objc_send(Id, workspace, "notificationCenter")
	intrinsics.objc_send(nil, center, "postNotificationName:object:", NS.AT("NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification"), Id(nil))
}

@(private = "file")
setting_turn :: proc(a: ^App) {
	when window.MOTION_NATIVE_TEST_HOOKS {
		s := &a.script
		switch s.turn {
		case 10:
			s.before = window.reduced_motion(a.w)
			fmt.println("real reduce-motion setting:", s.before)
			expect(a, s.set_calls == 0, "%d calls before any change", s.set_calls)
			window.motion_test_reduced = !s.before
			post_options_changed()
			expect(a, s.set_calls == 1 && s.set_value == !s.before, "after the notification: %d calls", s.set_calls)
			// No notification for the change back: the health tick has to find it.
			window.motion_test_reduced = s.before
		case 16:
			expect(a, s.set_calls == 2 && s.set_value == s.before, "after the health tick: %d calls", s.set_calls)
			close_now(a)
		}
	} else {
		expect(a, false, "setting needs -define:MOTION_NATIVE_TEST_HOOKS=true")
		close_now(a)
	}
}

// ---- driver -------------------------------------------------------------------------

@(private = "file")
turn :: proc "c" (user: rawptr, _: ^NS.Timer) {
	context = runtime.default_context()
	a := (^App)(user)
	if a.script.done {return}
	a.script.turn += 1
	expect(a, !intrinsics.objc_send(bool, application(), "isActive"), "the application is active")
	switch a.script.name {
	case "frames":
		frames_turn(a)
	case "hidden":
		hidden_turn(a)
	case "idle":
		idle_turn(a)
	case "move":
		move_turn(a)
	case "setting":
		setting_turn(a)
	}
}

// Called from the init hook. Without a scenario nothing is scripted.
script_start :: proc(a: ^App) -> bool {
	if a.script.name == "" {return true}
	expect(a, !window.frame_clock_start(a.w), "a start inside init was accepted")
	if a.script.name == "frames" {
		win := window.native_window(a.w)
		if win == nil {return false}
		win->setLevel(AK.FloatingWindowLevel)
	}
	// Away from the origin, where the windows of other checks open.
	intrinsics.objc_send(nil, native(a), "setFrameOrigin:", NS.Point{400, 400})
	block := NS.Block_createGlobalWithParam(a, turn)
	a.script.timer = NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast block)
	return a.script.timer != nil
}

script_finish :: proc(a: ^App, res: window.Result) -> int {
	s := &a.script
	if s.timer != nil {s.timer->invalidate()}
	// Nothing may call into the closed window.
	loop := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSRunLoop")), "currentRunLoop")
	date := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSDate")), "dateWithTimeIntervalSinceNow:", f64(0.3))
	intrinsics.objc_send(nil, loop, "runUntilDate:", date)
	post_options_changed()
	expect(a, window.result_ok(res), "window result %v gpu %v", res.failure, res.gpu)
	expect(a, s.done && s.closed, "the scenario did not run to the end")
	expect(a, s.ticks == s.mark, "%d ticks after close", s.ticks - s.mark)
	if s.failed != 0 {return 1}
	if s.skipped {
		fmt.println("SKIP move: one display")
		return 0
	}
	fmt.printfln("PASS %s", s.name)
	return 0
}
