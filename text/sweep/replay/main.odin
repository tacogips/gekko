#+feature dynamic-literals
package main

// Production Quint replay driver for text/sweep/sweep.qnt.
//
// Dispatches only `op` and fixture `arg` from each ITF state, executes the shared
// production header check (`caret_sweep_check_header`) and single-comparison cursor
// step (`caret_sweep_compare`) from symlinked `text/index.odin` via `sut`, cross-checks
// every terminal ("done" / "failed") result against the full production `caret_stop_units`
// in the same symlinked `text/index.odin`, and compares all 7 Quint state fields
// (`op`, `arg`, `phase`, `pos`, `cursor`, `units`, `error`) after init and every
// transition with tracked zero-leak cleanup.
//
// Run via Raven:
//   RAVEN_RUNNER=text/sweep/replay .raven/raven quint test text/sweep/sweep.qnt safe 100 60 12345
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sut "sut"

FIXTURE_COUNT :: 13

Fixture_Kind :: enum u8 {
	Normal,
	Nil_Table,
	Empty_Table,
}

Fixture :: struct {
	text:   string,
	native: []int,
	kind:   Fixture_Kind,
}

TEXT_MASKED :: "a😀\u0301b"

N0 := [1]int{0}
N1 := [5]int{0, 1, 3, 4, 5}
N2 := [3]int{0, 4, 5}
N3 := [3]int{0, 2, 5}
N4 := [4]int{0, 1, 1, 5}
N5 := [4]int{0, 4, 3, 5}
N6 := [3]int{0, -1, 5}
N7 := [3]int{0, 6, 5}
N9 := [2]int{1, 5}
N10 := [2]int{0, 4}
N11 := [2]int{0, 5}

FIXTURES := [FIXTURE_COUNT]Fixture {
	0  = {text = "", native = N0[:], kind = .Normal},
	1  = {text = TEXT_MASKED, native = N1[:], kind = .Normal},
	2  = {text = TEXT_MASKED, native = N2[:], kind = .Normal},
	3  = {text = TEXT_MASKED, native = N3[:], kind = .Normal},
	4  = {text = TEXT_MASKED, native = N4[:], kind = .Normal},
	5  = {text = TEXT_MASKED, native = N5[:], kind = .Normal},
	6  = {text = TEXT_MASKED, native = N6[:], kind = .Normal},
	7  = {text = TEXT_MASKED, native = N7[:], kind = .Normal},
	8  = {text = TEXT_MASKED, native = nil, kind = .Normal},
	9  = {text = TEXT_MASKED, native = N9[:], kind = .Normal},
	10 = {text = TEXT_MASKED, native = N10[:], kind = .Normal},
	11 = {text = TEXT_MASKED, native = N11[:], kind = .Nil_Table},
	12 = {text = TEXT_MASKED, native = N11[:], kind = .Empty_Table},
}

Sut :: struct {
	track:       mem.Tracking_Allocator,
	sut_alloc:   runtime.Allocator,
	ready:       bool,
	op:          string,
	arg:         i64,
	phase:       string,
	pos:         int,
	cursor:      int,
	prev:        int,
	err:         sut.Error,
	has_table:   bool,
	table:       sut.Index_Table,
	allowed:     []bool,
	units:       [dynamic]int,
	has_units:   bool,
}

error_name_sut :: proc(e: sut.Error) -> string {
	switch e {
	case .None:
		return "None"
	case .Invalid_UTF8:
		return "Invalid_UTF8"
	case .Hard_Break:
		return "Hard_Break"
	case .Bad_Size:
		return "Bad_Size"
	case .Bad_Input:
		return "Bad_Input"
	case .Too_Large:
		return "Too_Large"
	case .Allocation:
		return "Allocation"
	case .Native:
		return "Native"
	case .Inconsistent_Ranges:
		return "Inconsistent_Ranges"
	case .Stale_Scale:
		return "Stale_Scale"
	case .Not_Ready:
		return "Not_Ready"
	case .Metal:
		return "Metal"
	}
	return "Unknown"
}

sut_init :: proc(s: ^Sut, backing: runtime.Allocator) {
	s^ = {}
	mem.tracking_allocator_init(&s.track, backing)
	s.sut_alloc = mem.tracking_allocator(&s.track)
	s.arg = -1
	s.phase = "idle"
	s.prev = -1
}

release_session :: proc(s: ^Sut) {
	if s.has_units {
		delete(s.units)
		s.units = nil
		s.has_units = false
	}
	if s.allowed != nil {
		delete(s.allowed, s.sut_alloc)
		s.allowed = nil
	}
	if s.has_table {
		sut.index_table_destroy(&s.table)
		s.has_table = false
	}
	s.table = {}
}

sut_cleanup :: proc(s: ^Sut) -> bool {
	release_session(s)
	leaks := len(s.track.allocation_map)
	bad_frees := len(s.track.bad_free_array)
	if leaks > 0 || bad_frees > 0 {
		fmt.eprintfln("SUT memory error: %d leaked allocations, %d bad frees", leaks, bad_frees)
		for _, entry in s.track.allocation_map {
			fmt.eprintfln("  sut leak %d bytes at %v", entry.size, entry.location)
		}
		for bf in s.track.bad_free_array {
			fmt.eprintfln("  sut bad free %p at %v", bf.memory, bf.location)
		}
	}
	mem.tracking_allocator_destroy(&s.track)
	return leaks == 0 && bad_frees == 0
}

// Cross-checks a terminal replay state ("done" or "failed") against the full
// production `caret_stop_units` call on the same fixture.
cross_check_production :: proc(s: ^Sut, id: int) -> bool {
	f := FIXTURES[id]
	prod_table: sut.Index_Table
	tab_ptr: ^sut.Index_Table
	switch f.kind {
	case .Normal:
		if terr := sut.index_table_init(&prod_table, f.text, s.sut_alloc); terr != .None {
			fmt.eprintfln("  production cross-check index_table_init(%d) failed: %v", id, terr)
			return false
		}
		tab_ptr = &prod_table
	case .Nil_Table:
		tab_ptr = nil
	case .Empty_Table:
		tab_ptr = &prod_table
	}
	defer if f.kind == .Normal {
		sut.index_table_destroy(&prod_table)
	}

	got, gerr := sut.caret_stop_units(f.text, tab_ptr, f.native, s.sut_alloc)
	defer if got != nil {
		delete(got, s.sut_alloc)
	}

	if gerr != s.err {
		fmt.eprintfln("  production cross-check(%d): error mismatch step=%v prod=%v", id, s.err, gerr)
		return false
	}
	if gerr != .None {
		if got != nil {
			fmt.eprintfln("  production cross-check(%d): non-nil units on error %v", id, gerr)
			return false
		}
		return true
	}
	if len(got) != len(s.units) {
		fmt.eprintfln("  production cross-check(%d): len mismatch step=%d prod=%d", id, len(s.units), len(got))
		return false
	}
	for i in 0 ..< len(got) {
		if got[i] != s.units[i] {
			fmt.eprintfln("  production cross-check(%d): unit[%d] mismatch step=%d prod=%d", id, i, s.units[i], got[i])
			return false
		}
	}
	return true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	arg, ok := q.integer(row["arg"])
	if !ok || arg != -1 {
		fmt.eprintfln("  init expects arg=-1, got %v", row["arg"])
		return false
	}
	release_session(s)
	s.ready = true
	s.op = "init"
	s.arg = -1
	s.phase = "idle"
	s.pos = 0
	s.cursor = 0
	s.prev = -1
	s.err = .None
	return true
}

act_load :: proc(s: ^Sut, row: q.Row) -> bool {
	if !s.ready {
		fmt.eprintln("  load before init")
		return false
	}
	if s.phase == "scan" {
		fmt.eprintln("  load while scan is still active")
		return false
	}
	arg, ok := q.integer(row["arg"])
	if !ok || arg < 0 || arg >= FIXTURE_COUNT {
		fmt.eprintfln("  load arg %d outside 0..<%d", arg, FIXTURE_COUNT)
		return false
	}
	release_session(s)
	if len(s.track.allocation_map) != 0 {
		fmt.eprintfln("  leaked %d allocations before load(%d)", len(s.track.allocation_map), arg)
		return false
	}

	id := int(arg)
	f := FIXTURES[id]
	s.op = "load"
	s.arg = arg
	s.pos = 0
	s.cursor = 0
	s.prev = -1

	tab_ptr: ^sut.Index_Table
	switch f.kind {
	case .Normal:
		if terr := sut.index_table_init(&s.table, f.text, s.sut_alloc); terr != .None {
			fmt.eprintfln("  sut index_table_init(%d) failed: %v", id, terr)
			return false
		}
		s.has_table = true
		tab_ptr = &s.table
	case .Nil_Table:
		tab_ptr = nil
	case .Empty_Table:
		s.table = {}
		tab_ptr = &s.table
	}

	count, herr := sut.check_header(tab_ptr, f.native)
	if herr != .None {
		s.phase = "failed"
		s.err = herr
		return cross_check_production(s, id)
	}

	allowed, gerr := sut.glue_allowed(f.text, count, s.sut_alloc)
	if gerr != .None {
		fmt.eprintfln("  sut glue_allowed(%d) failed: %v", id, gerr)
		return false
	}
	s.allowed = allowed

	units, uerr := make([dynamic]int, 0, len(f.native), s.sut_alloc)
	if uerr != nil {
		fmt.eprintfln("  sut units buffer alloc(%d) failed: %v", id, uerr)
		return false
	}
	s.units = units
	s.has_units = true
	s.phase = "scan"
	s.err = .None
	return true
}

act_tick :: proc(s: ^Sut, row: q.Row) -> bool {
	_ = row
	if !s.ready || s.phase != "scan" {
		fmt.eprintfln("  tick in invalid phase %q", s.phase)
		return false
	}
	id := int(s.arg)
	if id < 0 || id >= FIXTURE_COUNT {
		fmt.eprintfln("  tick with invalid active fixture %d", id)
		return false
	}
	f := FIXTURES[id]
	if s.pos < 0 || s.pos >= len(f.native) {
		fmt.eprintfln("  tick pos %d out of range 0..<%d", s.pos, len(f.native))
		return false
	}
	u := f.native[s.pos]
	s.op = "tick"

	switch sut.compare_step(s.table.units, s.cursor, s.prev, u) {
	case .Advance:
		s.cursor += 1
		s.err = .None
	case .Hit:
		s.prev = u
		if s.allowed[s.cursor] {
			_, aerr := append(&s.units, u)
			if aerr != nil {
				fmt.eprintfln("  tick append failed: %v", aerr)
				return false
			}
		}
		s.pos += 1
		s.err = .None
		if s.pos == len(f.native) {
			s.phase = "done"
			return cross_check_production(s, id)
		}
	case .Reject:
		clear(&s.units)
		s.phase = "failed"
		s.err = .Inconsistent_Ranges
		return cross_check_production(s, id)
	}
	return true
}

compare_int :: proc(ok: ^bool, row: q.Row, name: string, actual: i64) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  field %s: malformed expectation %v", name, row[name])
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

compare_str :: proc(ok: ^bool, row: q.Row, name: string, actual: string) {
	expected, is_str := row[name].(string)
	if !is_str {
		fmt.eprintfln("  field %s: malformed expectation %v", name, row[name])
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %q, actual %q", name, expected, actual)
		ok^ = false
	}
}

compare_units :: proc(ok: ^bool, row: q.Row, actual: []int) {
	arr, is_arr := row["units"].(json.Array)
	if !is_arr {
		fmt.eprintfln("  field units: malformed expectation %v", row["units"])
		ok^ = false
		return
	}
	if len(arr) != len(actual) {
		fmt.eprintfln("  field units: expected len %d (%v), actual len %d (%v)", len(arr), arr, len(actual), actual)
		ok^ = false
		return
	}
	for elem, i in arr {
		exp, decoded := q.integer(elem)
		if !decoded {
			fmt.eprintfln("  field units[%d]: malformed expectation %v", i, elem)
			ok^ = false
			return
		}
		if exp != i64(actual[i]) {
			fmt.eprintfln("  field units: mismatch at index %d: expected %d, actual %d (actual=%v)", i, exp, actual[i], actual)
			ok^ = false
			return
		}
	}
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	if len(s.track.bad_free_array) > 0 {
		fmt.eprintfln("  bad free detected during step (%d bad frees)", len(s.track.bad_free_array))
		return false
	}
	ok := true
	compare_str(&ok, row, "op", s.op)
	compare_int(&ok, row, "arg", s.arg)
	compare_str(&ok, row, "phase", s.phase)
	compare_int(&ok, row, "pos", i64(s.pos))
	compare_int(&ok, row, "cursor", i64(s.cursor))
	compare_units(&ok, row, s.units[:] if s.has_units else nil)
	compare_str(&ok, row, "error", error_name_sut(s.err))
	return ok
}

replay_all :: proc(model: q.Model(Sut), backing: runtime.Allocator) -> int {
	for path in os.args[1:] {
		s: Sut
		sut_init(&s, backing)
		ok := q.replay(model, &s, path)
		clean := sut_cleanup(&s)
		free_all(context.temp_allocator)
		if !clean {
			fmt.eprintln("MEMORY ERROR in trace", path)
			return 3
		}
		if !ok {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
	}
	fmt.println("Replayed", len(os.args) - 1, "traces")
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE...", os.args[0])
		os.exit(2)
	}

	base_alloc := context.allocator
	harness_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&harness_track, base_alloc)
	context.allocator = mem.tracking_allocator(&harness_track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init" = act_init,
			"load" = act_load,
			"tick" = act_tick,
		},
		matches  = matches,
	}
	code := replay_all(model, base_alloc)
	delete(model.actions)

	if len(harness_track.allocation_map) > 0 || len(harness_track.bad_free_array) > 0 {
		fmt.eprintfln("harness memory error: %d leaked allocations, %d bad frees", len(harness_track.allocation_map), len(harness_track.bad_free_array))
		for _, entry in harness_track.allocation_map {
			fmt.eprintfln("  harness leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&harness_track)
	os.exit(code)
}
