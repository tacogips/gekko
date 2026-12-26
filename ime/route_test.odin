#+test
#+build darwin
package gekko_ime

// Selector table, range conversion and routing rules. The routed entry points are
// driven by real Objective-C sends to a windowless view.

import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(test)
test_selector_table :: proc(t: ^testing.T) {
	Row :: struct {
		op:       Edit_Op,
		extend:   bool, // the AndModifySelection: form is accepted
		names:    []string,
	}
	rows := []Row {
		{.Left, true, {"moveLeft", "moveBackward"}},
		{.Right, true, {"moveRight", "moveForward"}},
		{.Word_Left, true, {"moveWordLeft", "moveWordBackward"}},
		{.Word_Right, true, {"moveWordRight", "moveWordForward"}},
		{.Up, true, {"moveUp"}},
		{.Down, true, {"moveDown"}},
		{.Line_Start, true, {"moveToBeginningOfLine", "moveToLeftEndOfLine"}},
		{.Line_End, true, {"moveToEndOfLine", "moveToRightEndOfLine"}},
		{.Paragraph_Start, true, {"moveToBeginningOfParagraph"}},
		{.Paragraph_End, true, {"moveToEndOfParagraph"}},
		{.Document_Start, true, {"moveToBeginningOfDocument"}},
		{.Document_End, true, {"moveToEndOfDocument"}},
		{.Delete_Backward, false, {"deleteBackward", "deleteBackwardByDecomposingPreviousCharacter"}},
		{.Delete_Forward, false, {"deleteForward"}},
		{.Delete_Word_Backward, false, {"deleteWordBackward"}},
		{.Delete_Word_Forward, false, {"deleteWordForward"}},
		{.Delete_To_Line_Start, false, {"deleteToBeginningOfLine"}},
		{.Delete_To_Line_End, false, {"deleteToEndOfLine"}},
		{.Delete_To_Paragraph_Start, false, {"deleteToBeginningOfParagraph"}},
		{.Delete_To_Paragraph_End, false, {"deleteToEndOfParagraph"}},
		{.Newline, false, {"insertNewline", "insertLineBreak", "insertNewlineIgnoringFieldEditor"}},
		{.Tab, false, {"insertTab", "insertTabIgnoringFieldEditor"}},
		{.Backtab, false, {"insertBacktab"}},
		{.Cancel, false, {"cancelOperation"}},
		{.Select_All, false, {"selectAll"}},
		{.Copy, false, {"copy"}},
		{.Cut, false, {"cut"}},
		{.Paste, false, {"paste"}},
		{.Undo, false, {"undo"}},
		{.Redo, false, {"redo"}},
	}
	buf: [128]u8
	for row in rows {
		for name in row.names {
			n := copy(buf[:], name)
			n += copy(buf[n:], ":")
			c, ok := edit_command(string(buf[:n]))
			testing.expectf(t, ok && c == Edit_Command{row.op, false}, "%s", name)
			n = copy(buf[:], name)
			n += copy(buf[n:], "AndModifySelection:")
			c, ok = edit_command(string(buf[:n]))
			testing.expectf(t, ok == row.extend && (!ok || c == Edit_Command{row.op, true}), "%s extended", name)
		}
	}
	for name in ([]string{"moveParagraphBackwardAndModifySelection:", "moveParagraphForwardAndModifySelection:"}) {
		c, ok := edit_command(name)
		testing.expect(t, ok && c.extend)
	}
	for name in ([]string{"selectLeft:", "moveleft:", "moveLeft", "", ":"}) {
		_, ok := edit_command(name)
		testing.expectf(t, !ok, "%q is unknown", name)
	}

	Shortcut :: struct {chars: string, want: Edit_Op}
	for row in ([]Shortcut{{"c", .Copy}, {"X", .Cut}, {"v", .Paste}, {"a", .Select_All}, {"z", .Undo}}) {
		chars, want := row.chars, row.want
		c, ok := edit_shortcut(chars, false, false, false)
		testing.expect(t, ok && c.op == want)
		_, ok = edit_shortcut(chars, false, true, false)
		testing.expect(t, !ok, "Option")
		_, ok = edit_shortcut(chars, false, false, true)
		testing.expect(t, !ok, "Control")
	}
	c, ok := edit_shortcut("Z", true, false, false)
	testing.expect(t, ok && c.op == .Redo)
	_, ok = edit_shortcut("c", true, false, false)
	testing.expect(t, !ok, "Shift+C")
}

@(test)
test_range_conversion_matches_the_index_table :: proc(t: ^testing.T) {
	value := "a😀b\n"
	s: Session
	testing.expect_value(t, session_init_with_options(&s, value, 0, 0, {}, nil, {multiline = true}), Error.None)
	defer session_destroy(&s)
	ranges: [dynamic]Range
	defer delete(ranges)
	for location in 0 ..= uint(6) {
		for length in 0 ..= uint(6) {
			append(&ranges, Range{location, length})
		}
	}
	append(&ranges, MISSING, Range{1, max(uint)}, Range{max(uint), 2})
	for r in ranges {
		a, b, ok := resolve_range(&s.live.table, r)
		lo, hi, got := range_to_bytes(value, r)
		testing.expectf(t, got == ok && (!ok || (lo == a && hi == b)), "%v: %d %d %v", r, lo, hi, got)
		if ok {
			back, bok := bytes_to_range(value, lo, hi)
			testing.expect(t, bok && back == r)
		}
	}
	_, ok := bytes_to_range(value, 2, 3)
	testing.expect(t, !ok, "inside a scalar")
}

// ---- routed entry points ------------------------------------------------------

@(private = "file")
Probe :: struct {
	delivery:           Delivery,
	key_route:          Key_Route,
	permit:             bool,
	kinds:              [dynamic]Message_Kind,
	settled, keys:      int,
	forwarded:          int, // keyDown: on the next responder
	interpreted:        int,
	destroy_in_settled: bool,
	released:           bool,
	s:                  ^Session,
	view:               rawptr,
}

@(private = "file")
g_probe: ^Probe
@(private = "file")
g_route_context: runtime.Context

@(private = "file")
probe_interpret :: proc "c" (self: rawptr, _: NS.SEL, events: rawptr) {
	context = g_route_context
	g_probe.interpreted += 1
}

@(private = "file")
probe_key_down :: proc "c" (self: rawptr, _: NS.SEL, event: rawptr) {
	context = g_route_context
	g_probe.forwarded += 1
}

@(private = "file")
probe_route :: proc() -> Route {
	return Route {
		permit = proc(user: rawptr, kind: Message_Kind) -> bool {return (^Probe)(user).permit},
		deliver = proc(user: rawptr, m: Message) -> Delivery {
			p := (^Probe)(user)
			append(&p.kinds, m.kind)
			return p.delivery
		},
		key = proc(user: rawptr, event: rawptr, k: Key_State) -> Key_Route {
			p := (^Probe)(user)
			p.keys += 1
			return p.key_route
		},
		settled = proc(user: rawptr) {
			p := (^Probe)(user)
			p.settled += 1
			if p.destroy_in_settled {
				p.released = detach(p.view) == .None && session_destroy(p.s) == .None
			}
		},
	}
}

@(private = "file")
send_insert :: proc(view: rawptr, value: cstring) {
	str := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(ObjC.objc_lookUpClass("NSString"))), "stringWithUTF8String:", value)
	intrinsics.objc_send(nil, (^NS.Object)(view), "insertText:replacementRange:", str, NS._NSRange{NS.UInteger(NOT_FOUND), 0})
}

@(test)
test_route_rules :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	g_route_context = context
	super := intrinsics.objc_find_class("NSView")
	cls := ObjC.objc_allocateClassPair(super, "GekkoRouteTestView", 0)
	testing.expect_value(t, install_routed(cls), Install_Error.None)
	ObjC.class_addMethod(cls, intrinsics.objc_find_selector("interpretKeyEvents:"), auto_cast probe_interpret, "v@:@")
	ObjC.objc_registerClassPair(cls)
	next_cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSResponder"), "GekkoRouteTestResponder", 0)
	ObjC.class_addMethod(next_cls, intrinsics.objc_find_selector("keyDown:"), auto_cast probe_key_down, "v@:@")
	ObjC.objc_registerClassPair(next_cls)

	view := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
	next := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(next_cls)), "new")
	defer intrinsics.objc_send(nil, next, "release")
	defer intrinsics.objc_send(nil, view, "release")
	intrinsics.objc_send(nil, view, "setNextResponder:", next)

	s: Session
	p := Probe{permit = true, delivery = .Session, s = &s, view = view}
	defer delete(p.kinds)
	g_probe = &p
	defer g_probe = nil
	testing.expect_value(t, session_set_route(&s, probe_route()), Error.Not_Ready)
	testing.expect_value(t, session_init(&s, "", 0, 0, {}, &p), Error.None)
	testing.expect_value(t, session_set_route(&s, probe_route()), Error.None)
	testing.expect_value(t, attach(view, &s), Attach_Error.None)
	testing.expect_value(t, session_set_route(&s, {}), Error.Bound)

	send_insert(view, "a")
	testing.expect_value(t, session_read(&s).text, "a")
	testing.expect_value(t, p.settled, 1)
	p.delivery = .Handled
	send_insert(view, "b")
	testing.expect_value(t, session_read(&s).text, "a")
	testing.expect_value(t, s.last, Error.None)
	p.delivery = .Refused
	send_insert(view, "b")
	testing.expect_value(t, s.last, Error.Rejected)
	p.permit = false
	p.delivery = .Session
	n := len(p.kinds)
	send_insert(view, "b")
	testing.expect_value(t, len(p.kinds), n)
	testing.expect_value(t, s.last, Error.Rejected)
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "selectedRange").location, NS.UInteger(NOT_FOUND))
	p.permit = true
	testing.expect_value(t, p.settled, 4)
	intrinsics.objc_send(NS._NSRange, view, "selectedRange")
	testing.expect_value(t, p.settled, 4) // queries never settle

	event := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(ObjC.objc_lookUpClass("NSObject"))), "new")
	defer intrinsics.objc_send(nil, event, "release")
	for route, i in ([]Key_Route{.Interpret, .Consumed, .Next_Responder}) {
		p.key_route = route
		intrinsics.objc_send(nil, view, "keyDown:", event)
		testing.expect_value(t, p.keys, i + 1)
	}
	testing.expect_value(t, p.interpreted, 1)
	testing.expect_value(t, p.forwarded, 1)
	testing.expect_value(t, p.settled, 7)

	// A document the session does not hold answers the queries.
	testing.expect_value(t, detach(view), Error.None)
	route := probe_route()
	route.snapshot = proc(user: rawptr) -> (View, bool) {
		return View{text = "x😀y", sel_lo = 1, sel_hi = 5, has_mark = true, mark_lo = 1, mark_hi = 5}, true
	}
	testing.expect_value(t, session_set_route(&s, route), Error.None)
	testing.expect_value(t, attach(view, &s), Attach_Error.None)
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "selectedRange"), NS._NSRange{1, 2})
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "markedRange"), NS._NSRange{1, 2})
	testing.expect(t, bool(intrinsics.objc_send(NS.BOOL, view, "hasMarkedText")))
	actual: NS._NSRange
	sub := intrinsics.objc_send(^NS.Object, view, "attributedSubstringForProposedRange:actualRange:", NS._NSRange{1, 2}, &actual)
	testing.expect(t, sub != nil && actual == NS._NSRange{1, 2})

	p.destroy_in_settled = true
	p.delivery = .Handled
	send_insert(view, "z")
	testing.expect(t, p.released, "settled may detach and destroy the session")
}

@(private = "file")
Query_Probe :: struct {
 view: rawptr,
 allow, snapshot_ok, detach_permit, detach_snapshot: bool,
 permits, snapshots, settles, carets, hits: int,
 depth_before, depth_after: int,
 nested_range: NS._NSRange,
 s: ^Session,
 permit_detach, snapshot_detach, geometry_detach: Error,
}

@(test)
test_query_callback_pin :: proc(t: ^testing.T) {
 NS.scoped_autoreleasepool()
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoQueryPinTestView", 0)
 testing.expect_value(t, install_routed(cls), Install_Error.None)
 ObjC.objc_registerClassPair(cls)
 view := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
 defer intrinsics.objc_send(nil, view, "release")
 s: Session
 p := Query_Probe{view = view, s = &s, allow = true, snapshot_ok = true}
 hooks := Hooks{
  caret = proc(user: rawptr, v: View, lo, hi: int) -> (Rect, int, bool) {
   p := (^Query_Probe)(user); p.carets += 1; p.geometry_detach = detach(p.view)
   return Rect{1, 2, 3, 4}, hi, true
  },
  hit = proc(user: rawptr, v: View, point: Point) -> (int, bool) {
   p := (^Query_Probe)(user); p.hits += 1; p.geometry_detach = detach(p.view)
   return 1, true
  },
 }
 testing.expect_value(t, session_init(&s, "x😀y", 1, 5, hooks, &p), Error.None)
 route := Route{
  permit = proc(user: rawptr, kind: Message_Kind) -> bool {
   p := (^Query_Probe)(user)
   if kind == .Query {p.permits += 1; if p.detach_permit {p.permit_detach = detach(p.view)}}
   return p.allow
  },
  snapshot = proc(user: rawptr) -> (View, bool) {
   p := (^Query_Probe)(user); p.snapshots += 1
   if p.detach_snapshot {p.snapshot_detach = detach(p.view)}
   return View{text = "x😀y", sel_lo = 1, sel_hi = 5, has_mark = true, mark_lo = 1, mark_hi = 5}, p.snapshot_ok
  },
  deliver = proc(user: rawptr, m: Message) -> Delivery {
   p := (^Query_Probe)(user)
   p.depth_before = p.s.pins
   p.nested_range = intrinsics.objc_send(NS._NSRange, (^NS.Object)(p.view), "selectedRange")
   p.depth_after = p.s.pins
   return .Handled
  },
  settled = proc(user: rawptr) {(^Query_Probe)(user).settles += 1},
 }
 testing.expect_value(t, session_set_route(&s, route), Error.None)
 for mode in 0..<4 {
  for selector in 0..<6 {
   if bound_session(view) == nil {testing.expect_value(t, attach(view, &s), Attach_Error.None)}
   p.allow = mode != 1
   p.snapshot_ok = mode != 3
   p.detach_permit = mode <= 1
   p.detach_snapshot = mode >= 2
   p.permits, p.snapshots, p.carets, p.hits = 0, 0, 0, 0
   p.permit_detach, p.snapshot_detach = .None, .None
   prior := Error.Busy if mode == 1 else Error.Rejected
   s.last = prior
   actual := NS._NSRange{0, 0}
   switch selector {
   case 0:
    result := intrinsics.objc_send(NS._NSRange, view, "selectedRange")
    testing.expect(t, result == (NS._NSRange{1, 2} if mode == 0 || mode == 2 else missing_ns()))
   case 1:
    result := intrinsics.objc_send(NS._NSRange, view, "markedRange")
    testing.expect(t, result == (NS._NSRange{1, 2} if mode == 0 || mode == 2 else missing_ns()))
   case 2:
    result := intrinsics.objc_send(NS.BOOL, view, "hasMarkedText")
    testing.expect(t, bool(result) == (mode == 0 || mode == 2))
   case 3:
    result := intrinsics.objc_send(^NS.Object, view, "attributedSubstringForProposedRange:actualRange:", NS._NSRange{1, 2}, &actual)
    testing.expect(t, (result != nil) == (mode == 0 || mode == 2))
    testing.expect(t, actual == (NS._NSRange{1, 2} if result != nil else missing_ns()))
    if result != nil {
     str := intrinsics.objc_send(^NS.Object, result, "string")
     utf8 := intrinsics.objc_send(cstring, str, "UTF8String")
     testing.expect_value(t, string(utf8), "😀")
    }
   case 4:
    result := intrinsics.objc_send(NS.Rect, view, "firstRectForCharacterRange:actualRange:", NS._NSRange{1, 2}, &actual)
    testing.expect(t, result.size.width == (3 if mode == 0 || mode == 2 else 0))
    testing.expect(t, actual == (NS._NSRange{1, 2} if mode == 0 || mode == 2 else missing_ns()))
   case 5:
    result := intrinsics.objc_send(NS.UInteger, view, "characterIndexForPoint:", NS.Point{1, 2})
    testing.expect(t, result == (1 if mode == 0 || mode == 2 else NS.UInteger(NOT_FOUND)))
   }
   testing.expect_value(t, p.carets, 1 if selector == 4 && (mode == 0 || mode == 2) else 0)
   testing.expect_value(t, p.hits, 1 if selector == 5 && (mode == 0 || mode == 2) else 0)
   if p.carets + p.hits > 0 {testing.expect_value(t, p.geometry_detach, Error.Busy)}
   testing.expect_value(t, p.permits, 1)
   testing.expect_value(t, p.snapshots, 0 if mode == 1 else 1)
   if p.detach_permit {testing.expect_value(t, p.permit_detach, Error.Busy)}
   if p.detach_snapshot {testing.expect_value(t, p.snapshot_detach, Error.Busy)}
   testing.expect(t, bound_session(view) == &s)
   testing.expect_value(t, s.pins, 0)
   testing.expect_value(t, s.last, prior)
   testing.expect_value(t, p.settles, 0)
   if bound_session(view) != nil {testing.expect_value(t, detach(view), Error.None)}
  }
 }
 p.allow, p.snapshot_ok, p.detach_permit, p.detach_snapshot = true, true, true, true
 testing.expect_value(t, attach(view, &s), Attach_Error.None)
 send_insert(view, "z")
 testing.expect_value(t, p.depth_before, 1)
 testing.expect_value(t, p.depth_after, 1)
 testing.expect_value(t, p.nested_range, NS._NSRange{1, 2})
 testing.expect_value(t, p.permit_detach, Error.Busy)
 testing.expect_value(t, p.snapshot_detach, Error.Busy)
 testing.expect_value(t, p.settles, 1)
 testing.expect_value(t, s.pins, 0)
 testing.expect_value(t, session_read(&s).text, "x😀y")
 testing.expect_value(t, detach(view), Error.None)
 testing.expect_value(t, session_destroy(&s), Error.None)
}

@(private = "file")
Query_Edit_Probe :: struct {
 view: rawptr,
 session: ^Session,
 deny, snapshot_ok, in_query, released: bool,
 edits, settles, early: int,
}

@(test)
test_query_edit_settles_on_final_release :: proc(t: ^testing.T) {
 NS.scoped_autoreleasepool()
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoQueryEditSettlementView", 0)
 testing.expect_value(t, install_routed(cls), Install_Error.None)
 ObjC.objc_registerClassPair(cls)
 view := intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
 defer intrinsics.objc_send(nil, view, "release")
 for mode in 0..<3 {
  s: Session
  p := Query_Edit_Probe{view = view, session = &s, deny = mode == 1, snapshot_ok = mode != 2}
  hooks := Hooks{changed = proc(user: rawptr, kind: Change_Kind, old, new: View) {(^Query_Edit_Probe)(user).edits += 1}}
  testing.expect_value(t, session_init(&s, "a", 1, 1, hooks, &p), Error.None)
  route := Route{
   permit = proc(user: rawptr, kind: Message_Kind) -> bool {
    p := (^Query_Edit_Probe)(user)
    if kind == .Query {
     p.in_query = true
     send_insert((^NS.Object)(p.view), "b")
     p.in_query = false
     return !p.deny
    }
    return true
   },
   snapshot = proc(user: rawptr) -> (View, bool) {
    p := (^Query_Edit_Probe)(user)
    p.in_query = true
    v := session_read(p.session)
    p.in_query = false
    return v, p.snapshot_ok
   },
   settled = proc(user: rawptr) {
    p := (^Query_Edit_Probe)(user)
    p.settles += 1
    if p.in_query {p.early += 1}
    if detach(p.view) == .None && session_destroy(p.session) == .None {p.released = true}
   },
  }
  testing.expect_value(t, session_set_route(&s, route), Error.None)
  testing.expect_value(t, attach(view, &s), Attach_Error.None)
  result := intrinsics.objc_send(NS._NSRange, view, "selectedRange")
  testing.expect_value(t, result, NS._NSRange{2, 0} if mode == 0 else missing_ns())
  testing.expect_value(t, p.edits, 1)
  testing.expect_value(t, p.early, 0)
  testing.expect_value(t, p.settles, 1)
  testing.expect(t, p.released)
  if !p.released {detach(view); session_destroy(&s)}
 }
}

// One native acquisition of the range query fixture, refused on request.
@(private = "file")
Range_Setup :: enum {
	None,
	Class,
	Install,
	Instance,
}

// The two native queries convert only the range each was asked for, and stop at its end.
// Each acquisition is checked before use; only an installed class is registered and only a
// live view is attached. Returns the acquisition that failed.
@(private = "file")
range_queries :: proc(t: ^testing.T, refuse: Range_Setup, name: cstring) -> Range_Setup {
	NS.scoped_autoreleasepool()
	cls: ObjC.Class
	if refuse != .Class {
		cls = ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), name, 0)
	}
	if cls == nil {
		return .Class
	}
	installed := Install_Error.Method_Failed
	if refuse != .Install {
		installed = install_routed(cls)
	}
	if installed != .None {
		ObjC.objc_disposeClassPair(cls)
		return .Install
	}
	ObjC.objc_registerClassPair(cls)
	view: ^NS.Object
	if refuse != .Instance {
		view = intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
	}
	if view == nil {
		return .Instance
	}
	defer intrinsics.objc_send(nil, view, "release")

	value := strings.repeat("a", 1 << 16, context.temp_allocator)
	s: Session
	document := View{text = value, sel_lo = 1, sel_hi = 2, has_mark = true, mark_lo = 0, mark_hi = 3}
	testing.expect_value(t, session_init(&s, "", 0, 0, {}, &document), Error.None)
	defer session_destroy(&s)
	route := Route {
		snapshot = proc(user: rawptr) -> (View, bool) {return (^View)(user)^, true},
	}
	testing.expect_value(t, session_set_route(&s, route), Error.None)
	testing.expect_value(t, attach(view, &s), Attach_Error.None)
	defer detach(view)

	range_runes = 0
	selected := intrinsics.objc_send(NS._NSRange, view, "selectedRange")
	marked := intrinsics.objc_send(NS._NSRange, view, "markedRange")
	visits := range_runes
	testing.expect_value(t, selected, NS._NSRange{1, 1})
	testing.expect_value(t, marked, NS._NSRange{0, 3})
	log.infof("%d rune visits", visits)
	testing.expect(t, visits > 0 && visits <= 7)

	// No mark, an empty range at the end, an interior byte and an astral scalar.
	document.has_mark = false
	document.sel_lo, document.sel_hi = len(value), len(value)
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "markedRange"), missing_ns())
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "selectedRange"), NS._NSRange{1 << 16, 0})
	document = View{text = "a😀b", sel_lo = 1, sel_hi = 5, has_mark = true, mark_lo = 2, mark_hi = 5}
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "selectedRange"), NS._NSRange{1, 2})
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, view, "markedRange"), missing_ns())
	return .None
}

@(test)
test_native_range_queries_stop_at_their_range :: proc(t: ^testing.T) {
	testing.expect_value(t, range_queries(t, .None, "GekkoRangeWorkTestView"), Range_Setup.None)
}

@(test)
test_native_range_setup_refusals :: proc(t: ^testing.T) {
	testing.expect_value(t, range_queries(t, .Class, "GekkoRangeRefusalView"), Range_Setup.Class)
	testing.expect_value(t, range_queries(t, .Install, "GekkoRangeRefusalView"), Range_Setup.Install)
	// The pair refused at install was disposed, so its name is free again.
	testing.expect_value(t, range_queries(t, .Instance, "GekkoRangeRefusalView"), Range_Setup.Instance)
}
