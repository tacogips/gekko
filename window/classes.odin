#+build darwin
package window

// Registered Objective-C classes: the MTKView subclass (events, responder status) and
// the window delegate. Classes are cached by immutable mode and installer identity
// and are never disposed once registered. Instance state lives in a nonretaining
// session ivar bound after initialization.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Class_Error :: enum u8 {
	None,
	Alloc, // allocateClassPair failed (name collision or runtime refusal)
	Ivar,
	Method, // a reserved selector collided or was refused
	Installer, // the extension returned false
	Verify, // text-client claim of keyDown:/acceptsFirstResponder or protocol missing
	Cache_Full,
}

Class_Entry :: struct {
	mode:      Key_Mode,
	installer: Class_Installer,
	cls:       NS.Class,
}

@(private = "file")
g_classes: [16]Class_Entry
@(private = "file")
g_class_count: int
@(private = "file")
g_class_serial: int
@(private = "file")
g_delegate_class: NS.Class

// Counts of classes registered by this process (tests).
registered_class_count :: proc() -> int {
	return g_class_count
}

// ---- instance slot ----------------------------------------------------------

@(private)
slot_for :: proc "contextless" (obj: rawptr, name: cstring) -> ^^Window {
	if obj == nil {
		return nil
	}
	cls := object_getClass(obj)
	if cls == nil {
		return nil
	}
	iv := class_getInstanceVariable(cls, name)
	if iv == nil {
		return nil
	}
	off := ivar_getOffset(iv)
	if off < 0 || uint(off) + size_of(rawptr) > class_getInstanceSize(cls) {
		return nil
	}
	return (^^Window)(rawptr(uintptr(obj) + uintptr(off)))
}

// Resolves the bound session through the receiver and rejects stale bindings and
// views other than the one the session created.
bound_window :: proc "contextless" (view: rawptr) -> ^Window {
	slot := slot_for(view, VIEW_IVAR)
	if slot == nil || slot^ == nil {
		return nil
	}
	w := slot^
	if !w.native_state.bound || rawptr(w.native_state.view) != view {
		return nil
	}
	return w
}

@(private)
bind_view :: proc(view: rawptr, w: ^Window) -> bool {
	slot := slot_for(view, VIEW_IVAR)
	if slot == nil || slot^ != nil {
		return false
	}
	slot^ = w
	return true
}

@(private)
unbind_view :: proc(view: rawptr) {
	if slot := slot_for(view, VIEW_IVAR); slot != nil {
		slot^ = nil
	}
}

// ---- class construction -----------------------------------------------------

// Builds one view class (not cached). The pair is disposed on any failure, so only a
// complete class is ever registered.
@(private)
build_view_class :: proc(mode: Key_Mode, installer: Class_Installer, name: cstring) -> (cls: NS.Class, err: Class_Error) {
	super := intrinsics.objc_find_class("MTKView")
	c := ObjC.objc_allocateClassPair(super, name, 0)
	if c == nil {
		return nil, .Alloc
	}
	if !class_addIvar(c, VIEW_IVAR, size_of(rawptr), 3, "^v") {
		ObjC.objc_disposeClassPair(c)
		return nil, .Ivar
	}
	ok := true
	add :: proc(target: NS.Class, sel: cstring, imp: rawptr, types: cstring) -> bool {
		return bool(ObjC.class_addMethod(target, ObjC.sel_registerName(sel), auto_cast imp, types))
	}
	ok = add(c, "acceptsFirstMouse:", auto_cast imp_accepts_first_mouse, "B@:@") && ok
	ok = add(c, "mouseDown:", auto_cast imp_mouse_down, "v@:@") && ok
	ok = add(c, "mouseDragged:", auto_cast imp_mouse_dragged, "v@:@") && ok
	ok = add(c, "mouseUp:", auto_cast imp_mouse_up, "v@:@") && ok
	ok = add(c, "mouseMoved:", auto_cast imp_mouse_moved, "v@:@") && ok
	ok = add(c, "mouseEntered:", auto_cast imp_mouse_entered, "v@:@") && ok
	ok = add(c, "mouseExited:", auto_cast imp_mouse_exited, "v@:@") && ok
	ok = add(c, "scrollWheel:", auto_cast imp_scroll_wheel, "v@:@") && ok
	ok = add(c, "keyUp:", auto_cast imp_key_up, "v@:@") && ok
	ok = add(c, "flagsChanged:", auto_cast imp_flags_changed, "v@:@") && ok
	ok = add(c, "becomeFirstResponder", auto_cast imp_become_first_responder, "B@:") && ok
	ok = add(c, "resignFirstResponder", auto_cast imp_resign_first_responder, "B@:") && ok
	if mode == .Normal {
		ok = add(c, "acceptsFirstResponder", auto_cast imp_accepts_first_responder, "B@:") && ok
		ok = add(c, "keyDown:", auto_cast imp_key_down, "v@:@") && ok
	}
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return nil, .Method
	}
	if installer != nil {
		if !installer(c) {
			ObjC.objc_disposeClassPair(c)
			return nil, .Installer
		}
	}
	if !add_extra_input(c, super) {
		ObjC.objc_disposeClassPair(c)
		return nil, .Method
	}
	if mode == .Text_Client && (!verify_text_client(c, super) || !replace_wrap_text_key(c)) {
		ObjC.objc_disposeClassPair(c)
		return nil, .Verify
	}
	ObjC.objc_registerClassPair(c)
	return c, .None
}

// The installer must provide both responder methods locally and the protocol.
@(private)
verify_text_client :: proc(cls, super: NS.Class) -> bool {
	for name in ([2]cstring{"keyDown:", "acceptsFirstResponder"}) {
		sel := ObjC.sel_registerName(name)
		local := class_getInstanceMethod(cls, sel)
		inherited := class_getInstanceMethod(super, sel)
		if local == nil {
			return false
		}
		if inherited != nil && method_getImplementation(local) == method_getImplementation(inherited) {
			return false // not a local override
		}
	}
	proto := objc_getProtocol("NSTextInputClient")
	return proto != nil && class_conformsToProtocol(cls, proto)
}

// The cached class for (mode, installer), building and registering it on first use.
@(private)
view_class_for :: proc(mode: Key_Mode, installer: Class_Installer) -> (NS.Class, Class_Error) {
	for i in 0 ..< g_class_count {
		e := g_classes[i]
		if e.mode == mode && e.installer == installer {
			return e.cls, .None
		}
	}
	if g_class_count == len(g_classes) {
		return nil, .Cache_Full
	}
	g_class_serial += 1
	name := fmt.ctprintf("GekkoWindowView%d", g_class_serial)
	cls, err := build_view_class(mode, installer, name)
	if err != .None {
		return nil, err
	}
	g_classes[g_class_count] = Class_Entry{mode, installer, cls}
	g_class_count += 1
	return cls, .None
}

// ---- alpha-capable subclass ---------------------------------------------------
//
// For transmitting surfaces the MTKView must report isOpaque == false.
// NSView has no setOpaque: setter, so a cached subclass of the actual
// registered base class overrides only isOpaque. Ivars, installer methods,
// responder and input behavior are inherited; the installer never reruns.
// Direct protocols are copied explicitly because ime's exact-class
// NSTextInputClient conformance check walks the object's own class.

Alpha_Class_Entry :: struct {
	mode:      Key_Mode,
	installer: Class_Installer,
	base:      NS.Class,
	cls:       NS.Class,
}

@(private = "file")
g_alpha_classes: [16]Alpha_Class_Entry
@(private = "file")
g_alpha_count: int
@(private = "file")
g_alpha_serial: int

@(private)
imp_is_opaque_false :: proc "c" (self: ^NS.Object, _: NS.SEL) -> bool {
	return false
}

@(private)
build_alpha_view_class :: proc(base: NS.Class, mode: Key_Mode, name: cstring) -> (cls: NS.Class, err: Class_Error) {
	if base == nil {return nil, .Alloc}
	c := ObjC.objc_allocateClassPair(base, name, 0)
	if c == nil {return nil, .Alloc}
	ok := true
	// Copy the base's direct protocols before registration; the C array is
	// freed on every path.
	count: u32
	protos := class_copyProtocolList(base, &count)
	if protos != nil {
		defer bd_free(rawptr(protos))
		for i in 0 ..< int(count) {
			if !class_addProtocol(c, rawptr(protos[i])) {
				ok = false
			}
		}
	}
	if !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("isOpaque"), auto_cast imp_is_opaque_false, "B@:")) {
		ok = false
	}
	if mode == .Text_Client {
		proto := objc_getProtocol("NSTextInputClient")
		if proto == nil || !class_conformsToProtocol(base, proto) || !class_conformsToProtocol(c, proto) {
			ok = false
		}
	}
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return nil, .Verify
	}
	ObjC.objc_registerClassPair(c)
	return c, .None
}

// The cached alpha-capable subclass for (mode, installer, base), built and
// registered once on the main thread. Only successful classes are cached
// and a registered class is never disposed.
@(private)
alpha_view_class_for :: proc(base: NS.Class, mode: Key_Mode, installer: Class_Installer) -> (NS.Class, Class_Error) {
	for i in 0 ..< g_alpha_count {
		e := g_alpha_classes[i]
		if e.mode == mode && e.installer == installer && e.base == base {
			return e.cls, .None
		}
	}
	if g_alpha_count == len(g_alpha_classes) {
		return nil, .Cache_Full
	}
	g_alpha_serial += 1
	name := fmt.ctprintf("GekkoAlphaView%d", g_alpha_serial)
	cls, err := build_alpha_view_class(base, mode, name)
	if err != .None {
		return nil, err
	}
	g_alpha_classes[g_alpha_count] = Alpha_Class_Entry{mode, installer, base, cls}
	g_alpha_count += 1
	return cls, .None
}

// Reusable NSObject delegate class with a per-instance session slot.
@(private)
window_delegate_class :: proc() -> NS.Class {
	if g_delegate_class != nil {
		return g_delegate_class
	}
	if ObjC.objc_lookUpClass("GekkoWindowDelegate") != nil {
		return nil // an unrelated class owns the name; never reuse it
	}
	c := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoWindowDelegate", 0)
	if c == nil {
		return nil
	}
	ok := class_addIvar(c, DELEGATE_IVAR, size_of(rawptr), 3, "^v")
	add :: proc(target: NS.Class, sel: cstring, imp: rawptr) -> bool {
		return bool(ObjC.class_addMethod(target, ObjC.sel_registerName(sel), auto_cast imp, "v@:@"))
	}
	ok = add(c, "windowWillClose:", auto_cast imp_will_close) && ok
	ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("windowShouldClose:"), auto_cast imp_should_close, "B@:@")) && ok
	ok = add(c, "windowDidBecomeKey:", auto_cast imp_did_become_key) && ok
	ok = add(c, "windowDidResignKey:", auto_cast imp_did_resign_key) && ok
	ok = add(c, "windowDidResize:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidChangeScreen:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidChangeBackingProperties:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidMiniaturize:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidDeminiaturize:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidEndLiveResize:", auto_cast imp_geometry) && ok
	ok = add(c, "windowDidChangeOcclusionState:", auto_cast imp_occlusion) && ok
	for name in FULL_SCREEN_SELECTORS {
		ok = add(c, name, auto_cast imp_full_screen) && ok
	}
	ok = add(c, FRAME_TICK_SEL, auto_cast imp_frame_tick) && ok
	ok = add(c, OPTIONS_SEL, auto_cast imp_display_options) && ok
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return nil
	}
	if proto := objc_getProtocol("NSWindowDelegate"); proto != nil {
		_ = class_addProtocol(c, proto)
	}
	ObjC.objc_registerClassPair(c)
	g_delegate_class = c
	return c
}

// ---- delegate implementations -------------------------------------------------

@(private)
delegate_window :: proc "contextless" (self: rawptr) -> ^Window {
	slot := slot_for(self, DELEGATE_IVAR)
	if slot == nil || slot^ == nil {
		return nil
	}
	w := slot^
	// A stale or foreign sender never reaches reused session storage: the session must be
	// bound and must own exactly this delegate instance.
	if !w.native_state.bound || rawptr(w.native_state.window_delegate) != self {
		return nil
	}
	return w
}

// True when the notification names the window this session owns. Called inside the
// callback's autorelease pool.
@(private)
note_is_window :: proc(w: ^Window, note: ^NS.Notification) -> bool {
	return note != nil && w.native_state.window != nil && rawptr(note->object()) == rawptr(w.native_state.window)
}

@(private)
imp_will_close :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	w := delegate_window(self)
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if !note_is_window(w, note) {
		return
	}
	window_native_closed(w)
}

@(private)
imp_did_become_key :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	w := delegate_window(self)
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if !note_is_window(w, note) {
		return
	}
	focus_sync(w)
}

@(private)
imp_did_resign_key :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	w := delegate_window(self)
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if !note_is_window(w, note) {
		return
	}
	focus_sync(w)
}

@(private)
imp_occlusion :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	w := delegate_window(self)
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if !note_is_window(w, note) {
		return
	}
	bd_occlusion(w)
	window_visibility_poll(w, false)
	window_frame_clock_sync(w)
}

@(private)
imp_geometry :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	w := delegate_window(self)
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if !note_is_window(w, note) {
		return
	}
	side_relayout(w)
	bd_geometry_recheck(w)
	window_geometry_changed(w)
	window_visibility_poll(w, false)
	window_frame_clock_sync(w)
}

// Effective focus is the window being key and the view being first responder.
// Re-reads both from the native objects, so repeated notifications deduplicate.
@(private)
focus_sync :: proc(w: ^Window) {
	ns := &w.native_state
	if ns.window == nil || ns.view == nil {
		return
	}
	key := bool(ns.window->isKeyWindow())
	responder := side_native_has_focus(w) if w.side.pane != nil || w.side.host != nil || w.text_subviews else (^NS.Object)(ns.window->firstResponder()) == (^NS.Object)(ns.view)
	focus_apply(w, key, responder)
	if p := w.side.pane; p != nil do focus_sync(p)
}

@(private)
focus_apply :: proc(w: ^Window, key, responder: bool) {
	if !deliverable(w) {
		return
	}
	changed, active := focus_update(&w.native_state.focus, key, responder)
	if !changed {
		return
	}
	host := side_host(w)
	if active && !host.side.focusing {
		host.side.entry = .Direct
		host.side.target = .Content if host == w else .Side
	}
	if window_deliver_focus(w, active) {
		window_request_display(w)
	}
}

// ---- view implementations -----------------------------------------------------

// Window point to top-left logical points of this view (never scaled).
event_point :: proc(view: ^MTK.View, event: ^AK.Event) -> (x, y: f64, ok: bool) {
	loc := event->locationInWindow()
	p := view->convertPoint_fromView(loc, nil)
	b := view->bounds()
	return to_top_left(f64(p.x), f64(p.y), f64(b.origin.x), f64(b.origin.y), f64(b.size.width), f64(b.size.height))
}

@(private)
deliver_mouse :: proc(self: ^MTK.View, event: ^AK.Event, kind: Pointer_Kind) {
	w := bound_window(self)
	if w == nil || event == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	p, ok := read_pointer(self, event, kind)
	if ok {window_deliver_pointer(w, p)}
}

@(private)
read_pointer :: proc(self: ^MTK.View, event: ^AK.Event, kind: Pointer_Kind) -> (Pointer, bool) {
	x, y, ok := event_point(self, event)
	if !ok {
		return {}, false
	}
	flags := transmute(u64)event->modifierFlags()
	p := Pointer{kind = kind, x = x, y = y, modifiers = modifiers_from_flags(flags), flags = flags}
	if kind == .Down || kind == .Up {
		p.click_count = int(event->clickCount())
	}
	return p, true
}

@(private)
imp_accepts_first_mouse :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) -> bool {
	context = runtime.default_context()
	w := bound_window(self)
	if w == nil || event == nil || w.hooks.first_mouse == nil || !dispatch_begin(w) {return false}
	defer dispatch_end(w)
	x,y,ok := event_point(self,event)
	if !ok {return false}
	context = w.ctx
	return w.hooks.first_mouse(w,w.user,x,y) && deliverable(w)
}

@(private)
imp_mouse_down :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Down)
}
@(private)
imp_mouse_dragged :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Drag)
}
@(private)
imp_mouse_up :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Up)
}
@(private)
imp_mouse_moved :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Move)
}
@(private)
imp_mouse_entered :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Enter)
}
@(private)
imp_mouse_exited :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	deliver_mouse(self, event, .Leave)
}

@(private)
imp_scroll_wheel :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	w := bound_window(self)
	if w == nil || event == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	x, y, ok := event_point(self, event)
	dx, dy := f64(event->scrollingDeltaX()), f64(event->scrollingDeltaY())
	if !ok || !finite(dx) || !finite(dy) {
		return
	}
	flags := transmute(u64)event->modifierFlags()
	s := Scroll {
		x              = x,
		y              = y,
		dx             = dx, // not flipped, natural scrolling not reapplied
		dy             = dy,
		precise        = bool(event->hasPreciseScrollingDeltas()),
		phase          = transmute(u64)event->phase(),
		momentum_phase = transmute(u64)event->momentumPhase(),
		modifiers      = modifiers_from_flags(flags),
		flags          = flags,
	}
	window_deliver_scroll(w, s)
}

@(private)
deliver_key :: proc(self: ^MTK.View, event: ^AK.Event, kind: Key_Kind) -> (consumed: bool, delivered: bool) {
	w := bound_window(self)
	if w == nil || event == nil {
		return false, false
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	flags := transmute(u64)event->modifierFlags()
	k := Key {
		kind      = kind,
		key_code  = u16(event->keyCode()),
		flags     = flags,
		modifiers = modifiers_from_flags(flags),
		event     = event,
	}
	if kind == .Down {
		k.is_repeat = bool(event->isARepeat())
	}
	return window_deliver_key(w, k)
}

@(private)
imp_key_down :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	consumed, delivered := deliver_key(self, event, .Down)
	if delivered && !consumed {
		if next := intrinsics.objc_send(^AK.Responder, self, "nextResponder"); next != nil {
			intrinsics.objc_send(nil, next, "keyDown:", event) // once
		}
	}
}

@(private)
imp_key_up :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	consumed, delivered := deliver_key(self, event, .Up)
	if delivered && !consumed {
		if next := intrinsics.objc_send(^AK.Responder, self, "nextResponder"); next != nil {
			intrinsics.objc_send(nil, next, "keyUp:", event)
		}
	}
}

@(private)
imp_flags_changed :: proc "c" (self: ^MTK.View, _: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	consumed, delivered := deliver_key(self, event, .Flags_Changed)
	if delivered && !consumed {
		if next := intrinsics.objc_send(^AK.Responder, self, "nextResponder"); next != nil {
			intrinsics.objc_send(nil, next, "flagsChanged:", event)
		}
	}
}

@(private)
imp_accepts_first_responder :: proc "c" (self: ^MTK.View, _: NS.SEL) -> bool {
	return true
}

@(private)
imp_become_first_responder :: proc "c" (self: ^MTK.View, _: NS.SEL) -> bool {
	context = runtime.default_context()
	if w := bound_window(self); w != nil && w.native_state.window != nil {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		focus_apply(w, bool(w.native_state.window->isKeyWindow()), true)
	}
	return true
}

@(private)
imp_resign_first_responder :: proc "c" (self: ^MTK.View, _: NS.SEL) -> bool {
	context = runtime.default_context()
	if w := bound_window(self); w != nil && w.native_state.window != nil {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		if !w.text_subviews do focus_apply(w, bool(w.native_state.window->isKeyWindow()), false)
	}
	return true
}
