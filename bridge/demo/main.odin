#+build darwin
package main

// Runnable demo of the ui.Window -> metal.Quad bridge on the reusable window session.
// Building never opens a window; run the binary explicitly ("$(bin/raven home)/bridge-demo"). The window
// package owns the native shell, submission and GPU drain; the demo owns the model in
// model.odin, translates window events into it and encodes its quads.
//
// Interactive (default): click the red or blue target to focus it (white
// outline), drag the yellow card (it is clipped to the dark panel and keeps
// following the pointer outside it), click the translucent strip to clear
// focus, and switch to another app mid-drag to see the drag cancel.
//
// `--smoke` runs unattended: an NSTimer sends real NSEvents, only to this
// window's view, through its mouseDown:, mouseDragged: and mouseUp: methods. It focuses
// target A, drags the card to a point outside the card, observes the moved card
// in a frame that completed on the GPU, then closes the window. Exit status 0
// means every step was observed; anything else is a failure.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import gm "../../metal"
import ui "../../ui"
import win "../../window"
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

SMOKE_DEADLINE :: 20 * time.Second
PROCESS_DEADLINE :: 35 * time.Second // covers startup and drain; enforced by the watchdog
INITIAL_SIZE :: NS.Size{800, 600}
TOLERANCE :: 0.01 // logical points; event coordinates round trip through f64

// Seam so headless tests can stand in for the GPU encoder.
Encode :: #type proc(r: ^gm.Renderer, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, lw, lh: f64, quads: []gm.Quad, clear: MTL.ClearColor) -> (bool, string)

Smoke_Stage :: enum {
	Await_First_Frame,
	Await_Focus_Frame,
	Await_Drag_Frame,
	Closing,
}

Demo :: struct {
	w:               ^win.Window,
	encode:          Encode,
	model:           Model, // stable address: the UI window and drag state live here
	smoke:           bool,
	stage:           Smoke_Stage,
	started:         time.Time,
	failed:          bool,
	closes:          int,
	timer:           ^NS.Timer,
	timer_block:     ^NS.Block,
	// The last proposed frame; it counts only once its sequence is submitted and settled.
	frames:          int,
	frame_seq:       u32,
	frame_quads:     int,
	frame_focus:     ui.ID,
	frame_card:      ui.Point, // published card origin that frame was built from
	frame_card_seen: bool,
	frame_card_rect: gm.Rect, // the card's projected (clipped) quad
	expect_card:     ui.Point,
	expect_rect:     gm.Rect,
}

demo: Demo
watchdog_cancel: u32

fail :: proc(msg: string) {
	fmt.eprintln("gekko bridge demo:", msg)
	demo.failed = true
	if demo.w != nil {
		win.request_close(demo.w)
	}
}

request_display :: proc(d: ^Demo, w: ^win.Window) {
	if d.model.dirty {
		win.request_display(w)
	}
}

// ---- hooks ------------------------------------------------------------------

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	d := (^Demo)(user)
	d.w = w
	if d.smoke {
		d.started = time.now()
		block := NS.Block_createLocalWithParam(nil, smoke_tick)
		if block == nil {
			fmt.eprintln("gekko bridge demo: smoke block allocation failed")
			return false
		}
		d.timer_block = block
		timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast block)
		if timer == nil {
			fmt.eprintln("gekko bridge demo: smoke timer allocation failed")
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
	// Close the UI while the sink is still live: removal may emit Cancel, Blur.
	model_close(&d.model)
	d.w = nil
	if d.smoke && d.stage != .Closing && reason != .Failure {
		fmt.eprintfln("smoke closed early in stage %v", d.stage)
		d.failed = true
	}
}

h_resize :: proc(w: ^win.Window, user: rawptr, m: win.Metrics) {
	(^Demo)(user).model.dirty = true // the next draw rebuilds from the current bounds
}

h_pointer :: proc(w: ^win.Window, user: rawptr, e: win.Pointer) {
	d := (^Demo)(user)
	p := ui.Point{f32(e.x), f32(e.y)} // view coordinates, narrowed once
	#partial switch e.kind {
	case .Down:
		model_down(&d.model, p)
	case .Drag:
		model_move(&d.model, p)
	case .Up:
		model_up(&d.model, p)
	case:
		return
	}
	request_display(d, w)
}

// Losing effective focus cancels capture before focus, then ignores input.
h_focus :: proc(w: ^win.Window, user: rawptr, active: bool) {
	d := (^Demo)(user)
	if active {
		model_become_key(&d.model)
	} else {
		model_resign(&d.model)
	}
	request_display(d, w)
}

h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	d := (^Demo)(user)
	// Rebuild dirty geometry, then project the committed scene in paint order.
	lw, lh := f.metrics.width, f.metrics.height
	count, berr, perr := model_frame(&d.model, lw, lh)
	if perr != .None || berr == .Bad_View || berr == .Closed {
		win.defer_frame(w) // never present a stale prefix or a collapsed view
		return true
	}
	if berr == .Frame {
		fmt.eprintln("gekko bridge demo: frame rejected:", d.model.last_frame_err)
	}
	ok, err := d.encode(f.renderer, f.command_buffer, f.pass, lw, lh, d.model.quads[:count], MTL.ClearColor{0.08, 0.08, 0.1, 1})
	if !ok {
		fmt.eprintln("gekko bridge demo: frame rejected:", err)
		return false // fails the session without submission
	}
	// Recorded for the smoke script; the sequence is only confirmed once it is submitted.
	d.frames += 1
	d.frame_seq = f.sequence
	d.frame_quads = count
	d.frame_focus = ui.window_focus(&d.model.win)
	d.frame_card = d.model.published_card
	d.frame_card_seen = false
	for q in d.model.quads[:count] {
		if q.rgba == CARD_COLOR {
			d.frame_card_seen = true
			d.frame_card_rect = q.bounds
		}
	}
	return true
}

// ---- smoke script -----------------------------------------------------------

// A frame counts only once it was committed (its proposed sequence is the submitted
// count) and every submission has completed successfully.
frame_settled :: proc(d: ^Demo, snap: win.Gpu_Snapshot) -> bool {
	return d.frames >= 1 && snap.settled && snap.submitted > 0 && d.frame_seq == snap.submitted
}

// Sends the event to this window's view through its responder method only. It is not
// posted to the application queue, so nothing else can receive it.
send_mouse :: proc(kind: win.Pointer_Kind, p: ui.Point) {
	if !win.send_synthetic_mouse(demo.w, kind, f64(p.x), f64(p.y)) {
		fail("could not create a mouse event")
	}
}

near :: proc(a, b: f64) -> bool {
	return abs(a - b) <= TOLERANCE
}

// Main-thread timer (smoke only): advances the scripted scenario and enforces
// the deadline, independent of whether the view is currently producing frames.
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
	settled := frame_settled(d, snap)
	m := &d.model

	switch d.stage {
	case .Await_First_Frame:
		if d.frames == 0 {
			win.request_display(w) // an inactive app may not have drawn yet
		}
		if !settled || !m.published {
			return
		}
		fmt.printfln("smoke: first frame presented and completed on GPU (%d quads)", d.frame_quads)
		// Click the center of target A with a press and a release.
		lay := layout_for(m.published_w, m.published_h, m.published_card)
		a_pt := ui.Point{lay.a.left + lay.a.width / 2, lay.a.top + lay.a.height / 2}
		send_mouse(.Down, a_pt)
		if ui.window_focus(&m.win) != m.id_a || ui.window_capture(&m.win) != m.id_a {
			fail("smoke: pressing target A did not focus and capture it")
			return
		}
		send_mouse(.Up, a_pt)
		if ui.window_capture(&m.win) != ui.NO_ID {
			fail("smoke: releasing did not end capture")
			return
		}
		d.stage = .Await_Focus_Frame

	case .Await_Focus_Frame:
		// Focus outline: panel, A, B, card, blocker and four outline strips.
		if !settled || d.frame_focus != m.id_a || d.frame_quads != 9 {
			return
		}
		fmt.printfln("smoke: focus on target A shown in a completed frame (%d quads)", d.frame_quads)
		lay := layout_for(m.published_w, m.published_h, m.published_card)
		u := lay.u
		press := ui.Point{lay.card.left + 0.5 * u, lay.card.top + 0.25 * u}
		to := ui.Point{press.x + 0.5 * u, press.y + 1.5 * u}
		if !(to.y > lay.card.top + lay.card.height) {
			fail("smoke: drag target is not outside the card")
			return
		}
		origin := m.published_card
		d.expect_card = origin + (to - press)
		// The visible part is the moved card clipped by the panel.
		panel_r := lay.panel.left + lay.panel.width
		panel_b := lay.panel.top + lay.panel.height
		x0 := f64(max(d.expect_card.x, lay.panel.left))
		y0 := f64(max(d.expect_card.y, lay.panel.top))
		x1 := f64(min(d.expect_card.x + lay.card.width, panel_r))
		y1 := f64(min(d.expect_card.y + lay.card.height, panel_b))
		d.expect_rect = gm.Rect{x0, y0, x1 - x0, y1 - y0}

		send_mouse(.Down, press)
		if ui.window_capture(&m.win) != m.id_card {
			fail("smoke: pressing the card did not capture it")
			return
		}
		send_mouse(.Drag, to)
		if ui.window_capture(&m.win) != m.id_card {
			fail("smoke: capture lost while dragging outside the card")
			return
		}
		send_mouse(.Up, to)
		if ui.window_capture(&m.win) != ui.NO_ID || m.drag.active {
			fail("smoke: releasing did not end the drag")
			return
		}
		if !near(f64(m.card.x), f64(d.expect_card.x)) || !near(f64(m.card.y), f64(d.expect_card.y)) {
			fail(fmt.tprintf("smoke: model card %v, expected %v", m.card, d.expect_card))
			return
		}
		d.stage = .Await_Drag_Frame

	case .Await_Drag_Frame:
		e := d.expect_card
		if !settled || !near(f64(d.frame_card.x), f64(e.x)) || !near(f64(d.frame_card.y), f64(e.y)) {
			return
		}
		r, want := d.frame_card_rect, d.expect_rect
		if !d.frame_card_seen ||
		   !near(r.x, want.x) || !near(r.y, want.y) || !near(r.width, want.width) || !near(r.height, want.height) {
			fail(fmt.tprintf("smoke: card quad %v, expected %v", r, want))
			return
		}
		fmt.printfln(
			"smoke: card moved to %v and drawn at %v in a completed frame; closing",
			d.frame_card, r,
		)
		d.stage = .Closing // set before closing the native window
		native_window: ^AK.Window = win.native_window(w)
		native_window->close() // windowWillClose stops the loop

	case .Closing:
	}
}

// Demo-only, joined and cancellable; it never touches AppKit. A stalled loop or drain
// exits the process nonzero without running unsafe destructors.
watchdog :: proc() {
	start := time.now()
	for sync.atomic_load(&watchdog_cancel) == 0 {
		if time.since(start) > PROCESS_DEADLINE {
			fmt.eprintln("gekko bridge demo: process deadline exceeded (stalled loop or drain)")
			os.exit(1)
		}
		time.sleep(50 * time.Millisecond)
	}
}

config :: proc(smoke: bool) -> win.Config {
	return win.Config {
		title    = "Gekko bridge: window to Metal",
		width    = f64(INITIAL_SIZE.width),
		height   = f64(INITIAL_SIZE.height),
		activate = !smoke, // smoke suppresses activation
		report_release_failure = true,
	}
}

hooks :: proc() -> win.Hooks {
	return win.Hooks{init = h_init, resize = h_resize, pointer = h_pointer, focus = h_focus, draw = h_draw, close = h_close}
}

main :: proc() {
	demo.encode = gm.encode_quads
	for arg in os.args[1:] {
		if arg == "--smoke" {
			demo.smoke = true
		} else {
			fmt.eprintln("gekko bridge demo: unknown argument:", arg)
			os.exit(2)
		}
	}
	if !model_init(&demo.model) {
		fmt.eprintln("gekko bridge demo: model initialization failed")
		os.exit(1)
	}

	wd: ^thread.Thread
	if demo.smoke {
		wd = thread.create_and_start(watchdog)
		if wd == nil {
			fmt.eprintln("gekko bridge demo: watchdog thread allocation failed")
			os.exit(1)
		}
	}
	res := win.run(config(demo.smoke), hooks(), &demo)
	if wd != nil {
		sync.atomic_store(&watchdog_cancel, 1)
		thread.destroy(wd) // joins
	}
	model_close(&demo.model) // no-op after the close hook

	if !exit_ok(&demo, &res) {
		os.exit(1)
	}
}

// The exit decision of a finished run, with the diagnostics that explain a failure.
exit_ok :: proc(d: ^Demo, res: ^win.Result) -> bool {
	ok := win.result_ok(res^) && !d.failed
	if res.failure != .None {
		fmt.eprintfln("gekko bridge demo: run failed: %v (%s)", res.failure, win.result_diag(res))
	}
	if d.smoke {
		if d.stage != .Closing || res.reason != .Native_Closed || d.closes != 1 {
			fmt.eprintfln("gekko bridge demo: smoke ended in stage %v, reason %v, %d close hooks", d.stage, res.reason, d.closes)
			ok = false
		}
		if !(res.gpu.settled && res.gpu.submitted > 0 && res.gpu.completed == res.gpu.submitted) {
			fmt.eprintfln("gekko bridge demo: GPU not settled: %v", res.gpu)
			ok = false
		}
	}
	return ok
}
