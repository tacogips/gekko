#+build darwin
package gekko_ime

// Native NSTextInputClient adapter for custom NSView / MTKView subclasses.
// See ime/design.md. A host allocates its view subclass with objc_allocateClassPair,
// calls `install` on the fresh unregistered pair, then registers it. Every attached
// view instance binds one Session through a private pointer ivar. The adapter creates
// no window, app or event loop and never posts an event.
//
// Main thread only. All entry points are typed `proc "c"` functions that restore the
// Odin context first. Odin has no exceptions, so no failure unwinds across the ABI;
// failures are recorded in Session.last or reported through the documented missing
// values (NSNotFound ranges, zero rects, nil objects).

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import "../text_index"

IVAR_NAME: cstring : "gekko_ime_session"
PROTOCOL_NAME: cstring : "NSTextInputClient"

Install_Error :: enum {
	None,
	Nil_Class,
	No_Protocol, // NSTextInputClient is not known to the runtime
	Ivar_Failed, // class already registered, or the ivar name collides
	Protocol_Failed,
	Method_Failed, // a local method already exists, or the runtime refused it
}

Attach_Error :: enum {
	None,
	Bad_View, // nil view or nil session
	Not_Installed, // the view's class was not prepared by `install`
	Not_Ready, // session not initialized
	Busy, // session is executing a transaction or native conversion
	Session_Bound, // the session is already attached to a view
	View_Bound, // the view already has a session
}

// ---------------------------------------------------------------------------------
// Installation

// Installs the ivar, the NSTextInputClient protocol and all methods on a fresh,
// unregistered class pair. Never replaces an existing local method. On any failure the
// host must discard the pair with objc_disposeClassPair and start over.
install :: proc(cls: NS.Class) -> Install_Error {
	if cls == nil {
		return .Nil_Class
	}
	proto := ObjC.objc_getProtocol(PROTOCOL_NAME)
	if proto == nil {
		return .No_Protocol
	}
	if !ObjC.class_addIvar(cls, IVAR_NAME, size_of(rawptr), 3, "^v") {
		return .Ivar_Failed
	}
	if !ObjC.class_conformsToProtocol(cls, proto) && !ObjC.class_addProtocol(cls, proto) {
		return .Protocol_Failed
	}
	ok := true
	// NSTextInputClient
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("insertText:replacementRange:"), auto_cast imp_insert_text, "v@:@{_NSRange=QQ}")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("doCommandBySelector:"), auto_cast imp_do_command, "v@::")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("setMarkedText:selectedRange:replacementRange:"), auto_cast imp_set_marked_text, "v@:@{_NSRange=QQ}{_NSRange=QQ}")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("unmarkText"), auto_cast imp_unmark_text, "v@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("selectedRange"), auto_cast imp_selected_range, "{_NSRange=QQ}@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("markedRange"), auto_cast imp_marked_range, "{_NSRange=QQ}@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("hasMarkedText"), auto_cast imp_has_marked_text, "B@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("attributedSubstringForProposedRange:actualRange:"), auto_cast imp_attributed_substring, "@@:{_NSRange=QQ}^{_NSRange=QQ}")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("validAttributesForMarkedText"), auto_cast imp_valid_attributes, "@@:")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("firstRectForCharacterRange:actualRange:"), auto_cast imp_first_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("characterIndexForPoint:"), auto_cast imp_character_index, "Q@:{CGPoint=dd}")) && ok
	// NSResponder
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("keyDown:"), auto_cast imp_key_down, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("cancelOperation:"), auto_cast imp_cancel_operation, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("acceptsFirstResponder"), auto_cast imp_accepts_first_responder, "B@:")) && ok
	if !ok {
		return .Method_Failed
	}
	return .None
}

// Allocates `name` below `super`, installs the adapter and registers the class. A
// failed pair is disposed here, so nothing partial is ever registered.
install_new_class :: proc(super: NS.Class, name: cstring) -> (cls: NS.Class, err: Install_Error) {
	if super == nil {
		return nil, .Nil_Class
	}
	c := ObjC.objc_allocateClassPair(super, name, 0)
	if c == nil {
		return nil, .Nil_Class
	}
	if e := install(c); e != .None {
		ObjC.objc_disposeClassPair(c)
		return nil, e
	}
	ObjC.objc_registerClassPair(c)
	return c, .None
}

// ---------------------------------------------------------------------------------
// Binding

@(private)
slot_ptr :: proc "contextless" (view: rawptr) -> (slot: ^^Session, ok: bool) {
	if view == nil {
		return nil, false
	}
	cls := ObjC.object_getClass((ObjC.id)(view))
	if cls == nil {
		return nil, false
	}
	iv := ObjC.class_getInstanceVariable(cls, IVAR_NAME)
	if iv == nil {
		return nil, false
	}
	off := ObjC.ivar_getOffset(iv)
	if off < 0 || uint(off) + size_of(rawptr) > uint(ObjC.class_getInstanceSize(cls)) {
		return nil, false
	}
	proto := ObjC.objc_getProtocol(PROTOCOL_NAME)
	if proto == nil || !ObjC.class_conformsToProtocol(cls, proto) {
		return nil, false
	}
	return (^^Session)(rawptr(uintptr(view) + uintptr(off))), true
}

// The session bound to `view`, or nil (detached, unbound, or not an installed class).
bound_session :: proc "contextless" (view: rawptr) -> ^Session {
	slot, ok := slot_ptr(view)
	if !ok {
		return nil
	}
	return slot^
}

// Binds `s` to `view` one to one. The caller keeps the view alive and the session
// address, allocator and hook context stable until `detach`. A stale mark is resolved
// before attach returns, with a discard if its old context was never told.
attach :: proc(view: rawptr, s: ^Session) -> Attach_Error {
	if view == nil || s == nil {
		return .Bad_View
	}
	slot, ok := slot_ptr(view)
	if !ok {
		return .Not_Installed
	}
	if !s.inited {
		return .Not_Ready
	}
	if s.busy > 0 || s.pins > 0 || s.discard.sending {
		return .Busy
	}
	if s.bound {
		return .Session_Bound
	}
	if slot^ != nil {
		return .View_Bound
	}
	if gate := gate_slot(view); gate != nil && gate^ != nil do s.gate = gate^^
	slot^ = s
	s.bound = true
	s.view = view
	s.answered = {mark = MISSING}
	// lifetime: the caller keeps the session and view alive across attach.
	s.pins += 1
	if still_marked(s) {
		told := s.discard.told
		end_marked(s)
		s.discard.owed = !told
	}
	s.discard.told = false
	if !s.settlement_pending do close_message(s)
	query_release(s, leave_gate = false)
	return .None
}

// Clears the slot and backlink before any storage is released; emits no edit.
// Refused while the session is delivering a change or dispatching a key event.
// Detaching an unbound view is a no-op. An outstanding mark or debt is reported
// after the slot is cleared, to the input context of the old view.
detach :: proc(view: rawptr) -> Error {
	slot, ok := slot_ptr(view)
	if !ok {
		return .None
	}
	s := slot^
	if s == nil {
		return .None
	}
	if s.busy > 0 || s.pins > 0 || s.discard.sending {
		return .Busy
	}
	// lifetime: the caller owns the view; busy keeps s alive in its snapshot hook.
	s.busy += 1
	marked := still_marked(s)
	s.busy -= 1
	owe := s.discard.owed || marked
	s.discard = {told = marked}
	slot^ = nil
	s.bound = false
	s.view = nil
	s.gate = {}
	if owe do discard_marked_text(view)
	return .None
}

// ---------------------------------------------------------------------------------
// String conversion

@(private)
to_range :: proc "contextless" (r: NS._NSRange) -> Range {
	return Range{uint(r.location), uint(r.length)}
}

@(private)
from_range :: proc "contextless" (r: Range) -> NS._NSRange {
	return NS._NSRange{NS.UInteger(r.location), NS.UInteger(r.length)}
}

@(private)
missing_ns :: proc "contextless" () -> NS._NSRange {
	return from_range(MISSING)
}

// Copies an NSString or NSAttributedString (including subclasses) to validated UTF-8.
// Nil and unrelated objects are rejected. The object is only borrowed for the call.
// Free the result with `delete(out, allocator)`.
ns_to_utf8 :: proc(obj: rawptr, allocator: runtime.Allocator) -> (out: []u8, err: Error) {
	if obj == nil {
		return nil, .Bad_Input
	}
	o := (^NS.Object)(obj)
	str := o
	if intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSAttributedString")) {
		str = intrinsics.objc_send(^NS.Object, o, "string")
		if str == nil {
			return nil, .Bad_Input
		}
	} else if !intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSString")) {
		return nil, .Bad_Input
	}
	n := uint(intrinsics.objc_send(NS.UInteger, str, "length"))
	if n > uint(text_index.MAX_TEXT_BYTES) {
		return nil, .Too_Large
	}
	if n == 0 {
		return nil, .None
	}
	units, aerr := make([]u16, int(n), allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	defer delete(units, allocator)
	intrinsics.objc_send(nil, str, "getCharacters:range:", raw_data(units), NS._NSRange{0, NS.UInteger(n)})
	return utf16_to_utf8(units, allocator)
}

// Creates an autoreleased, unstyled NSAttributedString from UTF-8 bytes with an
// explicit length. Nil on failure.
@(private)
make_attributed :: proc(str: string) -> rawptr {
	nsstr := NS.String.alloc()->initWithBytes(raw_data(str), NS.UInteger(len(str)), NS.UTF8StringEncoding)
	if nsstr == nil {
		return nil
	}
	astr := NS.AttributedString.alloc()->initWithString(nsstr)
	(^NS.Object)(nsstr)->release()
	if astr == nil {
		return nil
	}
	return rawptr((^NS.Object)(astr)->autorelease())
}

// Name of a selector forwarded to the command hook.
selector_name :: proc(sel: rawptr) -> string {
	if sel == nil {
		return ""
	}
	return string(ObjC.sel_getName(NS.SEL(sel)))
}

// ---------------------------------------------------------------------------------
// Entry points (typed proc "c", self and SEL first)

@(private)
imp_accepts_first_responder :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	return bound_session(self) != nil
}

@(private)
NS_KEY_DOWN :: NS.UInteger(10)
@(private)
NS_KEY_UP :: NS.UInteger(11)

// Reads the fields of a real key event. A host or test may pass any other object; it
// then only reports that a key is being dispatched.
@(private)
key_state_of :: proc(s: ^Session, event: rawptr) -> Key_State {
	k := Key_State{present = true}
	o := (^NS.Object)(event)
	if intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSEvent")) &&
	   intrinsics.objc_send(NS.UInteger, o, "type") == NS_KEY_DOWN {
		k.key_code = u16(intrinsics.objc_send(u16, o, "keyCode"))
		k.flags = u64(intrinsics.objc_send(NS.UInteger, o, "modifierFlags"))
		k.is_repeat = intrinsics.objc_send(bool, o, "isARepeat")
	}
	if v, ok := query_view(s); ok {
		k.marked_at_entry = v.has_mark
	}
	return k
}

@(private)
interpret :: proc(self: rawptr, event: rawptr) {
	// One interpretation of one event. No parallel insertion, no second dispatch to
	// super. The mutation guard is not held, so the client callbacks can run.
	events := NS.Array.arrayWithObject(NS.id(event))
	if events == nil {
		return
	}
	intrinsics.objc_send(nil, (^NS.Object)(self), "interpretKeyEvents:", events)
}

@(private)
imp_key_down :: proc "c" (self: rawptr, _: NS.SEL, event: rawptr) {
	context = runtime.default_context()
	s := bound_session(self)
	if s == nil || !s.inited || event == nil || s.busy > 0 || s.in_key_down || s.discard.sending {
		return
	}
	if !gate_permitted(s, .Command) do return
	s.in_key_down = true
	pin(s)
	defer message_end(s)
	saved := s.key
	s.key = key_state_of(s, event)
	defer {
		s.key = saved
		s.in_key_down = false
	}
	decision := Key_Route.Interpret
	if s.route.key != nil {
		decision = s.route.key(s.user, event, s.key)
	}
	switch decision {
	case .Interpret:
		interpret(self, event)
	case .Consumed:
	case .Next_Responder:
		next := intrinsics.objc_send(^NS.Object, (^NS.Object)(self), "nextResponder")
		if next != nil {
			intrinsics.objc_send(nil, next, "keyDown:", (^NS.Object)(event))
		}
	}
}

// Command selectors share the native message boundary.
@(private)
// lifetime: message_begin pins s through delivery and command callbacks.
native_command :: proc(s: ^Session, sel: rawptr, is_cancel: bool) {
	kind := Message_Kind.Cancel if is_cancel else Message_Kind.Command
	if !message_begin(s, kind) do return
	defer message_end(s)
	owed := s.discard.owed
	if route_deliver(s, Message{kind = kind, selector = sel, selected = MISSING, replacement = MISSING, key = s.key}) == .Session {
		command(s, sel, is_cancel)
	}
	if is_cancel && !still_marked(s) do s.discard.owed = owed
}

@(private)
imp_cancel_operation :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	s := bound_session(self)
	if s == nil {
		return
	}
	native_command(s, rawptr(sel), true)
}

@(private)
imp_do_command :: proc "c" (self: rawptr, _: NS.SEL, sel: NS.SEL) {
	context = runtime.default_context()
	s := bound_session(self)
	if s == nil || sel == nil {
		return
	}
	is_cancel := sel == intrinsics.objc_find_selector("cancelOperation:")
	native_command(s, rawptr(sel), is_cancel)
}

// Insert and Mark. Rejects before any native allocation or conversion when the
// session cannot take an edit, recording the error the session transition would.
@(private)
native_edit :: proc(self: rawptr, kind: Message_Kind, str: rawptr, selected, repl: Range) {
	s := bound_session(self)
	if s == nil {
		return
	}
	if !message_begin(s, kind) {
		return
	}
	// lifetime: the message pin keeps the session alive until conversion and delivery end.
	defer message_end(s)
	if s.discard.owed || s.discard.refused {
		s.last = .Rejected
		return
	}
	marked := still_marked(s)
	allocator := s.allocator
	s.busy += 1
	utf8, err := ns_to_utf8(str, allocator)
	s.busy -= 1
	if err != .None {
		native_edit_outcome(s, kind, marked, 0, err)
		return
	}
	length := len(utf8)
	outcome: Error
	switch route_deliver(s, Message{kind = kind, text = string(utf8), selected = selected, replacement = repl, key = s.key}) {
	case .Session:
		if kind == .Mark {
			outcome = mark_text(s, string(utf8), selected, repl)
		} else {
			outcome = insert_text(s, string(utf8), repl)
		}
	case .Handled, .Refused:
		outcome = s.last
	}
	s.busy += 1
	delete(utf8, allocator)
	s.busy -= 1
	native_edit_outcome(s, kind, marked, length, outcome)
}

@(private)
// lifetime: native_edit holds the message pin through the snapshot hook.
native_edit_outcome :: proc(s: ^Session, kind: Message_Kind, marked: bool, length: int, outcome: Error) {
	s.last = outcome
	if outcome != .None {
		s.discard.refused = kind == .Mark || marked
		return
	}
	s.discard.owed = false
	if kind == .Mark && length > 0 {
		v, ok := query_view(s)
		s.discard.owed = ok && !v.has_mark
	}
}

@(private)
imp_insert_text ::proc "c" (self: rawptr, _: NS.SEL, str: rawptr, repl: NS._NSRange) {
	context = runtime.default_context()
	native_edit(self, .Insert, str, MISSING, to_range(repl))
}

@(private)
imp_set_marked_text :: proc "c" (self: rawptr, _: NS.SEL, str: rawptr, sel_range: NS._NSRange, repl: NS._NSRange) {
	context = runtime.default_context()
	native_edit(self, .Mark, str, to_range(sel_range), to_range(repl))
}

@(private)
imp_unmark_text :: proc "c" (self: rawptr, _: NS.SEL) {
	context = runtime.default_context()
	s := bound_session(self)
	if s == nil {
		return
	}
	if !message_begin(s, .Unmark) do return
	defer message_end(s)
	owed := s.discard.owed
	if route_deliver(s, Message{kind = .Unmark, selected = MISSING, replacement = MISSING, key = s.key}) == .Session {
		unmark(s)
	}
	if s.last == .None && !still_marked(s) do s.discard.owed = owed
}

// lifetime: the caller owns the view. A successful lookup pins its session until query_end.
@(private)
query_session :: proc(view: rawptr) -> (s: ^Session, allowed: bool) {
	p := bound_session(view)
	if p == nil || !p.inited do return nil, false
	pin(p)
	return p, query_permitted(p)
}

// Pure queries remain silent; an edit nested in a query settles at final release.
@(private)
query_end :: proc(s: ^Session) {
	query_release(s)
}

@(private)
query_ranges :: proc(view: rawptr) -> Answered {
	s, allowed := query_session(view)
	if s == nil do return {MISSING, MISSING}
	if allowed do checked_answer(s)
	answer := s.answered
	// Settled may destroy the session. The return value contains no borrowed storage.
	query_end(s)
	return answer
}

@(private)
imp_selected_range :: proc "c" (self: rawptr, _: NS.SEL) -> NS._NSRange {
	context = runtime.default_context()
	return from_range(query_ranges(self).sel)
}

@(private)
imp_marked_range :: proc "c" (self: rawptr, _: NS.SEL) -> NS._NSRange {
	context = runtime.default_context()
	return from_range(query_ranges(self).mark)
}

@(private)
imp_has_marked_text :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	return !is_missing(query_ranges(self).mark)
}

@(private)
imp_attributed_substring :: proc "c" (self: rawptr, _: NS.SEL, r: NS._NSRange, actual: ^NS._NSRange) -> rawptr {
	context = runtime.default_context()
	if actual != nil {
		actual^ = missing_ns()
	}
	s, allowed := query_session(self)
	if s == nil do return nil
	defer query_end(s)
	if !allowed do return nil
	v, checked := checked_answer(s)
	if !checked do return nil
	str: string
	act: Range
	ok: bool
	if s.route.snapshot != nil {
		lo, hi, clipped, overlap := clip_range(v.text, to_range(r))
		if !overlap do return nil
		str, act, ok = v.text[lo:hi], clipped, true
	} else {
		str, act, ok = substring(s, to_range(r))
	}
	if !ok {
		return nil
	}
	obj := make_attributed(str)
	if obj == nil {
		return nil
	}
	if actual != nil {
		actual^ = from_range(act)
	}
	return obj
}

@(private)
imp_valid_attributes :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	context = runtime.default_context()
	return rawptr(NS.Array.array())
}

@(private)
imp_first_rect :: proc "c" (self: rawptr, _: NS.SEL, r: NS._NSRange, actual: ^NS._NSRange) -> NS.Rect {
	context = runtime.default_context()
	if actual != nil {
		actual^ = missing_ns()
	}
	s, allowed := query_session(self)
	if s == nil do return {}
	defer query_end(s)
	if !allowed do return {}
	v, checked := checked_answer(s)
	if !checked do return {}
	generation := s.generation
	rc: Rect
	act: Range
	ok: bool
	if s.route.snapshot != nil {
		rc, act, ok = view_first_rect(s, v, to_range(r))
	} else {
		rc, act, ok = first_rect(s, to_range(r))
	}
	if ok && s.gate.clip != nil do rc, ok = s.gate.clip(s.gate.user, rc)
	if !ok || generation != s.generation do return {}
	if actual != nil {
		actual^ = from_range(act)
	}
	return NS.Rect{{NS.Float(rc.x), NS.Float(rc.y)}, {NS.Float(rc.w), NS.Float(rc.h)}}
}

@(private)
imp_character_index :: proc "c" (self: rawptr, _: NS.SEL, p: NS.Point) -> NS.UInteger {
	context = runtime.default_context()
	s, allowed := query_session(self)
	if s == nil do return NS.UInteger(NOT_FOUND)
	defer query_end(s)
	if !allowed do return NS.UInteger(NOT_FOUND)
	v, checked := checked_answer(s)
	point := Point{f64(p.x), f64(p.y)}
	if !checked || !text_index.finite(point.x) || !text_index.finite(point.y) do return NS.UInteger(NOT_FOUND)
	generation := s.generation
	index: uint
	if s.route.snapshot != nil {
		index = view_index_for_point(s, v, point)
	} else {
		index = index_for_point(s, point)
	}
	return NS.UInteger(index if generation == s.generation else NOT_FOUND)
}

// ---------------------------------------------------------------------------------
// Routed clients: key equivalents and the standard edit actions

// `install` plus performKeyEquivalent:, copy:, cut:, paste:, selectAll:, undo: and redo:.
install_routed :: proc(cls: NS.Class) -> Install_Error {
	if e := install(cls); e != .None {
		return e
	}
	ok := bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("performKeyEquivalent:"), auto_cast imp_equivalent, "B@:@"))
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("copy:"), auto_cast imp_copy, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("cut:"), auto_cast imp_cut, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("paste:"), auto_cast imp_paste, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("selectAll:"), auto_cast imp_select_all, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("undo:"), auto_cast imp_undo, "v@:@")) && ok
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("redo:"), auto_cast imp_redo, "v@:@")) && ok
	return .None if ok else .Method_Failed
}

// The superclass implementation below the class that owns ours. Window subclasses the
// installed class again for transparency, so the object's class is not the owner.
@(private)
super_equivalent :: proc(self: rawptr, sel: NS.SEL, event: rawptr) -> bool {
	ours := rawptr(imp_equivalent)
	for c := ObjC.object_getClass((ObjC.id)(self)); c != nil; c = ObjC.class_getSuperclass(c) {
		super := ObjC.class_getSuperclass(c)
		if super == nil {
			break
		}
		if rawptr(ObjC.class_getMethodImplementation(c, sel)) == ours &&
		   rawptr(ObjC.class_getMethodImplementation(super, sel)) != ours {
			next := cast(proc "c" (self: rawptr, sel: NS.SEL, event: rawptr) -> bool)rawptr(ObjC.class_getMethodImplementation(super, sel))
			return next(self, sel, event)
		}
	}
	return false
}

@(private)
imp_equivalent :: proc "c" (self: rawptr, sel: NS.SEL, event: rawptr) -> bool {
	context = runtime.default_context()
	s := bound_session(self)
	if s != nil && s.inited && !s.discard.sending && event != nil && s.route.equivalent != nil && gate_permitted(s, .Command) {
		window := intrinsics.objc_send(^NS.Object, (^NS.Object)(self), "window")
		if window != nil && rawptr(intrinsics.objc_send(^NS.Object, window, "firstResponder")) == self {
			if s.busy > 0 || s.delivering {
				s.last = .Busy
				return true
			}
			pin(s)
			saved := s.key
			s.key = key_state_of(s, event)
			handled := s.route.equivalent(s.user, event, s.key)
			s.key = saved
			message_end(s)
			if handled {
				return true
			}
		}
	}
	return super_equivalent(self, sel, event)
}

@(private)
native_action :: proc(self: rawptr, sel: NS.SEL, sender: rawptr, op: Edit_Op) {
	s := bound_session(self)
	if s != nil && s.discard.sending do return
	if s != nil && s.inited && s.route.action != nil {
		if !message_begin(s, .Command) {
			return
		}
		handled := s.route.action(s.user, op)
		message_end(s)
		if handled {
			return
		}
	} else if gate_slot(self) != nil && (s == nil || !s.inited || !gate_permitted(s, .Command)) {
		return
	}
	next := intrinsics.objc_send(^NS.Object, (^NS.Object)(self), "nextResponder")
	if next != nil {
		intrinsics.objc_send(bool, next, "tryToPerform:with:", sel, (^NS.Object)(sender))
	}
}

@(private)
imp_copy :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Copy)
}

@(private)
imp_cut :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Cut)
}

@(private)
imp_paste :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Paste)
}

@(private)
imp_select_all :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Select_All)
}

@(private)
imp_undo :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Undo)
}

@(private)
imp_redo :: proc "c" (self: rawptr, sel: NS.SEL, sender: rawptr) {
	context = runtime.default_context()
	native_action(self, sel, sender, .Redo)
}
