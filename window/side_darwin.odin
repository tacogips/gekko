#+build darwin
#+private
package window

import "base:intrinsics"
import "base:runtime"
import "core:time"
import bd "backdrop"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

Side_Native :: struct {
	container: Id, // +1 owned by the content .View slot
	divider: Id, // +1 owned by the side .View slot
	mask: NS.UInteger, // original content autoresize mask, for failed first open
}

side_native_main :: proc() -> bool {return bool(NS.Thread.isMainThreadStatic())}

side_native_marked :: proc(w: ^Window) -> bool {
	if w.b.fake do return false
	v := w.native_state.view
	sel := ObjC.sel_registerName("hasMarkedText")
	return v != nil && intrinsics.objc_send(bool, v, "respondsToSelector:", sel) &&
		intrinsics.objc_send(bool, v, "hasMarkedText")
}

side_native_wrapped :: proc(w: ^Window) -> bool {
	return w.side.native.container != nil || w.side.pane != nil && w.native_state.root != nil
}

side_native_root :: proc(w: ^Window) -> Id {
	if w.side.native.container != nil do return w.side.native.container
	return w.native_state.root
}

side_native_bounds :: proc(w: ^Window) -> Side_Rect {
	root := side_native_root(w)
	if root == nil do root = Id(w.native_state.view)
	b := intrinsics.objc_send(NS.Rect, root, "bounds")
	return {0, 0, f64(b.size.width), f64(b.size.height)}
}

side_native_rect :: proc(r: Side_Rect, h: f64) -> NS.Rect {
	return {{NS.Float(r.x), NS.Float(h - r.y - r.h)}, {NS.Float(r.w), NS.Float(r.h)}}
}

side_native_layout :: proc(w: ^Window) {
	p := w.side.pane
	if side_native_root(w) == nil do return
	ns := &w.native_state
	was_checking := ns.in_appearance
	ns.in_appearance = true
	defer ns.in_appearance = was_checking
	l, h := w.side.layout, w.side.total.h
	frame := side_native_rect(l.content, h)
	if ns.view->frame() != frame do ns.view->setFrame(frame)
	if p == nil || p.side.native.divider == nil do return
	ns_side := &p.native_state
	intrinsics.objc_send(nil, p.side.native.divider, "setHidden:", bool(!l.fits))
	intrinsics.objc_send(nil, ns_side.view, "setHidden:", bool(!l.fits))
	if l.fits {
		intrinsics.objc_send(nil, p.side.native.divider, "setFrame:", side_native_rect(l.divider, h))
		frame = side_native_rect(l.side, h)
		if ns_side.view->frame() != frame do ns_side.view->setFrame(frame)
	}
}

side_native_wait_modal :: proc(w: ^Window) {
	for ak_modal_busy(w.b, w) {
		NS.scoped_autoreleasepool()
		loop := NS.RunLoop.mainRunLoop()
		date := native_timer_ops.date(0.01)
		if loop != nil && date != nil {
			loop->runUntilDate(date)
			if AK.ModalPanelRunLoopMode != nil do loop->runMode(AK.ModalPanelRunLoopMode, date)
		}
		time.sleep(time.Millisecond)
	}
}

side_native_hide :: proc(p: ^Window) {
	if p.side.native.divider != nil do intrinsics.objc_send(nil, p.side.native.divider, "setHidden:", bool(true))
	if p.native_state.view != nil do intrinsics.objc_send(nil, p.native_state.view, "setHidden:", bool(true))
}

side_native_focus :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	if w.config.unattended || ns.window == nil || ns.view == nil do return false
	ok := intrinsics.objc_send(bool, ns.window, "makeFirstResponder:", ns.view)
	if ok do focus_sync(side_host(w))
	return ok
}

side_native_has_focus :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	if ns.window == nil || ns.view == nil do return false
	r := Id(ns.window->firstResponder())
	if r == nil do return false
	return r == Id(ns.view) || intrinsics.objc_send(bool, r, "isKindOfClass:", intrinsics.objc_find_class("NSView")) &&
		intrinsics.objc_send(bool, r, "isDescendantOf:", ns.view)
}

side_native_new_view :: proc(w: ^Window, mode: Key_Mode, installer: Class_Installer, frame: NS.Rect) -> (^MTK.View, NS.Class) {
	base, err := view_class_for(mode, installer)
	if err != .None do return nil, nil
	cls := base
	if w.config.appearance.surface != .Opaque {
		cls, err = alpha_view_class_for(base, mode, installer)
		if err != .None do return nil, nil
	}
	raw := intrinsics_alloc_view(cls)
	if raw == nil do return nil, nil
	view := raw->initWithFrame(frame, w.native_state.renderer.device)
	if view == nil do return nil, nil
	if !ak_view_setup(w, view) {
		view->release()
		return nil, nil
	}
	return view, base
}

side_native_tracking :: proc(v: ^MTK.View) -> ^AK.TrackingArea {
	raw := AK.TrackingArea.alloc()
	if raw == nil do return nil
	return raw->initWithRect(v->bounds(), {.MouseEnteredAndExited, .MouseMoved, .ActiveAlways, .InVisibleRect}, v, nil)
}

side_native_bind :: proc(w: ^Window) {
	ns := &w.native_state
	// lifetime: this delegate is stored in w and removed before w can be freed.
	ns.view_delegate = {drawInMTKView = ak_draw_in_view, drawableSizeWillChange = ak_drawable_size_will_change, user_data = w}
	MTK.View_setOdinDelegate(ns.view, &ns.view_delegate)
	ns.view_delegate_set = true
	ns.bound = true
}

side_native_reparent :: proc(w: ^Window, root: Id) {
	ns := &w.native_state
	view := ns.view
	win := ns.window
	r := Id(win->firstResponder())
	if r != nil do r->retain()
	bound, checking := ns.bound, ns.in_appearance
	ns.bound, ns.in_appearance = false, true
	unbind_view(view)
	if root != nil {
		intrinsics.objc_send(nil, win, "setContentView:", root)
		intrinsics.objc_send(nil, root, "addSubview:", view)
		intrinsics.objc_send(nil, view, "setAutoresizingMask:", NS.UInteger(0))
	} else {
		intrinsics.objc_send(nil, view, "removeFromSuperview")
		view->setFrame(intrinsics.objc_send(NS.Rect, w.side.native.container, "bounds"))
		intrinsics.objc_send(nil, win, "setContentView:", view)
		intrinsics.objc_send(nil, view, "setAutoresizingMask:", w.side.native.mask)
	}
	if r != nil {
		intrinsics.objc_send(nil, win, "makeFirstResponder:", r)
		r->release()
	}
	_ = bind_view(view, w) // the same, previously bound, view class
	ns.bound, ns.in_appearance = bound, checking
}

side_native_unwrap :: proc(w: ^Window) {
	if w.b.fake do return
	if container := w.side.native.container; container != nil {
		side_native_reparent(w, nil)
		w.side.native.container = nil
		container->release()
	}
}

side_native_acquire :: proc(b: ^Backend, p: ^Window, slot: Slot) -> bool {
	ns := &p.native_state
	w := p.side.host
	switch slot {
	case .View:
		checking := w.native_state.in_appearance
		w.native_state.in_appearance = true
		defer w.native_state.in_appearance = checking
		total := side_native_bounds(w)
		l := side_layout(total.w, total.h, w.side.config)
		r := l.side if l.fits else Side_Rect{0, 0, p.config.width, p.config.height}
		view, cls := side_native_new_view(p, p.config.key_mode, p.config.installer, side_native_rect(r, total.h))
		if view == nil do return false
		divider := side_divider_new(p)
		if divider == nil {
			view->release()
			return false
		}
		root := side_native_root(w)
		if root == nil {
			raw := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSView")), "alloc")
			if raw != nil do root = intrinsics.objc_send(Id, raw, "initWithFrame:", w.native_state.view->frame())
			if root == nil {
				divider->release()
				view->release()
				return false
			}
			w.side.native.mask = intrinsics.objc_send(NS.UInteger, w.native_state.view, "autoresizingMask")
			w.side.native.container = root
			intrinsics.objc_send(nil, root, "setAutoresizingMask:", NS.UInteger(2 | 16))
			side_native_reparent(w, root)
		}
		// lifetime: the host owns the window through side teardown.
		ns.window, ns.view, ns.cls = w.native_state.window, view, cls
		p.side.native.divider = divider
		intrinsics.objc_send(nil, root, "addSubview:", divider)
		intrinsics.objc_send(nil, root, "addSubview:", view)
		return true
	case .Delegates:
		cls := window_delegate_class()
		if cls == nil do return false
		del := intrinsics_alloc_object(cls)
		if del == nil do return false
		sp := slot_for(del, DELEGATE_IVAR)
		if sp == nil {
			del->release()
			return false
		}
		if !p.config.unattended {
			ns.tracking = side_native_tracking(ns.view)
			if ns.tracking == nil {
				del->release()
				return false
			}
		}
		if !bind_view(ns.view, p) {
			if ns.tracking != nil do ns.tracking->release()
			ns.tracking = nil
			del->release()
			return false
		}
		sp^ = p // lifetime: close clears this slot before freeing p
		ns.window_delegate = del
		side_native_bind(p)
		if ns.tracking != nil do ns.view->addTrackingArea(ns.tracking)
		if !p.config.unattended do ak_motion_observe(p, true)
		p.appearance = bd.resolve({}, false, false)
		p.last_appearance = p.appearance
		return true
	case .Timer:
		if p.config.unattended do return true
		if ak_acquire_slot(b, p, slot) do return true
		ak_release(b, p, slot)
		return false
	case .Block, .Renderer:
		return ak_acquire(b, p, slot)
	}
	return false
}

side_native_detach :: proc(b: ^Backend, p: ^Window) {
	ns := &p.native_state
	if !p.config.unattended do ak_motion_observe(p, false)
	ak_cursor_unwatch(p)
	if ns.window_delegate != nil {
		if sp := slot_for(ns.window_delegate, DELEGATE_IVAR); sp != nil do sp^ = nil
	}
	if ns.view != nil {
		if ns.tracking != nil do ns.view->removeTrackingArea(ns.tracking)
		if ns.view_delegate_set do MTK.View_setOdinDelegate(ns.view, nil)
		ns.view_delegate_set = false
	}
	ns.bound = false
}

side_native_release :: proc(b: ^Backend, p: ^Window, slot: Slot) {
	if slot != .View {
		ak_release(b, p, slot)
		return
	}
	ns := &p.native_state
	if ns.u_target != nil {
		ns.u_target->release()
		ns.u_target = nil
	}
	unbind_view(ns.view)
	intrinsics.objc_send(nil, ns.view, "removeFromSuperview")
	ns.view->release()
	ns.view, ns.window = nil, nil
	divider := p.side.native.divider
	if sp := slot_for(divider, VIEW_IVAR); sp != nil do sp^ = nil
	intrinsics.objc_send(nil, divider, "removeFromSuperview")
	divider->release()
	p.side.native.divider = nil
}

side_native_front :: proc(b: ^Backend, p: ^Window) -> bool {
	return p.startup_frame_guard || side_focus(p, .Side)
}

side_native_visibility :: proc(b: ^Backend, p: ^Window) -> Visibility {
	return ak_visibility(b, p) if side_visible(p.side.host) else .Hidden
}

side_backend: Backend = {
	preflight = proc(b: ^Backend) -> Failure {return .None},
	acquire = side_native_acquire, release = side_native_release,
	quiesce = ak_quiesce, detach = side_native_detach,
	close_native = proc(b: ^Backend, p: ^Window) {},
	front = side_native_front, sample = ak_sample, display = ak_display,
	native = ak_native, renderer = ak_renderer, modal_busy = ak_modal_busy,
	frame_begin = ak_frame_begin, frame_attach = ak_frame_attach,
	frame_commit = ak_frame_commit, frame_abandon = ak_frame_abandon,
	visibility = side_native_visibility, cursor = ak_cursor, frame_clock = ak_frame_clock, reduce_motion = ak_reduce_motion,
}

side_unattended_backend: Backend
side_native_backend :: proc(unattended: bool) -> ^Backend {
	if !unattended do return &side_backend
	if side_unattended_backend.preflight == nil {
		side_unattended_backend = side_backend
		side_unattended_backend.display = ak_unattended_display
		side_unattended_backend.cursor = nil
		side_unattended_backend.frame_begin = ak_unattended_frame_begin
		side_unattended_backend.frame_attach = ak_unattended_attach
	}
	return &side_unattended_backend
}

side_unattended_turn :: proc(w: ^Window) {
	p := w.side.pane
	if p == nil do return
	window_poll(p)
	window_replace_step(p)
	if !side_visible(w) || !dirty_draw_eligible(p) || !p.native_state.u_pending do return
	p.native_state.u_pending = false
	if window_frame_cycle(p) == .Skipped && p.frame_deferral != .Waiting do p.native_state.u_pending = true
}

side_divider_class: NS.Class
side_divider_new :: proc(p: ^Window) -> Id {
	if side_divider_class == nil {
		c := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoSideDivider", 0)
		if c == nil do return nil
		if !class_addIvar(c, VIEW_IVAR, size_of(rawptr), 3, "^v") ||
		   !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("mouseDown:"), auto_cast side_divider_down, "v@:@")) ||
		   !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("mouseDragged:"), auto_cast side_divider_drag, "v@:@")) ||
		   !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("mouseUp:"), auto_cast side_divider_up, "v@:@")) ||
		   !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("resetCursorRects"), auto_cast side_divider_cursor, "v@:")) {
			ObjC.objc_disposeClassPair(c)
			return nil
		}
		ObjC.objc_registerClassPair(c)
		side_divider_class = c
	}
	raw := intrinsics.objc_send(Id, Id(side_divider_class), "alloc")
	if raw == nil do return nil
	v := intrinsics.objc_send(Id, raw, "initWithFrame:", NS.Rect{})
	if v == nil do return nil
	if !bind_view(v, p) {v->release(); return nil}
	cfg := p.side.host.side.config
	c := cfg.divider_color
	color_class := Id(intrinsics.objc_find_class("NSColor"))
	color := intrinsics.objc_send(Id, color_class, "separatorColor")
	if c[3] != 0 {
		color = intrinsics.objc_send(Id, color_class, "colorWithSRGBRed:green:blue:alpha:", f64(c[0]), f64(c[1]), f64(c[2]), f64(c[3]))
	}
	intrinsics.objc_send(nil, v, "setWantsLayer:", bool(true))
	layer := intrinsics.objc_send(Id, v, "layer")
	if layer != nil && color != nil {
		intrinsics.objc_send(nil, layer, "setBackgroundColor:", intrinsics.objc_send(rawptr, color, "CGColor"))
	}
	return v
}

side_divider_event :: proc(self: Id, e: ^AK.Event, kind: Pointer_Kind) {
	// lifetime: divider's backlink is cleared before its side is freed.
	sp := slot_for(self, VIEW_IVAR)
	if sp == nil || sp^ == nil || e == nil do return
	p := sp^
	side_drag_event(p.side.host, kind, f64(e->locationInWindow().x))
}
side_divider_down :: proc "c" (self: Id, _: NS.SEL, e: ^AK.Event) {
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	side_divider_event(self, e, .Down)
}
side_divider_drag :: proc "c" (self: Id, _: NS.SEL, e: ^AK.Event) {
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	side_divider_event(self, e, .Drag)
}
side_divider_up :: proc "c" (self: Id, _: NS.SEL, e: ^AK.Event) {
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	side_divider_event(self, e, .Up)
}
side_divider_cursor :: proc "c" (self: Id, _: NS.SEL) {
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	cursor := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSCursor")), "resizeLeftRightCursor")
	if cursor != nil do intrinsics.objc_send(nil, self, "addCursorRect:cursor:", intrinsics.objc_send(NS.Rect, self, "bounds"), cursor)
}
