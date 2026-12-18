#+build darwin
package main

// Production replay runner for text/positions/positions.qnt.
//
// Dispatches only the input fields (`op`, `eventId`, `fault`) from each ITF state
// through the public `gekko_text` collector operations (`position_collector_init`,
// `position_collector_push`, `position_collector_slot`, `position_collector_finish`)
// and compares every model observable (`op`, `eventId`, `fault`, `history`,
// `poisoned`, `slots`, `done`, `error`, `calls`, `output`) after init and every
// transition, including post-finish reset (`all { done, init }`).
//
// Build/run:
//   RAVEN_RUNNER=text/positions/replay .raven/raven quint test text/positions/positions.qnt safe 100 60 12345
// Direct:
//   odin build text/positions/replay -vet -out:.raven/positions-replay && .raven/positions-replay TRACE...
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import CF "core:sys/darwin/CoreFoundation"
import q "../../../vendor/raven/quint-odin"
import text "../.."

PARENT_BASE :: 5
PARENT_SPAN :: 5
EVENT_COUNT :: 8

Event_Spec :: struct {
	parent:  CF.Index,
	leading: bool,
	offset:  f64,
}

EVENTS := [EVENT_COUNT]Event_Spec {
	0 = {parent = 6, leading = true, offset = 10.0},
	1 = {parent = 5, leading = false, offset = 10.0},
	2 = {parent = 8, leading = true, offset = 30.0},
	3 = {parent = 7, leading = false, offset = 20.0},
	4 = {parent = 6, leading = true, offset = 11.0},
	5 = {parent = 9, leading = true, offset = 40.0},
	6 = {parent = 6, leading = false, offset = 12.0},
	7 = {parent = 10, leading = true, offset = 50.0},
}

Action :: struct {
	op:       string,
	event_id: i64,
	fault:    bool,
}

Expected :: struct {
	op:       string,
	event_id: i64,
	fault:    bool,
	history:  []i64,
	poisoned: bool,
	slots:    []i64,
	done:     bool,
	error:    bool,
	calls:    []i64,
	output:   []i64,
}

Sut :: struct {
	initialized:  bool,
	units:        [2]int,
	stops:        [2]text.Stop,
	collector:    text.Position_Collector,
	op:           string,
	event_id:     i64,
	fault:        bool,
	history:      [dynamic]i64,
	done:         bool,
	error_flag:   bool,
	calls:        [dynamic]i64,
	output:       [dynamic]i64,
	frozen_slots: [4]i64,
}

decode_int_list :: proc(row: q.Record, field: string, a: mem.Allocator) -> ([]i64, q.Decode_Error) {
	v, rerr := q.require_field(row, field)
	if rerr != nil {
		return nil, rerr
	}
	list, lerr := q.expect_list(v)
	if lerr != nil {
		return nil, q.in_field(lerr, field)
	}
	out, aerr := q.alloc_slice(i64, len(list), a)
	if aerr != nil {
		return nil, aerr
	}
	for elem, i in list {
		n, nerr := q.expect_int(elem, i64)
		if nerr != nil {
			return nil, q.in_field(q.in_index(nerr, i), field)
		}
		out[i] = n
	}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	_ = a
	v_op := q.require_field(row, "op") or_return
	act.op = q.expect_string(v_op) or_return

	v_eid := q.require_field(row, "eventId") or_return
	act.event_id = q.expect_int(v_eid, i64) or_return

	v_flt := q.require_field(row, "fault") or_return
	act.fault = q.expect_bool(v_flt) or_return
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (exp: Expected, err: q.Decode_Error) {
	v_op := q.require_field(row, "op") or_return
	exp.op = q.expect_string(v_op) or_return

	v_eid := q.require_field(row, "eventId") or_return
	exp.event_id = q.expect_int(v_eid, i64) or_return

	v_flt := q.require_field(row, "fault") or_return
	exp.fault = q.expect_bool(v_flt) or_return

	exp.history = decode_int_list(row, "history", a) or_return

	v_pois := q.require_field(row, "poisoned") or_return
	exp.poisoned = q.expect_bool(v_pois) or_return

	exp.slots = decode_int_list(row, "slots", a) or_return

	v_done := q.require_field(row, "done") or_return
	exp.done = q.expect_bool(v_done) or_return

	v_err := q.require_field(row, "error") or_return
	exp.error = q.expect_bool(v_err) or_return

	exp.calls = decode_int_list(row, "calls", a) or_return
	exp.output = decode_int_list(row, "output", a) or_return
	return exp, nil
}

read_slot_code :: proc(c: ^text.Position_Collector, idx: int, leading: bool) -> (i64, bool) {
	st, off, ok := text.position_collector_slot(c, idx, leading)
	if !ok {
		return 0, false
	}
	switch st {
	case .Absent:
		return -1, true
	case .Duplicate:
		return -2, true
	case .Single:
		return i64(math.round(off)), true
	}
	return 0, false
}

snapshot_slots :: proc(c: ^text.Position_Collector) -> ([4]i64, bool) {
	out: [4]i64
	ok0, ok1, ok2, ok3: bool
	out[0], ok0 = read_slot_code(c, 0, true)
	out[1], ok1 = read_slot_code(c, 0, false)
	out[2], ok2 = read_slot_code(c, 1, true)
	out[3], ok3 = read_slot_code(c, 1, false)
	return out, ok0 && ok1 && ok2 && ok3
}

fixture_lookup :: proc(ctx: rawptr, parent_index: CF.Index) -> (f64, f64, bool) {
	s := (^Sut)(ctx)
	append(&s.calls, i64(parent_index))
	switch parent_index {
	case 6:
		return 10.0, 10.0, true
	case 8:
		if s.fault {
			return f64(0h7FF8000000000000), 30.0, true
		}
		return 20.0, 30.0, true
	}
	return 0, 0, false
}

reset_collector :: proc(s: ^Sut) -> bool {
	if !s.initialized {
		s.units = [2]int{1, 3}
		s.history = make([dynamic]i64, 0, 8)
		s.calls = make([dynamic]i64, 0, 2)
		s.output = make([dynamic]i64, 0, 8)
		s.initialized = true
	}
	if err := text.position_collector_init(&s.collector, PARENT_BASE, PARENT_SPAN, s.units[:], s.stops[:]); err != .None {
		return false
	}
	clear(&s.history)
	clear(&s.calls)
	clear(&s.output)
	s.op = "init"
	s.event_id = -1
	s.fault = false
	s.done = false
	s.error_flag = false
	s.frozen_slots = {-1, -1, -1, -1}
	return true
}

apply_init :: proc(s: ^Sut, act: Action) -> bool {
	if act.op != "init" || act.event_id != -1 || act.fault {
		return false
	}
	return reset_collector(s)
}

apply_step :: proc(s: ^Sut, act: Action) -> bool {
	if !s.initialized {
		return false
	}
	switch act.op {
	case "init":
		// Reset is only enabled in positions.qnt when done == true.
		if !s.done || act.event_id != -1 || act.fault {
			return false
		}
		return reset_collector(s)

	case "push":
		if s.done || act.fault || act.event_id < 0 || act.event_id >= EVENT_COUNT {
			return false
		}
		ev := EVENTS[act.event_id]
		text.position_collector_push(&s.collector, ev.parent, ev.leading, ev.offset)
		s.op = "push"
		s.event_id = act.event_id
		s.fault = false
		append(&s.history, act.event_id)
		s.done = false
		s.error_flag = false
		clear(&s.calls)
		clear(&s.output)
		return true

	case "finish":
		if s.done || act.event_id != -1 {
			return false
		}
		snap, ok := snapshot_slots(&s.collector)
		if !ok {
			return false
		}
		s.frozen_slots = snap
		s.op = "finish"
		s.event_id = -1
		s.fault = act.fault
		s.done = true
		clear(&s.calls)
		clear(&s.output)

		err := text.position_collector_finish(&s.collector, s, fixture_lookup)
		if err != .None {
			s.error_flag = true
			return true
		}
		s.error_flag = false
		for st in s.stops {
			append(&s.output, i64(st.utf16_offset))
			append(&s.output, i64(math.round(st.primary)))
			append(&s.output, i64(math.round(st.secondary)))
			append(&s.output, i64(1 if st.has_secondary else 0))
		}
		return true
	}
	return false
}

compare_state :: proc(s: ^Sut, exp: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	cur_slots: [4]i64
	if s.done {
		cur_slots = s.frozen_slots
	} else {
		ok_snap: bool
		cur_slots, ok_snap = snapshot_slots(&s.collector)
		if !ok_snap {
			append(diffs, q.Field_Diff{"slots", fmt.tprintf("%v", exp.slots), "unreadable"})
			return false
		}
	}

	ok := true
	ok = q.check_field(diffs, "op", exp.op, s.op) && ok
	ok = q.check_field(diffs, "eventId", exp.event_id, s.event_id) && ok
	ok = q.check_field(diffs, "fault", exp.fault, s.fault) && ok
	ok = q.check_list(diffs, "history", exp.history, s.history[:]) && ok
	ok = q.check_field(diffs, "poisoned", exp.poisoned, s.collector.poisoned) && ok
	ok = q.check_list(diffs, "slots", exp.slots, cur_slots[:]) && ok
	ok = q.check_field(diffs, "done", exp.done, s.done) && ok
	ok = q.check_field(diffs, "error", exp.error, s.error_flag) && ok
	ok = q.check_list(diffs, "calls", exp.calls, s.calls[:]) && ok
	ok = q.check_list(diffs, "output", exp.output, s.output[:]) && ok
	return ok
}

action_name :: proc(act: Action) -> string {
	return act.op
}

cleanup_sut :: proc(s: ^Sut) {
	if s.initialized {
		delete(s.history)
		delete(s.calls)
		delete(s.output)
		s.initialized = false
	}
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	driver := q.Driver(Sut, Expected, Action) {
		name            = "positions",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare_state,
		action_name     = action_name,
		cleanup         = cleanup_sut,
	}
	suite := q.Suite(Sut, Expected, Action) {
		driver = driver,
		traces = os.args[1:],
	}
	res := q.run_suite(suite, os.args[0])

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		for bf in track.bad_free_array {
			fmt.eprintfln("  bad free %p at %v", bf.memory, bf.location)
		}
		os.exit(3)
	}
	if res.failed > 0 {
		os.exit(1)
	}
	fmt.println("Replayed", res.passed, "traces")
}
