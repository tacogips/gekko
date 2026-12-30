#+build darwin
package main

// Noninteractive, short-lived window smoke for scene_paint. It runs the real window
// backend with activate = false through paint.hooks() and a typed Host, requests several
// redraws and closes from a LATER draw callback. It never activates the application,
// injects input or requests focus.
//
// Focus evidence (design.md "Native acceptance" item 5): the backend still calls
// makeKeyAndOrderFront, so the flag alone proves nothing. This executable records the
// NSWorkspace frontmostApplication PID before launch, at every live draw and after exit,
// and asserts NSApp.isActive == false at every live draw. The first PID sample after the
// first submitted frame is announced with a flushed marker; the session may close only
// after a LATER live sample with the same PID acknowledged it (synchronized in-process,
// since a single foreground check cannot run a second process).
//
// Closing inside draw abandons that particular frame; the earlier frames have submitted.
// This establishes execution and GPU completion. Visibility remains unverified.
//
//   odin build scene_paint/smoke -vet -o:speed -out:"$(bin/raven home)/scene-paint-smoke"
//   "$(bin/raven home)/scene-paint-smoke"        (exit 0 and one `SMOKE ok ...` line)

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import paint ".."
import ui "../../ui"
import window "../../window"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"

DEADLINE :: 30 * time.Second
MIN_FRAMES :: 5
MIN_SUBMITTED :: 3

Smoke :: struct {
	pid_before:        i32,
	pid_marker:        i32,
	marker_frame:      int,
	marked:            bool,
	acked:             bool,
	close_requested:   bool,
	frames:            int,
	pid_samples:       int,
	pid_bad:           int, // missing or changed
	active_violations: int,
	draw_failures:     int,
	inits:             int,
	closes:            int,
	close_reason:      window.Reason,
}

smoke: Smoke
watchdog_cancel: u32

// Test-only observers. A negative PID means the sample could not be taken.
front_pid :: proc() -> i32 {
	NS.scoped_autoreleasepool()
	cls := intrinsics.objc_find_class("NSWorkspace")
	ws := intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "sharedWorkspace")
	if ws == nil {return -1}
	app := intrinsics.objc_send(^NS.Object, ws, "frontmostApplication")
	if app == nil {return -1}
	return intrinsics.objc_send(i32, app, "processIdentifier")
}

app_active :: proc() -> bool {
	app := (^NS.Object)(AK.Application.sharedApplication())
	return bool(intrinsics.objc_send(NS.BOOL, app, "isActive"))
}

sample :: proc(s: ^Smoke) -> i32 {
	pid := front_pid()
	s.pid_samples += 1
	if pid < 0 || pid != s.pid_before {
		s.pid_bad += 1
	}
	return pid
}

on_init :: proc(h: ^paint.Host, w: ^window.Window) -> bool {
	(^Smoke)(h.user).inits += 1
	return true
}

on_close :: proc(h: ^paint.Host, w: ^window.Window, reason: window.Reason) {
	s := (^Smoke)(h.user)
	s.closes += 1
	s.close_reason = reason
}

on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
	s := (^Smoke)(h.user)
	sc := h.scene
	sc.width, sc.height, sc.scale = f.metrics.width, f.metrics.height, f.metrics.scale
	if paint.draw(h.painter, f, sc) != .None {
		s.draw_failures += 1
		return false
	}
	s.frames += 1
	if app_active() {
		s.active_violations += 1
	}
	pid := sample(s)
	// Invalid samples cannot ever satisfy the focus contract. Refuse this
	// frame and drain through the normal failure path instead of spinning
	// until the unrelated GPU watchdog expires.
	if pid <= 0 || pid != s.pid_before || s.active_violations != 0 {
		fmt.eprintfln("SMOKE focus lost frame=%d baseline=%d current=%d active=%d", s.frames, s.pid_before, pid, s.active_violations)
		return false
	}
	snap := window.gpu_snapshot(w)
	if !s.marked {
		if snap.submitted >= 1 {
			s.marked = true
			s.pid_marker = pid
			s.marker_frame = s.frames
			fmt.printfln("SMOKE_FIRST_SUBMITTED pid=%d", pid) // unbuffered stdout
		}
	} else if s.frames > s.marker_frame && pid == s.pid_marker && pid >= 0 {
		s.acked = true
	}
	if s.acked && s.frames >= MIN_FRAMES && snap.submitted >= MIN_SUBMITTED && !s.close_requested {
		s.close_requested = true
		window.request_close(w)
		return true
	}
	window.request_display(w)
	return true
}

watchdog :: proc() {
	start := time.now()
	for sync.atomic_load(&watchdog_cancel) == 0 {
		if time.since(start) > DEADLINE {
			fmt.eprintln("SMOKE: deadline exceeded (stalled loop or drain)")
			os.exit(1)
		}
		time.sleep(50 * time.Millisecond)
	}
}

fail :: proc(msg: string) -> bool {
	fmt.eprintln("SMOKE check failed:", msg)
	return false
}

// Standalone executable accounting: every Odin allocation of the run goes through one
// tracking allocator; any leak or bad free after the session has fully closed fails the
// smoke with exit 3. (Native Cocoa and Metal objects are not Odin allocations.)
main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := run_smoke()
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("SMOKE: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, e in track.allocation_map {
			fmt.eprintfln("  leak: %d bytes at %v", e.size, e.location)
		}
		for b in track.bad_free_array {
			fmt.eprintfln("  bad free at %v", b.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}

run_smoke :: proc() -> int {
	smoke.pid_before = front_pid()
	smoke.pid_samples += 1
	if smoke.pid_before <= 0 {
		fmt.eprintln("SMOKE: NSWorkspace has no frontmost application PID before launch")
		return 1
	}
	wd := thread.create_and_start(watchdog)

	cw: ui.Window
	ui.window_init(&cw)
	ok := ui.begin_frame(&cw, {0, 0, 320, 180}) == .None
	ok = ok && ui.add_decoration(&cw, {0, 0, 320, 180}, .Ordinary, {0.1, 0.2, 0.5, 1}) == .None
	ok = ok && ui.add_decoration(&cw, {40, 40, 120, 60}, .Ordinary, {0.9, 0.5, 0.1, 0.6}) == .None
	if _, err := ui.commit_frame(&cw); err != .None {ok = false}
	if !ok {
		fmt.eprintln("SMOKE: scene build failed")
		os.exit(1)
	}

	p: paint.Painter
	if paint.init(&p, {max_quads = 16, max_labels = 4}) != .None {
		fmt.eprintln("SMOKE: painter init failed")
		os.exit(1)
	}
	labels := [?]paint.Label {
		{text = "Smoke", size_pt = 20, tint = {1, 1, 1, 1}, baseline = {16, 40}, clip = {10, 10, 140, 40}},
		{text = "東京", size_pt = 20, tint = {1, 1, 0, 1}, baseline = {170, 40}, clip = {160, 10, 100, 40}},
	}
	h := paint.Host {
		painter  = &p,
		user     = &smoke,
		on_init  = on_init,
		on_close = on_close,
		draw     = on_draw,
		scene    = {scene = &cw, generation = 1, clear = {0, 0, 0, 1}, labels = labels[:]},
	}

	res := window.run({title = "scene_paint smoke", width = 320, height = 180, activate = false}, paint.hooks(), &h)
	after := sample(&smoke) // after exit

	sync.atomic_store(&watchdog_cancel, 1)
	thread.join(wd)
	thread.destroy(wd)
	paint.destroy(&p) // already destroyed by the adapter's close hook; must be harmless
	ui.window_close(&cw)

	good := true
	if !window.result_ok(res) {
		good = fail(fmt.tprintf("run failed: %v %s", res.failure, window.result_diag(&res)))
	}
	if res.reason != .Requested || smoke.close_reason != .Requested {
		good = fail(fmt.tprintf("close reason %v / %v", res.reason, smoke.close_reason))
	}
	if smoke.inits != 1 || smoke.closes != 1 {
		good = fail(fmt.tprintf("inits=%d closes=%d", smoke.inits, smoke.closes))
	}
	g := res.gpu
	if !(g.settled && g.submitted == g.finished && g.finished == g.completed && g.completed >= MIN_SUBMITTED && g.failed == 0) {
		good = fail(fmt.tprintf("gpu not settled: %v", g))
	}
	if !smoke.marked || !smoke.acked || smoke.pid_samples < 4 {
		good = fail(fmt.tprintf("missing PID samples marked=%v acked=%v samples=%d", smoke.marked, smoke.acked, smoke.pid_samples))
	}
	if smoke.pid_bad != 0 || after != smoke.pid_before {
		good = fail(fmt.tprintf("frontmost application changed or unreadable (bad=%d before=%d after=%d)", smoke.pid_bad, smoke.pid_before, after))
	}
	if smoke.active_violations != 0 {
		good = fail(fmt.tprintf("NSApp.isActive was true at %d live draws", smoke.active_violations))
	}
	if smoke.draw_failures != 0 || smoke.frames < MIN_FRAMES {
		good = fail(fmt.tprintf("frames=%d draw_failures=%d", smoke.frames, smoke.draw_failures))
	}
	if !good {
		os.exit(1)
	}
	fmt.printfln("SMOKE ok frames=%d submitted=%d pid_samples=%d", smoke.frames, g.submitted, smoke.pid_samples)
	return 0
}
