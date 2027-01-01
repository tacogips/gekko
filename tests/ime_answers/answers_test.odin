#+test
#+build darwin
package ime_answers_test

import "core:testing"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import rig "rig"

NF :: NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}

@(test)
host_end_discards_once :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	for operation in 0 ..< 3 {
		r: rig.Rig
		if !testing.expect(t, rig.init(&r, "ab", 2)) do return
		defer rig.destroy(&r)
		rig.text(&r, "に", true)
		switch operation {
		case 0: testing.expect_value(t, ime.unmark(&r.session), ime.Error.None)
		case 1: testing.expect_value(t, ime.cancel(&r.session), ime.Error.None)
		case 2:
			testing.expect_value(t, ime.cancel(&r.session), ime.Error.None)
			testing.expect_value(t, ime.session_reset(&r.session, "next", 0, 0), ime.Error.None)
		}
		ime.discard_hold(&r.session)
		ime.discard_release(&r.session)
		testing.expect(t, r.discards == [2]int{1, 0}, "each host end sends exactly one discard")
		testing.expect(t, !rig.has_mark(&r))
	}
}

@(test)
im_end_discards_nothing :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	if !testing.expect(t, rig.init(&r, "ab", 2)) do return
	defer rig.destroy(&r)
	for operation in 0 ..< 4 {
		rig.text(&r, "に", true)
		switch operation {
		case 0: rig.text(&r, "に")
		case 1: rig.text(&r, "", true)
		case 2: rig.unmark(&r)
		case 3: rig.cancel(&r)
		}
		testing.expect(t, r.discards == [2]int{} && !rig.has_mark(&r))
	}
}

@(test)
discard_waits_for_the_message :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	for routed in ([2]bool{false, true}) {
		r: rig.Rig
		seen := -1
		r.user = &seen
		route: ime.Route
		if routed {
			route.settled = proc(user: rawptr) {
				r := (^rig.Rig)(user)
				(^int)(r.user)^ = r.discards[0]
			}
		}
		if !testing.expect(t, rig.init(&r, "ab", 2, route)) do return
		defer rig.destroy(&r)
		rig.text(&r, "に", true)
		r.on_interpret = proc(r: ^rig.Rig) {ime.cancel(&r.session)}
		rig.key(&r)
		testing.expect(t, r.during_interpret == 0, "discard waits until interpretation returns")
		testing.expect_value(t, r.discard_depth, 1)
		testing.expect_value(t, r.discards[0], 1)
		if routed do testing.expect_value(t, seen, 1)
	}
}

@(test)
late_text_after_host_end :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	route := ime.Route{key = proc(user, _: rawptr, _: ime.Key_State) -> ime.Key_Route {
		r := (^rig.Rig)(user)
		ime.cancel(&r.session)
		return .Interpret
	}}
	if !testing.expect(t, rig.init(&r, "ab", 2, route)) do return
	defer rig.destroy(&r)
	rig.text(&r, "に", true)
	r.on_interpret = proc(r: ^rig.Rig) {rig.text(r, "に")}
	rig.key(&r)
	testing.expect_value(t, ime.session_read(&r.session).text, "ab")
	testing.expect_value(t, r.discards[0], 1)
	testing.expect_value(t, r.session.last, ime.Error.Rejected)
}

@(test)
refused_edit_ends_mark :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	for mode in 0 ..< 5 {
		r: rig.Rig
		// lifetime: the rig borrows this iteration's value until destroy.
		veto_mode := mode
		r.user = &veto_mode
		options := ime.Options{accept = proc(user: rawptr, kind: ime.Change_Kind, _, _: ime.View) -> bool {
			n := (^int)((^rig.Rig)(user).user)^
			switch kind {
			case .Mark: return n != 3
			case .Commit: return false
			case .Unmark: return n == 0
			case .Cancel: return n != 2
			}
			return true
		}}
		if !testing.expect(t, rig.init(&r, "ab", 2, options = options)) do return
		defer rig.destroy(&r)
		if mode < 3 do rig.text(&r, "に", true)
		rig.text(&r, "x", mode == 3)
		testing.expect(t, rig.has_mark(&r) == (mode == 2), "refused commit ends the mark")
		testing.expect(t, (rig.marked(&r) != NF) == (mode == 2))
		testing.expect_value(t, ime.session_read(&r.session).text, "abに" if mode == 0 || mode == 2 else "ab")
		testing.expect_value(t, r.discards[0], 0 if mode == 4 else 1)
		testing.expect_value(t, r.session.last, ime.Error.Rejected)
	}
}

@(test)
remark_in_delivery :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	route := ime.Route{deliver = proc(user: rawptr, m: ime.Message) -> ime.Delivery {
		r := (^rig.Rig)(user)
		if m.kind != .Mark || !ime.has_marked_text(&r.session) do return .Session
		assert(ime.cancel(&r.session) == .None)
		assert(ime.mark_text(&r.session, m.text, m.selected, m.replacement) == .None)
		return .Handled
	}}
	if !testing.expect(t, rig.init(&r, "ab", 2, route)) do return
	defer rig.destroy(&r)
	rig.text(&r, "に", true)
	rig.text(&r, "日本", true)
	testing.expect(t, r.discards == [2]int{} && rig.has_mark(&r))
	testing.expect_value(t, ime.session_read(&r.session).text, "ab日本")
}

@(test)
detach_and_attach :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	if !testing.expect(t, rig.init(&r, "ab", 2, bind = false)) do return
	defer rig.destroy(&r)
	testing.expect_value(t, ime.mark_text(&r.session, "に", ime.MISSING, ime.MISSING), ime.Error.None)
	testing.expect_value(t, ime.attach(r.views[0], &r.session), ime.Attach_Error.None)
	testing.expect(t, r.discards == [2]int{1, 0} && r.discard_bound)
	rig.text(&r, "に", true)
	testing.expect_value(t, ime.detach(r.views[0]), ime.Error.None)
	testing.expect(t, r.discards == [2]int{2, 0} && !r.discard_bound)
	testing.expect_value(t, ime.attach(r.views[1], &r.session), ime.Attach_Error.None)
	testing.expect(t, r.discards == [2]int{2, 0} && !ime.has_marked_text(&r.session))
}

@(test)
foreign_document :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	doc := ime.View{text = "ab", sel_lo = 2, sel_hi = 2}
	r.user = &doc
	route := ime.Route{snapshot = proc(user: rawptr) -> (ime.View, bool) {
		return (^ime.View)((^rig.Rig)(user).user)^, true
	}}
	if !testing.expect(t, rig.init(&r, "", 0, route)) do return
	defer rig.destroy(&r)
	ime.discard_hold(&r.session)
	ime.discard_hold(&r.session)
	ime.composition_ended(&r.session)
	ime.composition_ended(&r.session)
	ime.discard_release(&r.session)
	testing.expect_value(t, r.discards[0], 0)
	ime.discard_release(&r.session)
	testing.expect_value(t, r.discards[0], 1)
}

@(test)
discard_reentry :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	results: [5]ime.Error
	r.user = &results
	if !testing.expect(t, rig.init(&r, "ab", 2)) do return
	defer rig.destroy(&r)
	r.on_discard = proc(r: ^rig.Rig) {
		out := (^[5]ime.Error)(r.user)
		rig.text(r, "x")
		out[0] = r.session.last
		rig.text(r, "x", true)
		out[1] = r.session.last
		rig.unmark(r)
		out[2] = r.session.last
		out[3] = ime.detach(r.views[0])
		out[4] = ime.session_destroy(&r.session)
	}
	rig.text(&r, "に", true)
	testing.expect_value(t, ime.cancel(&r.session), ime.Error.None)
	testing.expect_value(t, results, [5]ime.Error{.Rejected, .Rejected, .Rejected, .Busy, .Busy})
	testing.expect_value(t, ime.session_read(&r.session).text, "ab")
	testing.expect_value(t, r.discards[0], 1)
}

@(test)
substring_clips :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	if !testing.expect(t, rig.init(&r, "abcd", 3)) do return
	defer rig.destroy(&r)
	rig.text(&r, "xy", true)
	value, actual, ok := rig.substring(&r, {1, 100})
	testing.expect(t, ok && value == "bcxyd" && actual == NS._NSRange{1, 5})
	rig.text(&r, "z", false, {1, 100})
	testing.expect_value(t, r.session.last, ime.Error.Invalid_Range)
	testing.expect_value(t, ime.session_read(&r.session).text, "abcxyd")
}

@(test)
substring_widens :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	// Exercise the single-scan path used by an external document.
	route := ime.Route{snapshot = proc(_: rawptr) -> (ime.View, bool) {
		return {text = "a😀b", sel_lo = 1, sel_hi = 5}, true
	}}
	if !testing.expect(t, rig.init(&r, "", 0, route)) do return
	defer rig.destroy(&r)
	for request, i in ([3]ime.Range{{2, 1}, {0, 2}, {2, 2}}) {
		expected := [3]NS._NSRange{{1, 2}, {0, 3}, {1, 3}}
		texts := [3]string{"😀", "a😀", "😀b"}
		result, actual, ok := rig.substring(&r, request)
		testing.expect(t, ok && result == texts[i] && actual == expected[i], "substring widens to whole scalars")
	}
}

@(test)
substring_none :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: rig.Rig
	if !testing.expect(t, rig.init(&r, "a😀b", 0)) do return
	defer rig.destroy(&r)
	for request in ([6]ime.Range{{0, 0}, {4, 0}, {4, 1}, {max(uint), 1}, ime.MISSING, {5, 0}}) {
		_, actual, ok := rig.substring(&r, request)
		testing.expect(t, !ok && actual == NF)
	}
	result, actual, ok := rig.substring(&r, {1, max(uint)})
	testing.expect(t, ok && result == "😀b" && actual == NS._NSRange{1, 3})
}

@(test)
answers_agree :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	Data :: struct {doc: ime.View, allowed: bool}
	d := Data{{text = "a😀b", sel_lo = 1, sel_hi = 5}, true}
	r: rig.Rig
	r.user = &d
	route := ime.Route{
		permit = proc(user: rawptr, kind: ime.Message_Kind) -> bool {
			return kind != .Query || (^Data)((^rig.Rig)(user).user).allowed
		},
		snapshot = proc(user: rawptr) -> (ime.View, bool) {return (^Data)((^rig.Rig)(user).user).doc, true},
	}
	if !testing.expect(t, rig.init(&r, "", 0, route)) do return
	defer rig.destroy(&r)
	d.doc.has_mark = true
	d.doc.mark_lo, d.doc.mark_hi = 2, 5
	testing.expect(t, !rig.has_mark(&r) && rig.marked(&r) == NF && rig.selected(&r) == NS._NSRange{},
		"invalid mark invalidates the entire answer")
	d.doc.mark_lo = 1
	testing.expect(t, rig.has_mark(&r) && rig.marked(&r) == NS._NSRange{1, 2})
	testing.expect_value(t, rig.selected(&r), NS._NSRange{1, 2})
	d.allowed = false
	d.doc = {}
	testing.expect(t, rig.has_mark(&r) && rig.marked(&r) == NS._NSRange{1, 2})
	testing.expect_value(t, rig.selected(&r), NS._NSRange{1, 2})
}

@(test)
clip_agrees :: proc(t: ^testing.T) {
	for value in ([5]string{"", "abc", "a😀b", "😀😀", "に😀é"}) {
		s: ime.Session
		if !testing.expect(t, ime.session_init(&s, value, 0, 0, {}, nil) == .None) do return
		defer ime.session_destroy(&s)
		for location in 0 ..= len(value)+1 {
			for length in 0 ..= len(value)+1 {
				request := ime.Range{uint(location), uint(length)}
				lo, hi, actual, ok := ime.clip_range(value, request)
				got, table, found := ime.substring(&s, request)
				testing.expect(t, ok == found && actual == table && value[lo:hi] == got)
			}
		}
	}
}
