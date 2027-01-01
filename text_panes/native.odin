#+build darwin
package gekko_text_panes

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ime "../ime"

@(require) foreign import appkit "system:AppKit.framework"
@(private, default_calling_convention = "c")
foreign appkit {
	NSAccessibilityPostNotification :: proc(element, notification: rawptr) ---
}

@(private)
Object :: ^NS.Object

@(private)
PANE_IVAR: cstring : "gekko_text_pane"

@(private)
pane_class: NS.Class

@(private)
pane_offset: uintptr

@(private)
prepare_class :: proc() -> bool {
	if pane_class != nil do return true
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoTextPane", 0)
	if cls == nil do return false
	registered := false
	defer if !registered do ObjC.objc_disposeClassPair(cls)
	if !ObjC.class_addIvar(cls, PANE_IVAR, size_of(rawptr), 3, "^v") || ime.install_gated(cls) != .None do return false
	if !add_method(cls, "hitTest:", rawptr(imp_hit), "@@:{CGPoint=dd}") ||
	   !add_method(cls, "acceptsFirstMouse:", rawptr(imp_first_mouse), "B@:@") ||
	   !add_method(cls, "becomeFirstResponder", rawptr(imp_become), "B@:") ||
	   !add_method(cls, "resignFirstResponder", rawptr(imp_resign), "B@:") ||
	   !add_method(cls, "isAccessibilityElement", rawptr(imp_ax_element), "B@:") ||
	   !add_method(cls, "accessibilityRole", rawptr(imp_ax_role), "@@:") ||
	   !add_method(cls, "accessibilityLabel", rawptr(imp_ax_label), "@@:") ||
	   !add_method(cls, "accessibilityFrame", rawptr(imp_ax_frame), "{CGRect={CGPoint=dd}{CGSize=dd}}@:") ||
	   !add_method(cls, "accessibilityValue", rawptr(imp_ax_value), "@@:") ||
	   !add_method(cls, "accessibilityNumberOfCharacters", rawptr(imp_ax_count), "Q@:") ||
	   !add_method(cls, "accessibilitySelectedText", rawptr(imp_ax_selected), "@@:") ||
	   !add_method(cls, "accessibilitySelectedTextRange", rawptr(imp_ax_range), "{_NSRange=QQ}@:") ||
	   !add_method(cls, "isAccessibilityFocused", rawptr(imp_ax_focused), "B@:") ||
	   !add_method(cls, "setAccessibilityFocused:", rawptr(imp_ax_set_focused), "v@:B") {
		return false
	}
	ObjC.objc_registerClassPair(cls)
	registered = true
	iv := ObjC.class_getInstanceVariable(cls, PANE_IVAR)
	pane_offset = uintptr(ObjC.ivar_getOffset(iv))
	pane_class = cls
	return true
}

@(private)
add_method :: proc(cls: NS.Class, name: cstring, imp: rawptr, encoding: cstring) -> bool {
	return bool(ObjC.class_addMethod(cls, ObjC.sel_registerName(name), auto_cast imp, encoding))
}

@(private)
main_thread :: proc() -> bool {return bool(NS.Thread.isMainThreadStatic())}

@(private)
mouse_pressed :: proc() -> bool {
	return intrinsics.objc_send(NS.UInteger, Object(rawptr(intrinsics.objc_find_class("NSEvent"))), "pressedMouseButtons") != 0
}

@(private)
root_is_view :: proc(root: rawptr) -> bool {
	return root != nil && intrinsics.objc_send(bool, Object(root), "isKindOfClass:", intrinsics.objc_find_class("NSView"))
}

@(private)
root_is_client :: proc(root: rawptr) -> bool {
	return ObjC.class_getInstanceVariable(ObjC.object_getClass(ObjC.id(root)), ime.IVAR_NAME) != nil
}

@(private)
make_view :: proc(root: rawptr) -> rawptr {
	bounds := intrinsics.objc_send(NS.Rect, Object(root), "bounds")
	obj := intrinsics.objc_send(Object, Object(rawptr(pane_class)), "alloc")
	if obj == nil do return nil
	return rawptr(intrinsics.objc_send(Object, obj, "initWithFrame:", bounds))
}

// lifetime: the view owns the ivar. Its value borrows a group slot until retirement.
@(private)
view_slot :: proc "contextless" (v: rawptr) -> ^^Pane {
	return (^^Pane)(rawptr(uintptr(v) + pane_offset))
}

@(private)
install_view :: proc(p: ^Pane) {
	view_slot(p.view)^ = p
	ime.view_set_gate(p.view, &p.gate)
	intrinsics.objc_send(nil, Object(p.view), "setAutoresizingMask:", NS.UInteger(2|16))
	intrinsics.objc_send(nil, Object(p.g.root), "addSubview:", Object(p.view))
}

@(private)
clear_view_slot :: proc(v: rawptr) {view_slot(v)^ = nil}

@(private)
remove_view :: proc(v: rawptr) {
	intrinsics.objc_send(nil, Object(v), "removeFromSuperview")
	Object(v)->release()
}

@(private)
first_responder :: proc(g: ^Group) -> rawptr {
	win := intrinsics.objc_send(Object, Object(g.root), "window")
	return intrinsics.objc_send(rawptr, win, "firstResponder") if win != nil else nil
}

@(private)
make_first_responder :: proc(g: ^Group, v: rawptr) -> bool {
	win := intrinsics.objc_send(Object, Object(g.root), "window")
	return win != nil && intrinsics.objc_send(bool, win, "makeFirstResponder:", Object(v))
}

@(private)
notify :: proc(p: ^Pane, ax: bool) {
	g := p.g
	g.moving += 1
	defer {
		g.moving -= 1
		wake_if_waiting(g)
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	if g.current == p.id do ime.invalidate_coordinates(p.view)
	if ax && p.phase == .Open {
		NSAccessibilityPostNotification(p.view, ax_string("AXValueChanged"))
		if p.phase == .Open do NSAccessibilityPostNotification(p.view, ax_string("AXSelectedTextChanged"))
	}
}

@(private)
imp_hit :: proc "c" (self: rawptr, _: NS.SEL, point: NS.Point) -> rawptr {
	context = runtime.default_context()
	p := view_slot(self)^
	if p == nil || p.phase != .Open || ime.bound_session(self) == nil do return nil
	context = p.g.ctx
	bounds := intrinsics.objc_send(NS.Rect, Object(p.g.root), "bounds")
	x := f64(point.x - bounds.origin.x)
	y := f64(point.y - bounds.origin.y)
	if !intrinsics.objc_send(bool, Object(p.g.root), "isFlipped") do y = f64(bounds.size.height) - y
	return self if pane_at(p.g, x, y) == p.id else nil
}

@(private)
imp_first_mouse :: proc "c" (self: rawptr, _: NS.SEL, event: Object) -> bool {
	context = runtime.default_context()
	p := view_slot(self)^
	if p == nil do return false
	context = p.g.ctx
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	return intrinsics.objc_send(bool, Object(p.g.root), "acceptsFirstMouse:", event)
}

@(private)
imp_become :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	p := view_slot(self)^
	if p == nil do return false
	g, id := p.g, p.id
	context = g.ctx
	g.moving += 1
	defer g.moving -= 1
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	if focus_target(g, id) != .None do return false
	g.current = id
	cb, user := p.client.focus, p.client.user
	if cb != nil do cb(user, true)
	return true
}

@(private)
imp_resign :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	p := view_slot(self)^
	if p == nil do return true
	g, id := p.g, p.id
	context = g.ctx
	g.moving += 1
	defer g.moving -= 1
	pool := NS.AutoreleasePool.alloc()->init()
	defer if pool != nil do pool->drain()
	if p.resolving || !idle(p) do return false
	p.resolving = true
	if document_marked(self) {
		how := p.policy
		// lifetime: the binding owns the session. After resolve, use the old address
		// only for identity; detach already consumes the hold.
		binding := ime.bound_session(self)
		ime.discard_hold(binding)
		resolve_mark(p, how)
		p = lookup(g, id)
		if how == .Commit && document_marked(self) {
			resolve_mark(p, .Cancel)
			p = lookup(g, id)
		}
		marked := document_marked(self)
		session := ime.bound_session(p.view)
		if session == binding {
			if !marked do ime.composition_ended(session)
			ime.discard_release(session)
		}
		if marked && p.phase != .Closing {
			p.resolving = false
			return false
		}
	}
	g.current = 0
	p.resolving = false
	cb, user := p.client.focus, p.client.user
	if cb != nil do cb(user, false)
	return true
}

@(private)
document_marked :: proc(v: rawptr) -> bool {
	doc, ok := ime.view_document(v)
	return ok && doc.has_mark
}

@(private)
resolve_mark :: proc(p: ^Pane, how: Resolve) {
	cb, user := p.client.resolve, p.client.user
	if cb != nil {
		cb(user, how)
	} else if s := ime.bound_session(p.view); s != nil {
		if how == .Commit do ime.unmark(s)
		else do ime.cancel(s)
	}
}

@(private)
gate_enter :: proc(user: rawptr) {(^Pane)(user).depth += 1}

@(private)
gate_leave :: proc(user: rawptr) {
	p := (^Pane)(user)
	p.depth -= 1
	if p.depth == 0 do finish(p.g, p.g.moving != 0)
}

@(private)
gate_permit :: proc(user: rawptr, _: ime.Message_Kind) -> bool {
	p := (^Pane)(user)
	return p.phase == .Open && !p.resolving && p.g.current == p.id
}

@(private)
gate_clip :: proc(user: rawptr, r: ime.Rect) -> (ime.Rect, bool) {
	p := (^Pane)(user)
	parts: [MAX_PARTS]ime.Rect
	n := 0
	for part in p.parts[:p.part_count] {
		part_screen, ok := ime.view_to_screen(p.g.root, part)
		if ok {
			parts[n] = part_screen
			n += 1
		}
	}
	if n == 0 {
		bounds := intrinsics.objc_send(NS.Rect, Object(p.g.root), "bounds")
		root_screen, ok := ime.view_to_screen(p.g.root, {0, 0, f64(bounds.size.width), f64(bounds.size.height)})
		if !ok || root_screen.w <= 0 || root_screen.h <= 0 do return {}, false
		parts[0] = root_screen
		n = 1
	}
	return clip_rect(r, parts[:n])
}
