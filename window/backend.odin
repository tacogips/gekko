#+build darwin
#+private
package window

// Production Backend: native resource slots and loop control for AppKit + MetalKit.
// Everything runs on the main thread except `gpu_completed`.

import "base:intrinsics"
import "base:runtime"
import gm "../metal"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

appkit_backend := Backend {
	preflight    = ak_preflight,
	acquire      = ak_acquire,
	release      = ak_release,
	quiesce      = ak_quiesce,
	detach       = ak_detach,
	close_native = ak_close_native,
	prepare_loop = ak_prepare_loop,
	front        = ak_front,
	sample       = ak_sample,
	display      = ak_display,
	run_loop     = ak_run_loop,
	loop_stop    = ak_loop_stop,
	loop_wake    = ak_loop_wake,
	native       = ak_native,
	renderer     = ak_renderer,
	frame_begin  = ak_frame_begin,
	frame_attach = ak_frame_attach,
	frame_commit = ak_frame_commit,
	frame_abandon = ak_frame_abandon,
}

// ---- resident variant ------------------------------------------------------------------
//
// The production backend for `run_resident`. It differs from `appkit_backend` in exactly
// three entries: preflight only inspects an existing accessory application and never
// changes policy, detach also orders a still-open window out after the ordinary detach, and
// update refreshes display state from the owner. The loop entries stay but are never used.

resident_backend := Backend {
	preflight    = ak_resident_preflight,
	acquire      = ak_acquire,
	release      = ak_release,
	quiesce      = ak_quiesce,
	detach       = ak_resident_detach,
	close_native = ak_close_native,
	prepare_loop = ak_prepare_loop,
	front        = ak_front,
	sample       = ak_sample,
	display      = ak_display,
	run_loop     = ak_run_loop,
	loop_stop    = ak_loop_stop,
	loop_wake    = ak_loop_wake,
	native       = ak_native,
	renderer     = ak_renderer,
	frame_begin  = ak_frame_begin,
	frame_attach = ak_frame_attach,
	frame_commit = ak_frame_commit,
	frame_abandon = ak_frame_abandon,
	update       = ak_update,
}

foreign import resident_system "system:System.framework"

@(private = "file", default_calling_convention = "c")
foreign resident_system {
	dlsym :: proc(handle: rawptr, name: cstring) -> rawptr ---
}

RESIDENT_POLICY_ACCESSORY :: 1 // NSApplicationActivationPolicyAccessory

// The application singleton if one already exists. Never creates it: reading the NSApp
// global does not call sharedApplication.
existing_app :: proc() -> ^NS.Object {
	p := dlsym(rawptr(~uintptr(1)), "NSApp") // RTLD_DEFAULT
	if p == nil {
		return nil
	}
	return (^^NS.Object)(p)^
}

// Rechecks main thread, an existing accessory application and that no external loop is
// running. Changes nothing.
ak_resident_preflight :: proc(b: ^Backend) -> Failure {
	if !bool(NS.Thread.isMainThreadStatic()) {
		return .Not_Main_Thread
	}
	app := existing_app()
	if app == nil {
		return .Bad_Config
	}
	if intrinsics.objc_send(NS.Integer, app, "activationPolicy") != NS.Integer(RESIDENT_POLICY_ACCESSORY) {
		return .Bad_Config
	}
	if intrinsics.objc_send(bool, app, "isRunning") {
		return .Nested_Run
	}
	return .None
}

// Ordinary detach first, so bound callbacks are disconnected. Only then is a window that is
// still open ordered out: the synchronous resign and tracking messages that causes find no
// bound session. A natively closed window is already out.
ak_resident_detach :: proc(b: ^Backend, w: ^Window) {
	ak_detach(b, w)
	ns := &w.native_state
	if .View in w.acquired && !w.native_closed && ns.window != nil {
		ns.window->orderOut(nil)
	}
}

// Retained variant: the same production backend except detach also clears the
// view ivar and orders a still-open window out, so synchronous resign and
// tracking callbacks during orderOut see no bound session. `ak_detach` itself
// is unchanged for ordinary and resident callers.
retained_backend := Backend {
	preflight    = ak_preflight,
	acquire      = ak_acquire,
	release      = ak_release,
	quiesce      = ak_quiesce,
	detach       = ak_retained_detach,
	close_native = ak_close_native,
	prepare_loop = ak_prepare_loop,
	front        = ak_front,
	sample       = ak_sample,
	display      = ak_display,
	run_loop     = ak_run_loop,
	loop_stop    = ak_loop_stop,
	loop_wake    = ak_loop_wake,
	native       = ak_native,
	renderer     = ak_renderer,
	frame_begin  = ak_frame_begin,
	frame_attach = ak_frame_attach,
	frame_commit = ak_frame_commit,
	frame_abandon = ak_frame_abandon,
}

// Ordinary detach first (delegates off, tracking removed, delegate ivar nil),
// then clear the view backlink `ak_detach` leaves set, then order a still-open
// window out. Nil native objects (partial acquisition or an injected fake
// view) are tolerated.
ak_retained_detach :: proc(b: ^Backend, w: ^Window) {
	ak_detach(b, w)
	ns := &w.native_state
	if ns.view != nil {
		unbind_view(ns.view)
	}
	if .View in w.acquired && !w.native_closed && ns.window != nil {
		ns.window->orderOut(nil)
	}
}

ak_update :: proc(b: ^Backend, w: ^Window) {
	if app := existing_app(); app != nil {
		intrinsics.objc_send(nil, app, "updateWindows")
	}
}

ak_preflight :: proc(b: ^Backend) -> Failure {
	if !bool(NS.Thread.isMainThreadStatic()) {
		return .Not_Main_Thread
	}
	nsapp := AK.Application.sharedApplication()
	if nsapp->isRunning() {
		return .Nested_Run
	}
	nsapp->setActivationPolicy(.Regular)
	return .None
}

// ---- GPU completion (Metal thread) ---------------------------------------------

// Restores a default context, uses a pool and touches only stable GPU accounting.
gpu_completed :: proc "c" (user_data: rawptr, cmd: ^MTL.CommandBuffer) {
	context = runtime.default_context()
	s := (^Gpu_Stats)(user_data)
	NS.scoped_autoreleasepool()
	if cmd->status() == .Completed {
		gpu_record(s, true, "")
	} else {
		text := "command buffer ended without Completed status"
		if e := cmd->error(); e != nil {
			text = e->localizedDescription()->odinString()
		}
		gpu_record(s, false, text)
	}
}

// ---- acquisition ----------------------------------------------------------------

record_diag :: proc(w: ^Window, text: string) {
	if w.diag_len == 0 {
		n := min(len(text), len(w.diag))
		copy(w.diag[:n], text[:n])
		w.diag_len = n
	}
}

// A failed slot rolls back its own partial resources: the core releases only slots that
// were fully acquired.
ak_acquire :: proc(b: ^Backend, w: ^Window, slot: Slot) -> bool {
	if ak_acquire_slot(b, w, slot) {
		return true
	}
	if slot == .Delegates {
		ak_detach(b, w)
	}
	ak_release(b, w, slot)
	return false
}

ak_acquire_slot :: proc(b: ^Backend, w: ^Window, slot: Slot) -> bool {
	ns := &w.native_state
	switch slot {
	case .Renderer:
		if err := gm.renderer_init(&ns.renderer); err != "" {
			record_diag(w, err)
			delete(err)
			return false
		}
		return true

	case .Block:
		block := NS.Block_createLocalWithParam(&w.gpu, gpu_completed)
		if block == nil {
			return false
		}
		ns.gpu_block = block
		return true

	case .View:
		cls, cerr := view_class_for(w.config.key_mode, w.config.installer)
		if cerr != .None {
			record_diag(w, "view class registration failed")
			return false
		}
		ns.cls = cls
		frame := NS.Rect{{0, 0}, {NS.Float(w.config.width), NS.Float(w.config.height)}}
		win := AK.Window.alloc()->initWithContentRect(frame, {.Titled, .Closable, .Resizable, .Miniaturizable}, .Buffered, false)
		if win == nil {
			return false
		}
		ns.window = win
		win->setReleasedWhenClosed(false)
		if len(w.config.title) > 0 {
			title := NS.String.alloc()->initWithOdinString(w.config.title)
			if title != nil {
				win->setTitle(title)
				title->release()
			}
		}
		raw := intrinsics_alloc_view(cls)
		if raw == nil {
			return false
		}
		view := raw->initWithFrame(frame, ns.renderer.device)
		if view == nil {
			return false
		}
		ns.view = view
		view->setColorPixelFormat(gm.PIXEL_FORMAT)
		view->setSampleCount(1)
		view->setAutoResizeDrawable(true)
		view->setPaused(true)
		view->setEnableSetNeedsDisplay(true)
		return true

	case .Delegates:
		dcls := window_delegate_class()
		if dcls == nil {
			return false
		}
		del := intrinsics_alloc_object(dcls)
		if del == nil {
			return false
		}
		ns.window_delegate = del
		if sp := slot_for(del, DELEGATE_IVAR); sp != nil {
			sp^ = w
		} else {
			return false
		}
		if !bind_view(ns.view, w) {
			return false
		}
		ns.bound = true
		ns.view_delegate = MTK.OdinViewDelegate {
			drawInMTKView          = ak_draw_in_view,
			drawableSizeWillChange = ak_drawable_size_will_change,
			user_data              = w,
		}
		MTK.View_setOdinDelegate(ns.view, &ns.view_delegate)
		ns.view_delegate_set = true
		ns.window->setContentView(ns.view)
		ns.window->setAcceptsMouseMovedEvents(true)
		area := AK.TrackingArea.alloc()->initWithRect(
			ns.view->bounds(),
			{.MouseEnteredAndExited, .MouseMoved, .ActiveAlways, .InVisibleRect},
			ns.view,
			nil,
		)
		if area == nil {
			return false
		}
		ns.tracking = area
		ns.view->addTrackingArea(area)
		ns.window->setDelegate((^AK.WindowDelegate)(del))
		return true

	case .Timer:
		block := NS.Block_createLocalWithParam(w, ak_health_tick)
		if block == nil {
			return false
		}
		ns.timer_block = block
		timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(HEALTH_INTERVAL, true, auto_cast block)
		if timer == nil {
			return false
		}
		timer->retain() // kept beyond the pool that scheduled it
		ns.timer = timer
		return true
	}
	return false
}

// Idempotent per slot; the core calls it at most once per acquired slot.
ak_release :: proc(b: ^Backend, w: ^Window, slot: Slot) {
	ns := &w.native_state
	switch slot {
	case .Timer:
		if ns.timer != nil {
			ns.timer->invalidate()
			ns.timer->release()
			ns.timer = nil
		}
		if ns.timer_block != nil {
			ns.timer_block->release()
			ns.timer_block = nil
		}
	case .Delegates:
		if ns.tracking != nil {
			ns.tracking->release()
			ns.tracking = nil
		}
		if ns.window_delegate != nil {
			ns.window_delegate->release()
			ns.window_delegate = nil
		}
	case .View:
		if ns.view != nil {
			unbind_view(ns.view)
		}
		if ns.window != nil {
			// Also on the native-close path, where ak_close_native is skipped.
			ns.window->setDelegate(nil)
			ns.window->setContentView(nil)
		}
		if ns.view != nil {
			ns.view->release()
			ns.view = nil
		}
		if ns.window != nil {
			ns.window->release()
			ns.window = nil
		}
	case .Block:
		if ns.gpu_block != nil {
			ns.gpu_block->release()
			ns.gpu_block = nil
		}
	case .Renderer:
		gm.renderer_destroy(&ns.renderer) // only after the drain barrier
	}
}

// Stop gate: pause delivery and invalidate the timer. The MTK delegate stays set until
// `detach` so a draw callback that stopped the session is never freed under its feet.
ak_quiesce :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	if ns.view != nil {
		ns.view->setPaused(true)
	}
	if ns.timer != nil {
		ns.timer->invalidate()
	}
}

// Delegates off, tracking removed, backlinks cleared; the view is unbound at release.
ak_detach :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	if ns.window != nil {
		ns.window->setDelegate(nil)
	}
	if ns.window_delegate != nil {
		if slot := slot_for(ns.window_delegate, DELEGATE_IVAR); slot != nil {
			slot^ = nil
		}
	}
	if ns.view != nil {
		if ns.tracking != nil {
			ns.view->removeTrackingArea(ns.tracking)
		}
		if ns.view_delegate_set {
			MTK.View_setOdinDelegate(ns.view, nil)
			ns.view_delegate_set = false
		}
		ns.view->setPaused(true)
	}
	ns.bound = false
}

// Called after the host close hook: clear the view's slot, disconnect content and close
// a still-open window with callbacks already disabled.
ak_close_native :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	if ns.view != nil {
		unbind_view(ns.view)
	}
	if ns.window != nil {
		ns.window->setDelegate(nil)
		ns.window->setContentView(nil)
		ns.window->close()
	}
}

// ---- loop -----------------------------------------------------------------------

ak_prepare_loop :: proc(b: ^Backend, w: ^Window) -> bool {
	ev := AK.Event.otherEventWithType(.ApplicationDefined, {0, 0}, {}, 0, 0, nil, 0, 0, 0)
	if ev == nil {
		return false
	}
	w.native_state.wake_event = ev
	return true
}

ak_run_loop :: proc(b: ^Backend, w: ^Window) {
	AK.Application.sharedApplication()->run()
}

ak_loop_stop :: proc(b: ^Backend, w: ^Window) {
	AK.Application.sharedApplication()->stop(nil)
}

// Posts the prepared benign event at the front so an idle loop returns. Never input.
ak_loop_wake :: proc(b: ^Backend, w: ^Window) -> bool {
	ev := w.native_state.wake_event
	if ev == nil {
		return false
	}
	AK.Application.sharedApplication()->postEvent(ev, true)
	return true
}

ak_native :: proc(b: ^Backend, w: ^Window) -> Native {
	return Native{window = w.native_state.window, view = w.native_state.view}
}

ak_renderer :: proc(b: ^Backend, w: ^Window) -> ^gm.Renderer {
	return &w.native_state.renderer
}

// Fronts the window, makes the view first responder, activates only when requested and
// rechecks key and responder state.
ak_front :: proc(b: ^Backend, w: ^Window) -> bool {
	ns := &w.native_state
	ns.window->makeKeyAndOrderFront(nil)
	if w.stopped { // a reentrant focus hook may have requested close
		return true
	}
	if !bool(ns.window->makeFirstResponder(ns.view)) {
		return w.stopped
	}
	if w.stopped {
		return true
	}
	if w.config.activate {
		AK.Application.sharedApplication()->activate()
	}
	if w.stopped {
		return true
	}
	focus_sync(w)
	return true
}

// Bounds, backing scale and drawable size sampled together.
ak_sample :: proc(b: ^Backend, w: ^Window) -> (Metrics, bool) {
	ns := &w.native_state
	if ns.view == nil || ns.window == nil {
		return {}, false
	}
	bounds := ns.view->bounds()
	ds := ns.view->drawableSize()
	scale := f64(ns.window->backingScaleFactor())
	pw, ph, ok := pixel_extent(f64(ds.width), f64(ds.height))
	if !ok {
		return {}, false
	}
	return Metrics{width = f64(bounds.size.width), height = f64(bounds.size.height), scale = scale, pixel_w = pw, pixel_h = ph}, true
}

ak_display :: proc(b: ^Backend, w: ^Window) {
	if v := w.native_state.view; v != nil {
		v->setNeedsDisplay(true)
	}
}

// ---- view delegate and health timer ----------------------------------------------

ak_draw_in_view :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View) {
	context = runtime.default_context()
	w := (^Window)(self.user_data)
	if w == nil || !w.native_state.bound || w.native_state.view != view {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	window_poll(w)
	window_frame_cycle(w)
}

ak_drawable_size_will_change :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View, size: NS.Size) {
	context = runtime.default_context()
	w := (^Window)(self.user_data)
	if w == nil || !w.native_state.bound || w.native_state.view != view {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	window_geometry_changed(w)
}

// Checks asynchronous failure even while clean and retries pending drawable misses at
// bounded frequency. Never requests clean or host-deferred frames.
ak_health_tick :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	w := (^Window)(user_data)
	if w == nil || w.phase == .Closed || w.phase == .New {
		return
	}
	// Only the timer this session currently owns may poll or retry; an old sender must not
	// touch reused storage.
	if !w.native_state.bound || timer == nil || w.native_state.timer != timer {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	window_health_tick(w)
}

// ---- frame ---------------------------------------------------------------------

ak_frame_begin :: proc(b: ^Backend, w: ^Window, f: ^Frame) -> Frame_Decision {
	ns := &w.native_state
	ns.cmd = nil
	ns.drawable = nil
	view := ns.view
	if view == nil || ns.renderer.state != .Ready {
		return .Skip
	}
	bounds := view->bounds()
	rpd := view->currentRenderPassDescriptor()
	drawable := view->currentDrawable() // never reused across cycles
	p: Frame_Probe
	p.has_pass = rpd != nil
	p.has_drawable = drawable != nil
	lw, lh := f64(bounds.size.width), f64(bounds.size.height)
	p.logical_ok = finite(lw) && finite(lh) && lw > 0 && lh > 0
	if ns.window == nil {
		return .Skip
	}
	scale := f64(ns.window->backingScaleFactor())
	if p.has_pass && p.has_drawable {
		tex := drawable->texture()
		p.has_texture = tex != nil
		if tex != nil {
			att := rpd->colorAttachments()->object(0)->texture()
			p.attach_matches = att == tex
			p.tex_w, p.tex_h = int(tex->width()), int(tex->height())
			p.device_ok = tex->device() == ns.renderer.device
			p.format_ok = tex->pixelFormat() == gm.PIXEL_FORMAT
			p.samples_ok = tex->sampleCount() == 1
			ds := view->drawableSize()
			p.stale = !finite(f64(ds.width)) || !finite(f64(ds.height)) ||
				abs(f64(p.tex_w) - f64(ds.width)) > 1 || abs(f64(p.tex_h) - f64(ds.height)) > 1
		}
	}
	decision := frame_decide(p)
	if decision != .Draw {
		return decision
	}
	cmd := ns.renderer.queue->commandBuffer()
	if cmd == nil {
		window_fail(w, .Command_Buffer, "command buffer allocation failed")
		return .Fail
	}
	if cmd->status() != .NotEnqueued || cmd->device() != ns.renderer.device {
		window_fail(w, .Frame_Contract, "command buffer is not a fresh buffer of the renderer device")
		return .Fail
	}
	ns.cmd = cmd
	ns.drawable = drawable
	f.command_buffer = cmd
	f.pass = rpd
	// Actual pixels for projection; never assume exactly W x scale after rounding.
	f.metrics = Metrics{width = lw, height = lh, scale = scale, pixel_w = p.tex_w, pixel_h = p.tex_h}
	return .Draw
}

ak_frame_attach :: proc(b: ^Backend, w: ^Window) -> bool {
	ns := &w.native_state
	if ns.cmd == nil || ns.drawable == nil || w.stopped {
		return false
	}
	if ns.cmd->status() != .NotEnqueued {
		return false // the host enqueued or committed it
	}
	ns.cmd->presentDrawable(ns.drawable)
	ns.cmd->addCompletedHandler(auto_cast ns.gpu_block) // copied by Metal
	return true
}

ak_frame_commit :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	cmd := ns.cmd
	ns.cmd = nil
	ns.drawable = nil
	if cmd != nil {
		cmd->commit() // exactly once; completion may arrive before this returns
	}
}

ak_frame_abandon :: proc(b: ^Backend, w: ^Window) {
	w.native_state.cmd = nil
	w.native_state.drawable = nil
}

// ---- small helpers ---------------------------------------------------------------

intrinsics_alloc_view :: proc(cls: NS.Class) -> ^MTK.View {
	return intrinsics.objc_send(^MTK.View, (^MTK.View)(cls), "alloc")
}

intrinsics_alloc_object :: proc(cls: NS.Class) -> ^NS.Object {
	obj := intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "alloc")
	if obj == nil {
		return nil
	}
	return intrinsics.objc_send(^NS.Object, obj, "init")
}
