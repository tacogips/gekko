#+build darwin
package main

// Runnable AppKit + Metal quad demo on the reusable window session. Building never opens a
// window; run the binary explicitly ("$(bin/raven home)/metal-demo"). The window package owns the native
// shell, submission and GPU drain; the demo only builds quads.
//
// `--smoke` runs unattended: render and present, observe a completed GPU submission,
// request a resize, observe a resized frame that also completed on the GPU, then close the
// window. Exit status 0 means every step was observed; anything else is a failure.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import gm ".."
import win "../../window"
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

SMOKE_DEADLINE :: 20 * time.Second
PROCESS_DEADLINE :: 35 * time.Second // covers startup and drain; enforced by the watchdog
INITIAL_SIZE :: NS.Size{800, 600}
SMOKE_RESIZE_TO :: NS.Size{640, 480}

// Seam so headless tests can stand in for the GPU encoder.
Encode :: #type proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string)

Smoke_Stage :: enum {
	Await_First_Completion,
	Await_Resized_Frame,
	Await_Resized_Completion,
	Closing,
}

Demo :: struct {
	w:           ^win.Window,
	encode:      Encode,
	smoke:       bool,
	stage:       Smoke_Stage,
	started:     time.Time,
	failed:      bool,
	closes:      int,
	// The last proposed frame; it counts only once its sequence is submitted and settled.
	frames:      int,
	last_seq:    u32,
	last_px:     [2]int,
	first_px:    [2]int,
	timer:       ^NS.Timer,
	timer_block: ^NS.Block,
}

demo: Demo
watchdog_cancel: u32

fail :: proc(msg: string) {
	fmt.eprintln("gekko metal demo:", msg)
	demo.failed = true
	if demo.w != nil {
		win.request_close(demo.w)
	}
}

// Overlapping translucent fills plus clipped ones, sized from the current bounds.
build_scene :: proc(lw, lh: f64, out: ^[6]gm.Quad) {
	vp := gm.Rect{0, 0, lw, lh}
	u := min(lw, lh) / 8
	out[0] = {bounds = {u, u, 3 * u, 3 * u}, clip = vp, rgba = {0.9, 0.2, 0.2, 1}}
	out[1] = {bounds = {2 * u, 2 * u, 3 * u, 3 * u}, clip = vp, rgba = {0.2, 0.3, 0.9, 0.5}}
	// Clipped: only the part inside the clip shows.
	out[2] = {bounds = {lw - 4 * u, u, 4 * u, 4 * u}, clip = {lw - 3 * u, 1.5 * u, 2 * u, 2 * u}, rgba = {0.2, 0.8, 0.3, 1}}
	out[3] = {bounds = {lw - 3.5 * u, 2 * u, 2 * u, 2 * u}, clip = vp, rgba = {1, 1, 0.2, 0.5}}
	// Partly off-screen (negative origin) and fully off-screen.
	out[4] = {bounds = {-u, lh - 2 * u, 3 * u, 3 * u}, clip = vp, rgba = {0.8, 0.2, 0.8, 0.7}}
	out[5] = {bounds = {-10 * u, -10 * u, u, u}, clip = vp, rgba = {1, 1, 1, 1}}
}

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	d := (^Demo)(user)
	d.w = w
	if d.smoke {
		// Armed before waiting for frames, independent of whether the view draws.
		d.started = time.now()
		block := NS.Block_createLocalWithParam(nil, smoke_tick)
		if block == nil {
			fmt.eprintln("gekko metal demo: smoke block allocation failed")
			return false
		}
		d.timer_block = block
		timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast block)
		if timer == nil {
			fmt.eprintln("gekko metal demo: smoke timer allocation failed")
			return false
		}
		timer->retain() // retained beyond the scheduling pool until invalidated in close
		d.timer = timer
	}
	return true
}

h_close :: proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {
	d := (^Demo)(user)
	d.closes += 1
	// Invalidate before releasing the block.
	if d.timer != nil {
		d.timer->invalidate()
		d.timer->release()
		d.timer = nil
	}
	if d.timer_block != nil {
		d.timer_block->release()
		d.timer_block = nil
	}
	d.w = nil
	if d.smoke && d.stage != .Closing && reason != .Failure {
		fmt.eprintfln("smoke closed early in stage %v", d.stage)
		d.failed = true
	}
}

h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	d := (^Demo)(user)
	lw, lh := f.metrics.width, f.metrics.height
	scene: [6]gm.Quad
	build_scene(lw, lh, &scene)
	ok, err := d.encode(f.renderer, f.command_buffer, f.pass, lw, lh, scene[:], MTL.ClearColor{0.08, 0.08, 0.1, 1})
	if !ok {
		fmt.eprintln("gekko metal demo: frame rejected:", err)
		return false // fails the session without submission
	}
	d.frames += 1
	d.last_seq = f.sequence
	d.last_px = {f.metrics.pixel_w, f.metrics.pixel_h}
	if !d.smoke {
		win.request_display(w) // interactive drawing is continuous; the smoke script paces itself
	}
	return true
}

// A frame counts only once it was committed (its proposed sequence is the submitted
// count) and every submission has completed successfully.
frame_settled :: proc(d: ^Demo, snap: win.Gpu_Snapshot) -> bool {
	return d.frames >= 1 && snap.settled && snap.submitted > 0 && d.last_seq == snap.submitted
}

// Main-thread timer (smoke only): advances the scripted scenario and enforces the deadline,
// independent of whether the view is currently producing frames.
smoke_tick :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	d := &demo
	if d.w == nil || d.stage == .Closing || d.failed {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	w := d.w
	snap := win.gpu_snapshot(w)
	if time.since(d.started) > SMOKE_DEADLINE {
		fail(fmt.tprintf(
			"smoke timeout in stage %v (frames=%d submitted=%d completed=%d)",
			d.stage, d.frames, snap.submitted, snap.completed,
		))
		return
	}
	if snap.failed > 0 {
		fail("GPU command buffer failed")
		return
	}
	switch d.stage {
	case .Await_First_Completion:
		if d.frames == 0 {
			win.request_display(w) // an inactive app may not have drawn yet
		}
		if frame_settled(d, snap) {
			d.first_px = d.last_px
			fmt.printfln("smoke: first frame %dx%d px presented and completed on GPU", d.first_px[0], d.first_px[1])
			d.stage = .Await_Resized_Frame
			native_window: ^AK.Window = win.native_window(w)
			native_window->setContentSize(SMOKE_RESIZE_TO)
		}
	case .Await_Resized_Frame:
		if d.last_px != d.first_px {
			d.stage = .Await_Resized_Completion
		}
	case .Await_Resized_Completion:
		if frame_settled(d, snap) {
			fmt.printfln(
				"smoke: resized frame %dx%d px (was %dx%d) completed on GPU; closing",
				d.last_px[0], d.last_px[1], d.first_px[0], d.first_px[1],
			)
			d.stage = .Closing // set before closing the native window
			native_window: ^AK.Window = win.native_window(w)
			native_window->close() // windowWillClose stops the loop
		}
	case .Closing:
	}
}

// Demo-only, joined and cancellable; it never touches AppKit. A stalled loop or drain
// exits the process nonzero without running unsafe destructors.
watchdog :: proc() {
	start := time.now()
	for sync.atomic_load(&watchdog_cancel) == 0 {
		if time.since(start) > PROCESS_DEADLINE {
			fmt.eprintln("gekko metal demo: process deadline exceeded (stalled loop or drain)")
			os.exit(1)
		}
		time.sleep(50 * time.Millisecond)
	}
}

config :: proc(smoke: bool) -> win.Config {
	return win.Config {
		title    = "Gekko Metal quads",
		width    = f64(INITIAL_SIZE.width),
		height   = f64(INITIAL_SIZE.height),
		activate = !smoke, // smoke suppresses activation
		report_release_failure = true,
	}
}

hooks :: proc() -> win.Hooks {
	return win.Hooks{init = h_init, draw = h_draw, close = h_close}
}

main :: proc() {
	demo.encode = gm.encode_quads
	for arg in os.args[1:] {
		if arg == "--smoke" {
			demo.smoke = true
		} else {
			fmt.eprintln("gekko metal demo: unknown argument:", arg)
			os.exit(2)
		}
	}

	wd: ^thread.Thread
	if demo.smoke {
		wd = thread.create_and_start(watchdog)
		if wd == nil {
			fmt.eprintln("gekko metal demo: watchdog thread allocation failed")
			os.exit(1)
		}
	}
	res := win.run(config(demo.smoke), hooks(), &demo)
	if wd != nil {
		sync.atomic_store(&watchdog_cancel, 1)
		thread.destroy(wd) // joins
	}

	if !exit_ok(&demo, &res) {
		os.exit(1)
	}
}

// The exit decision of a finished run, with the diagnostics that explain a failure.
exit_ok :: proc(d: ^Demo, res: ^win.Result) -> bool {
	ok := win.result_ok(res^) && !d.failed
	if res.failure != .None {
		fmt.eprintfln("gekko metal demo: run failed: %v (%s)", res.failure, win.result_diag(res))
	}
	if d.smoke {
		if d.stage != .Closing || res.reason != .Native_Closed || d.closes != 1 {
			fmt.eprintfln("gekko metal demo: smoke ended in stage %v, reason %v, %d close hooks", d.stage, res.reason, d.closes)
			ok = false
		}
		if !(res.gpu.settled && res.gpu.submitted > 0 && res.gpu.completed == res.gpu.submitted) {
			fmt.eprintfln("gekko metal demo: GPU not settled: %v", res.gpu)
			ok = false
		}
	}
	return ok
}
