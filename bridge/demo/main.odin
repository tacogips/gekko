#+build darwin
package main

// Runnable AppKit + MetalKit demo of the ui.Window -> metal.Quad bridge.
// Building never launches it; run the binary explicitly (.raven/bridge-demo).
//
// Interactive (default): click the red or blue target to focus it (white
// outline), drag the yellow card (it is clipped to the dark panel and keeps
// following the pointer outside it), click the translucent strip to clear
// focus, and switch to another app mid-drag to see the drag cancel.
//
// `--smoke` runs unattended: an NSTimer sends real NSEvents, only to this
// view, through its mouseDown:, mouseDragged: and mouseUp: methods. It focuses
// target A, drags the card to a point outside the card, observes the moved card
// in a frame that completed on the GPU, then closes the window. Exit status 0
// means every step was observed; anything else is a failure.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:time"
import br ".."
import gm "../../metal"
import ui "../../ui"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

SMOKE_DEADLINE :: 20 * time.Second
DRAIN_DEADLINE :: 5 * time.Second
INITIAL_SIZE :: NS.Size{800, 600}
TOLERANCE :: 0.01 // logical points; event coordinates round trip through f64

// Written by Metal completion threads, read on the main thread. Fixed address;
// no borrowed frame memory is captured.
Gpu_Stats :: struct {
	submitted: u32, // incremented on the main thread before commit
	finished:  u32, // incremented last by the completion handler
	completed: u32, // finished with status Completed
	failed:    u32, // finished with any other status
	err_state: u32, // 0 none, 1 writing, 2 text valid
	err_len:   int,
	err_text:  [256]u8,
}

Smoke_Stage :: enum {
	Await_First_Frame,
	Await_Focus_Frame,
	Await_Drag_Frame,
	Closing,
}

App :: struct {
	renderer:        gm.Renderer,
	model:           br.Model, // stable address: the UI window and drag state live here
	window:          ^AK.Window,
	view:            ^MTK.View,
	window_delegate: ^AK.WindowDelegate,
	delegate:        MTK.OdinViewDelegate, // stable address until detached
	gpu:             Gpu_Stats,
	gpu_block:       ^NS.Block, // owned block released after all submissions finished
	smoke_block:     ^NS.Block,
	smoke_timer:     ^NS.Timer,
	running:         bool, // callbacks are enabled
	failed:          bool,
	stopping:        bool,
	// The last committed frame (main thread only).
	frames:          int,
	frame_seq:       u32, // submissions including that frame
	frame_quads:     int,
	frame_focus:     ui.ID,
	frame_card:      ui.Point, // published card origin that frame was built from
	frame_card_seen: bool,
	frame_card_rect: gm.Rect, // the card's projected (clipped) quad
	// Smoke state.
	smoke:           bool,
	stage:           Smoke_Stage,
	started:         time.Time,
	event_number:    int,
	expect_card:     ui.Point,
	expect_rect:     gm.Rect,
}

// Single instance with a stable address; callbacks reach it through user_data
// or this global.
app: App

// Idempotent. Disables callbacks, detaches the view delegate and ends the loop,
// posting a dummy event so `run` returns even when no user event is pending.
// Main thread only.
stop_loop :: proc() {
	if app.stopping {
		return
	}
	app.stopping = true
	app.running = false
	if app.view != nil {
		app.view->setPaused(true)
		MTK.View_setOdinDelegate(app.view, nil)
	}
	nsapp := AK.Application.sharedApplication()
	nsapp->stop(nil)
	if ev := AK.Event.otherEventWithType(.ApplicationDefined, {0, 0}, {}, 0, 0, nil, 0, 0, 0); ev != nil {
		nsapp->postEvent(ev, true)
	}
}

fail :: proc(msg: string) {
	fmt.eprintln("gekko bridge demo:", msg)
	app.failed = true
	stop_loop()
}

request_display :: proc() {
	if app.running && app.model.dirty && app.view != nil {
		app.view->setNeedsDisplay(true)
	}
}

// ---- GPU completion ---------------------------------------------------------

// Metal completion thread: record the outcome atomically. No frame memory.
gpu_completed :: proc "c" (user_data: rawptr, cmd: ^MTL.CommandBuffer) {
	context = runtime.default_context() // Metal thread: no Odin context is inherited
	s := (^Gpu_Stats)(user_data)
	NS.scoped_autoreleasepool()
	if cmd->status() == .Completed {
		sync.atomic_add(&s.completed, 1)
	} else {
		if _, won := sync.atomic_compare_exchange_strong(&s.err_state, 0, 1); won {
			text := "command buffer ended without Completed status"
			if e := cmd->error(); e != nil {
				text = e->localizedDescription()->odinString()
			}
			n := copy(s.err_text[:], transmute([]u8)text)
			s.err_len = n
			sync.atomic_store(&s.err_state, 2)
		}
		sync.atomic_add(&s.failed, 1)
	}
	sync.atomic_add(&s.finished, 1) // last: teardown waits for this
}

// Reports the first async GPU failure once. Main thread.
check_gpu :: proc() {
	if sync.atomic_load(&app.gpu.err_state) == 2 && !app.failed {
		fail(fmt.tprintf("GPU command buffer failed: %s", string(app.gpu.err_text[:app.gpu.err_len])))
	}
}

// ---- drawing ---------------------------------------------------------------

draw_in_view :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View) {
	context = runtime.default_context()
	a := (^App)(self.user_data)
	if !a.running || a.stopping || a.renderer.state != .Ready || a.failed {
		return
	}

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	check_gpu()
	if a.failed {
		return
	}

	// Read bounds, pass and drawable from the same view cycle; never cache them.
	bounds := view->bounds()
	rpd := view->currentRenderPassDescriptor()
	drawable := view->currentDrawable()
	if rpd == nil || drawable == nil {
		return
	}
	tex := drawable->texture()
	if tex == nil || rpd->colorAttachments()->object(0)->texture() != tex {
		return // transient mismatch; retry on a later display cycle
	}
	if tex->width() == 0 || tex->height() == 0 {
		return // zero extent during live resize or minimize: skip, not an error
	}
	lw, lh := f64(bounds.size.width), f64(bounds.size.height)
	if math.is_inf(lw) || math.is_inf(lh) || !(lw > 0) || !(lh > 0) {
		return // collapsed or unrepresentable view
	}

	// Rebuild dirty geometry, then project the committed scene in paint order.
	count, berr, perr := br.model_frame(&a.model, lw, lh)
	if perr != .None {
		return // closed or short output: never present a stale prefix
	}
	switch berr {
	case .Bad_View, .Closed:
		return
	case .Frame:
		fmt.eprintln("gekko bridge demo: frame rejected:", a.model.last_frame_err)
	case .None:
	}

	cmd := a.renderer.queue->commandBuffer()
	if cmd == nil {
		fail("command buffer allocation failed")
		return
	}
	ok, err := gm.encode_quads(&a.renderer, cmd, rpd, lw, lh, a.model.quads[:count], MTL.ClearColor{0.08, 0.08, 0.1, 1})
	if !ok {
		fail(err) // nothing committed: the buffer is abandoned; err is a static literal
		return
	}
	cmd->presentDrawable(drawable)
	cmd->addCompletedHandler(auto_cast a.gpu_block) // ^Block -> ^Objc_Block; copied by Metal
	sync.atomic_add(&a.gpu.submitted, 1)
	cmd->commit()

	// Record what this frame showed, for the smoke script.
	a.frames += 1
	a.frame_seq = sync.atomic_load(&a.gpu.submitted)
	a.frame_quads = count
	a.frame_focus = ui.window_focus(&a.model.win)
	a.frame_card = a.model.published_card
	a.frame_card_seen = false
	for q in a.model.quads[:count] {
		if q.rgba == br.CARD_COLOR {
			a.frame_card_seen = true
			a.frame_card_rect = q.bounds
		}
	}
}

drawable_size_will_change :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View, size: NS.Size) {
	context = runtime.default_context()
	a := (^App)(self.user_data)
	if a.running {
		a.model.dirty = true // the next draw rebuilds from the current bounds
		view->setNeedsDisplay(true)
	}
}

// ---- input: an MTKView subclass with primary-button responder methods -------

// View coordinates: top-left origin, y down, narrowed to f32 once.
event_point :: proc(view: ^MTK.View, event: rawptr) -> ui.Point {
	loc := (^AK.Event)(event)->locationInWindow()
	p := view->convertPoint_fromView(loc, nil) // window to view coordinates
	b := view->bounds()
	lx := f64(p.x) - f64(b.origin.x)
	ly := f64(p.y) - f64(b.origin.y)
	h := f64(b.size.height)
	return ui.Point{f32(lx), f32(h - ly)} // the view is unflipped
}

mouse_down :: proc "c" (self: ^MTK.View, _: NS.SEL, event: rawptr) {
	context = runtime.default_context()
	if !app.running {return}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	br.model_down(&app.model, event_point(self, event))
	request_display()
}

mouse_dragged :: proc "c" (self: ^MTK.View, _: NS.SEL, event: rawptr) {
	context = runtime.default_context()
	if !app.running {return}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	br.model_move(&app.model, event_point(self, event))
	request_display()
}

mouse_up :: proc "c" (self: ^MTK.View, _: NS.SEL, event: rawptr) {
	context = runtime.default_context()
	if !app.running {return}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	br.model_up(&app.model, event_point(self, event))
	request_display()
}

accepts_first_responder :: proc "c" (self: ^MTK.View, _: NS.SEL) -> bool {
	return true
}

// Losing first-responder status interrupts any tracking in progress.
resign_first_responder :: proc "c" (self: ^MTK.View, _: NS.SEL) -> bool {
	context = runtime.default_context()
	if app.running {
		br.model_cancel(&app.model)
		request_display()
	}
	return true
}

// Registers GekkoBridgeView, a subclass of MTKView, once.
make_view_class :: proc() -> NS.Class {
	super := intrinsics.objc_find_class("MTKView")
	cls := ObjC.objc_allocateClassPair(super, "GekkoBridgeView", 0)
	if cls == nil {
		return nil
	}
	added := true
	added = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("mouseDown:"), auto_cast mouse_down, "v@:@")) && added
	added = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("mouseDragged:"), auto_cast mouse_dragged, "v@:@")) && added
	added = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("mouseUp:"), auto_cast mouse_up, "v@:@")) && added
	added = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("acceptsFirstResponder"), auto_cast accepts_first_responder, "B@:")) && added
	added = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("resignFirstResponder"), auto_cast resign_first_responder, "B@:")) && added
	if !added {
		ObjC.objc_disposeClassPair(cls)
		return nil
	}
	ObjC.objc_registerClassPair(cls)
	return cls
}

// ---- smoke script -----------------------------------------------------------

// Builds an NSEvent at a view point and sends it to this view's responder
// method only. It is not posted to the application queue, so nothing else can
// receive it.
send_mouse :: proc(kind: AK.EventType, p: ui.Point) {
	b := app.view->bounds()
	local := NS.Point{f64(p.x) + f64(b.origin.x), f64(b.size.height) - f64(p.y) + f64(b.origin.y)}
	in_window := app.view->convertPoint_toView(local, nil)
	app.event_number += 1
	pressure: f32 = 0 if kind == .LeftMouseUp else 1
	ev := AK.Event.mouseEventWithType(
		kind,
		in_window,
		{},
		0,
		app.window->windowNumber(),
		nil,
		NS.Integer(app.event_number),
		1,
		pressure,
	)
	if ev == nil {
		fail("could not create a mouse event")
		return
	}
	// objc_send needs constant selectors.
	#partial switch kind {
	case .LeftMouseDown:
		intrinsics.objc_send(nil, app.view, "mouseDown:", ev)
	case .LeftMouseDragged:
		intrinsics.objc_send(nil, app.view, "mouseDragged:", ev)
	case .LeftMouseUp:
		intrinsics.objc_send(nil, app.view, "mouseUp:", ev)
	}
}

near :: proc(a, b: f64) -> bool {
	return abs(a - b) <= TOLERANCE
}

// Main-thread timer (smoke only): advances the scripted scenario and enforces
// the deadline, independent of whether the view is currently producing frames.
smoke_tick :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	if app.stopping {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	check_gpu()
	if app.failed {
		return
	}
	if time.since(app.started) > SMOKE_DEADLINE {
		fail(fmt.tprintf(
			"smoke timeout in stage %v (frames=%d submitted=%d completed=%d)",
			app.stage, app.frames, sync.atomic_load(&app.gpu.submitted), sync.atomic_load(&app.gpu.completed),
		))
		return
	}
	// A frame counts only once it and everything before it finished on the GPU.
	settled := app.frames >= 1 && sync.atomic_load(&app.gpu.failed) == 0 && sync.atomic_load(&app.gpu.finished) >= app.frame_seq
	m := &app.model

	switch app.stage {
	case .Await_First_Frame:
		if app.frames == 0 {
			app.view->setNeedsDisplay(true) // an inactive app may not have drawn yet
		}
		if !settled || !m.published {
			return
		}
		fmt.printfln("smoke: first frame presented and completed on GPU (%d quads)", app.frame_quads)
		// Click the center of target A with a press and a release.
		lay := br.layout_for(m.published_w, m.published_h, m.published_card)
		a_pt := ui.Point{lay.a.left + lay.a.width / 2, lay.a.top + lay.a.height / 2}
		send_mouse(.LeftMouseDown, a_pt)
		if ui.window_focus(&m.win) != m.id_a || ui.window_capture(&m.win) != m.id_a {
			fail("smoke: pressing target A did not focus and capture it")
			return
		}
		send_mouse(.LeftMouseUp, a_pt)
		if ui.window_capture(&m.win) != ui.NO_ID {
			fail("smoke: releasing did not end capture")
			return
		}
		app.stage = .Await_Focus_Frame

	case .Await_Focus_Frame:
		// Focus outline: panel, A, B, card, blocker and four outline strips.
		if !settled || app.frame_focus != m.id_a || app.frame_quads != 9 {
			return
		}
		fmt.printfln("smoke: focus on target A shown in a completed frame (%d quads)", app.frame_quads)
		lay := br.layout_for(m.published_w, m.published_h, m.published_card)
		u := lay.u
		press := ui.Point{lay.card.left + 0.5 * u, lay.card.top + 0.25 * u}
		to := ui.Point{press.x + 0.5 * u, press.y + 1.5 * u}
		if !(to.y > lay.card.top + lay.card.height) {
			fail("smoke: drag target is not outside the card")
			return
		}
		origin := m.published_card
		app.expect_card = origin + (to - press)
		// The visible part is the moved card clipped by the panel.
		panel_r := lay.panel.left + lay.panel.width
		panel_b := lay.panel.top + lay.panel.height
		x0 := f64(max(app.expect_card.x, lay.panel.left))
		y0 := f64(max(app.expect_card.y, lay.panel.top))
		x1 := f64(min(app.expect_card.x + lay.card.width, panel_r))
		y1 := f64(min(app.expect_card.y + lay.card.height, panel_b))
		app.expect_rect = gm.Rect{x0, y0, x1 - x0, y1 - y0}

		send_mouse(.LeftMouseDown, press)
		if ui.window_capture(&m.win) != m.id_card {
			fail("smoke: pressing the card did not capture it")
			return
		}
		send_mouse(.LeftMouseDragged, to)
		if ui.window_capture(&m.win) != m.id_card {
			fail("smoke: capture lost while dragging outside the card")
			return
		}
		send_mouse(.LeftMouseUp, to)
		if ui.window_capture(&m.win) != ui.NO_ID || m.drag.active {
			fail("smoke: releasing did not end the drag")
			return
		}
		if !near(f64(m.card.x), f64(app.expect_card.x)) || !near(f64(m.card.y), f64(app.expect_card.y)) {
			fail(fmt.tprintf("smoke: model card %v, expected %v", m.card, app.expect_card))
			return
		}
		app.stage = .Await_Drag_Frame

	case .Await_Drag_Frame:
		e := app.expect_card
		if !settled || !near(f64(app.frame_card.x), f64(e.x)) || !near(f64(app.frame_card.y), f64(e.y)) {
			return
		}
		r, w := app.frame_card_rect, app.expect_rect
		if !app.frame_card_seen ||
		   !near(r.x, w.x) || !near(r.y, w.y) || !near(r.width, w.width) || !near(r.height, w.height) {
			fail(fmt.tprintf("smoke: card quad %v, expected %v", r, w))
			return
		}
		fmt.printfln(
			"smoke: card moved to %v and drawn at %v in a completed frame; closing",
			app.frame_card, r,
		)
		app.stage = .Closing
		app.window->close() // windowWillClose stops the loop

	case .Closing:
	}
}

// ---- lifecycle --------------------------------------------------------------

// Idempotent, nil-safe teardown in reverse creation order. Main thread.
teardown :: proc() {
	app.running = false // disable callbacks first
	if app.view != nil {
		app.view->setPaused(true)
		MTK.View_setOdinDelegate(app.view, nil)
	}
	if app.smoke_timer != nil {
		app.smoke_timer->invalidate()
		app.smoke_timer = nil
	}
	if app.window != nil {
		app.window->setDelegate(nil)
		app.window->setContentView(nil)
	}
	// Close the UI while the sink is still live: removal may emit Cancel, Blur.
	br.model_close(&app.model)

	// Wait for every handler to finish so none runs against freed state.
	start := time.now()
	for sync.atomic_load(&app.gpu.finished) < sync.atomic_load(&app.gpu.submitted) {
		if time.since(start) > DRAIN_DEADLINE {
			fmt.eprintln("gekko bridge demo: timed out waiting for in-flight GPU work")
			app.failed = true
			break
		}
		time.sleep(time.Millisecond)
	}
	if sync.atomic_load(&app.gpu.err_state) == 2 {
		fmt.eprintfln("gekko bridge demo: GPU failure: %s", string(app.gpu.err_text[:app.gpu.err_len]))
		app.failed = true
	}
	if !gm.renderer_destroy_checked(&app.renderer) {
		// The renderer and what its submissions use stay in `app` until the process ends.
		fmt.eprintln("gekko bridge demo: GPU drain could not be established")
		app.failed = true
		return
	}

	if app.window_delegate != nil {
		app.window_delegate->release()
		app.window_delegate = nil
	}
	if app.view != nil {
		app.view->release()
		app.view = nil
	}
	if app.window != nil {
		app.window->release()
		app.window = nil
	}
	if app.gpu_block != nil {
		app.gpu_block->release()
		app.gpu_block = nil
	}
	if app.smoke_block != nil {
		app.smoke_block->release()
		app.smoke_block = nil
	}
}

// Builds everything; on false the caller runs `teardown` to unwind what exists.
startup :: proc() -> bool {
	if !br.model_init(&app.model) {
		fmt.eprintln("gekko bridge demo: model initialization failed")
		return false
	}
	if status, err := gm.renderer_init_checked(&app.renderer); status != .Ready {
		fmt.eprintln("gekko bridge demo:", status, err)
		delete(err)
		return false
	}

	block := NS.Block_createLocalWithParam(&app.gpu, gpu_completed)
	if block == nil {
		fmt.eprintln("gekko bridge demo: completion block allocation failed")
		return false
	}
	app.gpu_block = block

	cls := make_view_class()
	if cls == nil {
		fmt.eprintln("gekko bridge demo: view class registration failed")
		return false
	}

	frame := NS.Rect{{0, 0}, INITIAL_SIZE}
	app.window = AK.Window.alloc()->initWithContentRect(
		frame,
		{.Titled, .Closable, .Resizable, .Miniaturizable},
		.Buffered,
		false,
	)
	if app.window == nil {
		fmt.eprintln("gekko bridge demo: window allocation failed")
		return false
	}
	app.window->setReleasedWhenClosed(false)
	app.window->setTitle(NS.AT("Gekko bridge: window to Metal"))

	// [[GekkoBridgeView alloc] initWithFrame:device:]
	raw := intrinsics.objc_send(^MTK.View, (^MTK.View)(cls), "alloc")
	if raw == nil {
		fmt.eprintln("gekko bridge demo: view allocation failed")
		return false
	}
	app.view = raw->initWithFrame(frame, app.renderer.device)
	if app.view == nil {
		fmt.eprintln("gekko bridge demo: view initialization failed")
		return false
	}
	app.view->setColorPixelFormat(gm.PIXEL_FORMAT)
	app.view->setSampleCount(1)
	app.view->setAutoResizeDrawable(true)
	app.view->setEnableSetNeedsDisplay(true) // display on demand
	app.view->setPaused(true)

	app.window_delegate = AK.window_delegate_register_and_alloc(
		{
			windowDidBecomeKey = proc(_: ^NS.Notification) {
				if app.running {
					br.model_become_key(&app.model)
					request_display()
				}
			},
			// Cancel capture, then clear focus, immediately.
			windowDidResignKey = proc(_: ^NS.Notification) {
				if app.running {
					br.model_resign(&app.model)
					request_display()
				}
			},
			windowWillClose = proc(_: ^NS.Notification) {
				// Stop callbacks first, then end the loop and wake it.
				stop_loop()
			},
		},
		"GekkoBridgeWindowDelegate",
		context,
	)
	if app.window_delegate == nil {
		fmt.eprintln("gekko bridge demo: window delegate allocation failed")
		return false
	}

	app.delegate = MTK.OdinViewDelegate {
		drawInMTKView          = draw_in_view,
		drawableSizeWillChange = drawable_size_will_change,
		user_data              = &app,
	}
	MTK.View_setOdinDelegate(app.view, &app.delegate)
	app.window->setContentView(app.view)
	app.window->setDelegate(app.window_delegate)

	if app.smoke {
		app.started = time.now()
		tblock := NS.Block_createLocalWithParam(nil, smoke_tick)
		if tblock == nil {
			fmt.eprintln("gekko bridge demo: smoke block allocation failed")
			return false
		}
		app.smoke_block = tblock
		app.smoke_timer = NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast tblock)
		if app.smoke_timer == nil {
			fmt.eprintln("gekko bridge demo: smoke timer allocation failed")
			return false
		}
	}
	return true
}

run_app :: proc() -> int {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	for arg in os.args[1:] {
		if arg == "--smoke" {
			app.smoke = true
		} else {
			fmt.eprintln("gekko bridge demo: unknown argument:", arg)
			return 2
		}
	}

	nsapp := AK.Application.sharedApplication()
	nsapp->setActivationPolicy(.Regular)

	if startup() {
		app.running = true
		app.window->makeKeyAndOrderFront(nil)
		app.window->makeFirstResponder(app.view)
		if !app.smoke {nsapp->activate()}
		app.view->setNeedsDisplay(true)
		nsapp->run()
		if app.smoke && !app.failed && app.stage != .Closing {
			fmt.eprintfln("smoke closed early in stage %v", app.stage)
			app.failed = true
		}
	} else {
		app.failed = true
	}
	teardown()
	return 1 if app.failed else 0
}

main :: proc() {
	if code := run_app(); code != 0 {
		os.exit(code)
	}
}
