#+build darwin
package panes_rig

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ime "../../../ime"
import panes "../../../text_panes"

Object :: ^NS.Object
Signal :: enum u8 {Resolve, Focus_In, Focus_Out, Closed}
Editor :: struct {
	id:           panes.Id,
	view:         Object, // lifetime: the rig retains the view through destroy or the next open.
	fake_context: Object, // lifetime: owned by the rig through destroy.
	session:      ^ime.Session, // lifetime: owned by the editor until its closed callback.
	owner:        ^Rig, // lifetime: the caller keeps the rig stable until destroy.
	policy:       panes.Resolve,
	discards, invalidations, edits, closes, equivalents, actions: int,
	stuck, reject_commit, echo_discard: bool,
	caret: ime.Rect,
	signals: [64]Signal,
	signal_count: int,
	key: proc(e: ^Editor),
	on_signal: proc(e: ^Editor, signal: Signal),
	on_settled: proc(e: ^Editor),
}
Rig :: struct {
	group: panes.Group,
	ctx: runtime.Context,
	root, window: Object, // lifetime: the rig owns these from init through destroy.
	editors: [panes.MAX_PANES]Editor,
	wakes, mouse_ups, copies, responder_requests: int,
	pressed: bool,
	on_root_focus: proc(r: ^Rig),
	on_remove: proc(r: ^Rig),
	user: rawptr, // lifetime: caller data borrowed through destroy.
}

@(private)
active: ^Rig // lifetime: borrowed for the test between init and destroy.
@(private)
root_class, window_class, context_class: NS.Class
@(private)
patched: bool

class_object :: proc(name: cstring) -> Object {return Object(rawptr(ObjC.objc_lookUpClass(name)))}

@(private)
add :: proc(cls: NS.Class, name: cstring, imp: rawptr, encoding: cstring) {
	assert(ObjC.class_addMethod(cls, ObjC.sel_registerName(name), auto_cast imp, encoding))
}

@(private)
allocate_class :: proc(super, name: cstring) -> NS.Class {
	cls := ObjC.objc_allocateClassPair(NS.Class(rawptr(class_object(super))), name, 0)
	assert(cls != nil)
	return cls
}

@(private)
register :: proc() {
	if root_class != nil do return
	app := intrinsics.objc_send(Object, class_object("NSApplication"), "sharedApplication")
	assert(app != nil)
	if intrinsics.objc_send(NS.Integer, app, "activationPolicy") != 2 {
		intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(2))
		assert(intrinsics.objc_send(NS.Integer, app, "activationPolicy") == 2)
	}
	context_class = allocate_class("NSObject", "GekkoPaneTestInputContext")
	add(context_class, "discardMarkedText", rawptr(imp_discard), "v@:")
	add(context_class, "invalidateCharacterCoordinates", rawptr(imp_invalidate), "v@:")
	ObjC.objc_registerClassPair(context_class)

	root_class = allocate_class("NSView", "GekkoPaneTestRoot")
	add(root_class, "acceptsFirstResponder", rawptr(imp_yes), "B@:")
	add(root_class, "becomeFirstResponder", rawptr(imp_root_focus), "B@:")
	add(root_class, "willRemoveSubview:", rawptr(imp_remove), "v@:@")
	add(root_class, "mouseUp:", rawptr(imp_mouse_up), "v@:@")
	add(root_class, "copy:", rawptr(imp_copy), "v@:@")
	ObjC.objc_registerClassPair(root_class)

	window_class = allocate_class("NSWindow", "GekkoPaneTestWindow")
	add(window_class, "makeFirstResponder:", rawptr(imp_make_responder), "B@:@")
	ObjC.objc_registerClassPair(window_class)
}

init :: proc(r: ^Rig, allocator := context.allocator) {
	assert(active == nil)
	active = r
	r.ctx = context
	register()
	frame := NS.Rect{{0, 0}, {300, 120}}
	root := intrinsics.objc_send(Object, Object(rawptr(root_class)), "alloc")
	assert(root != nil)
	r.root = intrinsics.objc_send(Object, root, "initWithFrame:", frame)
	assert(r.root != nil)
	window := intrinsics.objc_send(Object, Object(rawptr(window_class)), "alloc")
	assert(window != nil)
	frame.origin = {100, 200}
	r.window = intrinsics.objc_send(Object, window, "initWithContentRect:styleMask:backing:defer:",
		frame, NS.UInteger(0), NS.UInteger(2), bool(true))
	assert(r.window != nil)
	intrinsics.objc_send(nil, r.window, "setReleasedWhenClosed:", bool(false))
	intrinsics.objc_send(nil, r.window, "setContentView:", r.root)
	assert(make_first(r, r.root))
	assert(panes.group_init(&r.group, rawptr(r.root), {r, wake}, allocator) == .None)
	r.group.pressed = pressed
}

destroy :: proc(r: ^Rig) {
	for &e in r.editors {
		e.key, e.on_signal, e.on_settled = nil, nil, nil
	}
	r.on_root_focus, r.on_remove = nil, nil
	for &e in r.editors {
		if e.id != 0 && panes.view(&r.group, e.id) != nil do panes.close(&r.group, e.id)
	}
	panes.service(&r.group)
	err := panes.group_destroy(&r.group)
	assert(err == .None || err == .Not_Ready)
	r.window->release()
	r.root->release()
	for &e in r.editors {
		if e.view != nil do e.view->release()
		if e.fake_context != nil do e.fake_context->release()
	}
	active = nil
}

open :: proc(r: ^Rig, index: int, text := "", policy := panes.Resolve.Commit, bind := true) -> ^Editor {
	e := &r.editors[index]
	assert(e.id == 0 || e.closes > 0)
	if e.view != nil do e.view->release()
	if e.fake_context != nil do e.fake_context->release()
	previous_closes := e.closes
	e^ = {owner = r, policy = policy}
	id, err := panes.open(&r.group, {name = "Pane", resolve = policy,
		client = {user = e, resolve = resolve, focus = on_focus, closed = closed}})
	assert(err == .None && id != 0)
	e.id = id
	e.view = Object(panes.view(&r.group, id))
	assert(e.view != nil)
	e.view->retain()
	e.fake_context = intrinsics.objc_send(Object, Object(rawptr(context_class)), "new")
	assert(e.fake_context != nil)
	e.closes = previous_closes
	if !patched {
		cls := ObjC.object_getClass(ObjC.id(e.view))
		add(cls, "inputContext", rawptr(imp_input_context), "@@:")
		add(cls, "interpretKeyEvents:", rawptr(imp_interpret), "v@:@")
		patched = true
	}
	if bind {
		s, alloc_err := new(ime.Session)
		assert(alloc_err == nil)
		e.session = s
		assert(ime.session_init_with_options(s, text, len(text), len(text), {changed = edited, caret = caret},
			e, {accept = accept}) == .None)
		assert(ime.session_set_route(s, {settled = settled, equivalent = equivalent, action = action}) == .None)
		assert(ime.attach(rawptr(e.view), s) == .None)
	}
	return e
}

@(private)
wake :: proc(user: rawptr) {(^Rig)(user).wakes += 1}
@(private)
pressed :: proc() -> bool {return active != nil && active.pressed}
@(private)
accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
	e := (^Editor)(user)
	return !(e.reject_commit && kind == .Unmark)
}
@(private)
edited :: proc(user: rawptr, kind: ime.Change_Kind, old, next: ime.View) {(^Editor)(user).edits += 1}
@(private)
caret :: proc(user: rawptr, v: ime.View, lo, hi: int) -> (ime.Rect, int, bool) {
	r, ok := ime.view_to_screen(rawptr((^Editor)(user).view), (^Editor)(user).caret)
	return r, hi, ok
}
@(private)
equivalent :: proc(user: rawptr, event: rawptr, key: ime.Key_State) -> bool {
	(^Editor)(user).equivalents += 1
	return true
}
@(private)
action :: proc(user: rawptr, op: ime.Edit_Op) -> bool {
	(^Editor)(user).actions += 1
	return false
}
@(private)
settled :: proc(user: rawptr) {
	e := (^Editor)(user)
	if e.on_settled != nil do e.on_settled(e)
}
@(private)
signal :: proc(e: ^Editor, s: Signal) {
	if e.signal_count < len(e.signals) {
		e.signals[e.signal_count] = s
		e.signal_count += 1
	}
	if e.on_signal != nil do e.on_signal(e, s)
}
@(private)
on_focus :: proc(user: rawptr, focused: bool) {signal((^Editor)(user), .Focus_In if focused else .Focus_Out)}
@(private)
resolve :: proc(user: rawptr, how: panes.Resolve) -> bool {
	e := (^Editor)(user)
	signal(e, .Resolve)
	if e.stuck || e.session == nil do return false
	return (ime.unmark(e.session) if how == .Commit else ime.cancel(e.session)) == .None
}
@(private)
closed :: proc(user: rawptr) {
	e := (^Editor)(user)
	e.closes += 1
	signal(e, .Closed)
	if e.session != nil {
		assert(ime.detach(rawptr(e.view)) == .None)
		assert(ime.session_destroy(e.session) == .None)
		free(e.session)
		e.session = nil
	}
}

@(private)
find :: proc "contextless" (obj: Object, by_context: bool) -> ^Editor {
	if active == nil do return nil
	for &e in active.editors {
		if (e.fake_context if by_context else e.view) == obj do return &e
	}
	return nil
}
@(private)
imp_yes :: proc "c" (self: Object, _: NS.SEL) -> bool {return true}
@(private)
imp_root_focus :: proc "c" (self: Object, _: NS.SEL) -> bool {
	context = runtime.default_context()
	if active != nil && active.on_root_focus != nil {
		context = active.ctx
		active.on_root_focus(active)
	}
	return true
}
@(private)
imp_make_responder :: proc "c" (self: Object, cmd: NS.SEL, next: Object) -> bool {
	context = runtime.default_context()
	if active != nil do active.responder_requests += 1
	super := ObjC.class_getSuperclass(window_class)
	call := cast(proc "c" (Object, NS.SEL, Object) -> bool)rawptr(ObjC.class_getMethodImplementation(super, cmd))
	return call(self, cmd, next)
}
@(private)
imp_remove :: proc "c" (self: Object, _: NS.SEL, child: Object) {
	context = runtime.default_context()
	if active != nil && active.on_remove != nil {
		context = active.ctx
		active.on_remove(active)
	}
}
@(private)
imp_mouse_up :: proc "c" (self: Object, _: NS.SEL, event: Object) {
	context = runtime.default_context()
	if active != nil do active.mouse_ups += 1
}
@(private)
imp_copy :: proc "c" (self: Object, _: NS.SEL, sender: Object) {
	context = runtime.default_context()
	if active != nil do active.copies += 1
}
@(private)
imp_discard :: proc "c" (self: Object, _: NS.SEL) {
	context = runtime.default_context()
	if e := find(self, true); e != nil {
		context = e.owner.ctx
		e.discards += 1
		if e.echo_discard {
			send(e.view, "に")
			intrinsics.objc_send(NS._NSRange, e.view, "selectedRange")
		}
	}
}
@(private)
imp_invalidate :: proc "c" (self: Object, _: NS.SEL) {
	context = runtime.default_context()
	if e := find(self, true); e != nil do e.invalidations += 1
}
@(private)
imp_input_context :: proc "c" (self: Object, _: NS.SEL) -> Object {
	context = runtime.default_context()
	if e := find(self, false); e != nil do return e.fake_context
	return nil
}
@(private)
imp_interpret :: proc "c" (self: Object, _: NS.SEL, events: Object) {
	context = runtime.default_context()
	if e := find(self, false); e != nil && e.key != nil {
		context = e.owner.ctx
		e.key(e)
	}
}

make_first :: proc(r: ^Rig, v: Object) -> bool {
	return intrinsics.objc_send(bool, r.window, "makeFirstResponder:", v)
}
first :: proc(r: ^Rig) -> Object {return intrinsics.objc_send(Object, r.window, "firstResponder")}

send :: proc(v: Object, str: string, mark := false) {
	obj := NS.String.alloc()->initWithBytes(raw_data(str), NS.UInteger(len(str)), NS.UTF8StringEncoding)
	assert(obj != nil)
	defer Object(obj)->release()
	missing := NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}
	if mark {
		r, ok := ime.bytes_to_range(str, 0, len(str))
		assert(ok)
		intrinsics.objc_send(nil, v, "setMarkedText:selectedRange:replacementRange:", obj,
			NS._NSRange{NS.UInteger(r.length), 0}, missing)
	} else {
		intrinsics.objc_send(nil, v, "insertText:replacementRange:", obj, missing)
	}
}

key_down :: proc(e: ^Editor, handler: proc(e: ^Editor)) {
	e.key = handler
	defer e.key = nil
	event := intrinsics.objc_send(Object, class_object("NSObject"), "new")
	assert(event != nil)
	defer event->release()
	intrinsics.objc_send(nil, e.view, "keyDown:", event)
}
