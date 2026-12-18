#+build darwin
package main

// Public consumer of composited window backgrounds. One resident scope in
// a fresh process runs four bounded attempts through the public API only:
// opaque, transparent, blurred, then a blurred reopen that quits while
// live. Each attempt uses paint.Host with a fractional straight clear and
// leaves visible gaps in the scene; native facts are read back without
// mutation in native.odin. No activation, settings change, screen capture
// or synthetic desktop input. Prints the exact OK line only when every
// observation succeeded.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import paint "../../../scene_paint"
import si "../../../status_item"
import ui "../../../ui"
import window "../../../window"

TITLE_PREFIX :: "Gekko Backdrop"
MAX_TURNS :: 4000
DEADLINE :: 90 * time.Second

App :: struct {
	painter:       paint.Painter,
	host:          paint.Host,
	scene_window:  ui.Window,
	labels:        [1]paint.Label,
	current:       int, // attempt index 0..3
	opens:         int,
	ended:         int,
	turns:         int,
	started:       time.Time,
	failed:        bool,
	session_draws: int,
	inspected:     bool,
	session_ok:    bool,
	init_snap_ok:  bool,
	close_snap_ok: bool,
	hit_all:       bool,
	attempt_ok:    [4]bool,
	attempt_sub:   [4]u32,
}

expected_surface :: proc(attempt: int) -> window.Surface {
	switch attempt {
	case 0: return .Opaque
	case 1: return .Transparent
	case 2, 3: return .Blurred
	}
	return .Opaque
}

attempt_title :: proc(attempt: int) -> string {
	switch attempt {
	case 0: return "Gekko Backdrop Opaque"
	case 1: return "Gekko Backdrop Transparent"
	case 2: return "Gekko Backdrop Blurred"
	case 3: return "Gekko Backdrop Reopened"
	}
	return "Gekko Backdrop"
}

attempt_clear :: proc(attempt: int) -> [4]f32 {
	if attempt == 0 {return {0.10, 0.14, 0.20, 1}}
	return {0.12, 0.18, 0.24, 0.35}
}

check :: proc(a: ^App, cond: bool, what: string) {
	if !cond {
		a.failed = true
		fmt.eprintln("BACKDROP_CONSUMER check failed:", what)
	}
}

build_scene :: proc(w: ^ui.Window) -> bool {
	ui.window_init(w)
	if ui.begin_frame(w, {0, 0, 360, 220}) != .None {return false}
	// A solid panel and a translucent accent; the clear shows around them.
	if ui.add_decoration(w, {24, 52, 312, 144}, .Ordinary, {0.16, 0.22, 0.30, 1}) != .None {return false}
	if ui.add_decoration(w, {24, 52, 312, 28}, .Ordinary, {0.20, 0.50, 0.70, 0.85}) != .None {return false}
	if _, err := ui.commit_frame(w); err != .None {return false}
	return true
}

on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
	a := (^App)(h.user)
	m, ok := window.current_metrics(w)
	if !ok {return false}
	s := h.scene
	s.width, s.height, s.scale = m.width, m.height, m.scale
	if paint.draw(h.painter, f, s) != .None {return false}
	a.session_draws += 1
	if !a.inspected {
		a.inspected = true
		a.session_ok = inspect_session(a, w)
	}
	return true
}

on_init :: proc(h: ^paint.Host, w: ^window.Window) -> bool {
	a := (^App)(h.user)
	snap := window.current_appearance(w)
	a.init_snap_ok = snap.valid && snap.surface == expected_surface(a.current) && snap.fallback == .None
	return true
}

on_close :: proc(h: ^paint.Host, w: ^window.Window, reason: window.Reason) {
	a := (^App)(h.user)
	a.close_snap_ok = window.current_appearance(w).valid
}

open_request :: proc(a: ^App) -> window.Resident_Request {
	if a.painter.state != nil {
		paint.destroy(&a.painter) // a rejected attempt leaves cleanup to the caller
	}
	if paint.init(&a.painter, {max_quads = 512, max_labels = 4}) != .None {
		check(a, false, "painter init")
		return {action = .Quit}
	}
	a.session_draws = 0
	a.inspected = false
	a.session_ok = false
	a.init_snap_ok = false
	a.close_snap_ok = false
	a.host = paint.Host {
		painter = &a.painter,
		on_init = on_init,
		on_close = on_close,
		draw    = on_draw,
		user    = a,
		scene   = {scene = &a.scene_window, generation = 1, clear = attempt_clear(a.current), labels = a.labels[:]},
	}
	a.opens += 1
	return window.Resident_Request {
		action = .Open,
		config = {
			title = attempt_title(a.current),
			width = 360,
			height = 220,
			appearance = {surface = expected_surface(a.current), transparent_titlebar = true},
		},
		hooks = paint.hooks(),
		user  = &a.host,
	}
}

record_ended :: proc(a: ^App, r: window.Result) {
	idx := a.current
	a.ended += 1
	a.attempt_sub[idx] = r.gpu.submitted
	ok := window.result_ok(r) && a.session_draws >= 1 && a.inspected && a.session_ok &&
		a.init_snap_ok && a.close_snap_ok &&
		r.appearance.valid && r.appearance.surface == expected_surface(idx) &&
		r.appearance.fallback == .None && r.appearance.transparent_titlebar &&
		r.gpu.submitted > 0 && r.gpu.settled
	if !ok {
		fmt.eprintfln(
			"BACKDROP_CONSUMER attempt %d not ok: failure=%v ok=%v draws=%d inspected=%v session=%v init=%v close=%v appearance=%v gpu=%v",
			idx, r.failure, window.result_ok(r), a.session_draws, a.inspected, a.session_ok,
			a.init_snap_ok, a.close_snap_ok, r.appearance, r.gpu,
		)
		a.failed = true
	}
	a.attempt_ok[idx] = ok
	if a.painter.state != nil {
		paint.destroy(&a.painter)
	}
	a.current += 1
}

turn :: proc(ev: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	a := (^App)(user)
	a.turns += 1
	if a.turns > MAX_TURNS || time.since(a.started) > DEADLINE {
		check(a, false, "turn or time budget exhausted")
		return {action = .Quit}
	}
	if ev.phase == .Ended {
		record_ended(a, ev.result)
		return {action = .Wait}
	}
	// The application's own accessory event pump, positive wait only.
	if _, res := si.pump_once(10); res != .Ok {
		check(a, false, "accessory pump")
		return {action = .Quit}
	}
	if a.failed {
		return {action = .Quit}
	}
	switch ev.phase {
	case .Idle:
		if a.current < 4 {
			return open_request(a)
		}
		return {action = .Quit}
	case .Live:
		if a.session_draws >= 1 && a.inspected {
			if a.current == 3 {
				return {action = .Quit}
			}
			return {action = .Close}
		}
		return {action = .Wait}
	case .Draining:
		return {action = .Wait}
	case .Ended:
		return {action = .Wait}
	}
	return {action = .Wait}
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	a: App
	a.hit_all = true
	a.started = time.now()
	a.labels[0] = paint.Label {
		text     = "Backdrop",
		size_pt  = 20,
		tint     = {1, 1, 1, 1},
		baseline = {36, 84},
		clip     = {24, 52, 312, 56},
	}
	ok := true
	if !build_scene(&a.scene_window) {
		fmt.eprintln("BACKDROP_CONSUMER: scene build failed")
		ok = false
	}
	final: window.Result
	if ok {
		if res := si.begin_accessory(); res != .Ok {
			fmt.eprintln("BACKDROP_CONSUMER: begin_accessory:", res)
			ok = false
		}
	}
	if ok {
		final = window.run_resident(turn, &a)
	}
	ui.window_close(&a.scene_window)

	opaque_ok := a.attempt_ok[0]
	transparent_ok := a.attempt_ok[1]
	blurred_ok := a.attempt_ok[2]
	resumed_ok := a.attempt_ok[3] && a.opens == 4 && a.ended == 4 && a.attempt_sub[3] > 0
	hit_ok := a.hit_all && a.ended == 4
	all := ok && !a.failed && opaque_ok && transparent_ok && blurred_ok && resumed_ok && hit_ok &&
		window.result_ok(final)
	code := 0
	if all {
		fmt.println("BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1")
	} else {
		code = 1
		fmt.eprintfln(
			"BACKDROP_CONSUMER FAILED ok=%v failed=%v opaque=%v transparent=%v blurred=%v resumed=%v hit=%v final=%v opens=%d ended=%d",
			ok, a.failed, opaque_ok, transparent_ok, blurred_ok, resumed_ok, hit_ok, final.failure, a.opens, a.ended,
		)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
