#+build darwin
#+private
package window

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

Replace_View :: struct {
	view: ^MTK.View, // owned until exchanged or dropped
	track: ^AK.TrackingArea,
	base: NS.Class,
	layer: Id, // lifetime: borrowed from view
	app, delegate: Id, // lifetime: process singletons
}

replace_view_prepare :: proc(w: ^Window, r: Replacement) -> (Replace_View, bool) {
	if r.key_mode == w.config.key_mode && r.installer == w.config.installer do return {}, true
	if w.b.fake {
		f := fake_of(w.b)
		return {}, !f.fail_tracking && !(f.fail_acquire && f.fail_slot == .View)
	}
	ns := &w.native_state
	v, base := side_native_new_view(w, r.key_mode, r.installer, ns.view->frame())
	if v == nil do return {}, false
	candidate := Replace_View{view = v, base = base}
	if bd_layer_must_be_nonopaque(w) {
		intrinsics.objc_send(nil, v, "setWantsLayer:", bool(true))
	}
	layer := intrinsics.objc_send(Id, v, "layer")
	if layer == nil {
		replace_view_drop(&candidate)
		return {}, false
	}
	if bd_layer_must_be_nonopaque(w) {
		intrinsics.objc_send(nil, layer, "setOpaque:", bool(false))
		intrinsics.objc_send(nil, layer, "setBackgroundColor:", rawptr(nil))
		if intrinsics.objc_send(bool, layer, "isOpaque") || intrinsics.objc_send(Id, layer, "backgroundColor") != nil {
			replace_view_drop(&candidate)
			return {}, false
		}
	}
	candidate.layer = layer
	if !w.config.unattended {
		candidate.track = side_native_tracking(v)
		if candidate.track == nil {
			replace_view_drop(&candidate)
			return {}, false
		}
	}
	if slot_for(v, VIEW_IVAR) == nil {
		replace_view_drop(&candidate)
		return {}, false
	}
	return candidate, true
}

replace_view_drop :: proc(v: ^Replace_View) {
	if v.track != nil do v.track->release()
	if v.view != nil do v.view->release()
	v^ = {}
}

replace_close_prepare :: proc(w: ^Window, r: Replacement, reserve: bool, v: ^Replace_View) -> bool {
	if r.hooks.close_request == nil do return true
	if reserve && g_close.count + g_close.reserved >= len(g_close.windows) do return false
	if w.b.fake do return !fake_of(w.b).foreign_delegate
	v.app, v.delegate = existing_app(), app_delegate_object()
	if v.app == nil || v.delegate == nil do return false
	cur := intrinsics.objc_send(Id, v.app, "delegate")
	return cur == nil || cur == v.delegate
}

replace_close_install :: proc(w: ^Window, v: ^Replace_View) -> bool {
	if v.app == nil do return true
	cur := intrinsics.objc_send(Id, v.app, "delegate")
	if cur != nil && cur != v.delegate do return false
	if cur == nil do intrinsics.objc_send(nil, v.app, "setDelegate:", v.delegate)
	w.native_state.quit_attached = true
	return true
}

replace_view_exchange :: proc(w: ^Window, v: ^Replace_View, held_focus: bool) {
	next := v.view
	if next == nil do return
	ns := &w.native_state
	old := ns.view
	win := ns.window
	parent := intrinsics.objc_send(Id, old, "superview")
	direct := intrinsics.objc_send(Id, win, "contentView") == Id(old)
	ns.bound = false
	ns.in_appearance = true
	unbind_view(old)
	ak_cursor_unwatch(w)
	if ns.view_delegate_set do MTK.View_setOdinDelegate(old, nil)
	if ns.tracking != nil {
		old->removeTrackingArea(ns.tracking)
		ns.tracking->release()
	}
	intrinsics.objc_send(nil, next, "setAutoresizingMask:", intrinsics.objc_send(NS.UInteger, old, "autoresizingMask"))
	intrinsics.objc_send(nil, next, "setHidden:", intrinsics.objc_send(bool, old, "isHidden"))
	if direct {
		intrinsics.objc_send(nil, win, "setContentView:", next)
	} else {
		intrinsics.objc_send(nil, parent, "replaceSubview:with:", old, next)
	}
	ns.view, ns.tracking, ns.cls, ns.layer_id = next, v.track, v.base, rawptr(v.layer)
	_ = bind_view(next, w) // checked before prepare, with no external references to next
	side_native_bind(w)
	if ns.tracking != nil do next->addTrackingArea(ns.tracking)
	if held_focus && !w.config.unattended do intrinsics.objc_send(nil, win, "makeFirstResponder:", next)
	ns.in_appearance = false
	v^ = {}
	old->release()
}

replace_wake :: proc(w: ^Window) {
	if w == nil || w.b.fake || w.stopped || w.native_state.timer == nil do return
	NS.scoped_autoreleasepool()
	if date := native_timer_ops.date(0); date != nil do native_timer_ops.move(w.native_state.timer, date)
}

// Preserve the installer's keyDown: method and selector when calling it.
REPLACE_KEY_ALIAS :: "gekkoInstalledKeyDown:"

replace_wrap_text_key :: proc(c: NS.Class) -> bool {
	sel := ObjC.sel_registerName("keyDown:")
	impl := method_getImplementation(class_getInstanceMethod(c, sel))
	if impl == nil || !bool(ObjC.class_addMethod(c, ObjC.sel_registerName(REPLACE_KEY_ALIAS), auto_cast impl, "v@:@")) do return false
	_ = ObjC.class_replaceMethod(c, sel, auto_cast replace_text_key_down, "v@:@")
	return true
}

replace_text_key_down :: proc "c" (self: ^MTK.View, cmd: NS.SEL, e: ^AK.Event) {
	context = runtime.default_context()
	impl := method_getImplementation(class_getInstanceMethod(object_getClass(self), ObjC.sel_registerName(REPLACE_KEY_ALIAS)))
	if impl == nil do return
	original := cast(proc "c" (^MTK.View, NS.SEL, ^AK.Event))impl
	w := bound_window(self)
	if w == nil {
		original(self, cmd, e)
		return
	}
	if w.replace.active || w.replace.filter {
		if e == nil || !deliverable(w) || !replace_key_allowed(w, {kind = .Down, key_code = u16(e->keyCode()), is_repeat = bool(e->isARepeat())}) do return
	}
	was_dispatching := w.replace.text_dispatch
	w.replace.text_dispatch = true
	original(self, cmd, e)
	w.replace.text_dispatch = was_dispatching
}

replace_draw :: proc(w: ^Window) {
	if w.b.fake || w.config.unattended {
		window_frame_cycle(w)
		return
	}
	ns := &w.native_state
	if ns.view != nil do intrinsics.objc_send(nil, ns.view, "draw")
}
