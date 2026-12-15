#+feature dynamic-literals
#+build darwin
package main

// Replays Quint ITF traces of pasteboard.qnt through the public package operations.
// STAGED ONLY (needs the fixture: bound disposable board and the one-shot setter
// suppression). Each trace starts with `init` on a fresh, cleared, uniquely named
// board that is released globally when the trace ends. API steps call read_text and
// write_text; `external` seeds the board natively and independently; after every step
// the board is observed through native NSData (not through the package) and compared
// with the model's `cur`. Nothing restores state from expected columns.
//
// Usage: replay TRACE...   Exit codes: 0 ok, 1 replay failure, 2 setup, 3 memory error.
// Prints `REPLAY traces=N steps=M` on success.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import NS "core:sys/darwin/Foundation"
import q "../../vendor/raven/quint-odin"
import pb ".."

PBT :: "public.utf8-plain-text"
CAP :: 1 << 24

// Ids 2..5 are the nonempty values; 1 is the empty string; 0 is unused.
// Value 4 is a precomposed e-acute, NUL, 'a'. Value 5 is CRLF, 'x', then a BOM (all by byte escape).
VALUES :: [6]string{"", "", "日本語 text", "\U0001F600\U0001D11E", "\xC3\xA9\x00a", "\r\nx\xEF\xBB\xBF"}

Sut :: struct {
	board:                            ^NS.Object,
	ready:                            bool,
	op:                               string,
	arg:                              i64,
	cur, pcur, res, rpres, rdata:     int,
	big:                              string, // oversized text for write_bad 1
	steps:                            int,
}

// ---- independent native helpers -------------------------------------------------

ns_str :: proc(s: string) -> ^NS.Object {
	return (^NS.Object)(NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding))
}

ns_release :: proc(o: ^NS.Object) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
	}
}

new_board :: proc() -> ^NS.Object {
	return intrinsics.objc_send(
		^NS.Object,
		cast(^NS.Object)intrinsics.objc_find_class("NSPasteboard"),
		"pasteboardWithUniqueName",
	)
}

native_clear :: proc(b: ^NS.Object) {
	intrinsics.objc_send(NS.Integer, b, "clearContents")
}

native_set :: proc(b: ^NS.Object, bytes: string) -> bool {
	t := ns_str(PBT)
	d := intrinsics.objc_send(
		^NS.Object,
		intrinsics.objc_send(^NS.Object, cast(^NS.Object)intrinsics.objc_find_class("NSData"), "alloc"),
		"initWithBytes:length:",
		raw_data(bytes),
		NS.UInteger(len(bytes)),
	)
	defer {
		ns_release(t)
		ns_release(d)
	}
	if t == nil || d == nil {
		return false
	}
	return intrinsics.objc_send(bool, b, "setData:forType:", d, t)
}

// The id of the board's UTF-8 data: 0 absent, 1 empty, 2..5 a known value, 99 unknown.
observe_id :: proc(b: ^NS.Object) -> int {
	t := ns_str(PBT)
	defer ns_release(t)
	d := intrinsics.objc_send(^NS.Object, b, "dataForType:", t)
	if d == nil {
		return 0
	}
	n := int(intrinsics.objc_send(NS.UInteger, d, "length"))
	if n == 0 {
		return 1
	}
	p := cast([^]u8)intrinsics.objc_send(rawptr, d, "bytes")
	if p == nil {
		return 99
	}
	got := string(p[:n])
	values := VALUES
	for id in 2 ..= 5 {
		if got == values[id] {
			return id
		}
	}
	return 99
}

id_of :: proc(data: []u8) -> int {
	if len(data) == 0 {
		return 1
	}
	values := VALUES
	for id in 2 ..= 5 {
		if string(data) == values[id] {
			return id
		}
	}
	return 99
}

b2i :: proc(b: bool) -> int {
	return 1 if b else 0
}

// ---- plumbing ------------------------------------------------------------------------

bounded :: proc(row: q.Row, name: string, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row[name])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument %s (want %d..%d)", name, lo, hi)
		return 0, false
	}
	return v, true
}

begin :: proc(s: ^Sut, op: string, row: q.Row, lo, hi: i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	arg, ok := bounded(row, "arg", lo, hi)
	if !ok {
		return false
	}
	s.op = op
	s.arg = arg
	s.pcur = observe_id(s.board)
	s.res, s.rpres, s.rdata = 0, 0, 0
	return true
}

finish :: proc(s: ^Sut) -> bool {
	s.cur = observe_id(s.board)
	return true
}

teardown :: proc(s: ^Sut) {
	if s.ready {
		pb.fixture_unbind()
		intrinsics.objc_send(nil, s.board, "releaseGlobally")
		s.board = nil
		s.ready = false
	}
}

// ---- actions ------------------------------------------------------------------------

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := bounded(row, "arg", 0, 0); !ok {
		return false
	}
	teardown(s)
	board := new_board()
	if board == nil {
		fmt.eprintln("no unique board")
		return false
	}
	s.board = board
	s.ready = true
	if !pb.fixture_bind(board) {
		fmt.eprintln("bind failed")
		teardown(s)
		return false
	}
	native_clear(board)
	s.op, s.arg = "init", 0
	s.cur = observe_id(board)
	s.pcur = s.cur
	s.res, s.rpres, s.rdata = 0, 0, 0
	if s.cur != 0 {
		fmt.eprintln("invalid initial state: the board is not absent")
		return false
	}
	return true
}

act_write :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "write", row, 1, 5) {
		return false
	}
	values := VALUES
	s.res = int(pb.write_text(values[s.arg]))
	return finish(s)
}

act_write_bad :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "write_bad", row, 0, 1) {
		return false
	}
	text := s.big if s.arg == 1 else "\xC0\x80"
	s.res = int(pb.write_text(text))
	return finish(s)
}

act_write_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "write_fail", row, 1, 5) {
		return false
	}
	values := VALUES
	taken := pb.fixture_suppress_taken()
	pb.fixture_suppress_next()
	s.res = int(pb.write_text(values[s.arg]))
	if pb.fixture_suppress_taken() != taken + 1 || pb.fixture_suppress_armed() {
		fmt.eprintln("the one-shot setter suppression was not consumed exactly once")
		return false
	}
	return finish(s)
}

act_read :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "read", row, 0, 0) {
		return false
	}
	data, present, err := pb.read_text(context.allocator)
	s.res = int(err)
	s.rpres = b2i(present)
	if present {
		s.rdata = id_of(data)
	}
	delete(data, context.allocator)
	return finish(s)
}

act_read_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "read_fail", row, 0, 0) {
		return false
	}
	data, present, err := pb.read_text(runtime.Allocator{})
	s.res = int(err)
	s.rpres = b2i(present)
	if data != nil {
		fmt.eprintln("failed read returned data")
		delete(data, context.allocator)
		return false
	}
	return finish(s)
}

act_external :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin(s, "external", row, 0, 5) {
		return false
	}
	values := VALUES
	native_clear(s.board)
	if s.arg >= 1 && !native_set(s.board, values[s.arg]) {
		fmt.eprintln("native seeding failed")
		return false
	}
	return finish(s)
}

// ---- comparison ----------------------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: int) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != i64(actual) {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	s.steps += 1
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", int(s.arg))
	compare(&ok, row, "cur", s.cur)
	compare(&ok, row, "pcur", s.pcur)
	compare(&ok, row, "res", s.res)
	compare(&ok, row, "rpres", s.rpres)
	compare(&ok, row, "rdata", s.rdata)
	return ok
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}
	if !pb.fixture_on_main_thread() {
		fmt.eprintln("replay fixture: not on the main thread")
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"write" = act_write,
			"write_bad" = act_write_bad,
			"write_fail" = act_write_fail,
			"read" = act_read,
			"read_fail" = act_read_fail,
			"external" = act_external,
		},
		matches  = matches,
	}
	s: Sut
	big := make([]u8, CAP + 1)
	for i in 0 ..< len(big) {
		big[i] = 'a'
	}
	s.big = string(big)

	code := 0
	traces := 0
	{
		NS.scoped_autoreleasepool() // fixture pool for the whole run
		for path in os.args[1:] {
			ok := false
			{
				NS.scoped_autoreleasepool() // one pool per trace
				ok = q.replay(model, &s, path)
				teardown(&s)
			}
			free_all(context.temp_allocator)
			if !ok {
				fmt.eprintln("FAILED trace", path)
				code = 1
				break
			}
			traces += 1
		}
	}
	delete(big)
	delete(model.actions)
	if code == 0 {
		fmt.printfln("REPLAY traces=%d steps=%d", traces, s.steps)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln("replay fixture: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
