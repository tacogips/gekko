#+build darwin
package ime_answers_rig

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ime "../../../ime"

// The fixture looks up NSView by name in both tests and standalone replays.
@(require) foreign import appkit "system:AppKit.framework"

Rig :: struct {
	session: ime.Session,
	views, contexts: [2]^NS.Object,
	event: ^NS.Object,
	ctx: runtime.Context,
	discards: [2]int,
	during_interpret, discard_depth: int,
	discard_bound: bool,
	interpreting: bool,
	on_interpret, on_discard: proc(r: ^Rig),
	user: rawptr, // lifetime: borrowed from the test or replay through destroy
}

@(private)
active: rawptr // lifetime: caller-owned Rig, cleared before destroy returns
@(private)
view_class, context_class: NS.Class

@(private)
obj :: proc(cls: NS.Class) -> ^NS.Object {
	return (^NS.Object)(rawptr(cls))
}

@(private)
discard :: proc "c" (self: rawptr, _: NS.SEL) {
	context = runtime.default_context()
	r := (^Rig)(active)
	if r == nil do return
	context = r.ctx
	for input, i in r.contexts {
		if rawptr(input) != self do continue
		r.discards[i] += 1
		r.discard_bound = ime.bound_session(r.views[i]) != nil
		r.discard_depth = r.session.pins
		if r.interpreting do r.during_interpret += 1
		if r.on_discard != nil do r.on_discard(r)
		return
	}
}

@(private)
input_context :: proc "c" (self: rawptr, _: NS.SEL) -> ^NS.Object {
	r := (^Rig)(active)
	if r == nil do return nil
	for view, i in r.views {
		if rawptr(view) == self do return r.contexts[i]
	}
	return nil
}

@(private)
interpret :: proc "c" (_: rawptr, _: NS.SEL, _: rawptr) {
	context = runtime.default_context()
	r := (^Rig)(active)
	if r == nil || r.on_interpret == nil do return
	context = r.ctx
	r.interpreting = true
	r.on_interpret(r)
	r.interpreting = false
}

@(private)
register :: proc() -> bool {
	if view_class != nil do return true
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoIMEAnswersView", 0)
	if cls == nil do return false
	if ime.install_routed(cls) != .None ||
	   !ObjC.class_addMethod(cls, intrinsics.objc_find_selector("inputContext"), auto_cast input_context, "@@:") ||
	   !ObjC.class_addMethod(cls, intrinsics.objc_find_selector("interpretKeyEvents:"), auto_cast interpret, "v@:@") {
		ObjC.objc_disposeClassPair(cls)
		return false
	}
	input := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoIMEAnswersContext", 0)
	if input == nil {
		ObjC.objc_disposeClassPair(cls)
		return false
	}
	if !ObjC.class_addMethod(input, intrinsics.objc_find_selector("discardMarkedText"), auto_cast discard, "v@:") {
		ObjC.objc_disposeClassPair(input)
		ObjC.objc_disposeClassPair(cls)
		return false
	}
	ObjC.objc_registerClassPair(input)
	ObjC.objc_registerClassPair(cls)
	view_class, context_class = cls, input
	return true
}

// lifetime: r is owned by the caller and stays at its address until destroy.
init :: proc(r: ^Rig, value: string, at: int, route: ime.Route = {}, options: ime.Options = {}, bind := true) -> bool {
	if active != nil || !register() do return false
	r.ctx = context
	if ime.session_init_with_options(&r.session, value, at, at, {}, r, options) != .None do return false
	active = rawptr(r)
	for i in 0 ..< len(r.views) {
		r.views[i] = intrinsics.objc_send(^NS.Object, obj(view_class), "new")
		r.contexts[i] = intrinsics.objc_send(^NS.Object, obj(context_class), "new")
		if r.views[i] == nil || r.contexts[i] == nil {
			destroy(r)
			return false
		}
	}
	r.event = NS.Object.alloc()->init()
	if r.event == nil || ime.session_set_route(&r.session, route) != .None ||
	   (bind && ime.attach(r.views[0], &r.session) != .None) {
		destroy(r)
		return false
	}
	return true
}

// lifetime: active borrows r until the last detach callback has returned.
destroy :: proc(r: ^Rig) {
	r.on_discard = nil
	for view in r.views do if view != nil {assert(ime.detach(view) == .None)}
	assert(ime.session_destroy(&r.session) == .None)
	for view in r.views do if view != nil {view->release()}
	for input in r.contexts do if input != nil {input->release()}
	if r.event != nil do r.event->release()
	active = nil
}

key :: proc(r: ^Rig) {
	intrinsics.objc_send(nil, r.views[0], "keyDown:", r.event)
}

text :: proc(r: ^Rig, value: cstring, marked := false, replacement := ime.MISSING) {
	view := r.views[0]
	string := NS.String.stringWithUTF8String(value)
	assert(string != nil)
	repl := NS._NSRange{NS.UInteger(replacement.location), NS.UInteger(replacement.length)}
	if marked {
		intrinsics.objc_send(nil, view, "setMarkedText:selectedRange:replacementRange:", string,
			NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}, repl)
	} else {
		intrinsics.objc_send(nil, view, "insertText:replacementRange:", string, repl)
	}
}

unmark :: proc(r: ^Rig) {
	intrinsics.objc_send(nil, r.views[0], "unmarkText")
}

cancel :: proc(r: ^Rig) {
	intrinsics.objc_send(nil, r.views[0], "cancelOperation:", (^NS.Object)(nil))
}

selected :: proc(r: ^Rig) -> NS._NSRange {
	return intrinsics.objc_send(NS._NSRange, r.views[0], "selectedRange")
}

marked :: proc(r: ^Rig) -> NS._NSRange {
	return intrinsics.objc_send(NS._NSRange, r.views[0], "markedRange")
}

has_mark :: proc(r: ^Rig) -> bool {
	return bool(intrinsics.objc_send(NS.BOOL, r.views[0], "hasMarkedText"))
}

substring :: proc(r: ^Rig, range: ime.Range) -> (string, NS._NSRange, bool) {
	actual := NS._NSRange{}
	result := intrinsics.objc_send(^NS.Object, r.views[0], "attributedSubstringForProposedRange:actualRange:",
		NS._NSRange{NS.UInteger(range.location), NS.UInteger(range.length)}, &actual)
	if result == nil do return "", actual, false
	value := intrinsics.objc_send(^NS.Object, result, "string")
	bytes := intrinsics.objc_send(cstring, value, "UTF8String")
	return string(bytes), actual, true
}
