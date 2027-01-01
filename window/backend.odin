#+build darwin
#+private
package window

// Production Backend: native resource slots and loop control for AppKit + MetalKit.
// Everything runs on the main thread except `gpu_completed`.

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:time"
import bd "backdrop"
import gm "../metal"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

appkit_activation: Activation
turn_wanted: bool

appkit_backend := Backend {
	policy       = ak_policy,
	set_policy   = ak_set_policy,
	app_state    = ak_app_state,
	activate     = ak_activate,
	activation   = &appkit_activation,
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
	modal_busy   = ak_modal_busy,
	close_now    = ak_close_now,
	terminate    = ak_terminate,
	visibility   = ak_visibility,
	frame_clock  = ak_frame_clock,
	reduce_motion = ak_reduce_motion,
	full_screen = ak_full_screen,
	toggle_full_screen = ak_toggle_full_screen,
	cursor       = ak_cursor,
}

// ---- resident variant ------------------------------------------------------------------
//
// The resident backend inspects the existing Accessory app, brings a requested window
// forward immediately, and orders a still-open window out after detaching. Its owner
// controls the event loop and display updates.

resident_backend := Backend {
	preflight    = ak_resident_preflight,
	acquire      = ak_acquire,
	release      = ak_release,
	quiesce      = ak_quiesce,
	detach       = ak_resident_detach,
	close_native = ak_close_native,
	prepare_loop = ak_prepare_loop,
	front        = ak_resident_front,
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
	modal_busy   = ak_modal_busy,
	close_now    = ak_close_now,
	terminate    = ak_terminate,
	visibility   = ak_visibility,
	frame_clock  = ak_frame_clock,
	reduce_motion = ak_reduce_motion,
	full_screen = ak_full_screen,
	toggle_full_screen = ak_toggle_full_screen,
	cursor       = ak_cursor,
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
	policy       = ak_policy,
	set_policy   = ak_set_policy,
	app_state    = ak_app_state,
	activate     = ak_activate,
	activation   = &appkit_activation,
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
	modal_busy   = ak_modal_busy,
	close_now    = ak_close_now,
	terminate    = ak_terminate,
	visibility   = ak_visibility,
	frame_clock  = ak_frame_clock,
	reduce_motion = ak_reduce_motion,
	full_screen = ak_full_screen,
	toggle_full_screen = ak_toggle_full_screen,
	cursor       = ak_cursor,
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
	when WINDOW_HIDDEN_PRESENTATION {
		ak_hidden_draw(w)
	}
	if app := existing_app(); app != nil {
		intrinsics.objc_send(nil, app, "updateWindows")
	}
}

ak_policy :: proc(_: ^Backend) -> Policy {
	app := AK.Application.sharedApplication()
	return Policy(intrinsics.objc_send(NS.Integer, app, "activationPolicy"))
}

ak_set_policy :: proc(_: ^Backend, policy: Policy) {
	app := AK.Application.sharedApplication()
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(policy))
}

ak_app_state :: proc(_: ^Backend) -> (bool, bool) {
	app := AK.Application.sharedApplication()
	return bool(app->isRunning()), intrinsics.objc_send(bool, app, "isActive")
}

ak_activate :: proc(_: ^Backend) {
	AK.Application.sharedApplication()->activate()
}

ak_preflight :: proc(b: ^Backend) -> Failure {
	if !bool(NS.Thread.isMainThreadStatic()) do return .Not_Main_Thread
	if AK.Application.sharedApplication()->isRunning() do return .Nested_Run
	return preflight_policy(b, false)
}

ak_nonactivating_preflight :: proc(b: ^Backend) -> Failure {
	if !bool(NS.Thread.isMainThreadStatic()) do return .Not_Main_Thread
	if AK.Application.sharedApplication()->isRunning() do return .Nested_Run
	return preflight_policy(b, true)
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
		status, err := gm.renderer_init_checked(&ns.renderer)
		defer delete(err)
		if status != .Ready {
			record_diag(w, err if err != "" else "renderer initialization failed")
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
		// Sample capabilities and resolve before installing anything.
		req := w.config.appearance
		candidate := bd.resolve(req, bd_reduced_transparency(), bd_material_supported())
		ns.candidate = candidate
		ns.plan_surface = candidate.surface
		ns.n_tokens = 0
		ns.root = nil
		ns.effect = nil
		ns.layer_id = nil
		ns.native_close_issued = false
		base_cls, cerr := view_class_for(w.config.key_mode, w.config.installer)
		if cerr != .None {
			record_diag(w, "view class registration failed")
			return false
		}
		ns.cls = base_cls
		eff_cls := base_cls
		if req.surface != .Opaque {
			// Transmitting request (including an initial fallback over
			// solid backing) needs an alpha-capable MTKView subclass.
			acls, aerr := alpha_view_class_for(base_cls, w.config.key_mode, w.config.installer)
			if aerr != .None {
				record_diag(w, "alpha view class registration failed")
				return false
			}
			eff_cls = acls
		}
		frame := NS.Rect{{0, 0}, {NS.Float(w.config.width), NS.Float(w.config.height)}}
		style: AK.WindowStyleMask = {.Titled, .Closable, .Resizable, .Miniaturizable}
		win: ^AK.Window
		if w.config.utility_panel {
			style += {.NonactivatingPanel}
			win = intrinsics.objc_send(^AK.Window, Id(intrinsics.objc_find_class("NSPanel")), "alloc")
		} else {
			win = AK.Window.alloc()
		}
		if win != nil {
			win = win->initWithContentRect(frame, style, .Buffered, false)
		}
		if win == nil {
			return false
		}
		ns.window = win
		bd_token_push(w, .Window)
		win->setReleasedWhenClosed(false)
		if w.config.min_width > 0 || w.config.min_height > 0 {
			win->setContentMinSize(NS.Size{NS.Float(w.config.min_width), NS.Float(w.config.min_height)})
		}
		if len(w.config.title) > 0 {
			title := NS.String.alloc()->initWithOdinString(w.config.title)
			if title != nil {
				win->setTitle(title)
				title->release()
			}
		}
		raw := intrinsics_alloc_view(eff_cls)
		if raw == nil {
			return false
		}
		view := raw->initWithFrame(frame, ns.renderer.device)
		if view == nil {
			return false // a nil initializer consumes its receiver: no token
		}
		ns.view = view
		bd_token_push(w, .Metal)
		if !ak_view_setup(w, view) do return false
		if candidate.surface == .Opaque && req.surface == .Opaque {
			// Default opaque path: original class, direct content.
			intrinsics.objc_send(nil, win, "setTitlebarAppearsTransparent:", candidate.transparent_titlebar)
			if bool(intrinsics.objc_send(bool, win, "titlebarAppearsTransparent")) != candidate.transparent_titlebar {
				return false
			}
			// Seed layer identity so the first recheck cannot mistake
			// the existing layer for a replacement.
			if layer := bd_view_layer(w); layer != nil {
				ns.layer_id = rawptr(layer)
			}
			return true
		}
		// Transmitting request: alpha channel through window, layer and view.
		if candidate.surface != .Opaque {
			if !bd_set_window_backing(w, false, bd_clear_color()) {
				return false
			}
		} else {
			// Initial fallback: solid backing beneath the alpha MTKView.
			if !bd_set_window_backing(w, true, bd_solid_backing_color()) {
				return false
			}
		}
		intrinsics.objc_send(nil, win, "setTitlebarAppearsTransparent:", candidate.transparent_titlebar)
		if bool(intrinsics.objc_send(bool, win, "titlebarAppearsTransparent")) != candidate.transparent_titlebar {
			return false
		}
		if !bd_apply_layer_flags(w) {
			return false
		}
		if candidate.surface == .Opaque {
			return true // fallback uses direct content and the solid plan
		}
		// Wrapper hierarchy: clear root, effect first for blur, MTK last.
		root_raw := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSView")), "alloc")
		if root_raw == nil {return false}
		root := intrinsics.objc_send(Id, root_raw, "initWithFrame:", frame)
		if root == nil {return false} // receiver consumed, no token
		ns.root = root
		bd_token_push(w, .Root)
		intrinsics.objc_send(nil, root, "setAutoresizingMask:", NS.UInteger(2 | 16))
		intrinsics.objc_send(nil, view, "setAutoresizingMask:", NS.UInteger(2 | 16))
		if candidate.surface == .Blurred {
			ve_cls := blur_effect_class()
			if ve_cls == nil {return false}
			e_raw := intrinsics.objc_send(Id, Id(ve_cls), "alloc")
			if e_raw == nil {return false}
			eff := intrinsics.objc_send(Id, e_raw, "initWithFrame:", frame)
			if eff == nil {return false}
			ns.effect = eff
			bd_token_push(w, .Effect)
			intrinsics.objc_send(nil, eff, "setMaterial:", NS.Integer(BLUR_MATERIAL))
			intrinsics.objc_send(nil, eff, "setBlendingMode:", NS.Integer(0))
			intrinsics.objc_send(nil, eff, "setState:", NS.Integer(1))
			intrinsics.objc_send(nil, eff, "setAutoresizingMask:", NS.UInteger(2 | 16))
			if int(intrinsics.objc_send(NS.Integer, eff, "material")) != BLUR_MATERIAL ||
			   int(intrinsics.objc_send(NS.Integer, eff, "blendingMode")) != 0 ||
			   int(intrinsics.objc_send(NS.Integer, eff, "state")) != 1 {
				return false
			}
			intrinsics.objc_send(nil, root, "addSubview:", eff)
			bd_token_push(w, .Effect_Parent)
		}
		intrinsics.objc_send(nil, root, "addSubview:", Id(view))
		bd_token_push(w, .Metal_Parent)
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
		// Install content (root for transmitting plans, the view itself
		// otherwise) and record token 7 immediately. Hierarchy and
		// properties are verified privately; nothing publishes yet.
		content_obj: Id = Id(ns.view)
		if ns.plan_surface != .Opaque {
			content_obj = ns.root
		}
		intrinsics.objc_send(nil, ns.window, "setContentView:", content_obj)
		bd_token_push(w, .Content)
		if intrinsics.objc_send(Id, ns.window, "contentView") != content_obj {
			return false
		}
		if !bd_verify_install(w) {
			return false
		}
		if !ak_quit_attach(w) {
			return false
		}
		if !w.config.unattended { // unattended: no input tracking of any kind
			ns.window->setAcceptsMouseMovedEvents(true)
			area := AK.TrackingArea.alloc()->initWithRect(
				ns.view->bounds(),
				{.MouseEnteredAndExited, .MouseMoved, .ActiveAlways, .InVisibleRect},
				ns.view,
				nil,
			)
			if area == nil {
				return false // tracking failure: snapshots stay invalid
			}
			ns.tracking = area
			ns.view->addTrackingArea(area)
		}
		ns.window->setDelegate((^AK.WindowDelegate)(del))
		if !w.config.unattended {
			ak_motion_observe(w, true)
		}
		if !bd_verify_install(w) {
			return false
		}
		// Commit both snapshots as the last successful step: no fallible
		// install work follows publication.
		if !window_publish_appearance(w, ns.candidate, bd_held_count(w), true) {
			return false
		}
		return true

	case .Timer:
		block := NS.Block_createLocalWithParam(w, ak_health_tick)
		if block == nil {
			return false
		}
		ns.timer_block = block // released by the rollback if scheduling fails
		ns.timer = native_timer_ops.schedule(HEALTH_INTERVAL, block, false)
		return ns.timer != nil
	}
	return false
}

ak_view_setup :: proc(w: ^Window, view: ^MTK.View) -> bool {
	if w.config.capture_drawable {
		intrinsics.objc_send(nil, view, "setFramebufferOnly:", bool(false))
	}
	when CAPTURE_NATIVE_TEST_HOOKS {
		// Verify the native default on the actual view used by the probe.
		if !w.config.capture_drawable && !bool(intrinsics.objc_send(bool, view, "framebufferOnly")) {
			return false
		}
	}
	view->setColorPixelFormat(gm.PIXEL_FORMAT)
	view->setSampleCount(1)
	view->setAutoResizeDrawable(true)
	view->setPaused(true)
	view->setEnableSetNeedsDisplay(true)
	return true
}

// Idempotent per slot; the core calls it at most once per acquired slot.
ak_release :: proc(b: ^Backend, w: ^Window, slot: Slot) {
	ns := &w.native_state
	switch slot {
	case .Timer:
		if ns.timer != nil {
			ns.timer->invalidate()
		}
		timer_drop(&native_timer_ops, &ns.timer, &ns.timer_block)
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
		// Unbind MTK before disconnecting content, then pop the exact
		// token prefix in reverse: detach edges, then balance +1s.
		if ns.view != nil {
			unbind_view(ns.view)
		}
		if ns.n_tokens > 0 {
			bd_release_tokens(w)
		} else {
			if ns.window != nil {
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
		}
		if root := w.side.native.container; root != nil {
			root->release()
			w.side.native.container = nil
		}
	case .Block:
		if ns.gpu_block != nil {
			ns.gpu_block->release()
			ns.gpu_block = nil
		}
	case .Renderer:
		if Capture_Phase(sync.atomic_load(&w.capture.phase)) != .Empty {
			capture_clear(w)
		}
		// Only after the drain barrier: every window submission is counted and has completed, or
		// none was made. The fence also waits for buffers a host committed on this queue; if it
		// cannot be established, the barrier still proves the window's own work finished and the
		// host's release contract covers the rest.
		window_release_renderer(w, &ns.renderer)
	}
}

// Stop gate: pause delivery; capture sessions retain the timer for draining. The MTK delegate stays set until
// `detach` so a draw callback that stopped the session is never freed under its feet.
ak_quiesce :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	if ns.view != nil {
		ns.view->setPaused(true)
	}
	if ns.timer != nil && !w.config.capture_drawable {
		ns.timer->invalidate()
	}
}

// Delegates off, tracking removed, backlinks cleared; the view is unbound at release.
ak_detach :: proc(b: ^Backend, w: ^Window) {
	ak_cursor_unwatch(w)
	ak_quit_detach(w)
	if !w.config.unattended {
		ak_motion_observe(w, false)
	}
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
		// Consume token 7 here and close once; .View release consumes
		// the remainder and skips the explicit close.
		if bd_has_token(w, .Content) {
			intrinsics.objc_send(nil, ns.window, "setContentView:", Id(nil))
			bd_token_remove(w, .Content)
		}
		ns.window->close()
		ns.native_close_issued = true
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

ak_activation_turn :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	activation_turn(&appkit_backend, turn_wanted)
}

ak_run_loop :: proc(b: ^Backend, w: ^Window) {
	when !WINDOW_HIDDEN_PRESENTATION {
		turn_wanted = w.config.activate && !w.stopped && !w.config.nonactivating
		if turn_wanted && b.activation != nil && !b.activation.asked {
			block := NS.Block_createLocal(nil, ak_activation_turn)
			if block != nil {
				// lifetime: the main run loop copies the block; it captures no Window.
				run_loop := NS.RunLoop.mainRunLoop()
				intrinsics.objc_send(nil, run_loop, "performBlock:", block)
				block->release()
			}
		}
	}
	AK.Application.sharedApplication()->run()
	turn_wanted = false
}

ak_loop_stop :: proc(b: ^Backend, w: ^Window) {
	turn_wanted = false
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

// Fronts the ordinary window and restores its keyboard focus.
ak_front :: proc(b: ^Backend, w: ^Window) -> bool {
	return front_window(w, false)
}

ak_resident_front :: proc(b: ^Backend, w: ^Window) -> bool {
	return front_window(w, w.config.activate)
}

front_window :: proc(w: ^Window, activate: bool) -> bool {
	when WINDOW_HIDDEN_PRESENTATION {
		return ak_front_hidden(w)
	}
	ns := &w.native_state
	if !bd_front_recheck(w) {
		return false // .View was recorded by the recheck; first failure wins
	}
	if bool(ns.window->isMiniaturized()) {
		ns.window->deminiaturize(nil)
		if w.stopped { return true }
	}
	if w.config.nonactivating {
		intrinsics.objc_send(nil, ns.window, "orderFrontRegardless")
		window_seed_visibility(w, bd_sample_visible(w))
		return true
	}
	ns.window->makeKeyAndOrderFront(nil)
	window_seed_visibility(w, bd_sample_visible(w))
	if w.stopped { // a reentrant focus hook may have requested close
		return true
	}
	if !bool(ns.window->makeFirstResponder(ns.view)) {
		return w.stopped
	}
	if w.stopped {
		return true
	}
	if activate {
		ak_activate(nil)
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
	w.native_state.u_delegate_calls += 1
	w.native_state.u_last = window_frame_cycle(w)
}

ak_drawable_size_will_change :: proc "c" (self: ^MTK.OdinViewDelegate, view: ^MTK.View, size: NS.Size) {
	context = runtime.default_context()
	w := (^Window)(self.user_data)
	if w == nil || !w.native_state.bound || w.native_state.view != view {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	bd_geometry_recheck(w)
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
	if timer == nil || w.native_state.timer != timer {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if w.phase == .Draining && w.config.capture_drawable {
		if w.drain_pump_armed && (window_drain_done(w) || (!w.drain_timed_out && i64(time.tick_since(w.drain_tick)) > DRAIN_DEADLINE_NS)) {
			w.b.loop_stop(w.b, w)
			if w.wake_ready {
				if !w.b.loop_wake(w.b, w) && w.failure == .None {w.failure = .Wake}
			}
		}
		return
	}
	if !w.native_state.bound {return}
	window_health_tick(w)
	bd_health_recheck(w)
	window_visibility_poll(w, true)
	window_cursor_poll(w)
	window_motion_poll(w)
	window_frame_clock_sync(w)
}

// ---- frame ---------------------------------------------------------------------

ak_frame_begin :: proc(b: ^Backend, w: ^Window, f: ^Frame) -> Frame_Decision {
	if w.appearance.valid && !bd_recheck(w) {
		return .Fail // .View already recorded; first failure wins
	}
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
			tw, th := tex->width(), tex->height()
			if u64(tw) > u64(max(int)) || u64(th) > u64(max(int)) {
				return .Skip
			}
			p.tex_w, p.tex_h = int(tw), int(th)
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
	if w.config.capture_drawable {
		w.capture.active_id = 0
		w.capture.native = {prepare = capture_native_prepare, discard = capture_native_discard}
		w.capture.pass = rpd
		w.capture.width, w.capture.height = p.tex_w, p.tex_h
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
	return true
}

ak_frame_commit :: proc(b: ^Backend, w: ^Window) {
	ns := &w.native_state
	cmd := ns.cmd
	ns.cmd = nil
	ns.drawable = nil
	if cmd != nil {
		// Metal may invoke completion handlers on an abandoned command buffer.
		// Attach only after the final stop check and submission accounting.
		if w.frame_completion != nil {
			when CAPTURE_NATIVE_TEST_HOOKS {capture_test_host_attachments += 1}
			cmd->addCompletedHandler(auto_cast w.frame_completion)
		}
		c := &w.capture
		if c.active_id != 0 && Capture_Phase(sync.atomic_load(&c.phase)) == .Staged {
			capture_submit(w, c.active_id)
			cmd->addCompletedHandler(auto_cast c.block)
			when CAPTURE_NATIVE_TEST_HOOKS {capture_test_blocks_released += 1}
			(^NS.Block)(c.block)->release()
			c.block = nil
			c.active_id = 0
		} else {
			cmd->addCompletedHandler(auto_cast ns.gpu_block)
		}
		cmd->commit() // exactly once; completion may arrive before this returns
	}
}

ak_frame_abandon :: proc(b: ^Backend, w: ^Window) {
	capture_abandon(w, w.capture.active_id)
	w.capture.active_id = 0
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
