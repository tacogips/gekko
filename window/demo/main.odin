#+build darwin
package main

// Runnable demo of the reusable window session. Building never opens a window; run the
// binary explicitly ("$(bin/raven home)/window-demo"). The demo owns only sample geometry (a card, a
// scroll stripe, a hover marker) and counters; the library owns the native shell.
//
// Interactive (default): drag the card with the primary button (it keeps following the
// pointer outside the window), scroll to move the stripe, Escape closes.
//
// `--smoke` runs unattended with synthetic events sent only to this window's own view:
//   1. wait for a settled initial GPU submission,
//   2. change the content size by a known amount and wait for a distinct resize callback
//      and a matching new draw with positive pixels and scale,
//   3. send Move, Down, Drag (outside the starting target) and Up, then a CoreGraphics
//      scroll event, and compare coordinates (0.01 point) and deltas with the native
//      events,
//   4. require a draw built from the final input, committed and settled on the GPU,
//   5. close through the native window and require windowWillClose, one close hook, a
//      successful run result and settled nonzero submission counts.
// Exit status 0 means every step was observed. Any early close, missing observation,
// timeout or GPU error exits 1. Completion proves command execution, not screen
// visibility.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import gm "../../metal"
import win ".."
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

SMOKE_DEADLINE :: 20 * time.Second
PROCESS_DEADLINE :: 35 * time.Second // covers startup and drain; enforced by the watchdog
TOLERANCE :: 0.01 // logical points
CARD_W :: 160.0
CARD_H :: 100.0
RESIZE_DW :: 120.0
RESIZE_DH :: 80.0
KEY_ESCAPE :: 53

Stage :: enum {
	Await_First_Frame,
	Await_Resize,
	Await_Input_Frame,
	Closing,
}

Event_Record :: struct {
	kind: win.Pointer_Kind,
	x, y: f64,
}

Draw_Record :: struct {
	seq:       u32,
	metrics:   win.Metrics,
	input_rev: int,
	card:      [2]f64,
	scroll:    f64,
}

Demo :: struct {
	w:           ^win.Window,
	smoke:       bool,
	stage:       Stage,
	started:     time.Time,
	failed:      bool,
	closes, quiet: int,
	// Sample geometry.
	card:        [2]f64,
	grab:        [2]f64,
	dragging:    bool,
	scroll_y:    f64,
	hover:       [2]f64,
	has_hover:   bool,
	input_rev:   int,
	// Observations.
	events:      [32]Event_Record,
	n_events:    int,
	last_scroll: win.Scroll,
	scrolls:     int,
	key_steps:   int,
	resizes:     int,
	last_resize: win.Metrics,
	frames:      int,
	last_draw:   Draw_Record,
	// Smoke bookkeeping.
	m0:          win.Metrics,
	target_w:    f64,
	target_h:    f64,
	expect_card: [2]f64,
	native_scroll: win.Synthetic_Scroll,
	input_rev_sent: int,
	timer:       ^NS.Timer,
	timer_block: ^NS.Block,
}

demo: Demo
watchdog_cancel: u32

fail :: proc(msg: string) {
	fmt.eprintln("gekko window demo:", msg)
	demo.failed = true
	if demo.w != nil {
		win.request_close(demo.w)
	}
}

near :: proc(a, b: f64) -> bool {
	return abs(a - b) <= TOLERANCE
}

// ---- hooks ---------------------------------------------------------------------

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	d := (^Demo)(user)
	d.w = w
	d.card = {60, 60}
	if d.smoke {
		// Armed before waiting for frames, independent of whether the view draws.
		d.started = time.now()
		block := NS.Block_createLocalWithParam(nil, smoke_tick)
		if block == nil {
			fmt.eprintln("gekko window demo: timer block allocation failed")
			return false
		}
		d.timer_block = block
		timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast block)
		if timer == nil {
			fmt.eprintln("gekko window demo: timer allocation failed")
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
	d.dragging = false // end outstanding interactions
	d.w = nil
	if d.smoke && d.stage != .Closing && reason != .Failure {
		fmt.eprintfln("gekko window demo: closed early in stage %v", d.stage)
		d.failed = true
	}
}

h_resize :: proc(w: ^win.Window, user: rawptr, m: win.Metrics) {
	d := (^Demo)(user)
	d.resizes += 1
	d.last_resize = m
}

over_card :: proc(w: ^win.Window, user: rawptr, x,y: f64) -> bool {
	d := (^Demo)(user)
	return x >= d.card.x && x < d.card.x + CARD_W && y >= d.card.y && y < d.card.y + CARD_H
}

h_pointer :: proc(w: ^win.Window, user: rawptr, e: win.Pointer) {
	d := (^Demo)(user)
	scripted := win.synthetic_event(w) != nil
	if d.smoke && !scripted {return}
	if d.smoke && d.n_events < len(d.events) {
		d.events[d.n_events] = Event_Record{e.kind, e.x, e.y}
		d.n_events += 1
	}
	switch e.kind {
	case .Down:
		if over_card(w,user,e.x,e.y) {
			d.dragging = true
			d.grab = {e.x - d.card.x, e.y - d.card.y}
		}
	case .Drag:
		if d.dragging { // capture continues outside the card and the window
			d.card = {e.x - d.grab.x, e.y - d.grab.y}
		}
	case .Up:
		d.dragging = false
	case .Move, .Enter:
		d.hover = {e.x, e.y}
		d.has_hover = true
	case .Leave:
		d.has_hover = false // leaving alone does not end a drag
	}
	d.input_rev += 1
	win.request_display(w)
}

h_scroll :: proc(w: ^win.Window, user: rawptr, e: win.Scroll) {
	d := (^Demo)(user)
	if d.smoke && win.synthetic_event(w) == nil {return}
	d.last_scroll = e
	d.scrolls += 1
	d.scroll_y += e.dy
	d.input_rev += 1
	win.request_display(w)
}

h_key :: proc(w: ^win.Window, user: rawptr, e: win.Key) -> bool {
	d := (^Demo)(user)
	if d.smoke {
		if win.synthetic_event(w) == nil || win.synthetic_event(w) != e.event || e.key_code != 49 {return false}
		want := win.Key_Kind.Down if d.key_steps == 0 else win.Key_Kind.Up
		if e.kind != want {d.key_steps = -1; return true}
		d.key_steps += 1
		return true
	}
	if e.kind == .Down && e.key_code == KEY_ESCAPE {
		win.request_close(w)
		return true
	}
	return false
}

h_focus :: proc(w: ^win.Window, user: rawptr, active: bool) {
	d := (^Demo)(user)
	if !active {
		d.dragging = false // focus loss cancels the drag
	}
	d.input_rev += 1
	win.request_display(w)
}

quad :: proc(x, y, w, h: f64, clip: gm.Rect, rgba: [4]f32) -> gm.Quad {
	return gm.Quad{bounds = gm.Rect{x, y, w, h}, clip = clip, rgba = rgba}
}

h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	d := (^Demo)(user)
	m := f.metrics
	full := gm.Rect{0, 0, m.width, m.height}
	stripe_y := math.mod(d.scroll_y, 100) + 100 // always positive offset in [0, 200)
	card_color := [4]f32{0.85, 0.35, 0.3, 1}
	if d.dragging {
		card_color = {0.95, 0.75, 0.2, 1}
	}
	hover_alpha := f32(0)
	if d.has_hover {
		hover_alpha = 1
	}
	quads := [?]gm.Quad {
		quad(0, 0, m.width, m.height, full, {0.12, 0.13, 0.17, 1}),
		quad(0, stripe_y, m.width, 10, full, {0.25, 0.45, 0.3, 1}),
		quad(d.card.x, d.card.y, CARD_W, CARD_H, full, card_color),
		quad(d.hover.x - 4, d.hover.y - 4, 8, 8, full, {0.9, 0.9, 0.95, hover_alpha}),
	}
	ok, err := gm.encode_quads(f.renderer, f.command_buffer, f.pass, m.width, m.height, quads[:], MTL.ClearColor{0.08, 0.08, 0.1, 1})
	if !ok {
		fmt.eprintln("gekko window demo: frame rejected:", err)
		return false // fails the session without submission
	}
	// Recorded for the smoke script; the sequence is only confirmed once it is submitted.
	d.frames += 1
	d.last_draw = Draw_Record{f.sequence, m, d.input_rev, d.card, d.scroll_y}
	return true
}

// ---- smoke script ------------------------------------------------------------------

// A frame counts only once it was committed (its proposed sequence is the submitted
// count) and every submission has completed successfully.
frame_settled :: proc(d: ^Demo, snap: win.Gpu_Snapshot) -> bool {
	return d.frames >= 1 && snap.settled && snap.submitted > 0 && d.last_draw.seq == snap.submitted
}

smoke_tick :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	d := &demo
	if d.w == nil || d.stage == .Closing || d.failed {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	w := d.w
	if time.since(d.started) > SMOKE_DEADLINE {
		snap := win.gpu_snapshot(w)
		fail(fmt.tprintf(
			"smoke timeout in stage %v (frames=%d resizes=%d submitted=%d finished=%d)",
			d.stage, d.frames, d.resizes, snap.submitted, snap.finished,
		))
		return
	}
	snap := win.gpu_snapshot(w)
	if snap.failed > 0 {
		fail("GPU command buffer failed")
		return
	}

	switch d.stage {
	case .Await_First_Frame:
		if d.frames == 0 {
			win.request_display(w) // an inactive app may not have drawn yet
		}
		m, ok := win.current_metrics(w)
		if !ok || !frame_settled(d, snap) {
			return
		}
		d.m0 = m
		d.target_w = m.width + RESIZE_DW
		d.target_h = m.height + RESIZE_DH
		fmt.printfln("smoke: initial frame committed and settled (%.1f x %.1f points, scale %.1f)", m.width, m.height, m.scale)
		if !win.resize_content_by(w, RESIZE_DW, RESIZE_DH) {
			fail("could not change the content size")
			return
		}
		d.stage = .Await_Resize

	case .Await_Resize:
		r := d.last_resize
		if d.resizes < 2 || !near2(r.width, d.target_w) || !near2(r.height, d.target_h) {
			return // wait for a distinct resize callback with the new size
		}
		if !(r.pixel_w > 0 && r.pixel_h > 0 && r.scale > 0) {
			fail("resize reported nonpositive pixels or scale")
			return
		}
		ld := d.last_draw
		if ld.metrics.revision < r.revision || !frame_settled(d, snap) {
			return // wait for a matching new draw that settled
		}
		if !near2(ld.metrics.width, d.target_w) || ld.metrics.pixel_w <= 0 || ld.metrics.scale <= 0 {
			return
		}
		fmt.printfln("smoke: resized to %.1f x %.1f points (%d x %d px) and redrawn", r.width, r.height, r.pixel_w, r.pixel_h)
		if !send_input(d) {
			return
		}
		d.stage = .Await_Input_Frame

	case .Await_Input_Frame:
		ld := d.last_draw
		if ld.input_rev < d.input_rev_sent || !frame_settled(d, snap) {
			return
		}
		e := d.expect_card
		if !near(ld.card.x, e.x) || !near(ld.card.y, e.y) {
			fail(fmt.tprintf("smoke: drawn card %v, expected %v", ld.card, e))
			return
		}
		if !near(ld.scroll, d.native_scroll.dy) {
			fail(fmt.tprintf("smoke: drawn scroll %v, expected %v", ld.scroll, d.native_scroll.dy))
			return
		}
		fmt.printfln("smoke: input reflected in a committed, settled frame (card %v); closing", ld.card)
		d.stage = .Closing // set before closing the native window
		native_window: ^AK.Window = win.native_window(w)
		native_window->close() // windowWillClose stops the loop
	case .Closing:
	}
}

near2 :: proc(a, b: f64) -> bool {
	return abs(a - b) <= 0.5 // window sizing may snap to whole points
}

// Synthetic native events, sent directly to this window's view only.
send_input :: proc(d: ^Demo) -> bool {
	w := d.w
	d.n_events = 0
	card0 := d.card
	start := [2]f64{card0.x + CARD_W / 2, card0.y + CARD_H / 2}
	to := [2]f64{start.x + 140.25, start.y + 90.5} // outside the starting card
	if !(to.x > card0.x + CARD_W && to.y > card0.y + CARD_H) {
		fail("smoke: drag target is not outside the starting card")
		return false
	}
	hover := [2]f64{20.25, 30.5}
	d.expect_card = {card0.x + (to.x - start.x), card0.y + (to.y - start.y)}

	steps := [4]struct {
		kind: win.Pointer_Kind,
		at:   [2]f64,
	}{{.Move, hover}, {.Down, start}, {.Drag, to}, {.Up, to}}
	for s in steps {
		if !win.send_synthetic_mouse(w, s.kind, s.at.x, s.at.y, through_window = true) {
			fail("smoke: could not send a synthetic mouse event")
			return false
		}
	}
	if d.n_events != 4 {
		fmt.println("received",d.events[:d.n_events])
		fail(fmt.tprintf("smoke: expected 4 pointer callbacks, got %d", d.n_events))
		return false
	}
	for s, i in steps {
		r := d.events[i]
		if r.kind != s.kind || !near(r.x, s.at.x) || !near(r.y, s.at.y) {
			fail(fmt.tprintf("smoke: callback %d was %v at (%v, %v), expected %v at %v", i, r.kind, r.x, r.y, s.kind, s.at))
			return false
		}
	}
	if !near(d.card.x, d.expect_card.x) || !near(d.card.y, d.expect_card.y) || d.dragging {
		fail(fmt.tprintf("smoke: card %v, expected %v", d.card, d.expect_card))
		return false
	}

	d.key_steps = 0
	if !win.send_synthetic_key(w,.Down,49," ") || !win.send_synthetic_key(w,.Up,49," ") ||
	   d.key_steps != 2 || win.synthetic_event(w) != nil {
		fail("smoke: missing or out-of-order Space events")
		return false
	}
	at := [2]f64{61.25,87.5}
	_, targeted := win.send_synthetic_scroll(w,-12,0,&at,{.Command,.Shift})
	if !targeted || d.last_scroll.modifiers != {.Command,.Shift} || d.last_scroll.x != at.x || d.last_scroll.y != at.y || d.last_scroll.dx != 0 ||
	   !d.last_scroll.precise || d.last_scroll.dy >= 0 || win.synthetic_event(w) != nil {
		fail("smoke: targeted scroll lost its coordinates or precision")
		return false
	}
	// Scroll: distinct signed axes through CoreGraphics, compared with the native event.
	d.scroll_y = 0
	scrolls_before := d.scrolls
	native, ok := win.send_synthetic_scroll(w, -37, 23)
	if !ok {
		fail("smoke: could not create a scroll event with nonzero native deltas")
		return false
	}
	if d.scrolls != scrolls_before + 1 {
		fail("smoke: the scroll callback was not delivered once")
		return false
	}
	got := d.last_scroll
	if got.modifiers != {} || got.dx != native.dx || got.dy != native.dy || got.precise != native.precise {
		fail(fmt.tprintf("smoke: scroll callback (%v, %v, precise %v) differs from the native event (%v, %v, precise %v)", got.dx, got.dy, got.precise, native.dx, native.dy, native.precise))
		return false
	}
	d.native_scroll = native
	d.input_rev_sent = d.input_rev
	fmt.printfln("smoke: pointer and scroll callbacks verified (scroll %v, %v)", native.dx, native.dy)
	win.request_display(w)
	return true
}

// ---- process watchdog -----------------------------------------------------------------

// Demo-only, joined and cancellable; it never touches AppKit. A stalled loop or drain
// exits the process nonzero without running unsafe destructors.
watchdog :: proc() {
	start := time.now()
	for sync.atomic_load(&watchdog_cancel) == 0 {
		if time.since(start) > PROCESS_DEADLINE {
			fmt.eprintln("gekko window demo: process deadline exceeded (stalled loop or drain)")
			os.exit(1)
		}
		time.sleep(50 * time.Millisecond)
	}
}

// ---- main -----------------------------------------------------------------------------

main :: proc() {
	for arg in os.args[1:] {
		if arg == "--smoke" {
			demo.smoke = true
		} else {
			fmt.eprintln("gekko window demo: unknown argument:", arg)
			os.exit(2)
		}
	}

	wd: ^thread.Thread
	if demo.smoke {
		wd = thread.create_and_start(watchdog)
	}

	cfg := win.Config {
		title    = "Gekko window session demo",
		width    = 800,
		height   = 600,
		activate = !demo.smoke, // smoke suppresses activation
	}
	hooks := win.Hooks {
		init    = h_init,
		resize  = h_resize,
		first_mouse = over_card,
		pointer = h_pointer,
		scroll  = h_scroll,
		key     = h_key,
		focus   = h_focus,
		draw    = h_draw,
		quiesce = proc(user: rawptr, reason: win.Reason) {
			d := (^Demo)(user)
			if d.closes == 0 && reason == .Native_Closed {d.quiet += 1}
		},
		close   = h_close,
	}
	res := win.run(cfg, hooks, &demo)

	if wd != nil {
		sync.atomic_store(&watchdog_cancel, 1)
		thread.join(wd)
		thread.destroy(wd)
	}

	ok := win.result_ok(res) && !demo.failed
	if res.failure != .None {
		fmt.eprintfln("gekko window demo: run failed: %v (%s)", res.failure, win.result_diag(&res))
	}
	if demo.smoke {
		if demo.stage != .Closing {
			fmt.eprintfln("gekko window demo: smoke ended in stage %v", demo.stage)
			ok = false
		}
		if res.reason != .Native_Closed || demo.closes != 1 || demo.quiet != 1 {
			fmt.eprintfln("gekko window demo: expected one native close, got reason %v and %d close hooks, %d pre-drain notifications", res.reason, demo.closes, demo.quiet)
			ok = false
		}
		if !(res.gpu.settled && res.gpu.submitted > 0 && res.gpu.completed == res.gpu.submitted) {
			fmt.eprintfln("gekko window demo: GPU not settled: %v", res.gpu)
			ok = false
		}
	}
	if ok {
		if demo.smoke {
			fmt.println("smoke: success")
		}
		return
	}
	os.exit(1)
}
