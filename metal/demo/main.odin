package main

// Runnable AppKit + MetalKit demo. Building never launches it; run the binary
// explicitly (.raven/metal-demo) to open the window.

import "base:runtime"
import "core:fmt"
import "core:os"
import gm ".."
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"

App :: struct {
	renderer:    gm.Renderer,
	window:      ^AK.Window,
	view:        ^MTK.View,
	delegate:    MTK.OdinViewDelegate, // stable address until detached
	last_cmd:    ^MTL.CommandBuffer, // retained last submission
	failed:      bool,
}

// Single instance with a stable address; callbacks reach it through user_data.
app: App

fail :: proc(msg: string) {
	fmt.eprintln("gekko metal demo:", msg)
	app.failed = true
	AK.Application.sharedApplication()->stop(nil)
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
	if a.renderer.state != .Ready || a.failed {
		return
	}

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	// Read bounds, pass and drawable from the same view cycle; never cache them.
	bounds := view->bounds()
	rpd := view->currentRenderPassDescriptor()
	drawable := view->currentDrawable()
	if rpd == nil || drawable == nil {
		return
	}
	if rpd->colorAttachments()->object(0)->texture() != drawable->texture() {
		return // transient mismatch; retry on a later callback
	}
	lw, lh := f64(bounds.size.width), f64(bounds.size.height)
	if !(lw > 0) || !(lh > 0) {
		return
	}

	scene: [6]gm.Quad
	build_scene(lw, lh, &scene)

	// Standard retained-reference command buffer, as designed.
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
	cmd->retain()
	cmd->commit()
	if a.last_cmd != nil {
		if a.last_cmd->status() == .Error {
			fail("GPU command buffer error")
		}
		a.last_cmd->release()
	}
	a.last_cmd = cmd
}

drawable_size_will_change :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View, size: NS.Size) {
	// Layout is derived from bounds on every draw; nothing is cached.
}

shutdown :: proc() {
	if app.view != nil {
		app.view->setPaused(true)
		app.view->setDelegate(nil)
	}
	if app.last_cmd != nil {
		app.last_cmd->waitUntilCompleted()
		if app.last_cmd->status() == .Error {
			fmt.eprintln("gekko metal demo: last submission failed")
			app.failed = true
		}
		app.last_cmd->release()
		app.last_cmd = nil
	}
	gm.renderer_destroy(&app.renderer)
	if app.view != nil {
		app.view->release()
		app.view = nil
	}
}

main :: proc() {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	nsapp := AK.Application.sharedApplication()
	nsapp->setActivationPolicy(.Regular)

	if err := gm.renderer_init(&app.renderer); err != "" {
		fmt.eprintln("gekko metal demo:", err)
		os.exit(1)
	}

	frame := NS.Rect{{0, 0}, {800, 600}}
	app.window = AK.Window.alloc()->initWithContentRect(
		frame,
		{.Titled, .Closable, .Resizable, .Miniaturizable},
		.Buffered,
		false,
	)
	app.window->setReleasedWhenClosed(false)
	app.window->setTitle(NS.AT("Gekko Metal quads"))

	app.view = MTK.View.alloc()->initWithFrame(frame, app.renderer.device)
	app.view->setColorPixelFormat(gm.PIXEL_FORMAT)
	app.view->setSampleCount(1)
	app.view->setAutoResizeDrawable(true)
	app.view->setEnableSetNeedsDisplay(false)
	app.view->setPaused(false)

	app.delegate = MTK.OdinViewDelegate {
		drawInMTKView          = draw_in_view,
		drawableSizeWillChange = drawable_size_will_change,
		user_data              = &app,
	}
	MTK.View_setOdinDelegate(app.view, &app.delegate)

	app.window->setContentView(app.view) // content view autoresizes with the window

	wd := AK.window_delegate_register_and_alloc(
		{
			windowWillClose = proc(_: ^NS.Notification) {
				// Stop callbacks first, then end the loop.
				app.view->setPaused(true)
				app.view->setDelegate(nil)
				AK.Application.sharedApplication()->stop(nil)
			},
		},
		"GekkoWindowDelegate",
		context,
	)
	app.window->setDelegate(wd)
	app.window->makeKeyAndOrderFront(nil)
	nsapp->activate()

	nsapp->run()

	shutdown()
	app.window->release()
	if app.failed {
		os.exit(1)
	}
}
