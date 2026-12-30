#+build darwin
package main

// Native acceptance for the pasteboard package. STAGED ONLY: it needs the fixture
// file (bind, lookup counters, one-shot setter suppression, decision probes), which
// check.py adds to a disposable copy of the package. Every case owns one private,
// uniquely named pasteboard that is released globally on every exit path, and the
// package's board lookup is replaced by the bound board, so the user's general board
// cannot be selected. ime is used only as an independent NSString/UTF-8 oracle.
//
// Protocol on stdout: `ROW publish` and `ROW balance` lines that check.py compares with Lean,
// one `CASE <name> PASS|FAIL` line per case and a final
// `NATIVE cases=.. failures=.. boards=.. released=.. ...` line. Exit codes: 0 pass,
// 1 failure, 2 setup, 3 memory error.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:thread"
import ctypes "core:c"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import text "../../text"
import pb ".."

PBT :: "public.utf8-plain-text"
OTHER :: "com.example.pasteboard-test.other"
CAP :: text.MAX_TEXT_BYTES

Ctx :: struct {
	cases, failures, boards, released: int,
	churn_iterations, churn_growth:    int,
	churn_retain_delta:                int,
	current:                           string,
	track:                             ^mem.Tracking_Allocator,
}

ctx: Ctx

expect :: proc(ok: bool, format: string, args: ..any) {
	if !ok {
		ctx.failures += 1
		fmt.eprintf("FAIL %s: ", ctx.current)
		fmt.eprintfln(format, ..args)
	}
}

outstanding :: proc() -> int {
	return int(ctx.track.current_memory_allocated)
}

// ---- independent native helpers ------------------------------------------------

cls :: proc($name: string) -> ^NS.Object {
	return cast(^NS.Object)intrinsics.objc_find_class(name)
}

ns_release :: proc(o: ^NS.Object) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
	}
}

// Owned NSString from UTF-8 bytes with an explicit length (NUL-safe).
ns_str :: proc(s: string) -> ^NS.Object {
	return (^NS.Object)(NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding))
}

new_board :: proc() -> ^NS.Object {
	return intrinsics.objc_send(^NS.Object, cls("NSPasteboard"), "pasteboardWithUniqueName")
}

change_count :: proc(b: ^NS.Object) -> int {
	return int(intrinsics.objc_send(NS.Integer, b, "changeCount"))
}

native_clear :: proc(b: ^NS.Object) {
	intrinsics.objc_send(NS.Integer, b, "clearContents")
}

native_set :: proc(b: ^NS.Object, type: string, bytes: []u8) -> bool {
	t := ns_str(type)
	defer ns_release(t)
	d := intrinsics.objc_send(
		^NS.Object,
		intrinsics.objc_send(^NS.Object, cls("NSData"), "alloc"),
		"initWithBytes:length:",
		raw_data(bytes),
		NS.UInteger(len(bytes)),
	)
	if d == nil || t == nil {
		return false
	}
	defer ns_release(d)
	return intrinsics.objc_send(bool, b, "setData:forType:", d, t)
}

// Seeds an NSString through setString:forType: (the oracle path for text).
native_set_string :: proc(b: ^NS.Object, s: string) -> bool {
	t := ns_str(PBT)
	str := ns_str(s)
	defer {
		ns_release(t)
		ns_release(str)
	}
	if t == nil || str == nil {
		return false
	}
	return intrinsics.objc_send(bool, b, "setString:forType:", str, t)
}

// Owned copy of the bytes for `type`; present reports a non-nil NSData.
native_get :: proc(b: ^NS.Object, type: string) -> (out: []u8, present: bool) {
	t := ns_str(type)
	defer ns_release(t)
	d := intrinsics.objc_send(^NS.Object, b, "dataForType:", t)
	if d == nil {
		return nil, false
	}
	n := int(intrinsics.objc_send(NS.UInteger, d, "length"))
	if n == 0 {
		return nil, true
	}
	p := intrinsics.objc_send(rawptr, d, "bytes")
	out = make([]u8, n)
	mem.copy(raw_data(out), p, n)
	return out, true
}

types_text :: proc(b: ^NS.Object) -> string {
	arr := intrinsics.objc_send(^NS.Object, b, "types")
	if arr == nil {
		return strings.clone("<nil>")
	}
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	n := int(intrinsics.objc_send(NS.UInteger, arr, "count"))
	for i in 0 ..< n {
		s := intrinsics.objc_send(^NS.Object, arr, "objectAtIndex:", NS.UInteger(i))
		c := intrinsics.objc_send(cstring, s, "UTF8String")
		strings.write_string(&sb, string(c))
		strings.write_byte(&sb, '|')
	}
	return strings.clone(strings.to_string(sb))
}

Snap :: struct {
	changes: int,
	types:   string,
	text:    []u8,
	present: bool,
	other:   []u8,
	other_p: bool,
}

snapshot :: proc(b: ^NS.Object) -> Snap {
	s: Snap
	s.changes = change_count(b)
	s.types = types_text(b)
	s.text, s.present = native_get(b, PBT)
	s.other, s.other_p = native_get(b, OTHER)
	return s
}

snap_free :: proc(s: ^Snap) {
	delete(s.types)
	delete(s.text)
	delete(s.other)
}

snap_same :: proc(a, b: Snap) -> bool {
	same_head := a.changes == b.changes && a.types == b.types && a.present == b.present
	return same_head && string(a.text) == string(b.text) && a.other_p == b.other_p && string(a.other) == string(b.other)
}

// ---- allocator doubles -----------------------------------------------------------

Alloc_Mode :: enum {
	Pass,
	Fail_First,
	Nil_Block,
	Short,
}

Probe_Alloc :: struct {
	inner: runtime.Allocator,
	mode:  Alloc_Mode,
	calls: int,
}

probe_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	p := (^Probe_Alloc)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		p.calls += 1
		switch p.mode {
		case .Pass:
		case .Fail_First:
			p.mode = .Pass
			return nil, .Out_Of_Memory
		case .Nil_Block:
			return nil, .None
		case .Short:
			// The backing request is the short view itself, so the reader's sized free matches it.
			if size < 2 {
				return nil, .None
			}
			return p.inner.procedure(p.inner.data, mode, size - 1, alignment, old_memory, old_size, loc)
		}
	}
	return p.inner.procedure(p.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

probe_allocator :: proc(p: ^Probe_Alloc, mode: Alloc_Mode) -> runtime.Allocator {
	p.inner = context.allocator
	p.mode = mode
	p.calls = 0
	return runtime.Allocator{procedure = probe_proc, data = p}
}

// A second, independent witness under Balance_Alloc: it records what the backing allocator was
// asked for and what comes back. A release with another pointer or size is counted; a known
// block is still released with its recorded size, so one fault stays one failure.
Size_Check :: struct {
	inner:          runtime.Allocator,
	ptr:            rawptr, // the one block, nil once released
	size:           int, // the backing request
	allocs:         int,
	releases:       int, // releases with the recorded pointer and size
	size_errors:    int,
	pointer_errors: int,
}

size_check_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	c := (^Size_Check)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if c.ptr != nil {
			return nil, .Out_Of_Memory
		}
		buf, err := c.inner.procedure(c.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err == .None && raw_data(buf) != nil {
			c.ptr = raw_data(buf)
			c.size = size
			c.allocs += 1
		}
		return buf, err
	case .Free:
		if c.ptr == nil || old_memory != c.ptr {
			c.pointer_errors += 1
			return nil, .Invalid_Pointer
		}
		sized := old_size == c.size
		buf, err := c.inner.procedure(c.inner.data, mode, 0, alignment, c.ptr, c.size, loc)
		if err != .None {
			return buf, err
		}
		c.ptr = nil
		if sized {
			c.releases += 1
		} else {
			c.size_errors += 1
		}
		return buf, .None
	}
	return nil, .Mode_Not_Implemented
}

size_check_expect :: proc(c: ^Size_Check, path: string) {
	expect(c.allocs == 1 && c.size == 5, "%s: %d backing requests, the last of %d bytes", path, c.allocs, c.size)
	expect(c.releases == 1 && c.size_errors == 0 && c.pointer_errors == 0 && c.ptr == nil,
	       "%s: %d sized releases, %d size errors, %d pointer errors, live %v", path, c.releases,
	       c.size_errors, c.pointer_errors, c.ptr != nil)
}

// Releases what a faulty reader left behind, without touching the measured counters. One pass:
// a block that cannot be released stays live and fails the case.
balance_release_leftovers :: proc(p: ^Balance_Alloc) {
	kept := 0
	for i in 0 ..< p.count {
		if err := block_release(p.live[i]); err != .None {
			expect(false, "leftover block of %d bytes not released: %v", p.live[i].size, err)
			p.live[kept] = p.live[i]
			kept += 1
		}
	}
	p.count = kept
}

// The short block that no reader frees: the cleanup helper must release its whole backing.
balance_short_leftover :: proc() {
	check := Size_Check{inner = context.allocator}
	p := Balance_Alloc{
		inner = {procedure = size_check_proc, data = &check}, // lifetime: check outlives p, in this proc
		mode  = .Short,
	}
	a := runtime.Allocator{procedure = balance_proc, data = &p} // lifetime: p outlives a, in this proc
	buf, err := runtime.mem_alloc_bytes(5, 1, a)
	expect(err == .None && len(buf) == 4, "leftover: view of %d bytes, %v", len(buf), err)
	expect(p.freed == 0 && p.count == 1, "leftover: freed %d, live %d before cleanup", p.freed, p.count)
	balance_release_leftovers(&p)
	expect(p.freed == 0 && p.acquired == 1 && p.bad == 0 && p.count == 0,
	       "leftover: freed %d, acquired %d, bad %d, live %d after cleanup", p.freed, p.acquired, p.bad, p.count)
	size_check_expect(&check, "leftover")
}

// Counts what read_from really does with one caller allocator. It only remembers the blocks
// it handed out: a free of anything else, or with another size than the view it returned,
// counts as `bad` and releases nothing. A release always uses the backing pointer, length and
// allocator saved here, never the caller's size.
Block :: struct {
	ptr:     rawptr, // the backing block; the view starts here too
	size:    int, // the backing length
	exposed: int, // the length of the view handed out
	backing: runtime.Allocator, // lifetime: the Balance_Alloc's inner allocator, which outlives the block
}

Balance_Alloc :: struct {
	inner:     runtime.Allocator,
	mode:      Alloc_Mode,
	live:      [4]Block,
	count:     int, // live blocks
	acquired:  int,
	freed:     int,
	bad:       int,
	requested: int, // the size of the last request
	exposed:   int, // the length of the last block handed out
}

block_release :: proc(b: Block, loc := #caller_location) -> runtime.Allocator_Error {
	return runtime.mem_free_with_size(b.ptr, b.size, b.backing, loc)
}

balance_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	p := (^Balance_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		p.requested = size
		#partial switch p.mode {
		case .Fail_First:
			return nil, .Out_Of_Memory
		case .Nil_Block:
			return nil, .None
		}
		if p.count == len(p.live) {
			return nil, .Out_Of_Memory
		}
		buf, err := p.inner.procedure(p.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err != .None || len(buf) < 1 {
			return nil, err
		}
		backing := len(buf)
		if p.mode == .Short {
			buf = buf[:len(buf) - 1]
		}
		p.live[p.count] = {raw_data(buf), backing, len(buf), p.inner}
		p.count += 1
		p.acquired += 1
		p.exposed = len(buf)
		return buf, .None
	case .Free:
		for i in 0 ..< p.count {
			if p.live[i].ptr == old_memory {
				if p.live[i].exposed != old_size {
					p.bad += 1
					return nil, .Invalid_Argument
				}
				if err := block_release(p.live[i], loc); err != .None {
					p.bad += 1 // the block stays live
					return nil, err
				}
				p.freed += 1
				p.count -= 1
				p.live[i] = p.live[p.count]
				return nil, .None
			}
		}
		p.bad += 1
		return nil, .Invalid_Pointer
	}
	return nil, .Mode_Not_Implemented
}

// The Lean step codes (Bounds.lean) of what read_text returns.
read_step :: proc(present: bool, err: pb.Error, n: int) -> int {
	#partial switch err {
	case .None:
		return 1 if !present else (2 if n == 0 else 0)
	case .Native:
		return 3
	case .Too_Large:
		return 4
	case .Allocation:
		return 5
	case .Invalid_UTF8:
		return 6
	}
	return -1
}

// ---- case plumbing ---------------------------------------------------------------

report :: proc(name: string, before: int) {
	fmt.printfln("CASE %s %s", name, "PASS" if ctx.failures == before else "FAIL")
}

// Runs `body` on one private board. Defer order: unbind, global release, pool drain.
// `post` runs after the board is released and the case pool is drained.
run_case :: proc(name: string, body: proc(b: ^NS.Object), post: proc() = nil) {
	ctx.cases += 1
	ctx.current = name
	before := ctx.failures
	{
		NS.scoped_autoreleasepool()
		board := new_board()
		if board == nil {
			expect(false, "no unique board")
		} else {
			ctx.boards += 1
			defer {
				intrinsics.objc_send(nil, board, "releaseGlobally")
				ctx.released += 1
			}
			if !pb.fixture_bind(board) {
				expect(false, "bind failed")
			} else {
				defer pb.fixture_unbind()
				body(board)
			}
		}
	}
	if post != nil {
		post()
	}
	report(name, before)
}

free_read :: proc(data: []u8, a: runtime.Allocator) {
	delete(data, a)
}

// ---- fixtures ----------------------------------------------------------------------

VALUES :: [?]string {
	"日本語のテキスト、こんにちは世界",
	"a\U0001F600b\U0001D11E\U00010000",
	"é and é",
	"line1\r\nline2\nline3\r",
	"x y z",
	"� replacement",
	"\xEF\xBB\xBFbom first",
	"\x00lead\x00mid\x00",
	"a",
}

INVALID :: [?]string {
	"\x80", // isolated continuation
	"\xC0\x80", // overlong NUL
	"\xE3\x81", // truncated three-byte sequence
	"\xED\xA0\x80", // surrogate
	"\xF4\x90\x80\x80", // above U+10FFFF
	"ok\x00\xFF", // invalid byte after NUL
}

// ---- cases --------------------------------------------------------------------------

case_absent :: proc(b: ^NS.Object) {
	types := types_text(b)
	defer delete(types)
	fmt.printfln("NOTE fresh board types=%s change=%d", types, change_count(b))
	d, p, e := pb.read_text(context.allocator)
	expect(e == .None && !p && d == nil, "fresh board: %v %v", e, p)

	native_clear(b)
	d, p, e = pb.read_text(context.allocator)
	expect(e == .None && !p && d == nil, "cleared board: %v %v", e, p)

	expect(native_set(b, OTHER, []u8{'x'}), "seed other type")
	d, p, e = pb.read_text(context.allocator)
	expect(e == .None && !p && d == nil, "only an unrelated type: %v %v", e, p)

	expect(pb.write_text("temp") == .None, "write temp")
	native_clear(b)
	d, p, e = pb.read_text(context.allocator)
	expect(e == .None && !p && d == nil, "after clear: %v %v", e, p)
}

case_empty_and_values :: proc(b: ^NS.Object) {
	expect(pb.write_text("") == .None, "write empty")
	raw, present := native_get(b, PBT)
	expect(present && len(raw) == 0, "empty data must be advertised: present=%v len=%d", present, len(raw))
	delete(raw)
	d, p, e := pb.read_text(context.allocator)
	expect(e == .None && p && d == nil, "present empty: %v %v", e, p)

	for v, i in VALUES {
		expect(pb.write_text(v) == .None, "write value %d", i)
		raw, present = native_get(b, PBT)
		expect(present && string(raw) == v, "native bytes differ for value %d", i)
		delete(raw)
		d, p, e = pb.read_text(context.allocator)
		expect(e == .None && p && string(d) == v, "read differs for value %d (err %v)", i, e)
		free_read(d, context.allocator)

		// Independent seeding by native data, then the package read.
		native_clear(b)
		expect(native_set(b, PBT, transmute([]u8)v), "seed value %d", i)
		d, p, e = pb.read_text(context.allocator)
		expect(e == .None && p && string(d) == v, "native-seeded read differs for value %d", i)
		free_read(d, context.allocator)
	}
}

ORACLE :: [?]string{"こんにちは世界", "a\U0001F600b", "é", "a\x00b", "plain"}

case_oracle_interop :: proc(b: ^NS.Object) {
	t := ns_str(PBT)
	defer ns_release(t)
	for v, i in ORACLE {
		native_clear(b)
		expect(native_set_string(b, v), "setString %d", i)
		d, p, e := pb.read_text(context.allocator)
		expect(e == .None && p && string(d) == v, "NSString-seeded read differs for %d: %v", i, e)
		free_read(d, context.allocator)

		expect(pb.write_text(v) == .None, "write %d", i)
		obj := intrinsics.objc_send(^NS.Object, b, "stringForType:", t)
		expect(obj != nil, "stringForType nil for %d", i)
		if obj != nil {
			out, err := ime.ns_to_utf8(rawptr(obj), context.allocator)
			expect(err == .None && string(out) == v, "oracle differs for %d: %v", i, err)
			delete(out)
		}
	}
}

case_mutation_independence :: proc(b: ^NS.Object) {
	src := "日本語 mutable"
	buf := make([]u8, len(src))
	defer delete(buf)
	copy(buf, src)
	expect(pb.write_text(string(buf)) == .None, "write")
	for i in 0 ..< len(buf) {
		buf[i] = 0xFF
	}
	d, p, e := pb.read_text(context.allocator)
	expect(e == .None && p && string(d) == src, "board must hold its own copy")
	free_read(d, context.allocator)
}

Life :: struct {
	a, b: []u8,
	ok:   bool,
}

life: Life
LIFE_TEXT :: "寿命 😀 lifetime"

life_body :: proc(b: ^NS.Object) {
	expect(pb.write_text(LIFE_TEXT) == .None, "seed")
	{
		NS.scoped_autoreleasepool()
		da, pa, ea := pb.read_text(context.allocator)
		db, pb_, eb := pb.read_text(context.allocator)
		expect(ea == .None && pa && eb == .None && pb_, "two reads")
		life.a, life.b, life.ok = da, db, ea == .None && eb == .None
	}
	if len(life.a) > 0 {
		life.a[0] ~= 0xFF // mutate one copy
	}
	expect(pb.write_text("replaced") == .None, "replace")
}

life_post :: proc() {
	// The board is released and the pool drained: the other copy is still intact.
	expect(life.ok && string(life.b) == LIFE_TEXT, "surviving copy changed")
	expect(len(life.a) == len(LIFE_TEXT) && string(life.a) != LIFE_TEXT, "mutated copy unexpectedly intact")
	free_read(life.a, context.allocator)
	free_read(life.b, context.allocator)
	life = {}
}

case_allocation :: proc(b: ^NS.Object) {
	expect(pb.write_text("日本語") == .None, "seed")
	base := outstanding()
	pa: Probe_Alloc
	a := probe_allocator(&pa, .Fail_First)
	d, p, e := pb.read_text(a)
	expect(e == .Allocation && !p && d == nil, "first allocation failure: %v", e)
	expect(outstanding() == base, "leak after failed allocation")
	d, p, e = pb.read_text(a)
	expect(e == .None && p && string(d) == "日本語", "read after the failure: %v", e)
	delete(d, a)
	expect(outstanding() == base, "leak after success")

	d, p, e = pb.read_text(runtime.Allocator{})
	expect(e == .Allocation && !p && d == nil, "zero allocator: %v", e)
	a = probe_allocator(&pa, .Nil_Block)
	d, p, e = pb.read_text(a)
	expect(e == .Allocation && !p && d == nil, "nil block with no error: %v", e)
	expect(pa.calls == 1, "nil block calls %d", pa.calls)
	// The witness under the probe: the backing request is the short view, and it comes back
	// once with that size.
	check := Size_Check{inner = context.allocator}
	a = probe_allocator(&pa, .Short)
	pa.inner = {procedure = size_check_proc, data = &check} // lifetime: check and pa outlive a, in this proc
	d, p, e = pb.read_text(a)
	expect(e == .Allocation && !p && d == nil, "short block: %v", e)
	expect(pa.calls == 1, "short block calls %d", pa.calls)
	short_size := len("日本語") - 1
	expect(check.allocs == 1 && check.size == short_size, "short block: %d backing requests, the last of %d bytes",
	       check.allocs, check.size)
	expect(check.releases == 1 && check.size_errors == 0 && check.pointer_errors == 0 && check.ptr == nil,
	       "short block: %d sized releases, %d size errors, %d pointer errors, live %v", check.releases,
	       check.size_errors, check.pointer_errors, check.ptr != nil)
	expect(outstanding() == base, "short block leaked: %d bytes", outstanding() - base)

	// Absence and emptiness never consult the allocator, even a missing one.
	a = probe_allocator(&pa, .Fail_First)
	native_clear(b)
	d, p, e = pb.read_text(a)
	expect(e == .None && !p && d == nil && pa.calls == 0, "absent used the allocator")
	d, p, e = pb.read_text(runtime.Allocator{})
	expect(e == .None && !p && d == nil, "absent with zero allocator: %v", e)
	expect(pb.write_text("") == .None, "write empty")
	d, p, e = pb.read_text(a)
	expect(e == .None && p && d == nil && pa.calls == 0, "empty used the allocator")
	d, p, e = pb.read_text(runtime.Allocator{})
	expect(e == .None && p && d == nil, "empty with zero allocator: %v", e)
}

fill :: proc(n: int, c: u8) -> []u8 {
	buf := make([]u8, n)
	for i in 0 ..< n {
		buf[i] = c
	}
	return buf
}

// `kana` three-byte あ followed by `tail` ASCII bytes.
multibyte :: proc(kana, tail: int) -> []u8 {
	buf := make([]u8, kana * 3 + tail)
	for i in 0 ..< kana {
		copy(buf[i * 3:], "あ")
	}
	for i in 0 ..< tail {
		buf[kana * 3 + i] = 'a'
	}
	return buf
}

// Every realisable read through read_from on seeded bytes, with its acquisitions, local frees
// and transfer measured. One row per case; check.py compares them with Bounds.lean.
case_read_balance :: proc(b: ^NS.Object) {
	Seed :: enum {
		Value,
		Absent,
		Empty,
		Invalid,
	}
	Spec :: struct {
		seed:                    Seed,
		mode:                    Alloc_Mode,
		acq, freed, trans, size: int,
	}
	specs := [7]Spec {
		{.Value, .Pass, 1, 0, 1, 5},
		{.Absent, .Pass, 0, 0, 0, 0},
		{.Empty, .Pass, 0, 0, 0, 0},
		{.Value, .Fail_First, 0, 0, 0, 5},
		{.Value, .Nil_Block, 0, 0, 0, 5},
		{.Value, .Short, 1, 1, 0, 5},
		{.Invalid, .Pass, 1, 1, 0, 2},
	}
	bad := [2]u8{0xFF, 0xFE}
	for spec, i in specs {
		switch spec.seed {
		case .Value:
			expect(pb.write_text("hello") == .None, "case %d: seed value", i)
		case .Absent:
			native_clear(b)
		case .Empty:
			expect(pb.write_text("") == .None, "case %d: seed empty", i)
		case .Invalid:
			native_clear(b)
			expect(native_set(b, PBT, bad[:]), "case %d: seed invalid", i)
		}
		check := Size_Check{inner = context.allocator}
		p := Balance_Alloc{inner = context.allocator, mode = spec.mode}
		if spec.mode == .Short {
			p.inner = {procedure = size_check_proc, data = &check} // lifetime: check outlives p, in this iteration
		}
		a := runtime.Allocator{procedure = balance_proc, data = &p} // lifetime: p outlives a, in this iteration
		data, present, err := pb.read_text(a)
		step := read_step(present, err, len(data))
		trans := 0
		if len(data) > 0 && p.count == 1 && p.live[0].ptr == raw_data(data) {
			trans = 1
		}
		freed := p.freed // local frees only: the output is released below
		fmt.printfln("ROW balance case=%d | step=%d acq=%d freed=%d trans=%d", i, step, p.acquired, freed, trans)
		expect(p.acquired == spec.acq && freed == spec.freed && trans == spec.trans,
		       "case %d: acquired %d freed %d transferred %d", i, p.acquired, freed, trans)
		expect(p.requested == spec.size && p.bad == 0, "case %d: requested %d bytes, %d bad frees", i, p.requested, p.bad)
		if trans == 1 {
			expect(string(data) == "hello", "case %d: wrong bytes", i)
			delete(data, a)
			expect(p.freed == freed + 1 && p.bad == 0, "case %d: the output was not released once", i)
		}
		// Reported above; only now release what a faulty reader left behind.
		balance_release_leftovers(&p)
		if spec.mode == .Short {
			expect(err == .Allocation && p.exposed == 4 && freed == 1, "rejected: %v, view %d, freed %d",
			       err, p.exposed, freed)
			size_check_expect(&check, "rejected")
		}
	}
	balance_short_leftover()
}

case_invalid_and_caps :: proc(b: ^NS.Object) {
	// Rejected input never clears: sentinel text, another type, change count and types stay.
	expect(pb.write_text("sentinel") == .None, "seed sentinel")
	expect(native_set(b, OTHER, []u8{'o', 'k'}), "seed other")
	before := snapshot(b)
	defer snap_free(&before)
	for bad, i in INVALID {
		e := pb.write_text(bad)
		expect(e == .Invalid_UTF8, "invalid %d returned %v", i, e)
		after := snapshot(b)
		expect(snap_same(before, after), "invalid %d disturbed the board", i)
		snap_free(&after)
	}

	// Malformed bytes seeded natively are rejected on read without a leak.
	base := outstanding()
	for bad, i in INVALID {
		native_clear(b)
		expect(native_set(b, PBT, transmute([]u8)bad), "seed invalid %d", i)
		d, p, e := pb.read_text(context.allocator)
		expect(e == .Invalid_UTF8 && !p && d == nil, "native invalid %d: %v", i, e)
		expect(outstanding() == base, "invalid read %d leaked", i)
	}

	// Cap in both directions: cap - 1, cap and cap + 1 bytes.
	for delta in -1 ..= 1 {
		n := CAP + delta
		src := fill(n, 'a')
		native_clear(b)
		expect(native_set(b, PBT, []u8{'s'}), "reseed")
		pre := snapshot(b)
		e := pb.write_text(string(src))
		if delta <= 0 {
			expect(e == .None, "write of %d bytes: %v", n, e)
			d, p, re := pb.read_text(context.allocator)
			expect(re == .None && p && len(d) == n && string(d) == string(src), "read-back of %d bytes: %v", n, re)
			free_read(d, context.allocator)
		} else {
			expect(e == .Too_Large, "write of %d bytes: %v", n, e)
			post := snapshot(b)
			expect(snap_same(pre, post), "oversized write disturbed the board")
			snap_free(&post)
		}
		snap_free(&pre)

		// Native bytes of this size read back the same way.
		native_clear(b)
		expect(native_set(b, PBT, src), "seed %d bytes", n)
		pa: Probe_Alloc
		a := probe_allocator(&pa, .Pass)
		d, p, re := pb.read_text(a)
		if delta <= 0 {
			expect(re == .None && p && len(d) == n, "read of %d bytes: %v", n, re)
			delete(d, a)
		} else {
			expect(re == .Too_Large && !p && d == nil, "read of %d bytes: %v", n, re)
			expect(pa.calls == 0, "oversize read allocated")
		}
		delete(src)
	}

	// Multibyte counts at the boundary: 3 * 5592405 = cap - 1 bytes, plus 0, 1 or 2 bytes.
	for tail in 0 ..= 2 {
		src := multibyte(5592405, tail)
		native_clear(b)
		e := pb.write_text(string(src))
		want := pb.Error.None if len(src) <= CAP else pb.Error.Too_Large
		expect(e == want, "multibyte %d bytes: %v", len(src), e)
		if len(src) <= CAP {
			d, p, re := pb.read_text(context.allocator)
			expect(re == .None && p && string(d) == string(src), "multibyte read-back of %d bytes: %v", len(src), re)
			free_read(d, context.allocator)
		}

		// Native-seeded bytes of the same size: exact at the cap, rejected above it
		// before any allocation.
		native_clear(b)
		expect(native_set(b, PBT, src), "seed multibyte %d bytes", len(src))
		pa: Probe_Alloc
		a := probe_allocator(&pa, .Pass)
		d, p, re := pb.read_text(a)
		if len(src) <= CAP {
			expect(re == .None && p && string(d) == string(src), "multibyte native read of %d bytes: %v", len(src), re)
			delete(d, a)
		} else {
			expect(re == .Too_Large && !p && d == nil, "multibyte native read of %d bytes: %v", len(src), re)
			expect(pa.calls == 0, "oversize multibyte read allocated")
		}
		delete(src)
	}
}

// ---- independent ownership evidence ------------------------------------------------
//
// The package owns an NSString, an NSData and one retain per call. This case checks the
// result from outside, with no package internals: the board object's retain count must
// not move, and the process physical footprint must not grow by anything near the data
// that would pile up if one NSData per call leaked or the call's own autorelease pool
// were missing (this case's pool stays open for the whole loop, so only the package's
// own pool can drain per call).

foreign import libsystem "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem {
	getpid :: proc() -> ctypes.int ---
	proc_pid_rusage :: proc(pid, flavor: ctypes.int, buffer: rawptr) -> ctypes.int ---
}

// Darwin SDK sys/resource.h: RUSAGE_INFO_V0 is 0, with ri_phys_footprint in
// bytes at offset 72 in the 96-byte rusage_info_v0.
RUSAGE_INFO_V0 :: 0
Rusage_Info_V0 :: struct {
	prefix:         [72]u8,
	phys_footprint: u64,
	times:          [2]u64,
}

physical_footprint :: proc() -> (bytes: int, ok: bool) {
	usage: Rusage_Info_V0
	// lifetime: usage is owned by this call and the SDK fills it synchronously.
	if proc_pid_rusage(getpid(), RUSAGE_INFO_V0, &usage) != 0 || usage.phys_footprint > u64(max(int)) {
		return 0, false
	}
	return int(usage.phys_footprint), true
}

retain_count :: proc(o: ^NS.Object) -> int {
	return int(intrinsics.objc_send(NS.UInteger, o, "retainCount"))
}

CHURN_ITERATIONS :: 1500
CHURN_BYTES :: 64 * 1024
CHURN_LIMIT :: 32 * 1024 * 1024 // a per-call leak of CHURN_BYTES would add about 96 MiB

case_ownership_churn :: proc(b: ^NS.Object) {
	payload := multibyte(CHURN_BYTES / 3, CHURN_BYTES % 3)
	defer delete(payload)
	src := string(payload)
	expect(len(src) == CHURN_BYTES, "payload size %d", len(src))

	// Warm up so one-time framework allocations are outside the measurement.
	expect(pb.write_text(src) == .None, "warm-up write")
	warm, warm_present, warm_err := pb.read_text(context.allocator)
	expect(warm_err == .None && warm_present && string(warm) == src, "warm-up read: %v", warm_err)
	free_read(warm, context.allocator)

	retain_before := retain_count(b)
	footprint_before, footprint_before_ok := physical_footprint()
	base := outstanding()
	done := 0
	for i in 0 ..< CHURN_ITERATIONS {
		if we := pb.write_text(src); we != .None {
			expect(false, "iteration %d write: %v", i, we)
			break
		}
		got, there, gerr := pb.read_text(context.allocator)
		good := gerr == .None && there && len(got) == CHURN_BYTES
		free_read(got, context.allocator)
		if !good {
			expect(false, "iteration %d read: %v present=%v", i, gerr, there)
			break
		}
		done += 1
	}
	footprint_after, footprint_after_ok := physical_footprint()
	retain_after := retain_count(b)

	expect(footprint_before_ok && footprint_after_ok, "proc_pid_rusage failed")
	growth := footprint_after - footprint_before
	ctx.churn_iterations = done
	ctx.churn_growth = growth
	ctx.churn_retain_delta = retain_after - retain_before
	expect(done == CHURN_ITERATIONS, "only %d of %d iterations ran", done, CHURN_ITERATIONS)
	// The mutation gate matches the legacy prefix for this specific assertion.
	expect(growth < CHURN_LIMIT, "peak RSS grew (legacy witness): physical footprint grew by %d bytes over %d iterations", growth, done)
	expect(retain_after == retain_before, "board retain count moved from %d to %d", retain_before, retain_after)
	expect(outstanding() == base, "allocator balance moved by %d bytes", outstanding() - base)
}

Worker :: struct {
	results: [5]pb.Error,
	big:     string,
}

worker_proc :: proc(w: ^Worker) {
	bad := [?]u8{0xFF}
	w.results[0] = pb.write_text(string(bad[:]))
	w.results[1] = pb.write_text(w.big)
	w.results[2] = pb.write_text("fine")
	w.results[4] = pb.write_png(bad[:])
	_, _, w.results[3] = pb.read_text(runtime.Allocator{})
}

case_thread_rejection :: proc(b: ^NS.Object) {
	big := fill(CAP + 1, 'a')
	defer delete(big)
	w := Worker {
		big = string(big),
	}
	th := thread.create_and_start_with_poly_data(&w, worker_proc)
	expect(th != nil, "worker did not start")
	if th == nil {
		return
	}
	thread.join(th)
	thread.destroy(th)
	for r, i in w.results {
		expect(r == .Wrong_Thread, "worker result %d: %v", i, r)
	}
	expect(pb.fixture_lookups() == 0, "worker reached the board lookup %d times", pb.fixture_lookups())

	// Synthetic thread-query results.
	expect(!pb.fixture_probe_thread(-1), "-1 accepted")
	expect(!pb.fixture_probe_thread(0), "0 accepted")
	expect(pb.fixture_probe_thread(1), "1 rejected")
	expect(!pb.fixture_probe_thread(2), "2 accepted")
	e, cleared := pb.fixture_probe_write(false, u64(CAP) + 1, false, false, false, false)
	expect(e == .Wrong_Thread && !cleared, "thread result precedes every other check")

	// The main thread still reaches the lookup exactly once per call.
	d, p, re := pb.read_text(context.allocator)
	expect(re == .None && !p && d == nil, "main-thread read: %v", re)
	expect(pb.fixture_lookups() == 1, "lookups %d", pb.fixture_lookups())
}

// One measured row of the publication sequence: the error, whether the real clear ran (the
// change count moved) and what the board holds afterwards. Contents: 0 absent, 1 the sentinel,
// 3 the retried value, 9 anything else.
publish_row :: proc(b: ^NS.Object, step: int, value: string, changes: int) -> (err: pb.Error) {
	err = pb.write_text(value)
	cleared := change_count(b) > changes
	data, present := native_get(b, PBT)
	defer delete(data)
	contents := 0
	if present {
		contents = 1 if string(data) == "sentinel" else (3 if string(data) == "after" else 9)
	}
	other, other_present := native_get(b, OTHER)
	delete(other)
	published := present && string(data) == value
	code := 9
	#partial switch err {
	case .None:
		code = 0
	case .Invalid_UTF8:
		code = 2
	case .Native:
		code = 5
	}
	fmt.printfln("ROW publish step=%d | err=%d cleared=%d published=%d contents=%d other=%d", step, code,
	             int(cleared), int(published), contents, int(other_present))
	return
}

case_failed_publication :: proc(b: ^NS.Object) {
	expect(pb.write_text("sentinel") == .None, "seed")
	other_ok := native_set(b, OTHER, []u8{'o'})
	expect(other_ok, "seed other")
	e := publish_row(b, 0, "\xFF", change_count(b))
	expect(e == .Invalid_UTF8, "rejected write: %v", e)
	cc := change_count(b)
	pb.fixture_suppress_next()
	expect(pb.fixture_suppress_armed(), "arm")
	e = publish_row(b, 1, "replacement", cc)
	expect(e == .Native, "suppressed publication: %v", e)
	expect(pb.fixture_suppress_taken() == 1, "suppression consumed %d times", pb.fixture_suppress_taken())
	expect(!pb.fixture_suppress_armed(), "flag survived the step")
	expect(change_count(b) > cc, "the real clear did not happen")
	d, p, re := pb.read_text(context.allocator)
	expect(re == .None && !p && d == nil, "old contents survived a failed publication: %v %v", re, p)
	other_bytes, other_present := native_get(b, OTHER)
	delete(other_bytes)
	expect(!other_present, "clear must remove every type")

	// The same board publishes on the next normal write.
	e = publish_row(b, 2, "after", change_count(b))
	expect(e == .None, "next write: %v", e)
	d, p, re = pb.read_text(context.allocator)
	expect(re == .None && p && string(d) == "after", "next write not published: %v", re)
	free_read(d, context.allocator)
	expect(pb.fixture_suppress_taken() == 1, "unexpected extra suppression")
}

case_classifier_probes :: proc(b: ^NS.Object) {
	// Branches AppKit cannot be made to produce on a real board are covered here through
	// the production classifiers: failed metadata, nil data, nil nonempty bytes, nil type
	// and failed data preparation (the board-less clear gate).
	r := pb.fixture_probe_read(0, false, 5, false, true, 0, true)
	expect(r.err == .Native && !r.present && r.acq == 0, "unavailable metadata")
	r = pb.fixture_probe_read(2, true, 5, false, true, 0, true)
	expect(r.err == .Native && !r.present && r.acq == 0, "advertised nil data")
	r = pb.fixture_probe_read(2, false, 5, true, true, 0, true)
	expect(r.err == .Native && !r.present && r.acq == 0, "nil nonempty bytes")
	r = pb.fixture_probe_read(2, false, 0, true, false, 1, false)
	expect(r.err == .None && r.present && r.acq == 0, "empty needs nothing else")
	r = pb.fixture_probe_read(2, false, 5, false, true, 3, true)
	expect(r.err == .Allocation && r.acq == 1 && r.freed == 1 && r.trans == 0, "short block")
	r = pb.fixture_probe_read(2, false, 5, false, true, 0, false)
	expect(r.err == .Invalid_UTF8 && r.acq == 1 && r.freed == 1 && r.trans == 0, "post-copy invalid")
	r = pb.fixture_probe_read(2, false, 5, false, true, 0, true)
	expect(r.err == .None && r.present && r.acq == 1 && r.freed == 0 && r.trans == 1, "success")
	for t in 0 ..< 3 {
		e, cleared := pb.fixture_probe_write(true, 5, true, t != 0, t != 1, t != 2)
		expect(e == .Native && !cleared, "preparation failure %d", t)
	}
	e, cleared := pb.fixture_probe_write(true, 5, true, true, true, true)
	expect(e == .None && cleared, "all gates open")
	e, cleared = pb.fixture_probe_write(true, 5, false, true, true, true)
	expect(e == .Invalid_UTF8 && !cleared, "invalid input never clears")
}

case_nil_board :: proc() {
	ctx.cases += 1
	ctx.current = "nil_board"
	before := ctx.failures
	pb.fixture_unbind() // no board bound: the lookup answers nil, never a default board
	d, p, e := pb.read_text(context.allocator)
	expect(e == .Native && !p && d == nil, "unbound read: %v", e)
	expect(pb.fixture_lookups() == 1, "read lookups %d", pb.fixture_lookups())
	we := pb.write_text("x")
	expect(we == .Native, "unbound write: %v", we)
	expect(pb.fixture_lookups() == 2, "write lookups %d", pb.fixture_lookups())
	// Rejected input stops before the lookup.
	_ = pb.write_text("\xFF")
	expect(pb.fixture_lookups() == 2, "invalid input reached the lookup")
	pb.fixture_unbind()
	report("nil_board", before)
}

main :: proc() {
	if !pb.fixture_on_main_thread() {
		fmt.eprintln("native fixture: not on the main thread")
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ctx.track = &track

	{
		NS.scoped_autoreleasepool() // outer fixture pool
		run_case("absent", case_absent)
		run_case("ownership_churn", case_ownership_churn)
		run_case("empty_and_values", case_empty_and_values)
		run_case("oracle_interop", case_oracle_interop)
		run_case("png", case_png)
		run_case("mutation_independence", case_mutation_independence)
		run_case("lifetime", life_body, life_post)
		run_case("allocation", case_allocation)
		run_case("read_balance", case_read_balance)
		run_case("invalid_and_caps", case_invalid_and_caps)
		run_case("thread_rejection", case_thread_rejection)
		run_case("failed_publication", case_failed_publication)
		run_case("classifier_probes", case_classifier_probes)
		case_nil_board()
	}

	code := 0
	if ctx.failures > 0 || ctx.boards != ctx.released {
		code = 1
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 || track.current_memory_allocated != 0 {
		fmt.eprintfln(
			"native fixture: %d leaked allocations, %d bad frees, %d bytes outstanding",
			len(track.allocation_map),
			len(track.bad_free_array),
			track.current_memory_allocated,
		)
		code = 3
	}
	fmt.printfln(
		"CHURN iterations=%d bytes=%d growth=%d limit=%d retain_delta=%d",
		ctx.churn_iterations,
		CHURN_BYTES,
		ctx.churn_growth,
		CHURN_LIMIT,
		ctx.churn_retain_delta,
	)
	fmt.printfln(
		"NATIVE cases=%d failures=%d boards=%d released=%d allocations=%d frees=%d outstanding=%d code=%d",
		ctx.cases,
		ctx.failures,
		ctx.boards,
		ctx.released,
		track.total_allocation_count,
		track.total_free_count,
		track.current_memory_allocated,
		code,
	)
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}

case_png :: proc(b: ^NS.Object) {
	// 1x1 RGBA fixture containing NUL and non-UTF-8 bytes.
	original :: "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xd0\xf0\x1f\x00\x06\x00\x02\x7f\x21\x02\x73\x3b\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82"
	expect(pb.write_text("keep") == .None, "seed PNG test")
	before := change_count(b)
	data := make([]u8,len(original))
	defer delete(data)
	copy(data,original)
	expect(pb.write_png(data[:len(data)-1]) == .Invalid_PNG, "truncated PNG")
	expect(change_count(b) == before, "rejected image cleared the board")
	expect(pb.write_png(data) == .None, "write PNG")
	data[0] = 0
	actual,present := native_get(b,"public.png")
	defer delete(actual)
	expect(present && string(actual) == original, "PNG ownership or byte mismatch")
	text,has,err := pb.read_text(context.allocator)
	defer delete(text)
	expect(!has && err == .None, "stale text after PNG publication")
}
