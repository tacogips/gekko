#+build darwin
package main

import "core:fmt"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ime ".."
import rig "../../tests/ime_answers/rig"
import q "../../vendor/raven/quint-odin"

Replay :: struct {
	rig: rig.Rig,
	rows: []q.Value, // lifetime: borrowed from the parsed trace until replay returns
	index, sent: int,
	ok, nested, remark: bool,
	veto: ime.Message_Kind,
}

field :: proc(row: q.Record, name: string, $T: typeid) -> (T, bool) {
	value, found := q.record_get(row, name)
	if !found do return {}, false
	when T == int {
		n, err := q.expect_int(value, int)
		return n, err == {}
	} else {
		return value.(T)
	}
}

current :: proc(r: ^Replay) -> (q.Record, string, int, bool) {
	row, valid := r.rows[r.index].(q.Record)
	op, named := field(row, "op", string)
	arg, numeric := field(row, "arg", int)
	return row, op, arg, valid && named && numeric
}

equal :: proc(row: q.Record, name: string, actual: $T) -> bool {
	expected, ok := field(row, name, T)
	if ok && expected == actual do return true
	fmt.eprintf("%s: got %v, expected %v\n", name, actual, expected)
	return false
}

observe :: proc(r: ^Replay, row: q.Record) -> bool {
	state, found := field(row, "state", q.Record)
	if !found do return false
	s := &r.rig.session
	total := r.rig.discards[0] + r.rig.discards[1]
	ok := equal(row, "sent", total - r.sent) &&
	      equal(state, "bound", ime.bound_session(r.rig.views[0]) == s) &&
	      equal(state, "marked", ime.has_marked_text(s)) &&
	      equal(state, "depth", s.pins) &&
	      equal(state, "holds", s.discard.holds) &&
	      equal(state, "owed", s.discard.owed) &&
	      equal(state, "refused", s.discard.refused) &&
	      equal(state, "told", s.discard.told)
	r.sent = total
	return ok
}

// An enter row is observed inside its actual native callback. A leave row is
// observed after that callback has unwound, so the adapter decides when to send.
frame :: proc(r: ^Replay) {
	row, op, arg, valid := current(r)
	r.ok = valid && op == "enter" && arg == 0 && observe(r, row)
	r.index += 1
	advance(r)
}

advance :: proc(r: ^Replay) {
	g := &r.rig
	for r.ok && r.index < len(r.rows) {
		row, op, arg, valid := current(r)
		if !valid {r.ok = false; return}
		if op == "leave" do return
		if op != "imMark" && arg != 0 {r.ok = false; return}
		switch op {
		case "enter":
			if g.session.pins == 0 {
				rig.key(g)
			} else {
				r.nested = true
				rig.selected(g)
			}
			if !r.ok || r.index >= len(r.rows) do return
			row, op, arg, valid = current(r)
			if !valid || op != "leave" || arg != 0 {r.ok = false; return}
		case "imMark":
			if arg < 0 || arg > 1 {r.ok = false; return}
			rig.text(g, "に" if arg == 0 else "", true)
		case "imMarkRefused":
			r.veto = .Mark
			rig.text(g, "x", true)
			r.veto = .Query
		case "imInsert":
			rig.text(g, "x")
		case "imInsertRefused":
			r.veto = .Insert
			rig.text(g, "x")
			r.veto = .Query
		case "imUnmark":
			rig.unmark(g)
		case "imCancel":
			rig.cancel(g)
		case "hostUnmark":
			r.ok = ime.unmark(&g.session) == .None
		case "hostCancel":
			r.ok = ime.cancel(&g.session) == .None
		case "hostMark":
			r.ok = ime.mark_text(&g.session, "に", ime.MISSING, ime.MISSING) == .None
		case "hostRemark":
			r.remark = true
			rig.text(g, "日本", true)
			r.remark = false
		case "hold":
			ime.discard_hold(&g.session)
		case "release":
			ime.discard_release(&g.session)
		case "detach":
			r.ok = ime.detach(g.views[0]) == .None
		case "attach":
			r.ok = ime.attach(g.views[0], &g.session) == .None
		case:
			r.ok = false
		}
		r.ok = r.ok && observe(r, row)
		if r.ok do r.index += 1
	}
}

replay :: proc(path: string) -> bool {
	NS.scoped_autoreleasepool()
	trace: q.Trace
	err, io := q.read_trace(&trace, path, context.allocator)
	if err != {} || io != nil {
		fmt.eprintf("%s: %v %v\n", path, err, io)
		return false
	}
	defer q.destroy_trace(&trace)
	r := Replay{rows = trace.states, veto = .Query, ok = true}
	// lifetime: the rig borrows this stack-owned replay until destroy below.
	r.rig.user = &r
	r.rig.on_interpret = proc(g: ^rig.Rig) {frame((^Replay)(g.user))}
	route := ime.Route{
		permit = proc(user: rawptr, kind: ime.Message_Kind) -> bool {
			r := (^Replay)((^rig.Rig)(user).user)
			if kind == .Query {
				if r.nested {
					r.nested = false
					frame(r)
				}
				return true
			}
			return r.veto != kind
		},
		deliver = proc(user: rawptr, m: ime.Message) -> ime.Delivery {
			g := (^rig.Rig)(user)
			r := (^Replay)(g.user)
			if m.kind == .Mark && r.remark {
				assert(ime.cancel(&g.session) == .None)
				assert(ime.mark_text(&g.session, m.text, m.selected, m.replacement) == .None)
				return .Handled
			}
			return .Session
		},
	}
	if !rig.init(&r.rig, "ab", 2, route) {
		fmt.eprintf("%s: could not initialize the fake input context\n", path)
		return false
	}
	defer rig.destroy(&r.rig)
	row, op, arg, valid := current(&r)
	if !valid || op != "init" || arg != 0 || !observe(&r, row) do return false
	r.index += 1
	advance(&r)
	if !r.ok || r.index != len(r.rows) {
		fmt.eprintf("%s: divergence at row %d\n", path, r.index + 1)
		return false
	}
	return true
}

main :: proc() {
	if len(os.args) < 2 do os.exit(2)
	for path in os.args[1:] {
		if !replay(path) do os.exit(1)
	}
	fmt.printf("Discard replay passed %d traces\n", len(os.args) - 1)
}
