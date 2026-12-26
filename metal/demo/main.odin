#+build darwin
package main

// Runnable AppKit + MetalKit demo. Building never launches it; run the binary
// explicitly (.raven/metal-demo) to open the window. Default launch is interactive.
//
// `--smoke` runs unattended: render and present, observe a completed GPU submission,
// request a resize, observe a resized frame that also completed on the GPU, then close the
// window. Exit status 0 means every step was observed; anything else is a failure.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:time"
import gm ".."
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"

SMOKE_DEADLINE :: 20 * time.Second
DRAIN_DEADLINE :: 5 * time.Second
INITIAL_SIZE :: NS.Size{800, 600}
SMOKE_RESIZE_TO :: NS.Size{640, 480}

// Written by Metal completion threads, read on the main thread. Fixed address, no
// borrowed frame memory is captured.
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
	Await_First_Completion,
	Await_Resized_Frame,
	Await_Resized_Completion,
	Closing,
}

App :: struct {
	renderer:       gm.Renderer,
	window:         ^AK.Window,
	view:           ^MTK.View,
	window_delegate: ^AK.WindowDelegate,
	delegate:       MTK.OdinViewDelegate, // stable address until detached
	gpu:            Gpu_Stats,
	gpu_block:      ^NS.Block, // owned block; each command retains its own reference
	smoke_block:    ^NS.Block,
	smoke_timer:    ^NS.Timer,
	failed:         bool,
	stopping:       bool,
	// Last presented frame (main thread only).
	frames:         int,
	last_px:        [2]int,
	// Smoke state.
	smoke:          bool,
	stage:          Smoke_Stage,
	started:        time.Time,
	first_px:       [2]int,
	resized_px:     [2]int,
	resize_mark:    u32, // submissions count when the resized frame was committed
}

// Single instance with a stable address; callbacks reach it through user_data.
app: App

// Posts a dummy event so `run` returns even when no user event is pending.
// Main thread only.
stop_loop :: proc() {
	if app.stopping {
		return
	}
	app.stopping = true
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
	fmt.eprintln("gekko metal demo:", msg)
	app.failed = true
	stop_loop()
}

// Metal completion thread: record the outcome atomically. No context, no frame memory.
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

draw_in_view :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View) {
	context = runtime.default_context()
	a := (^App)(self.user_data)
	if a.renderer.state != .Ready || a.failed || a.stopping {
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
		return // transient mismatch; retry on a later callback
	}
	px_w, px_h := int(tex->width()), int(tex->height())
	if px_w <= 0 || px_h <= 0 {
		return // zero extent during live resize or minimize: skip, not an error
	}
	lw, lh := f64(bounds.size.width), f64(bounds.size.height)
	if math.is_inf(lw) || math.is_inf(lh) || !(lw > 0) || !(lh > 0) {
		return
	}

	scene: [6]gm.Quad
	build_scene(lw, lh, &scene)

	cmd := a.renderer.queue->commandBuffer()
	if cmd == nil {
		fail("command buffer allocation failed")
		return
	}
	ok, err := gm.encode_quads(&a.renderer, cmd, rpd, lw, lh, scene[:], MTL.ClearColor{0.08, 0.08, 0.1, 1})
	if !ok {
		// Nothing committed: the buffer is abandoned.
		fail(err)
		return
	}
	cmd->presentDrawable(drawable)
	cmd->addCompletedHandler(auto_cast a.gpu_block) // ^Block -> ^Objc_Block; copied by Metal
	sync.atomic_add(&a.gpu.submitted, 1)
	cmd->commit()

	a.frames += 1
	a.last_px = {px_w, px_h}
	if a.smoke && a.stage == .Await_Resized_Frame && a.last_px != a.first_px {
		a.resized_px = a.last_px
		a.resize_mark = sync.atomic_load(&a.gpu.submitted)
		a.stage = .Await_Resized_Completion
	}
}

drawable_size_will_change :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View, size: NS.Size) {
	// Layout is derived from bounds on every draw; nothing is cached.
}

// Main-thread timer (smoke only): advances the scripted scenario and enforces the deadline,
// independent of whether the view is currently producing frames.
smoke_tick :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	if app.stopping {
		return
	}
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
	switch app.stage {
	case .Await_First_Completion:
		if app.frames >= 1 && sync.atomic_load(&app.gpu.completed) >= 1 {
			app.first_px = app.last_px
			fmt.printfln("smoke: first frame %dx%d px presented and completed on GPU", app.first_px[0], app.first_px[1])
			app.stage = .Await_Resized_Frame
			app.window->setContentSize(SMOKE_RESIZE_TO)
		}
	case .Await_Resized_Frame:
	// advanced from draw_in_view when a frame with a different pixel size is committed
	case .Await_Resized_Completion:
		if sync.atomic_load(&app.gpu.finished) >= app.resize_mark {
			if sync.atomic_load(&app.gpu.failed) != 0 {
				check_gpu()
				return
			}
			fmt.printfln(
				"smoke: resized frame %dx%d px (was %dx%d) completed on GPU; closing",
				app.resized_px[0], app.resized_px[1], app.first_px[0], app.first_px[1],
			)
			app.stage = .Closing
			app.window->close() // windowWillClose stops the loop
		}
	case .Closing:
	}
}

// Idempotent, nil-safe teardown in reverse creation order. Main thread.
teardown :: proc() {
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

	// Wait for every handler to finish so none runs against freed state.
	deadline := time.now()
	for sync.atomic_load(&app.gpu.finished) < sync.atomic_load(&app.gpu.submitted) {
		if time.since(deadline) > DRAIN_DEADLINE {
			fmt.eprintln("gekko metal demo: timed out waiting for in-flight GPU work")
			app.failed = true
			break
		}
		time.sleep(time.Millisecond)
	}
	if sync.atomic_load(&app.gpu.err_state) == 2 {
		fmt.eprintfln("gekko metal demo: GPU failure: %s", string(app.gpu.err_text[:app.gpu.err_len]))
		app.failed = true
	}
	if !gm.renderer_destroy_checked(&app.renderer) {
		// The renderer and what its submissions use stay in `app` until the process ends.
		fmt.eprintln("gekko metal demo: GPU drain could not be established")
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
	if status, err := gm.renderer_init_checked(&app.renderer); status != .Ready {
		fmt.eprintln("gekko metal demo:", status, err)
		delete(err)
		return false
	}

	block := NS.Block_createLocalWithParam(&app.gpu, gpu_completed)
	if block == nil {
		fmt.eprintln("gekko metal demo: completion block allocation failed")
		return false
	}
	app.gpu_block = block

	frame := NS.Rect{{0, 0}, INITIAL_SIZE}
	app.window = AK.Window.alloc()->initWithContentRect(
		frame,
		{.Titled, .Closable, .Resizable, .Miniaturizable},
		.Buffered,
		false,
	)
	if app.window == nil {
		fmt.eprintln("gekko metal demo: window allocation failed")
		return false
	}
	app.window->setReleasedWhenClosed(false)
	app.window->setTitle(NS.AT("Gekko Metal quads"))

	app.view = MTK.View.alloc()->initWithFrame(frame, app.renderer.device)
	if app.view == nil {
		fmt.eprintln("gekko metal demo: view allocation failed")
		return false
	}
	app.view->setColorPixelFormat(gm.PIXEL_FORMAT)
	app.view->setSampleCount(1)
	app.view->setAutoResizeDrawable(true)
	app.view->setEnableSetNeedsDisplay(false)
	app.view->setPaused(false)

	app.window_delegate = AK.window_delegate_register_and_alloc(
		{
			windowWillClose = proc(_: ^NS.Notification) {
				// Stop callbacks first, then end the loop and wake it.
				stop_loop()
			},
		},
		"GekkoWindowDelegate",
		context,
	)
	if app.window_delegate == nil {
		fmt.eprintln("gekko metal demo: window delegate allocation failed")
		return false
	}

	app.delegate = MTK.OdinViewDelegate {
		drawInMTKView          = draw_in_view,
		drawableSizeWillChange = drawable_size_will_change,
		user_data              = &app,
	}
	MTK.View_setOdinDelegate(app.view, &app.delegate)

	app.window->setContentView(app.view) // content view autoresizes with the window
	app.window->setDelegate(app.window_delegate)

	if app.smoke {
		app.started = time.now()
		tblock := NS.Block_createLocalWithParam(nil, smoke_tick)
		if tblock == nil {
			fmt.eprintln("gekko metal demo: smoke block allocation failed")
			return false
		}
		app.smoke_block = tblock
		app.smoke_timer = NS.Timer.scheduledTimerWithTimeInterval_repeats_block(
			0.05,
			true,
			auto_cast tblock,
		)
		if app.smoke_timer == nil {
			fmt.eprintln("gekko metal demo: smoke timer allocation failed")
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
			fmt.eprintln("gekko metal demo: unknown argument:", arg)
			return 2
		}
	}

	nsapp := AK.Application.sharedApplication()
	nsapp->setActivationPolicy(.Regular)

	if startup() {
		app.window->makeKeyAndOrderFront(nil)
		if !app.smoke {nsapp->activate()}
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
