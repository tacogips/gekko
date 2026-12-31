#+build darwin
#+test
package text_panes_test

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import "core:mem"
import "core:thread"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ime "../../ime"
import tf "../../text_field"
import panes "../../text_panes"
import "rig"

test_pool :: proc() -> ^NS.AutoreleasePool {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	return pool
}

take_focus :: proc(t: ^testing.T, r: ^rig.Rig, id: panes.Id) {
	done, err := panes.focus(&r.group, id)
	testing.expectf(t, done && err == .None, "focus %v: %v", id, err)
}

doc :: proc(e: ^rig.Editor) -> ime.View {v, _ := ime.view_document(rawptr(e.view)); return v}

@(test)
only_the_focused_pane_edits :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	b := rig.open(&r, 1)
	take_focus(t, &r, a.id)
	rig.send(a.view, "x")
	rig.send(b.view, "x")
	take_focus(t, &r, b.id)
	rig.send(a.view, "y")
	rig.send(b.view, "y")
	testing.expect(t, doc(a).text == "x" && doc(b).text == "y", "insertion belongs to the focused pane")
}

marked_pair :: proc(t: ^testing.T, r: ^rig.Rig, policy: panes.Resolve) -> (^rig.Editor, ^rig.Editor) {
	a := rig.open(r, 0, "ab", policy)
	b := rig.open(r, 1)
	take_focus(t, r, a.id)
	rig.send(a.view, "に", true)
	testing.expect(t, doc(a).has_mark)
	return a, b
}

@(test)
focus_commits_then_moves :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	take_focus(t, &r, b.id)
	testing.expect(t, doc(a).text == "abに" && !doc(a).has_mark, "commit clears the outgoing mark")
	testing.expect(t, a.discards == 1 && b.discards == 0 && rig.first(&r) == b.view)
}

@(test)
focus_cancels_then_moves :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Cancel)
	take_focus(t, &r, b.id)
	testing.expect(t, doc(a) == ime.View{text = "ab", sel_lo = 2, sel_hi = 2})
}

@(test)
late_text_reaches_no_editor :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	take_focus(t, &r, b.id)
	a_edits, b_edits := a.edits, b.edits
	rig.send(a.view, "late")
	rig.send(a.view, "late", true)
	intrinsics.objc_send(nil, a.view, "unmarkText")
	testing.expect(t, a.edits == a_edits && b.edits == b_edits, "late native messages change neither revision")
	testing.expect(t, doc(a) == ime.View{text = "abに", sel_lo = 5, sel_hi = 5} && doc(b) == ime.View{})
}

@(test)
discard_cannot_edit :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	a.echo_discard = true
	take_focus(t, &r, b.id)
	testing.expect(t, doc(a).text == "abに", "discard callback cannot insert a second copy")
}

@(test)
resolve_cannot_edit :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	a.on_signal = proc(e: ^rig.Editor, signal: rig.Signal) {
		if signal == .Resolve do rig.send(e.view, "x")
	}
	take_focus(t, &r, b.id)
	testing.expect(t, doc(a).text == "abに" && !doc(a).has_mark && a.discards == 1,
		"a native edit inside resolve changes no document")
}

@(test)
refused_commit_cancels :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	a.reject_commit = true
	take_focus(t, &r, b.id)
	testing.expect(t, doc(a).text == "ab" && !doc(a).has_mark && a.discards == 1)
}

@(test)
stuck_client_keeps_focus :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, b := marked_pair(t, &r, .Commit)
	a.stuck = true
	done, err := panes.focus(&r.group, b.id)
	testing.expect(t, !done && err == .Composing && rig.first(&r) == a.view)
	testing.expect(t, doc(a).has_mark && a.discards == 0 && doc(b).text == "")
}

@(test)
move_inside_a_key_waits :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	r.user = t
	a := rig.open(&r, 0)
	b := rig.open(&r, 1)
	take_focus(t, &r, a.id)
	rig.key_down(a, proc(e: ^rig.Editor) {
		r := e.owner
		t := (^testing.T)(r.user)
		done, err := panes.focus(&r.group, r.editors[1].id)
		testing.expect(t, !done && err == .None && rig.first(r) == e.view)
		rig.send(e.view, "z")
	})
	testing.expect(t, doc(a).text == "z" && rig.first(&r) == b.view)
	rig.key_down(b, proc(e: ^rig.Editor) {
		r := e.owner
		panes.focus(&r.group, r.editors[0].id)
		panes.focus(&r.group, 0)
	})
	testing.expect(t, rig.first(&r) == r.root)
}

@(test)
foreign_move_obeys_the_rule :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	r.user = t
	a, b := marked_pair(t, &r, .Commit)
	rig.key_down(a, proc(e: ^rig.Editor) {
		testing.expect((^testing.T)(e.owner.user), !rig.make_first(e.owner, e.owner.editors[1].view))
	})
	testing.expect(t, rig.first(&r) == a.view && doc(a).has_mark)
	testing.expect(t, rig.make_first(&r, b.view) && !doc(a).has_mark && doc(a).text == "abに")
}

@(test)
close_inside_a_key_waits :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	r.user = t
	a := rig.open(&r, 0)
	take_focus(t, &r, a.id)
	rig.key_down(a, proc(e: ^rig.Editor) {
		r := e.owner
		t := (^testing.T)(r.user)
		requests := r.responder_requests
		done, err := panes.close(&r.group, e.id)
		testing.expect(t, !done && err == .None && e.closes == 0)
		testing.expect(t, requests == r.responder_requests, "close makes no responder request inside the key")
		rig.send(e.view, "lost")
		testing.expect(t, doc(e).text == "")
	})
	testing.expect(t, a.closes == 1 && rig.first(&r) == r.root)
}

@(test)
close_in_every_phase :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	for policy in ([]panes.Resolve{.Commit, .Cancel}) {
		r: rig.Rig
		rig.init(&r)
		a, b := marked_pair(t, &r, policy)
		r.user = t
		a.on_signal = proc(e: ^rig.Editor, s: rig.Signal) {
			r := e.owner
			t := (^testing.T)(r.user)
			if s == .Resolve || s == .Focus_Out {
				done, err := panes.close(&r.group, e.id)
				testing.expect(t, !done && err == .None)
			}
			if s == .Closed {
				testing.expect(t, doc(e).text == ("abに" if e.policy == .Commit else "ab"))
				panes.close(&r.group, r.editors[1].id)
			}
		}
		done, err := panes.close(&r.group, a.id)
		testing.expect(t, done && err == .None && a.closes == 1 && b.closes == 0 && rig.first(&r) == r.root)
		_, again := panes.close(&r.group, a.id)
		testing.expect(t, again == .Unknown)
		panes.service(&r.group)
		testing.expect(t, b.closes == 1)
		rig.destroy(&r)
	}
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a, _ := marked_pair(t, &r, .Commit)
	a.stuck = true
	done, err := panes.close(&r.group, a.id)
	testing.expect(t, done && err == .None && a.closes == 1 && rig.first(&r) == r.root)
	b := &r.editors[1]
	take_focus(t, &r, b.id)
	b.on_settled = proc(e: ^rig.Editor) {panes.close(&e.owner.group, e.id)}
	rig.send(b.view, "settled")
	testing.expect(t, b.closes == 1 && rig.first(&r) == r.root)
}

@(test)
requests_while_resigning_wait :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	for move in ([]bool{false, true}) {
		r: rig.Rig
		rig.init(&r)
		r.user = t
		a, b := marked_pair(t, &r, .Commit)
		c := rig.open(&r, 2)
		a.echo_discard = true
		a.on_signal = proc(e: ^rig.Editor, signal: rig.Signal) {
			if signal != .Resolve do return
			r := e.owner
			panes.close(&r.group, e.id)
			panes.service(&r.group)
		}
		// Select a callback variant without changing the resolver's mark policy.
		if move {
			a.on_signal = proc(e: ^rig.Editor, signal: rig.Signal) {
				if signal == .Resolve {
					panes.focus(&e.owner.group, e.owner.editors[2].id)
					panes.service(&e.owner.group)
				}
			}
		}
		count, wakes := r.responder_requests, r.wakes
		take_focus(t, &r, b.id)
		testing.expect(t, r.responder_requests == count+1, "no nested responder request during resign")
		testing.expect(t, r.wakes > wakes && a.closes == 0 && a.signals[1] == .Resolve && a.signals[2] == .Focus_Out &&
			b.signals[0] == .Focus_In && c.signal_count == 0, "resolve and focus out precede deferred work")
		panes.service(&r.group)
		if move {
			testing.expect(t, rig.first(&r) == c.view)
		} else {
			testing.expect(t, a.closes == 1 && a.signal_count == 4 && a.signals[3] == .Closed)
		}
		rig.destroy(&r)
	}
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	take_focus(t, &r, a.id)
	r.on_root_focus = proc(r: ^rig.Rig) {panes.service(&r.group)}
	panes.close(&r.group, a.id)
	testing.expect(t, a.closes == 1)
}

@(test)
client_may_free_in_closed :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	take_focus(t, &r, a.id)
	panes.close(&r.group, a.id)
	testing.expect(t, a.session == nil && a.closes == 1)
	testing.expect(t, intrinsics.objc_send(NS._NSRange, a.view, "selectedRange").location == NS.UInteger(ime.NOT_FOUND))
	panes.service(&r.group)
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.None)
	for name in ([]cstring{ime.GATE_IVAR, "gekko_text_pane"}) {
		iv := ObjC.class_getInstanceVariable(ObjC.object_getClass(ObjC.id(a.view)), name)
		testing.expect(t, iv != nil)
		if iv != nil {
			// lifetime: the rig still owns the retained view and its ivars.
			slot := (^rawptr)(rawptr(uintptr(a.view) + uintptr(ObjC.ivar_getOffset(iv))))
			testing.expect(t, slot^ == nil)
		}
	}
	rig.send(a.view, "stale")
	testing.expect(t, ime.bound_session(rawptr(a.view)) == nil && a.edits == 0)
}

@(test)
retired_view_forwards_a_drag :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	r.pressed = true
	panes.close(&r.group, a.id)
	panes.service(&r.group)
	testing.expect(t, intrinsics.objc_send(rig.Object, a.view, "superview") == r.root)
	intrinsics.objc_send(nil, a.view, "mouseUp:", rig.Object(nil))
	testing.expect_value(t, r.mouse_ups, 1)
	r.pressed = false
	panes.service(&r.group)
	testing.expect(t, intrinsics.objc_send(rig.Object, a.view, "superview") == nil)
}

@(test)
candidate_rect_follows_parts :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	take_focus(t, &r, a.id)
	testing.expect_value(t, panes.place(&r.group, a.id, {{10,10,100,50}, {10,80,100,20}}), panes.Error.None)
	Example :: struct {caret, expected: ime.Rect}
	cases := []Example{
		{{20,30,1,16}, {20,30,1,16}}, {{20,50,1,16}, {20,50,1,10}},
		{{200,30,1,16}, {109,30,1,16}}, {{20,62,1,10}, {20,50,1,10}},
		{{20,500,1,16}, {20,104,1,16}},
	}
	for c, i in cases {
		if i == len(cases)-1 do panes.place(&r.group, a.id, nil)
		a.caret = c.caret
		actual: NS._NSRange
		rect := intrinsics.objc_send(NS.Rect, a.view, "firstRectForCharacterRange:actualRange:", NS._NSRange{}, &actual)
		expected := NS.Rect{{NS.Float(100+c.expected.x), NS.Float(320-c.expected.y-c.expected.h)},
			{NS.Float(c.expected.w), NS.Float(c.expected.h)}}
		testing.expectf(t, rect == expected && actual == NS._NSRange{}, "candidate rectangle follows its visible parts, row %d: %v != %v", i, rect, expected)
	}
}

@(test)
moving_a_pane_invalidates :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	b := rig.open(&r, 1)
	take_focus(t, &r, a.id)
	parts := []ime.Rect{{0,0,50,50}}
	panes.place(&r.group, a.id, parts)
	panes.place(&r.group, a.id, parts)
	panes.place(&r.group, b.id, parts)
	testing.expect(t, a.invalidations == 1 && b.invalidations == 0)
	panes.changed(&r.group, a.id)
	panes.changed(&r.group, b.id)
	testing.expect(t, a.invalidations == 2 && b.invalidations == 0)
}

@(test)
clicks_follow_visible_parts :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	b := rig.open(&r, 1)
	panes.place(&r.group, a.id, {{0,0,40,120}, {70,0,30,120}})
	panes.place(&r.group, b.id, {{90,0,50,120}})
	hit :: proc(r: ^rig.Rig, x: NS.Float) -> rig.Object {
		return intrinsics.objc_send(rig.Object, r.root, "hitTest:", NS.Point{x,60})
	}
	testing.expect(t, hit(&r, 20) == a.view && hit(&r, 120) == b.view)
	testing.expect(t, hit(&r, 50) == r.root, "a gap between the visible parts hits the root")
	testing.expect(t, hit(&r, 95) == a.view, "older pane wins an overlap")
	panes.close(&r.group, a.id)
	testing.expect(t, hit(&r, 20) == r.root)
}

@(test)
shortcuts_go_to_the_focused_pane :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	b := rig.open(&r, 1)
	take_focus(t, &r, a.id)
	z := NS.AT("z")
	event := intrinsics.objc_send(rig.Object, rig.class_object("NSEvent"),
		"keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
		NS.UInteger(10), NS.Point{}, NS.UInteger(1<<20), f64(0), NS.Integer(0), rig.Object(nil), z, z, bool(false), u16(6))
	testing.expect(t, intrinsics.objc_send(bool, r.root, "performKeyEquivalent:", event))
	testing.expect(t, a.equivalents == 1 && b.equivalents == 0)
	intrinsics.objc_send(nil, a.view, "copy:", rig.Object(nil))
	testing.expect(t, a.actions == 1 && b.actions == 0 && r.copies == 1)
	// A plain session on an unfocused view must not forward a stale action.
	assert(ime.detach(rawptr(b.view)) == .None)
	assert(ime.session_set_route(b.session, {}) == .None)
	assert(ime.attach(rawptr(b.view), b.session) == .None)
	intrinsics.objc_send(nil, b.view, "copy:", rig.Object(nil))
	panes.close(&r.group, a.id)
	intrinsics.objc_send(nil, a.view, "copy:", rig.Object(nil))
	testing.expect(t, r.copies == 1, "unfocused and retired views cannot forward stale actions")
}

@(test)
two_fields_keep_their_own_undo :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0, bind = false)
	b := rig.open(&r, 1, bind = false)
	slots: [2]tf.Slot
	fields: [2]tf.Field
	for e, i in ([]^rig.Editor{a,b}) {
		testing.expect_value(t, tf.init(&fields[i], {limit = 32, resolve = .Commit, undo_bytes = 128}, {}, ""), tf.Error.None)
		testing.expect_value(t, tf.slot_init(&slots[i], rawptr(e.view)), tf.Error.None)
		done, err := tf.slot_show(&slots[i], &fields[i])
		testing.expect(t, done && err == .None)
	}
	defer {
		for &slot, i in slots {
			tf.slot_show(&slot, nil, .Cancel)
			tf.slot_destroy(&slot)
			tf.destroy(&fields[i])
		}
	}
	take_focus(t, &r, a.id)
	rig.send(a.view, "a")
	take_focus(t, &r, b.id)
	rig.send(b.view, "b")
	take_focus(t, &r, a.id)
	intrinsics.objc_send(nil, a.view, "undo:", rig.Object(nil))
	testing.expect(t, tf.text(&fields[0]) == "" && tf.text(&fields[1]) == "b")
}

@(test)
accessible_text_area :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0, "a😀b")
	ime.session_select(a.session, 1, 5)
	panes.place(&r.group, a.id, {{10,10,50,30}, {90,70,90,40}})
	testing.expect(t, intrinsics.objc_send(bool, a.view, "isAccessibilityElement"))
	role := intrinsics.objc_send(rig.Object, a.view, "accessibilityRole")
	label := intrinsics.objc_send(rig.Object, a.view, "accessibilityLabel")
	selected := intrinsics.objc_send(rig.Object, a.view, "accessibilitySelectedText")
	value := intrinsics.objc_send(rig.Object, a.view, "accessibilityValue")
	testing.expect(t, intrinsics.objc_send(bool, role, "isEqualToString:", NS.AT("AXTextArea")))
	testing.expect(t, intrinsics.objc_send(bool, label, "isEqualToString:", NS.AT("Pane")))
	testing.expect(t, string((^NS.String)(selected)->UTF8String()) == "😀")
	testing.expect(t, string((^NS.String)(value)->UTF8String()) == "a😀b")
	testing.expect(t, intrinsics.objc_send(NS.UInteger, a.view, "accessibilityNumberOfCharacters") == 4)
	testing.expect(t, intrinsics.objc_send(NS._NSRange, a.view, "accessibilitySelectedTextRange") == NS._NSRange{1,2})
	testing.expect(t, intrinsics.objc_send(NS.Rect, a.view, "accessibilityFrame") == NS.Rect{{110,210},{170,100}})
	intrinsics.objc_send(nil, a.view, "setAccessibilityFocused:", bool(true))
	testing.expect(t, intrinsics.objc_send(bool, a.view, "isAccessibilityFocused") && rig.first(&r) == a.view)
}

@(test)
refusals_change_nothing :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0, bind = false)
	_, err := panes.focus(&r.group, a.id)
	testing.expect_value(t, err, panes.Error.No_Client)
	_, err = panes.focus(&r.group, a.id+16)
	testing.expect_value(t, err, panes.Error.Unknown)
	_, err = panes.open(&r.group, {})
	testing.expect_value(t, err, panes.Error.Bad_Config)
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.Busy)
	too_many: [panes.MAX_PARTS+1]ime.Rect
	testing.expect_value(t, panes.place(&r.group, a.id, too_many[:]), panes.Error.Bad_Placement)
	testing.expect_value(t, panes.place(&r.group, a.id, {{-1,0,10,10}}), panes.Error.Bad_Placement)
	for i in 1..<panes.MAX_PANES do rig.open(&r, i, bind = false)
	_, err = panes.open(&r.group, {resolve = .Commit, client = {closed = proc(_: rawptr) {}}})
	testing.expect_value(t, err, panes.Error.Full)
	testing.expect(t, panes.focused(&r.group) == 0 && rig.first(&r) == r.root)
}

@(test)
allocation_failure_leaves_group_unchanged :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r, mem.nil_allocator())
	defer rig.destroy(&r)
	cfg := panes.Pane_Config{name = "allocate", resolve = .Commit, client = {closed = proc(_: rawptr) {}}}
	id, err := panes.open(&r.group, cfg)
	if id != 0 do panes.close(&r.group, id)
	testing.expect(t, id == 0 && err == .Allocation)
	testing.expect(t, r.group.serial == 0 && panes.focused(&r.group) == 0)
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.None)
}

@(test)
invalid_root_and_missing_resolver_are_refused :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	e := rig.open(&r, 0, bind = false)
	c := panes.Group_Config{wake = proc(_: rawptr) {}}
	extra: panes.Group
	testing.expect_value(t, panes.group_init(&extra, rawptr(e.view), c), panes.Error.Root_Is_Client)
	testing.expect_value(t, panes.group_init(&extra, nil, c), panes.Error.Bad_Config)
	testing.expect_value(t, panes.group_destroy(&extra), panes.Error.Not_Ready)

	s: ime.Session
	assert(ime.session_init(&s, "", 0, 0, {}, nil) == .None)
	defer ime.session_destroy(&s)
	assert(ime.session_set_route(&s, {deliver = proc(_: rawptr, m: ime.Message) -> ime.Delivery {
		return .Session
	}}) == .None)
	id, opened := panes.open(&r.group, {resolve = .Cancel, client = {closed = proc(_: rawptr) {}}})
	assert(opened == .None)
	defer panes.close(&r.group, id)
	assert(ime.attach(panes.view(&r.group, id), &s) == .None)
	done, err := panes.focus(&r.group, id)
	testing.expect(t, !done && err == .No_Resolve && rig.first(&r) == r.root)
}

@(test)
busy_retirement_only_retries_detach :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)

	State :: struct {
		session: ime.Session,
		calls: int,
	}
	state: State
	assert(ime.session_init(&state.session, "", 0, 0, {}, nil) == .None)
	defer ime.session_destroy(&state.session)
	id, err := panes.open(&r.group, {resolve = .Cancel, client = {
		// lifetime: state stays alive until service has detached the session.
		user = &state,
		closed = proc(p: rawptr) {
			state := (^State)(p)
			state.calls += 1
			state.session.busy += 1
		},
	}})
	assert(err == .None)
	old := rig.Object(panes.view(&r.group, id))
	old->retain()
	defer old->release()
	assert(ime.attach(rawptr(old), &state.session) == .None)
	done, close_err := panes.close(&r.group, id)
	testing.expect(t, !done && close_err == .None && state.calls == 1)
	testing.expect(t, ime.bound_session(rawptr(old)) == &state.session)
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.Busy)
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, old, "selectedRange"), NS._NSRange{})
	testing.expect(t, state.calls == 1)
	state.session.busy -= 1
	panes.service(&r.group)
	testing.expect(t, ime.bound_session(rawptr(old)) == nil && state.calls == 1)
	testing.expect_value(t, intrinsics.objc_send(NS._NSRange, old, "selectedRange"), NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0})
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.None)
}

@(test)
focus_refuses_a_root_without_a_window :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	root := intrinsics.objc_send(rig.Object, rig.class_object("NSView"), "new")
	assert(root != nil)
	defer root->release()
	g: panes.Group
	assert(panes.group_init(&g, rawptr(root), {wake = proc(_: rawptr) {}}) == .None)
	defer panes.group_destroy(&g)
	done, err := panes.focus(&g, 0)
	testing.expect(t, !done && err == .Refused)
}

@(test)
pane_groups_require_the_main_thread :: proc(t: ^testing.T) {
	Job :: struct {result: ^panes.Error}
	result: panes.Error
	// lifetime: the test owns result and joins the worker before reading it.
	worker := thread.create_and_start_with_poly_data(Job{&result}, proc(job: Job) {
		job.result^ = panes.group_init(nil, nil, {})
	})
	if !testing.expect(t, worker != nil) do return
	thread.destroy(worker)
	testing.expect_value(t, result, panes.Error.Not_Main_Thread)
}

pane_alloc_imp: proc "c" (rig.Object, NS.SEL) -> rig.Object
deny_pane_alloc: bool

pane_alloc :: proc "c" (self: rig.Object, cmd: NS.SEL) -> rig.Object {
	context = runtime.default_context()
	if deny_pane_alloc do return nil
	return pane_alloc_imp(self, cmd)
}

@(test)
view_allocation_failure_releases_name :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	cls := ObjC.objc_lookUpClass("GekkoTextPane")
	assert(cls != nil)
	meta := ObjC.object_getClass(ObjC.id(cls))
	cmd := intrinsics.objc_find_selector("alloc")
	pane_alloc_imp = cast(proc "c" (rig.Object, NS.SEL) -> rig.Object)rawptr(ObjC.class_getMethodImplementation(meta, cmd))
	assert(pane_alloc_imp != nil)
	assert(ObjC.class_addMethod(meta, cmd, auto_cast pane_alloc, "@@:"))
	cfg := panes.Pane_Config{name = "name copied before view allocation", resolve = .Cancel,
		client = {closed = proc(_: rawptr) {}}}
	deny_pane_alloc = true
	id, err := panes.open(&r.group, cfg)
	deny_pane_alloc = false
	if id != 0 do panes.close(&r.group, id)
	testing.expect(t, id == 0 && err == .Allocation && r.group.serial == 0)
	e := rig.open(&r, 0)
	testing.expect(t, e.id == panes.Id(panes.MAX_PANES))
}

@(test)
destroy_refuses_open_from_removal_callback :: proc(t: ^testing.T) {
	pool := test_pool()
	defer pool->drain()
	r: rig.Rig
	rig.init(&r)
	defer rig.destroy(&r)
	a := rig.open(&r, 0)
	done, err := panes.close(&r.group, a.id)
	testing.expect(t, done && err == .None)
	State :: struct {calls: int, err: panes.Error}
	state: State
	r.user = &state // lifetime: group_destroy completes before the test releases state.
	r.on_remove = proc(r: ^rig.Rig) {
		state := (^State)(r.user)
		state.calls += 1
		_, state.err = panes.open(&r.group, {resolve = .Cancel, client = {closed = proc(_: rawptr) {}}})
	}
	testing.expect_value(t, panes.group_destroy(&r.group), panes.Error.None)
	r.on_remove = nil
	testing.expect(t, state.calls == 1 && state.err == .Busy)
}
