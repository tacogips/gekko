#+feature dynamic-literals
package main

// Typed-ITF replay for window/fixture/scale.qnt. Drives the REAL
// production policy transition (window/fixture/policy) from the `act`
// record alone and compares before, every Quint field of s, status and
// effect at initialization and every step. Expected state is never
// copied into the implementation state.
//
// Build/run via the Raven runner:
//   RAVEN_RUNNER=window/fixture/replay .raven/raven quint test \
//     window/fixture/scale.qnt safe 100 60 12345
// Directed: --directed   Negative: --negative
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import pol "../policy"

Sut :: struct {
	st:     pol.State,
	before: pol.State,
	status: pol.Status,
	effect: pol.Effect,
}

// Quint-visible subset of pol.State (orig_scale/width/height/tuple are
// replay constants: orig 1, points 3 by 2).
LState :: struct {
	phase:      i64,
	target:     i64,
	base_rev:   u64,
	last_rev:   u64,
	last_scale: i64,
	floor_seq:  u32,
	changed:    bool,
	left:       i64,
	moved:      bool,
	cause:      pol.Cause,
}

Expected :: struct {
	s:      LState,
	before: LState,
	status: pol.Status,
	effect: pol.Effect,
}

to_lstate :: proc(s: pol.State) -> LState {
	return LState {
		phase = i64(s.phase), target = s.target, base_rev = s.base_rev,
		last_rev = s.last_rev, last_scale = s.last_scale, floor_seq = s.floor_seq,
		changed = s.changed, left = s.left, moved = s.moved, cause = s.cause,
	}
}

// ---- decoding (exact fields and ranges, fail closed) --------------------------

range_fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{q.Error_Kind.Type_Mismatch, detail, 0}
}

get_int :: proc(r: q.Record, name: string, lo, hi: i64) -> (i64, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if x < lo || x > hi {
		return 0, range_fault(name)
	}
	return x, nil
}

get_bool :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	x, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return x, nil
}

get_string :: proc(r: q.Record, name: string) -> (string, q.Decode_Error) {
	x, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return x, nil
}

decode_lstate :: proc(v: q.Value) -> (LState, q.Decode_Error) {
	r, e := q.expect_record(v)
	if e != nil {
		return {}, e
	}
	names := []string{"phase", "target", "baseRev", "lastRev", "lastScale", "floorSeq", "changed", "left", "moved", "cause"}
	if e2 := q.require_exact_fields(r, names); e2 != nil {
		return {}, e2
	}
	out: LState
	x, e3 := get_int(r, "phase", 0, 5)
	if e3 != nil {return {}, e3}
	out.phase = x
	x, e3 = get_int(r, "target", 1, 2)
	if e3 != nil {return {}, e3}
	out.target = x
	x, e3 = get_int(r, "baseRev", 1, 1_000_000_000)
	if e3 != nil {return {}, e3}
	out.base_rev = u64(x)
	x, e3 = get_int(r, "lastRev", 1, 1_000_000_000)
	if e3 != nil {return {}, e3}
	out.last_rev = u64(x)
	x, e3 = get_int(r, "lastScale", 0, 3)
	if e3 != nil {return {}, e3}
	out.last_scale = x
	x, e3 = get_int(r, "floorSeq", 1, 1_000_000_000)
	if e3 != nil {return {}, e3}
	out.floor_seq = u32(x)
	xb, e4 := get_bool(r, "changed")
	if e4 != nil {return {}, e4}
	out.changed = xb
	x, e3 = get_int(r, "left", 0, 3)
	if e3 != nil {return {}, e3}
	out.left = x
	xb, e4 = get_bool(r, "moved")
	if e4 != nil {return {}, e4}
	out.moved = xb
	xs, e5 := get_string(r, "cause")
	if e5 != nil {return {}, e5}
	c, cok := pol.parse_cause(xs)
	if !cok {
		return {}, range_fault("cause")
	}
	out.cause = c
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (pol.Act, q.Decode_Error) {
	if e := q.require_exact_fields(row, {"act", "s", "before", "status", "effect"}); e != nil {
		return {}, e
	}
	av := q.field_value(row, "act")
	r, e := q.expect_record(av)
	if e != nil {
		return {}, q.in_field(e, "act")
	}
	names := []string{"op", "want", "available", "applied", "backing", "px", "py", "rev", "seq", "shown", "coherent", "original"}
	if e2 := q.require_exact_fields(r, names); e2 != nil {
		return {}, q.in_field(e2, "act")
	}
	out: pol.Act
	xs, e3 := get_string(r, "op")
	if e3 != nil {return {}, e3}
	op, ok := pol.parse_op(xs)
	if !ok {
		return {}, range_fault("op")
	}
	out.op = op
	x, e4 := get_int(r, "want", 0, 3)
	if e4 != nil {return {}, e4}
	out.want = x
	xb, e5 := get_bool(r, "available")
	if e5 != nil {return {}, e5}
	out.available = xb
	xb, e5 = get_bool(r, "applied")
	if e5 != nil {return {}, e5}
	out.applied = xb
	x, e4 = get_int(r, "backing", 0, 3)
	if e4 != nil {return {}, e4}
	out.backing = x
	x, e4 = get_int(r, "px", 0, 1000)
	if e4 != nil {return {}, e4}
	out.px = x
	x, e4 = get_int(r, "py", 0, 1000)
	if e4 != nil {return {}, e4}
	out.py = x
	x, e4 = get_int(r, "rev", 1, 1_000_000_000)
	if e4 != nil {return {}, e4}
	out.rev = u64(x)
	x, e4 = get_int(r, "seq", 1, 1_000_000_000)
	if e4 != nil {return {}, e4}
	out.seq = u32(x)
	xb, e5 = get_bool(r, "shown")
	if e5 != nil {return {}, e5}
	out.shown = xb
	xb, e5 = get_bool(r, "coherent")
	if e5 != nil {return {}, e5}
	out.coherent = xb
	xb, e5 = get_bool(r, "original")
	if e5 != nil {return {}, e5}
	out.original = xb
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (Expected, q.Decode_Error) {
	out: Expected
	s, e := decode_lstate(q.field_value(row, "s"))
	if e != nil {return {}, q.in_field(e, "s")}
	out.s = s
	b, e2 := decode_lstate(q.field_value(row, "before"))
	if e2 != nil {return {}, q.in_field(e2, "before")}
	out.before = b
	// Status/effect live at row top level; decode through a record view.
	st_raw, e3 := q.expect_string(q.field_value(row, "status"))
	if e3 != nil {return {}, e3}
	st, ok := pol.parse_status(st_raw)
	if !ok {
		return {}, range_fault("status")
	}
	out.status = st
	fx, e4 := q.expect_int(q.field_value(row, "effect"), i64)
	if e4 != nil {return {}, e4}
	if fx < 0 || fx > 5 {
		return {}, range_fault("effect")
	}
	out.effect = pol.Effect(fx)
	return out, nil
}

// ---- driver ---------------------------------------------------------------------

apply_init :: proc(s: ^Sut, a: pol.Act) -> bool {
	if a.op != .Init {
		return false
	}
	s.st = pol.zero_state()
	s.before = pol.zero_state()
	s.status = .Idle
	s.effect = .None
	return true
}

apply_step :: proc(s: ^Sut, a: pol.Act) -> bool {
	s.before = s.st
	r := pol.transition(s.st, a)
	s.st = r.state
	s.status = r.status
	s.effect = r.effect
	return true
}

compare_lstate :: proc(diffs: ^[dynamic]q.Field_Diff, prefix: string, exp: LState, act: pol.State) -> bool {
	got := to_lstate(act)
	ok := true
	ok = q.check_field(diffs, fmt.tprintf("%s.phase", prefix), exp.phase, got.phase) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.target", prefix), exp.target, got.target) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.baseRev", prefix), exp.base_rev, got.base_rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.lastRev", prefix), exp.last_rev, got.last_rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.lastScale", prefix), exp.last_scale, got.last_scale) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.floorSeq", prefix), exp.floor_seq, got.floor_seq) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.changed", prefix), exp.changed, got.changed) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.left", prefix), exp.left, got.left) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.moved", prefix), exp.moved, got.moved) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.cause", prefix), exp.cause, got.cause) && ok
	return ok
}

compare :: proc(s: ^Sut, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	ok = compare_lstate(diffs, "s", expected.s, s.st) && ok
	ok = compare_lstate(diffs, "before", expected.before, s.before) && ok
	ok = q.check_field(diffs, "status", expected.status, s.status) && ok
	ok = q.check_field(diffs, "effect", expected.effect, s.effect) && ok
	return ok
}

action_name :: proc(a: pol.Act) -> string {
	return pol.op_name(a.op)
}

make_driver :: proc() -> q.Driver(Sut, Expected, pol.Act) {
	return q.Driver(Sut, Expected, pol.Act) {
		name = "scale",
		decode_action = decode_action,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = action_name,
	}
}

// ---- directed runs (expectations transcribed from scale.qnt) ---------------------

seed_act :: proc(op: pol.Op) -> pol.Act {
	return pol.Act {
		op = op, want = 2, available = true, applied = true,
		backing = 2, px = 6, py = 4, rev = 2, seq = 2,
		shown = true, coherent = true, original = false,
	}
}

home_act :: proc() -> pol.Act {
	a := seed_act(.Sample)
	a.backing = 1
	a.px = 3
	a.py = 2
	a.original = true
	a.rev = 3
	a.seq = 3
	return a
}

directed :: proc() -> int {
	ok := true
	chk :: proc(cond: bool, what: string, ok_: ^bool) {
		if !cond {
			fmt.eprintfln("directed check failed: %s", what)
			ok_^ = false
		}
	}
	// roundTripTest
	{
		r := pol.transition(pol.zero_state(), seed_act(.Begin))
		chk(r.status == .Pending, "begin pending", &ok)
		r = pol.transition(r.state, seed_act(.Sample))
		chk(r.status == .Ready && r.state.phase == .Held, "ready", &ok)
		r = pol.transition(r.state, pol.Act{op = .Finish})
		chk(r.effect == .Restore_Redraw, "finish effect 3", &ok)
		r = pol.transition(r.state, home_act())
		chk(r.status == .Restored && r.state.cause == .Complete, "restored complete", &ok)
	}
	// unavailableTest
	{
		a := seed_act(.Begin)
		a.available = false
		r := pol.transition(pol.zero_state(), a)
		chk(r.state.cause == .Unavailable && r.effect == .Redraw, "unavailable", &ok)
		r = pol.transition(r.state, home_act())
		chk(r.status == .Restored && r.state.cause == .Unavailable, "unavailable restored", &ok)
	}
	// staleTest
	{
		r := pol.transition(pol.zero_state(), seed_act(.Begin))
		a := seed_act(.Sample)
		a.rev = 1
		r = pol.transition(r.state, a)
		chk(r.status == .Retry, "stale retry", &ok)
		r = pol.transition(r.state, seed_act(.Sample))
		r = pol.transition(r.state, seed_act(.Sample))
		chk(r.state.cause == .Timeout, "stale timeout", &ok)
		h := home_act()
		h.original = false
		r = pol.transition(r.state, h)
		chk(r.status == .Retry, "stale restore retry", &ok)
		r = pol.transition(r.state, pol.Act{op = .Timeout})
		chk(r.status == .Restore_Failed, "stale restore_failed", &ok)
	}
	// partialTest
	{
		a := seed_act(.Begin)
		a.applied = false
		r := pol.transition(pol.zero_state(), a)
		chk(r.effect == .Restore_Redraw && r.state.cause == .Setup, "partial setup", &ok)
		r = pol.transition(r.state, pol.Act{op = .Close})
		chk(r.status == .Closed && r.effect == .Undo_Release, "partial closed", &ok)
	}
	// conflictingRevisionTest
	{
		r := pol.transition(pol.zero_state(), seed_act(.Begin))
		h := home_act()
		h.rev = 2
		h.seq = 2
		r = pol.transition(r.state, h)
		chk(r.status == .Retry, "conflict saw 1x at rev 2", &ok)
		s2 := seed_act(.Sample)
		s2.seq = 3
		r = pol.transition(r.state, s2)
		chk(r.status == .Retry, "conflict rev 2 tuple mismatch", &ok)
		s3 := seed_act(.Sample)
		s3.seq = 4
		s3.rev = 3
		r = pol.transition(r.state, s3)
		chk(r.status == .Ready, "conflict ready at rev 3", &ok)
	}
	// sameScaleTest
	{
		a := seed_act(.Begin)
		a.want = 1
		r := pol.transition(pol.zero_state(), a)
		chk(r.effect == .Redraw && !r.state.moved, "same scale redraw", &ok)
		h := home_act()
		h.rev = 1
		h.seq = 2
		r = pol.transition(r.state, h)
		chk(r.status == .Ready, "same scale ready", &ok)
		r = pol.transition(r.state, pol.Act{op = .Cancel})
		chk(r.state.cause == .Cancel, "same scale cancel", &ok)
		r = pol.transition(r.state, h)
		chk(r.status == .Retry, "same scale stale seq", &ok)
		h.seq = 3
		r = pol.transition(r.state, h)
		chk(r.status == .Restored && r.state.cause == .Cancel, "same scale restored", &ok)
	}
	if !ok {
		return 1
	}
	fmt.println("directed: conflictingRevisionTest partialTest roundTripTest sameScaleTest staleTest unavailableTest ok")
	return 0
}

// ---- negative test ----------------------------------------------------------------

negative :: proc() -> int {
	// A record missing `px` must fail decoding closed.
	row := q.Record {
		q.Record_Field{name = "act", value = q.Record {
			q.Record_Field{name = "op", value = string("begin")},
			q.Record_Field{name = "want", value = q.Big_Int("2")},
			q.Record_Field{name = "available", value = true},
			q.Record_Field{name = "applied", value = true},
			q.Record_Field{name = "backing", value = q.Big_Int("2")},
			q.Record_Field{name = "py", value = q.Big_Int("4")},
			q.Record_Field{name = "rev", value = q.Big_Int("2")},
			q.Record_Field{name = "seq", value = q.Big_Int("2")},
			q.Record_Field{name = "shown", value = true},
			q.Record_Field{name = "coherent", value = true},
			q.Record_Field{name = "original", value = false},
		}},
		q.Record_Field{name = "s", value = q.Record{}},
		q.Record_Field{name = "before", value = q.Record{}},
		q.Record_Field{name = "status", value = string("pending")},
		q.Record_Field{name = "effect", value = q.Big_Int("2")},
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	if _, err := decode_action(row, mem.dynamic_arena_allocator(&arena)); err == nil {
		fmt.eprintln("negative test: act record missing px was accepted")
		return 1
	}
	// Comparator must reject a mutated status and accept the true row.
	s: Sut
	if !apply_init(&s, pol.Act{op = .Init}) {
		return 1
	}
	if !apply_step(&s, seed_act(.Begin)) {
		return 1
	}
	exp := Expected{s = to_lstate(s.st), before = to_lstate(s.before), status = s.status, effect = s.effect}
	diffs := make([dynamic]q.Field_Diff, context.temp_allocator)
	if !compare(&s, exp, &diffs) || len(diffs) > 0 {
		fmt.eprintln("negative test: correct expected row was rejected")
		return 1
	}
	exp.status = .Ready // the true status after begin is .Pending
	diffs2 := make([dynamic]q.Field_Diff, context.temp_allocator)
	if compare(&s, exp, &diffs2) || len(diffs2) == 0 {
		fmt.eprintln("negative test: mutated status was not detected")
		return 1
	}
	fmt.println("negative test: missing field rejected and mutated status detected")
	return 0
}

// ---- driver entry -------------------------------------------------------------------

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE... | --directed | --negative", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code: int
	if os.args[1] == "--directed" {
		code = directed()
	} else if os.args[1] == "--negative" {
		code = negative()
	} else {
		driver := make_driver()
		passed := 0
		for path in os.args[1:] {
			f: q.Failure
			if q.replay_file(driver, path, &f) {
				passed += 1
			} else {
				q.print_failure(f, os.args[0])
				q.destroy_failure(&f)
				fmt.eprintln("FAILED trace", path)
				code = 1
				break
			}
			free_all(context.temp_allocator)
		}
		if code == 0 {
			fmt.println("Replayed", passed, "traces")
		}
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
