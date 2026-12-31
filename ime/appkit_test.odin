#+test
package gekko_ime

// Native selector dispatch tests. They register a private NSView subclass, create
// windowless views and send typed Objective-C messages directly. The overridden
// interpretKeyEvents: on the test view replaces the system input method, so nothing is
// posted to the event queue, no application is activated and no window is opened.
//
// One test procedure runs every scenario in order, because the class is registered
// once per process. Run with -define:ODIN_TEST_THREADS=1 so views are used from one thread.

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

// Observe each retired allocation after it has actually been released.
@(private = "file")
Reset_Free_Observer :: struct {
	inner: runtime.Allocator,
	session: ^Session,
	view: rawptr,
	active: bool,
	count: int,
	valid: bool,
}

@(private = "file")
reset_free_observer :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	o := (^Reset_Free_Observer)(data)
	result, err := o.inner.procedure(o.inner.data, mode, size, alignment, old_memory, old_size, loc)
	if o.active && mode == .Free {
		o.count += 1
		c := (^AK.TextInputClient)(o.view)
		r := c->selectedRange()
		actual := n_range(9, 9)
		sub := c->attributedSubstringForProposedRange(n_range(1, 2), &actual)
		ok := r.location == 1 && r.length == 2 && actual.location == 1 && actual.length == 2
		if sub == nil {
			ok = false
		} else {
			ok = ok && sub->string()->odinString() == "😀"
		}
		ok = ok && session_read(o.session).text == "a😀b"
		ok = ok && session_reset(o.session, "nested", 0, 0) == .Busy
		o.valid = o.valid && ok
	}
	return result, err
}

// Re-enter precisely when the native UTF-8 conversion buffer is freed.
@(private = "file")
Conversion_Free_Observer :: struct {
 inner: runtime.Allocator,
 session: ^Session,
 view: rawptr,
 recorder: ^Multiline_Recorder,
 active: bool,
 allocations: int,
 buffer: rawptr,
 nested: Error,
 runs: int,
}

@(private = "file")
conversion_free_observer :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
 o := (^Conversion_Free_Observer)(data)
 if o.active && mode == .Free && old_memory == o.buffer && o.buffer != nil {
  o.active = false
  o.runs += 1
  o.recorder.deny = false
  (^AK.TextInputClient)(o.view)->setMarkedText(NS.id(n_str("nested")), NF, NF)
  o.nested = o.session.last
 }
 result, err := o.inner.procedure(o.inner.data, mode, size, alignment, old_memory, old_size, loc)
 if o.active && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
  o.allocations += 1
  if o.allocations == 2 {o.buffer = raw_data(result)}
 }
 return result, err
}

@(private = "file")
NF :: NS._NSRange{NS.UInteger(NOT_FOUND), 0}

@(private = "file")
N_Rec :: struct {
	changes:    int,
	kinds:      [16]Change_Kind,
	commands:   int,
	last_sel:   rawptr,
	rect:       Rect,
	actual_hi:  int,
	caret_ok:   bool,
	hit_off:    int,
	hit_ok:     bool,
	handled:    bool,
	view:       rawptr,
	hook_detach: bool,
	detach_err: Error,
	sess:       ^Session,
	caret_runs: int,
	hit_runs:   int,
	nest:       N_Nested,
}

// Results of native messages sent back into the view from inside a hook.
@(private = "file")
N_Nested :: struct {
	mode:           int, // 0 off, 1 changed, 2 command, 3 caret, 4 hit
	runs:           int,
	last_mark:      Error,
	last_mark_nil:  Error,
	last_insert:    Error,
	last_insert_nil: Error,
	last_unmark:    Error,
	last_cancel_op: Error,
	actual_range: NS._NSRange,
	rect_h:         f64,
	index:          uint,
	marked_still:   bool,
	changes_same:   bool,
	text_same:      bool,
	hooks_same:     bool,
}

@(private = "file")
n_nested_probe :: proc(r: ^N_Rec) {
	r.nest.mode = 0
	r.nest.runs += 1
	c := (^AK.TextInputClient)(r.view)
	s := r.sess
	changes0 := r.changes
	commands0, caret0, hit0 := r.commands, r.caret_runs, r.hit_runs
	text0 := string(session_read(s).text)
	r.nest.marked_still = bool(c->hasMarkedText())

	s.last = .None
	c->setMarkedText(NS.id(n_str("x")), NF, NF)
	r.nest.last_mark = s.last
	s.last = .None
	c->setMarkedText(nil, NF, NF) // must be Busy, not Bad_Input: rejected before conversion
	r.nest.last_mark_nil = s.last
	s.last = .None
	c->insertText(NS.id(n_str("x")), NF)
	r.nest.last_insert = s.last
	s.last = .None
	c->insertText(nil, NF)
	r.nest.last_insert_nil = s.last
	s.last = .None
	c->unmarkText()
	r.nest.last_unmark = s.last
	c->doCommandBySelector(intrinsics.objc_find_selector("deleteBackward:"))
	s.last = .None
	intrinsics.objc_send(nil, (^NS.Object)(r.view), "cancelOperation:", rawptr(nil))
	r.nest.last_cancel_op = s.last
	probe_range := n_range(7, 7)
	rc := c->firstRectForCharacterRange(n_range(1, 0), &probe_range)
	r.nest.actual_range = probe_range
	r.nest.rect_h = f64(rc.size.height)
	r.nest.index = uint(c->characterIndexForPoint({1, 1}))

	r.nest.changes_same = r.changes == changes0
	r.nest.text_same = string(session_read(s).text) == text0
	r.nest.hooks_same = r.commands == commands0 && r.caret_runs == caret0 && r.hit_runs == hit0
}

@(private = "file")
n_changed :: proc(user: rawptr, kind: Change_Kind, old, new: View) {
	r := (^N_Rec)(user)
	if r.changes < len(r.kinds) {
		r.kinds[r.changes] = kind
	}
	r.changes += 1
	if r.hook_detach {
		r.detach_err = detach(r.view)
		r.hook_detach = false
	}
	if r.nest.mode == 1 {
		n_nested_probe(r)
	}
}

@(private = "file")
n_command :: proc(user: rawptr, sel: rawptr) -> bool {
	r := (^N_Rec)(user)
	r.commands += 1
	r.last_sel = sel
	if r.nest.mode == 2 {
		n_nested_probe(r)
	}
	return r.handled
}

@(private = "file")
n_caret :: proc(user: rawptr, v: View, lo, hi: int) -> (Rect, int, bool) {
	r := (^N_Rec)(user)
	r.caret_runs += 1
	if r.nest.mode == 3 {
		n_nested_probe(r)
	}
	return r.rect, r.actual_hi, r.caret_ok
}

@(private = "file")
n_hit :: proc(user: rawptr, v: View, p: Point) -> (int, bool) {
	r := (^N_Rec)(user)
	r.hit_runs += 1
	if r.nest.mode == 4 {
		n_nested_probe(r)
	}
	return r.hit_off, r.hit_ok
}

@(private = "file")
n_hooks :: proc() -> Hooks {
	return Hooks{changed = n_changed, command = n_command, caret = n_caret, hit = n_hit}
}

// State shared with the test view's interpretKeyEvents: override.
@(private = "file")
N_Probe :: struct {
	interprets:   int,
	array_count:  int,
	saw_event:    bool,
	event:        rawptr,
	script:       int,
	nested_ran:   bool,
	detach_err:   Error,
	last_marked:  bool,
	last_cancel:  bool,
}

@(private = "file")
n_probe: N_Probe

@(private = "file")
n_str :: proc(s: string) -> ^NS.String {
	o := NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)
	(^NS.Object)(o)->autorelease()
	return o
}

@(private = "file")
n_attr :: proc(s: string) -> ^NS.AttributedString {
	str := n_str(s)
	a := NS.AttributedString.alloc()->initWithString(str)
	(^NS.Object)(a)->autorelease()
	return a
}

@(private = "file")
n_range :: proc(loc, length: uint) -> NS._NSRange {
	return NS._NSRange{NS.UInteger(loc), NS.UInteger(length)}
}

// Replacement for -interpretKeyEvents: on the test view. It plays the role of the
// input method by sending scripted protocol messages back to the view.
@(private = "file")
n_interpret :: proc "c" (self: rawptr, _: NS.SEL, events: rawptr) {
	context = runtime.default_context()
	n_probe.interprets += 1
	arr := (^NS.Array)(events)
	n_probe.array_count = int(arr->count())
	if n_probe.array_count == 1 {
		n_probe.saw_event = rawptr(arr->objectAtIndex(0)) == n_probe.event
	}
	client := (^AK.TextInputClient)(self)
	switch n_probe.script {
	case 1: // Japanese preedit then commit
		client->setMarkedText(NS.id(n_str("に")), NF, NF)
		client->setMarkedText(NS.id(n_attr("にほん")), n_range(1, 2), NF)
		n_probe.last_marked = bool(client->hasMarkedText())
		client->insertText(NS.id(n_str("日本")), NF)
	case 2: // nested key event, detach during dispatch, commands, cancel
		if !n_probe.nested_ran {
			n_probe.nested_ran = true
			intrinsics.objc_send(nil, (^NS.Object)(self), "keyDown:", n_probe.event)
		}
		n_probe.detach_err = detach(self)
		client->doCommandBySelector(intrinsics.objc_find_selector("deleteBackward:"))
		client->setMarkedText(NS.id(n_str("に")), NF, NF)
		client->doCommandBySelector(intrinsics.objc_find_selector("cancelOperation:"))
		n_probe.last_cancel = !bool(client->hasMarkedText())
	}
}

@(private = "file")
n_make_class :: proc(name: cstring) -> (NS.Class, Install_Error) {
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), name, 0)
	if cls == nil {
		return nil, .Nil_Class
	}
	if e := install(cls); e != .None {
		ObjC.objc_disposeClassPair(cls)
		return nil, e
	}
	added := bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("interpretKeyEvents:"), auto_cast n_interpret, "v@:@"))
	if !added {
		ObjC.objc_disposeClassPair(cls)
		return nil, .Method_Failed
	}
	ObjC.objc_registerClassPair(cls)
	return cls, .None
}

@(private = "file")
n_view :: proc(cls: NS.Class) -> rawptr {
	raw := intrinsics.objc_send(^AK.View, (^AK.View)(cls), "alloc")
	v := intrinsics.objc_send(^AK.View, raw, "initWithFrame:", NS.Rect{{0, 0}, {100, 20}})
	return rawptr(v)
}

@(private = "file")
n_release :: proc(v: rawptr) {
	(^NS.Object)(v)->release()
}

@(private = "file")
n_key_event :: proc() -> ^AK.Event {
	return AK.Event.keyEventWithType(.KeyDown, {0, 0}, {}, 0, 0, nil, NS.AT("a"), NS.AT("a"), false, 0)
}

@(private = "file")
n_expect_range :: proc(t: ^testing.T, got: NS._NSRange, loc, length: uint, caller := #caller_location) {
	testing.expect_value(t, uint(got.location), loc, caller)
	testing.expect_value(t, uint(got.length), length, caller)
}

@(test)
test_native_selector_dispatch :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()

	cls, ierr := n_make_class("GekkoImeTestView")
	testing.expect_value(t, ierr, Install_Error.None)
	if cls == nil {
		return
	}

	// --- conformance and selector availability --------------------------------
	proto := ObjC.objc_getProtocol(PROTOCOL_NAME)
	testing.expect(t, proto != nil)
	testing.expect(t, ObjC.class_conformsToProtocol(cls, proto))
	names := [?]cstring {
		"insertText:replacementRange:",
		"doCommandBySelector:",
		"setMarkedText:selectedRange:replacementRange:",
		"unmarkText",
		"selectedRange",
		"markedRange",
		"hasMarkedText",
		"attributedSubstringForProposedRange:actualRange:",
		"validAttributesForMarkedText",
		"firstRectForCharacterRange:actualRange:",
		"characterIndexForPoint:",
		"keyDown:",
		"cancelOperation:",
		"acceptsFirstResponder",
	}
	v1 := n_view(cls)
	v2 := n_view(cls)
	defer n_release(v1)
	defer n_release(v2)
	for n in names {
		ok := intrinsics.objc_send(bool, (^NS.Object)(v1), "respondsToSelector:", ObjC.sel_registerName(n))
		testing.expectf(t, ok, "view does not respond to %s", n)
	}

	// --- unbound view is inert ---------------------------------------------------
	c1 := (^AK.TextInputClient)(v1)
	c2 := (^AK.TextInputClient)(v2)
	n_expect_range(t, c1->selectedRange(), NOT_FOUND, 0)
	n_expect_range(t, c1->markedRange(), NOT_FOUND, 0)
	testing.expect(t, !bool(c1->hasMarkedText()))
	c1->setMarkedText(NS.id(n_str("x")), NF, NF)
	c1->insertText(NS.id(n_str("x")), NF)
	c1->unmarkText()
	testing.expect(t, !intrinsics.objc_send(bool, (^NS.Object)(v1), "acceptsFirstResponder"))
	probe_range := n_range(7, 7)
	testing.expect(t, c1->attributedSubstringForProposedRange(n_range(0, 1), &probe_range) == nil)
	n_expect_range(t, probe_range, NOT_FOUND, 0)

	// A reset publishes its replacement before any retired allocation is freed.
	observer := Reset_Free_Observer{inner = context.allocator, view = v1, valid = true}
	observed: Session
	observer.session = &observed
	observer_alloc := runtime.Allocator{procedure = reset_free_observer, data = &observer}
	testing.expect_value(t, session_init(&observed, "old", 0, 0, {}, nil, observer_alloc), Error.None)
	testing.expect_value(t, attach(v1, &observed), Attach_Error.None)
	observer.active = true
	testing.expect_value(t, session_reset(&observed, "a😀b", 1, 5), Error.None)
	observer.active = false
	testing.expect_value(t, observer.count, 3)
	testing.expect(t, observer.valid)
	testing.expect_value(t, detach(v1), Error.None)
	testing.expect_value(t, session_destroy(&observed), Error.None)

 // A vetoed native commit must remain authoritative during conversion cleanup.
 free_observer := Conversion_Free_Observer{inner = context.allocator, view = v1}
 free_session: Session
 free_rec: Multiline_Recorder
 free_observer.session = &free_session
 free_observer.recorder = &free_rec
 free_alloc := runtime.Allocator{procedure = conversion_free_observer, data = &free_observer}
 testing.expect_value(t, session_init_with_options(&free_session, "base", 0, 0, Hooks{changed = multiline_changed}, &free_rec, Options{multiline = true, accept = multiline_accept}, free_alloc), Error.None)
 testing.expect_value(t, attach(v1, &free_session), Attach_Error.None)
 c1->setMarkedText(NS.id(n_str("pre")), n_range(3, 0), NF)
 free_rec.deny = true
 free_observer.active = true
 c1->insertText(NS.id(n_str("commit")), NF)
 testing.expect_value(t, free_observer.runs, 1)
 testing.expect_value(t, free_observer.nested, Error.Busy)
 testing.expect_value(t, free_session.last, Error.Rejected)
 testing.expect_value(t, session_read(&free_session).text, "prebase")
 n_expect_range(t, c1->selectedRange(), 3, 0)
 n_expect_range(t, c1->markedRange(), NOT_FOUND, 0)
 testing.expect_value(t, free_rec.changes, 2)
 testing.expect_value(t, detach(v1), Error.None)
 testing.expect_value(t, session_destroy(&free_session), Error.None)

	// --- attach rules -----------------------------------------------------------
	r1, r2: N_Rec
	s1, s2: Session
	testing.expect_value(t, session_init(&s1, "a😀b", 1, 5, n_hooks(), &r1), Error.None)
	testing.expect_value(t, session_init(&s2, "xyz", 3, 3, n_hooks(), &r2), Error.None)
	r1.view, r2.view = v1, v2
	defer session_destroy(&s1)
	defer session_destroy(&s2)

	plain := NS.Object.alloc()->init()
	defer n_release(rawptr(plain))
	testing.expect_value(t, attach(rawptr(plain), &s1), Attach_Error.Not_Installed)
	testing.expect_value(t, attach(nil, &s1), Attach_Error.Bad_View)
	testing.expect_value(t, attach(v1, nil), Attach_Error.Bad_View)
	uninit: Session
	testing.expect_value(t, attach(v1, &uninit), Attach_Error.Not_Ready)
	testing.expect_value(t, attach(v1, &s1), Attach_Error.None)
	testing.expect_value(t, attach(v1, &s2), Attach_Error.View_Bound)
	testing.expect_value(t, attach(v2, &s1), Attach_Error.Session_Bound)
	testing.expect_value(t, attach(v2, &s2), Attach_Error.None)
	testing.expect_value(t, session_destroy(&s1), Error.Busy) // bound
	testing.expect(t, intrinsics.objc_send(bool, (^NS.Object)(v1), "acceptsFirstResponder"))
	testing.expect(t, bound_session(v1) == &s1)
	testing.expect(t, bound_session(v2) == &s2)

	// --- queries and ABI results ---------------------------------------------------
	n_expect_range(t, c1->selectedRange(), 1, 2)
	n_expect_range(t, c1->markedRange(), NOT_FOUND, 0)
	testing.expect(t, !bool(c1->hasMarkedText()))
	attrs := c1->validAttributesForMarkedText()
	testing.expect(t, attrs != nil)
	testing.expect_value(t, uint(attrs->count()), uint(0))

	// Substring with a null and a non-null actual-range pointer.
	sub := c1->attributedSubstringForProposedRange(n_range(0, 1), nil)
	testing.expect(t, sub != nil)
	actual := n_range(9, 9)
	sub = c1->attributedSubstringForProposedRange(n_range(1, 2), &actual)
	testing.expect(t, sub != nil)
	n_expect_range(t, actual, 1, 2)
	testing.expect_value(t, uint(sub->length()), uint(2))
	testing.expect_value(t, sub->string()->odinString(), "😀")
	actual = n_range(9, 9)
	sub = c1->attributedSubstringForProposedRange(n_range(2, 1), &actual)
	if testing.expect(t, sub != nil) do testing.expect_value(t, sub->string()->odinString(), "😀")
	n_expect_range(t, actual, 1, 2)
	testing.expect(t, c1->attributedSubstringForProposedRange(NF, &actual) == nil)
	testing.expect(t, c1->attributedSubstringForProposedRange(n_range(1, 0), &actual) == nil)

	// Fixed rect from the host, a hook failure and invalid geometry.
	r1.rect = Rect{10, 20, 5, 12}
	r1.actual_hi = 5
	r1.caret_ok = true
	actual = n_range(9, 9)
	rc := c1->firstRectForCharacterRange(n_range(1, 2), &actual)
	testing.expect_value(t, f64(rc.origin.x), 10.0)
	testing.expect_value(t, f64(rc.origin.y), 20.0)
	testing.expect_value(t, f64(rc.size.width), 5.0)
	testing.expect_value(t, f64(rc.size.height), 12.0)
	n_expect_range(t, actual, 1, 2)
	rc = c1->firstRectForCharacterRange(n_range(1, 2), nil)
	testing.expect_value(t, f64(rc.size.height), 12.0)
	r1.rect = Rect{0, 0, -1, 1}
	actual = n_range(9, 9)
	rc = c1->firstRectForCharacterRange(n_range(1, 2), &actual)
	testing.expect_value(t, f64(rc.size.width), 0.0)
	testing.expect_value(t, f64(rc.size.height), 0.0)
	n_expect_range(t, actual, NOT_FOUND, 0)
	r1.rect = Rect{1, 1, 1, 1}
	rc = c1->firstRectForCharacterRange(n_range(2, 0), &actual) // interior of the emoji
	testing.expect_value(t, f64(rc.size.width), 0.0)

	// Hit testing: exact unit offset, or NSNotFound.
	r1.hit_ok = true
	r1.hit_off = 5
	testing.expect_value(t, uint(c1->characterIndexForPoint({3, 4})), uint(3))
	r1.hit_off = 3
	testing.expect_value(t, uint(c1->characterIndexForPoint({3, 4})), NOT_FOUND)
	r1.hit_ok = false
	testing.expect_value(t, uint(c1->characterIndexForPoint({3, 4})), NOT_FOUND)

	// --- composition through typed messages: plain then attributed ----------------
	c1->setMarkedText(NS.id(n_str("に")), NF, NF)
	n_expect_range(t, c1->markedRange(), 1, 1)
	testing.expect(t, bool(c1->hasMarkedText()))
	c1->setMarkedText(NS.id(n_attr("にほん")), n_range(1, 2), NF)
	testing.expect_value(t, string(session_read(&s1).text), "aにほんb")
	n_expect_range(t, c1->selectedRange(), 2, 2)
	n_expect_range(t, c1->markedRange(), 1, 3)
	c1->insertText(NS.id(n_str("日本")), NF)
	testing.expect_value(t, string(session_read(&s1).text), "a日本b")
	n_expect_range(t, c1->selectedRange(), 3, 0)
	testing.expect(t, !bool(c1->hasMarkedText()))
	testing.expect_value(t, r1.changes, 3)

	// Reversed roles: attributed first, plain commit; then unmark and cancel endings.
	c1->setMarkedText(NS.id(n_attr("猫")), NF, n_range(1, 1))
	testing.expect_value(t, string(session_read(&s1).text), "a猫本b")
	c1->unmarkText()
	testing.expect(t, !bool(c1->hasMarkedText()))
	c1->setMarkedText(NS.id(n_attr("犬")), NF, n_range(1, 1))
	testing.expect_value(t, string(session_read(&s1).text), "a犬本b")
	c1->insertText(NS.id(n_attr("鳥")), NF)
	testing.expect_value(t, string(session_read(&s1).text), "a鳥本b")
	c1->setMarkedText(NS.id(n_str("魚")), NF, NF)
	n_probe.script = 0
	cancel(&s1)
	testing.expect_value(t, string(session_read(&s1).text), "a鳥本b")

	// --- invalid arguments leave state alone ----------------------------------------
	before_changes := r1.changes
	before_text := string(session_read(&s1).text)
	c1->setMarkedText(nil, NF, NF)
	testing.expect_value(t, s1.last, Error.Bad_Input)
	junk := NS.Object.alloc()->init()
	(^NS.Object)(junk)->autorelease()
	c1->insertText(NS.id(junk), NF) // unrelated object
	testing.expect_value(t, s1.last, Error.Bad_Input)
	lone := [1]u16{0xD800}
	bad := NS.String.alloc()->initWithCharacters(&lone[0], 1)
	(^NS.Object)(bad)->autorelease()
	c1->insertText(NS.id(bad), NF)
	testing.expect_value(t, s1.last, Error.Invalid_UTF8)
	c1->insertText(NS.id(n_str("a\nb")), NF)
	testing.expect_value(t, s1.last, Error.Hard_Break)
	c1->insertText(NS.id(n_str("x")), n_range(1, 99))
	testing.expect_value(t, s1.last, Error.Invalid_Range)
	c1->insertText(NS.id(n_str("x")), n_range(NOT_FOUND + 1, 0))
	testing.expect_value(t, s1.last, Error.Invalid_Range)
	testing.expect_value(t, r1.changes, before_changes)
	testing.expect_value(t, string(session_read(&s1).text), before_text)

	// --- instance isolation ---------------------------------------------------------
	n_expect_range(t, c2->selectedRange(), 3, 0)
	c2->setMarkedText(NS.id(n_str("い")), NF, NF)
	testing.expect_value(t, string(session_read(&s2).text), "xyzい")
	testing.expect(t, !bool(c1->hasMarkedText()))
	testing.expect(t, bool(c2->hasMarkedText()))
	testing.expect_value(t, string(session_read(&s1).text), "a鳥本b")
	c2->unmarkText()

	// --- keyDown: dispatch ------------------------------------------------------------
	ev := n_key_event()
	testing.expect(t, ev != nil)
	if ev != nil {
		n_probe = {}
		n_probe.event = rawptr(ev)
		n_probe.script = 1
		reset_err := session_reset(&s1, "a😀b", 1, 5)
		testing.expect_value(t, reset_err, Error.None)
		changes := r1.changes
		intrinsics.objc_send(nil, (^NS.Object)(v1), "keyDown:", ev)
		testing.expect_value(t, n_probe.interprets, 1)
		testing.expect_value(t, n_probe.array_count, 1)
		testing.expect(t, n_probe.saw_event)
		testing.expect(t, n_probe.last_marked)
		testing.expect_value(t, string(session_read(&s1).text), "a日本b")
		testing.expect_value(t, r1.changes, changes + 3)
		testing.expect_value(t, s1.pins, 0)
		testing.expect(t, !s1.in_key_down)

		// Nested keyDown is rejected; detach is refused while pinned; commands reach the
		// host once; Escape while composing cancels without reaching the host.
		n_probe = {}
		n_probe.event = rawptr(ev)
		n_probe.script = 2
		r1.commands = 0
		changes = r1.changes
		intrinsics.objc_send(nil, (^NS.Object)(v1), "keyDown:", ev)
		testing.expect_value(t, n_probe.interprets, 1)
		testing.expect_value(t, n_probe.detach_err, Error.Busy)
		testing.expect_value(t, r1.commands, 1)
		testing.expect_value(t, r1.last_sel, rawptr(intrinsics.objc_find_selector("deleteBackward:")))
		testing.expect(t, n_probe.last_cancel)
		testing.expect_value(t, r1.changes, changes + 2) // mark, cancel
		testing.expect_value(t, string(session_read(&s1).text), "a日本b")

		// An unbound view never interprets.
		n_probe = {}
		n_probe.event = rawptr(ev)
		n_probe.script = 1
		v3 := n_view(cls)
		defer n_release(v3)
		intrinsics.objc_send(nil, (^NS.Object)(v3), "keyDown:", ev)
		testing.expect_value(t, n_probe.interprets, 0)
		// A nil event is ignored.
		intrinsics.objc_send(nil, (^NS.Object)(v1), "keyDown:", rawptr(nil))
		testing.expect_value(t, n_probe.interprets, 0)
	}

	// --- native re-entrancy: every protocol message sent from inside a hook ----------------
	// Each scenario runs while composing. Edits are refused with Busy before any string
	// conversion (even with a nil argument), commands and queries never reach another
	// hook, and the outer operation's result is what remains recorded.
	r1.sess = &s1
	r1.rect = Rect{1, 1, 1, 1}
	r1.actual_hi = 1
	r1.caret_ok = true
	r1.hit_ok = true
	r1.hit_off = 1
	r1.handled = true
	testing.expect_value(t, session_reset(&s1, "a日本b", 1, 1), Error.None)
	for mode in 1 ..= 4 {
		r1.nest = {}
		if mode != 1 {
			c1->setMarkedText(NS.id(n_str("に")), NF, NF)
		}
		r1.nest.mode = mode
		switch mode {
		case 1:
			c1->setMarkedText(NS.id(n_str("に")), NF, NF)
			testing.expect_value(t, s1.last, Error.None)
		case 2:
			testing.expect(t, bool(c1->hasMarkedText()))
			c1->doCommandBySelector(intrinsics.objc_find_selector("deleteBackward:"))
		case 3:
			probe := n_range(7, 7)
			_ = c1->firstRectForCharacterRange(n_range(1, 0), &probe)
		case 4:
			_ = c1->characterIndexForPoint({1, 1})
		}
		nn := r1.nest
		testing.expectf(t, nn.runs == 1, "mode %d: probe ran %d times", mode, nn.runs)
		testing.expectf(t, nn.marked_still, "mode %d: composition visible inside hook", mode)
		testing.expect_value(t, nn.last_mark, Error.Busy)
		testing.expect_value(t, nn.last_mark_nil, Error.Busy)
		testing.expect_value(t, nn.last_insert, Error.Busy)
		testing.expect_value(t, nn.last_insert_nil, Error.Busy)
		testing.expect_value(t, nn.last_unmark, Error.Busy)
		testing.expect_value(t, nn.last_cancel_op, Error.Busy)
		n_expect_range(t, nn.actual_range, NOT_FOUND, 0)
		testing.expect_value(t, nn.rect_h, 0.0)
		testing.expect_value(t, nn.index, NOT_FOUND)
		testing.expectf(t, nn.changes_same, "mode %d: nested edit notified", mode)
		testing.expectf(t, nn.text_same, "mode %d: nested edit changed text", mode)
		testing.expectf(t, nn.hooks_same, "mode %d: nested call reached a hook", mode)
		testing.expect_value(t, s1.busy, 0)
		testing.expect(t, bool(c1->hasMarkedText()))
		testing.expect_value(t, cancel(&s1), Error.None)
		testing.expect_value(t, string(session_read(&s1).text), "a日本b")
	}
	r1.nest = {}

	// --- degenerate native strings ---------------------------------------------------------
	// Empty, embedded NUL, literal U+FFFD (all valid) and a lone surrogate inside an
	// attributed string (rejected before any state change).
	testing.expect_value(t, session_reset(&s1, "abc", 1, 1), Error.None)
	n0 := r1.changes
	c1->insertText(NS.id(n_str("")), NF)
	testing.expect_value(t, s1.last, Error.None)
	testing.expect_value(t, string(session_read(&s1).text), "abc")
	testing.expect_value(t, r1.changes, n0 + 1)
	n_expect_range(t, c1->selectedRange(), 1, 0)
	c1->setMarkedText(NS.id(n_attr("")), NF, NF)
	testing.expect_value(t, s1.last, Error.None)
	testing.expect(t, !bool(c1->hasMarkedText()))
	testing.expect_value(t, string(session_read(&s1).text), "abc")
	c1->insertText(NS.id(n_attr("")), NF)
	testing.expect_value(t, s1.last, Error.None)
	testing.expect_value(t, string(session_read(&s1).text), "abc")

	c1->insertText(NS.id(n_str("x\x00y")), NF)
	testing.expect_value(t, s1.last, Error.None)
	testing.expect_value(t, string(session_read(&s1).text), "ax\x00ybc")
	n_expect_range(t, c1->selectedRange(), 4, 0)
	c1->insertText(NS.id(n_attr("\xef\xbf\xbd")), NF)
	testing.expect_value(t, s1.last, Error.None)
	testing.expect_value(t, string(session_read(&s1).text), "ax\x00y\xef\xbf\xbdbc")
	n_expect_range(t, c1->selectedRange(), 5, 0)

	n1 := r1.changes
	lone2 := [1]u16{0xDC00}
	bad2 := NS.String.alloc()->initWithCharacters(&lone2[0], 1)
	(^NS.Object)(bad2)->autorelease()
	bad_attr := NS.AttributedString.alloc()->initWithString(bad2)
	(^NS.Object)(bad_attr)->autorelease()
	c1->insertText(NS.id(bad_attr), NF)
	testing.expect_value(t, s1.last, Error.Invalid_UTF8)
	c1->setMarkedText(NS.id(bad_attr), NF, NF)
	testing.expect_value(t, s1.last, Error.Invalid_UTF8)
	testing.expect_value(t, r1.changes, n1)
	testing.expect_value(t, string(session_read(&s1).text), "ax\x00y\xef\xbf\xbdbc")
	testing.expect(t, !bool(c1->hasMarkedText()))

	// --- cancelOperation: responder action -----------------------------------------------
	r1.commands = 0
	intrinsics.objc_send(nil, (^NS.Object)(v1), "cancelOperation:", rawptr(nil))
	testing.expect_value(t, r1.commands, 1) // idle goes to the host
	c1->setMarkedText(NS.id(n_str("に")), NF, NF)
	intrinsics.objc_send(nil, (^NS.Object)(v1), "cancelOperation:", rawptr(nil))
	testing.expect(t, !bool(c1->hasMarkedText()))
	testing.expect_value(t, r1.commands, 1)

	// --- detach during delivery is refused; afterwards the view is inert ---------------
	r1.hook_detach = true
	c1->setMarkedText(NS.id(n_str("に")), NF, NF)
	testing.expect_value(t, r1.detach_err, Error.Busy)
	testing.expect(t, bound_session(v1) == &s1)
	c1->unmarkText()
	testing.expect_value(t, detach(v1), Error.None)
	testing.expect(t, bound_session(v1) == nil)
	testing.expect(t, !s1.bound)
	changes := r1.changes
	c1->insertText(NS.id(n_str("zz")), NF)
	c1->setMarkedText(NS.id(n_str("zz")), NF, NF)
	c1->unmarkText()
	testing.expect_value(t, r1.changes, changes)
	n_expect_range(t, c1->selectedRange(), NOT_FOUND, 0)
	testing.expect_value(t, detach(v1), Error.None) // repeat is harmless
	testing.expect_value(t, session_destroy(&s1), Error.None)
	// The session can be rebound to another view once detached.
	testing.expect_value(t, session_init(&s1, "q", 0, 0, n_hooks(), &r1), Error.None)
	testing.expect_value(t, attach(v1, &s1), Attach_Error.None)
	testing.expect_value(t, detach(v1), Error.None)
	testing.expect_value(t, detach(v2), Error.None)

	// --- installation failures on disposable classes ---------------------------------------
	testing.expect_value(t, install(nil), Install_Error.Nil_Class)
	disp := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoImeDisposable", 0)
	testing.expect(t, disp != nil)
	if disp != nil {
		testing.expect_value(t, install(disp), Install_Error.None)
		testing.expect_value(t, install(disp), Install_Error.Ivar_Failed) // second install collides
		ObjC.objc_disposeClassPair(disp)
	}
	// A pre-existing local method is a collision, never replaced.
	coll := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoImeCollision", 0)
	testing.expect(t, coll != nil)
	if coll != nil {
		pre := bool(ObjC.class_addMethod(coll, intrinsics.objc_find_selector("selectedRange"), auto_cast n_interpret, "v@:@"))
		testing.expect(t, pre)
		testing.expect_value(t, install(coll), Install_Error.Method_Failed)
		ObjC.objc_disposeClassPair(coll)
	}
	// A registered class cannot gain the ivar.
	testing.expect_value(t, install(cls), Install_Error.Ivar_Failed)
	// install_new_class registers a working class exactly once.
	cls2, e2 := install_new_class(intrinsics.objc_find_class("NSView"), "GekkoImeInstalled")
	testing.expect_value(t, e2, Install_Error.None)
	testing.expect(t, cls2 != nil)
	_, e3 := install_new_class(intrinsics.objc_find_class("NSView"), "GekkoImeInstalled")
	testing.expect(t, e3 != .None) // name already registered
	testing.expect(t, cls2 != nil && ObjC.class_conformsToProtocol(cls2, proto))

	// --- repeated attach, update and destroy cycles --------------------------------------------
	for i in 0 ..< 50 {
		NS.scoped_autoreleasepool()
		view := n_view(cls)
		rec: N_Rec
		sess: Session
		if session_init(&sess, "a😀b", 1, 5, n_hooks(), &rec) != .None {
			testing.fail_now(t, "init failed")
		}
		testing.expect_value(t, attach(view, &sess), Attach_Error.None)
		cl := (^AK.TextInputClient)(view)
		cl->setMarkedText(NS.id(n_str("にほん")), n_range(1, 2), NF)
		cl->setMarkedText(NS.id(n_attr("日本")), NF, NF)
		if i % 2 == 0 {
			cl->insertText(NS.id(n_str("犬")), NF)
		} else {
			cl->unmarkText()
		}
		testing.expect_value(t, detach(view), Error.None)
		testing.expect_value(t, session_destroy(&sess), Error.None)
		n_release(view)
	}
}
