#+build darwin
package main

// Native replay of text_field/slot.qnt. Test-only.
//
// Drives the real slot and the real NSTextInputClient messages on an unshown view.
// The view's inputContext is a fake whose discardMarkedText clears the token this
// harness holds as the input method. A keyBegin row sends keyDown:, and the rows up
// to keyEnd run inside interpretKeyEvents:, so a key event really is open. Columns
// are read from the public API and the slot, never from the expected row.
//
// Build/run: RAVEN_RUNNER=text_field/replay bin/raven quint test text_field/slot.qnt safe N S SEED
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import q "../../vendor/raven/quint-odin"
import ime "../../ime"
import tf ".."

TOKENS :: 6
CHARS := [TOKENS + 1]string{"", "a", "😀", "に", "日", "é", "z"}

Sut :: struct {
	ctx:     runtime.Context,
	view:    ^NS.Object,
	slot:    tf.Slot,
	fields:  [2]tf.Field,
	states:  []q.Value,
	at:      int, // row being applied
	next_comparison: int,
	ok:      bool,
	pinned:  bool,
	key_entries, key_start: int,
	fresh:   int,
	holds:   int,
	marked:  [2]int, // marked token per field at the previous comparison
	dropped: [TOKENS + 1]bool,
	op:      string,
	arg:     int,
	commit:  bool,
	deny:    bool, // the validator refuses commits (a trace input)
	sending: bool, // an input method message is in flight; the veto leaves it alone
	done:    bool,
	refusals: int,
	reason:  string,
}

// ---- hooks -------------------------------------------------------------------

validate :: proc(user: rawptr, proposed: string) -> bool {
	s := (^Sut)(user)
	return s.sending || !s.deny
}

refused :: proc(user: rawptr, why: tf.Refusal) {
	s := (^Sut)(user)
	s.refusals += 1
	#partial switch why {
	case .Rejected:
		s.reason = "Rejected"
	case .Allocation:
		s.reason = "Allocation"
	case:
		s.reason = "other"
	}
}

g: ^Sut

// ---- the view -----------------------------------------------------------------

imp_discard :: proc "c" (self: rawptr, _: NS.SEL) {
	if g != nil {
		g.holds = 0
	}
}
imp_invalidate :: proc "c" (self: rawptr, _: NS.SEL) {}
g_context: ^NS.Object
imp_input_context :: proc "c" (self: rawptr, _: NS.SEL) -> rawptr {
	return rawptr(g_context)
}
imp_interpret :: proc "c" (self: rawptr, _: NS.SEL, events: rawptr) {
	context = g.ctx
	g.key_entries += 1
	if g.key_entries != 1 {
		g.at = g.key_start
		fail("key interpreter entered more than once")
		return
	}
	run_key()
}

new_object :: proc(cls: NS.Class) -> ^NS.Object {
	return intrinsics.objc_send(^NS.Object, (^NS.Object)(rawptr(cls)), "new")
}

make_classes :: proc() -> (view_class: NS.Class) {
	ctx_class := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoSlotReplayContext", 0)
	ObjC.class_addMethod(ctx_class, intrinsics.objc_find_selector("discardMarkedText"), auto_cast imp_discard, "v@:")
	ObjC.class_addMethod(ctx_class, intrinsics.objc_find_selector("invalidateCharacterCoordinates"), auto_cast imp_invalidate, "v@:")
	ObjC.objc_registerClassPair(ctx_class)
	g_context = new_object(ctx_class)
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoSlotReplayView", 0)
	if !tf.install_class(cls) {
		fmt.eprintln("install_class failed")
		os.exit(1)
	}
	ObjC.class_addMethod(cls, intrinsics.objc_find_selector("inputContext"), auto_cast imp_input_context, "@@:")
	ObjC.class_addMethod(cls, intrinsics.objc_find_selector("interpretKeyEvents:"), auto_cast imp_interpret, "v@:@")
	ObjC.objc_registerClassPair(cls)
	return cls
}

send_text :: proc(value: string, is_mark: bool) {
	str := NS.String.alloc()->initWithBytes(raw_data(value), NS.UInteger(len(value)), NS.UTF8StringEncoding)
	defer (^NS.Object)(str)->release()
	missing := NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}
	g.sending = true
	defer g.sending = false
	if is_mark {
		units := 0
		for c in value {
			units += 2 if c >= 0x10000 else 1
		}
		intrinsics.objc_send(nil, g.view, "setMarkedText:selectedRange:replacementRange:", (^NS.Object)(str), NS._NSRange{NS.UInteger(units), 0}, missing)
	} else {
		intrinsics.objc_send(nil, g.view, "insertText:replacementRange:", (^NS.Object)(str), missing)
	}
}

// ---- rows ---------------------------------------------------------------------

column :: proc(row: q.Record, name: string) -> q.Value {
	v, err := q.require_field(row, name)
	if err != nil {
		fail("missing column %s", name)
	}
	return v
}

fail :: proc(format: string, args: ..any) {
	fmt.eprintf("  step %d ", g.at)
	fmt.eprintfln(format, ..args)
	g.ok = false
}

number :: proc(v: q.Value) -> int {
	n, err := q.expect_int(v, int)
	if err != nil {
		fail("malformed integer")
	}
	return n
}

flag :: proc(v: q.Value) -> bool {
	b, err := q.expect_bool(v)
	if err != nil {
		fail("malformed boolean")
	}
	return b
}

word :: proc(v: q.Value) -> string {
	s, err := q.expect_string(v)
	if err != nil {
		fail("malformed string")
	}
	return s
}

record :: proc(v: q.Value) -> q.Record {
	r, err := q.expect_record(v)
	if err != nil {
		fail("malformed record")
	}
	return r
}

field_of :: proc(dest: int) -> ^tf.Field {
	return &g.fields[dest - 1] if dest == 1 || dest == 2 else nil
}

number_of :: proc(f: ^tf.Field) -> int {
	switch {
	case f == &g.fields[0]:
		return 1
	case f == &g.fields[1]:
		return 2
	}
	return 0
}

apply :: proc(row: q.Record) {
	g.op = word(column(row, "op"))
	g.arg, g.commit, g.done = 0, false, false
	active := tf.slot_active(&g.slot)
	switch g.op {
	case "veto":
		g.commit = flag(column(row, "commit"))
		g.deny = g.commit
	case "show", "blur":
		g.commit = flag(column(row, "commit"))
		how: tf.Resolve = .Commit if g.commit else .Cancel
		err: tf.Error
		if g.op == "show" {
			g.arg = number(column(row, "arg"))
			g.done, err = tf.slot_show(&g.slot, field_of(g.arg), how)
		} else {
			g.done, err = tf.slot_blur(&g.slot, how)
		}
		if err != .None {
			fail("%s failed: %v", g.op, err)
		}
	case "mark":
		if g.fresh > TOKENS || active == nil {
			fail("mark outside the model domain")
			return
		}
		g.holds = g.fresh
		g.fresh += 1
		send_text(CHARS[g.holds], true)
	case "insert":
		token := g.holds
		if token == 0 {
			if g.fresh > TOKENS || active == nil {
				fail("insert outside the model domain")
				return
			}
			token = g.fresh
			g.fresh += 1
		}
		send_text(CHARS[token], false)
		g.holds = 0
	case "escape":
		g.holds = 0
		intrinsics.objc_send(nil, g.view, "cancelOperation:", (^NS.Object)(nil))
	case:
		fail("unknown action %q", g.op)
	}
}

token_of :: proc(c: rune) -> int {
	for t, i in CHARS {
		for r in t {
			if r == c && i > 0 {
				return i
			}
		}
	}
	return -1
}

compare_int :: proc(row: q.Record, name: string, actual: int) {
	if expected := number(column(row, name)); expected != actual {
		fail("field %s: expected %d, actual %d", name, expected, actual)
	}
}

compare_bool :: proc(row: q.Record, name: string, actual: bool) {
	if expected := flag(column(row, name)); expected != actual {
		fail("field %s: expected %v, actual %v", name, expected, actual)
	}
}

compare :: proc(row: q.Record) {
	if g.at != g.next_comparison {
		if g.at > g.next_comparison {
			g.at = g.next_comparison
			fail("missing comparison")
		} else {
			fail("repeated comparison")
		}
		return
	}
	defer if g.ok {g.next_comparison += 1}
	if expected := word(column(row, "op")); expected != g.op {
		fail("field op: expected %s, actual %s", expected, g.op)
	}
	active := tf.slot_active(&g.slot)
	compare_int(row, "arg", g.arg)
	compare_bool(row, "commit", g.commit)
	compare_bool(row, "deny", g.deny)
	compare_bool(row, "done", g.done)
	compare_int(row, "refusals", g.refusals)
	if expected := word(column(row, "reason")); expected != g.reason {
		fail("field reason: expected %s, actual %s", expected, g.reason)
	}
	compare_int(row, "active", number_of(active))
	bound := ime.bound_session(g.view)
	if (active == nil) != (bound == nil) || (active != nil && bound != &active.session) {
		fail("field active: the view binding disagrees with the slot")
	}
	pending := "none"
	switch g.slot.pending {
	case .None:
	case .Show:
		pending = "show"
	case .Blur:
		pending = "blur"
	}
	if expected := word(column(row, "pending")); expected != pending {
		fail("field pending: expected %s, actual %s", expected, pending)
	}
	compare_int(row, "target", number_of(g.slot.target))
	compare_bool(row, "policy", pending != "none" && g.slot.how == .Commit)
	actual_pinned := bound != nil && bound.pins > 0 && bound.in_key_down
	compare_bool(row, "pinned", actual_pinned)

	present: [TOKENS + 1]bool
	current: [2]int
	for &f, i in g.fields {
		name := "f1" if i == 0 else "f2"
		expected := record(column(row, name))
		doc, derr := q.expect_list(column(expected, "doc"))
		if derr != nil {
			fail("malformed document")
			return
		}
		n := 0
		for c in tf.committed(&f) {
			t := token_of(c)
			if t < 1 || t > TOKENS {
				fail("field %s.doc: unknown token", name)
				return
			}
			if n >= len(doc) || number(doc[n]) != t {
				fail("field %s.doc: %q differs at %d", name, tf.committed(&f), n)
				break
			}
			present[t] = true
			n += 1
		}
		if n != len(doc) {
			fail("field %s.doc: expected %d tokens, actual %q", name, len(doc), tf.committed(&f))
		}
		live, committed := tf.text(&f), tf.committed(&f)
		lo, hi, has := tf.marked(&f)
		if has {
			if lo < 0 || hi < lo || hi > len(live) || lo != len(committed) || hi != len(live) || live[:lo] != committed {
				fail("field %s.mark: invalid live document or endpoints", name)
				return
			}
			for token in 1..=TOKENS {
				if live[lo:hi] == CHARS[token] {current[i] = token; break}
			}
			if current[i] == 0 {
				fail("field %s.mark: expected one known token", name)
				return
			}
			present[current[i]] = true
		} else if live != committed {
			fail("field %s.doc: live document differs from committed text", name)
			return
		}
		compare_int(expected, "mark", current[i])
	}
	compare_int(row, "holds", g.holds)
	compare_int(row, "fresh", g.fresh)

	// A token that stopped being marked and is in no document was dropped.
	for token in g.marked {
		if token != 0 && !present[token] {
			g.dropped[token] = true
		}
	}
	g.marked = current
	expected, serr := q.expect_set(column(row, "dropped"))
	if serr != nil {
		fail("malformed set")
		return
	}
	members: [TOKENS + 1]bool
	for v in expected {
		t := number(v)
		if t < 1 || t > TOKENS {fail("field dropped: invalid token %d", t); return}
		members[t] = true
	}
	if members != g.dropped {
		fail("field dropped: expected %v, actual %v", members, g.dropped)
	}
}

// Applies the rows inside one open key event.
run_key :: proc() {
	g.pinned = true
	compare(record(g.states[g.at]))
	for g.ok && g.at + 1 < len(g.states) {
		row := record(g.states[g.at + 1])
		if word(column(row, "op")) == "keyEnd" {
			break
		}
		g.at += 1
		apply(row)
		compare(record(g.states[g.at]))
	}
}

key_down :: proc() {
	event := new_object(intrinsics.objc_find_class("NSObject"))
	defer intrinsics.objc_send(nil, event, "release")
	intrinsics.objc_send(nil, g.view, "keyDown:", event)
}

start :: proc(view_class: NS.Class) {
	g.view = new_object(view_class)
	if tf.slot_init(&g.slot, g.view) != .None {
		fail("slot_init")
		return
	}
	for &f in g.fields {
		hooks := tf.Hooks{user = g, validate = validate, refused = refused} // lifetime: replay's Sut outlives stop()
		if tf.init(&f, {limit = 4096, undo_bytes = 8192, resolve = .Commit}, hooks, "") != .None {
			fail("init")
			return
		}
	}
	if _, err := tf.slot_show(&g.slot, &g.fields[0]); err != .None {
		fail("show: %v", err)
	}
	g.fresh = 1
	g.op = "init"
	g.reason = "none"
}

stop :: proc() {
	g.pinned = false
	if _, err := tf.slot_show(&g.slot, nil, .Cancel); err != .None {
		fail("release: %v", err)
	}
	if tf.slot_destroy(&g.slot) != .None {
		fail("slot_destroy")
	}
	for &f in g.fields {
		if tf.destroy(&f) != .None {
			fail("destroy")
		}
	}
	intrinsics.objc_send(nil, g.view, "release")
}

replay :: proc(view_class: NS.Class, path: string) -> bool {
	NS.scoped_autoreleasepool()
	trace: q.Trace
	derr, oerr := q.read_trace(&trace, path, context.allocator)
	if derr != nil || oerr != nil {
		fmt.eprintln(path, "cannot read the trace:", derr, oerr)
		return false
	}
	defer q.destroy_trace(&trace)
	if len(trace.states) == 0 {
		return false
	}
	s := Sut{ctx = context, states = trace.states[:], ok = true}
	g = &s
	defer g = nil
	start(view_class)
	if s.ok {
		compare(record(s.states[0]))
	}
	for s.ok && s.at + 1 < len(s.states) {
		s.at += 1
		row := record(s.states[s.at])
		switch word(column(row, "op")) {
		case "keyBegin":
			s.op, s.arg, s.commit, s.done = "keyBegin", 0, false, false
			s.key_entries, s.key_start = 0, s.at
			key_down()
			if s.key_entries != 1 {
				s.at = s.key_start
				fail("key interpreter entries: expected 1, got %d", s.key_entries)
			}
			// The message has returned: any pending request has been applied.
			s.pinned = false
			if s.ok && s.at + 1 < len(s.states) {
				s.at += 1
				end := record(s.states[s.at])
				s.op, s.arg, s.commit, s.done = "keyEnd", 0, false, false
				if word(column(end, "op")) != "keyEnd" {
					fail("expected keyEnd")
				}
				compare(end)
			}
		case:
			apply(row)
			compare(row)
		}
	}
	if s.ok && s.next_comparison != len(s.states) {
		s.at = s.next_comparison
		fail("missing comparison")
	}
	stop()
	return s.ok
}

run :: proc() -> int {
	view_class := make_classes()
	for path in os.args[1:] {
		if !replay(view_class, path) {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
		free_all(context.temp_allocator)
	}
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := run()
	leaks, bad := len(track.allocation_map), len(track.bad_free_array)
	if code == 0 {
		fmt.printfln("Replayed %d traces leaks=%d bad_frees=%d", len(os.args) - 1, leaks, bad)
		if leaks != 0 || bad != 0 {
			for _, e in track.allocation_map {
				fmt.eprintln("leak:", e.location, e.size)
			}
			code = 3
		}
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
