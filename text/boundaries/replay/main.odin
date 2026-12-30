#+build darwin
#+feature dynamic-literals
package main

// Production replay runner for text/boundaries/boundary.qnt.
//
// Dispatches only `op`, `arg` and `failAlloc` from each ITF state, calls the real
// `gekko_text.caret_boundaries` procedure under a dedicated tracking + fault-injecting
// allocator, and compares every model field (including the full `units` list and live
// block count) after init and every transition.
//
// Build/run:
//   RAVEN_RUNNER=text/boundaries/replay bin/raven quint test text/boundaries/boundary.qnt safe 100 60 12345
// Direct:
//   odin build text/boundaries/replay -vet -out:"$(bin/raven home)/boundaries-replay" && "$(bin/raven home)/boundaries-replay" TRACE...
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import text "../.."

FIXTURE_COUNT :: 9

Fault_Alloc :: struct {
	backing: runtime.Allocator,
	inject:  bool,
}

fault_alloc_proc :: proc(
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
	f := (^Fault_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.inject {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Sut :: struct {
	fixtures:   ^[FIXTURE_COUNT]string,
	track:      mem.Tracking_Allocator,
	fault:      Fault_Alloc,
	sut_alloc:  runtime.Allocator,
	ready:      bool,
	op:         string,
	arg:        i64,
	fail_alloc: bool,
	owner:      int,
	units:      []int,
	has_units:  bool,
	err:        text.Error,
	calls:      int,
	frees:      int,
	successes:  int,
}

error_name :: proc(e: text.Error) -> string {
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

sut_init_allocators :: proc(s: ^Sut, backing: runtime.Allocator, fixtures: ^[FIXTURE_COUNT]string) {
	s^ = {}
	s.fixtures = fixtures
	mem.tracking_allocator_init(&s.track, backing)
	s.fault = Fault_Alloc {
		backing = mem.tracking_allocator(&s.track),
		inject  = false,
	}
	s.sut_alloc = runtime.Allocator {
		procedure = fault_alloc_proc,
		data      = &s.fault,
	}
	s.owner = -1
}

release_owned :: proc(s: ^Sut) {
	s.fault.inject = false
	if s.has_units {
		delete(s.units, s.sut_alloc)
		s.units = nil
		s.has_units = false
		s.frees += 1
	}
}

sut_cleanup :: proc(s: ^Sut) -> bool {
	s.fault.inject = false
	if s.has_units {
		delete(s.units, s.sut_alloc)
		s.units = nil
		s.has_units = false
	}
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

read_action_inputs :: proc(row: q.Row) -> (arg: i64, fail_alloc: bool, ok: bool) {
	a, a_ok := q.integer(row["arg"])
	if !a_ok {
		fmt.eprintln("  malformed input arg")
		return 0, false, false
	}
	fa, fa_ok := row["failAlloc"].(bool)
	if !fa_ok {
		fmt.eprintln("  malformed input failAlloc")
		return 0, false, false
	}
	return a, fa, true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	arg, fa, ok := read_action_inputs(row)
	if !ok || arg != -1 || fa {
		fmt.eprintfln("  init expects arg=-1 failAlloc=false, got arg=%d failAlloc=%v", arg, fa)
		return false
	}
	s.fault.inject = false
	if s.has_units {
		delete(s.units, s.sut_alloc)
		s.units = nil
		s.has_units = false
	}
	s.ready = true
	s.op = "init"
	s.arg = -1
	s.fail_alloc = false
	s.owner = -1
	s.err = .None
	s.calls = 0
	s.frees = 0
	s.successes = 0
	return true
}

act_load :: proc(s: ^Sut, row: q.Row) -> bool {
	if !s.ready {
		fmt.eprintln("  load before init")
		return false
	}
	arg, fa, ok := read_action_inputs(row)
	if !ok || arg < 0 || arg >= FIXTURE_COUNT {
		fmt.eprintfln("  load arg %d outside 0..<%d", arg, FIXTURE_COUNT)
		return false
	}
	s.op = "load"
	s.arg = arg
	s.fail_alloc = fa

	release_owned(s)

	s.fault.inject = fa
	units, err := text.caret_boundaries(s.fixtures[arg], s.sut_alloc)
	s.fault.inject = false

	s.calls += 1
	s.err = err
	if err == .None {
		if units == nil || len(units) == 0 {
			fmt.eprintln("  caret_boundaries returned nil or empty slice on .None")
			if units != nil {
				delete(units, s.sut_alloc)
			}
			return false
		}
		s.units = units
		s.has_units = true
		s.owner = int(arg)
		s.successes += 1
	} else {
		if units != nil {
			fmt.eprintfln("  caret_boundaries returned non-nil slice on error %v", err)
			delete(units, s.sut_alloc)
			return false
		}
		s.units = nil
		s.has_units = false
		s.owner = -1
	}
	return true
}

act_read :: proc(s: ^Sut, row: q.Row) -> bool {
	if !s.ready {
		fmt.eprintln("  read before init")
		return false
	}
	arg, fa, ok := read_action_inputs(row)
	if !ok || arg != -1 || fa {
		fmt.eprintfln("  read expects arg=-1 failAlloc=false, got arg=%d failAlloc=%v", arg, fa)
		return false
	}
	if !s.has_units || s.units == nil || len(s.units) == 0 {
		fmt.eprintln("  read without a live result")
		return false
	}
	// Inspect every retained offset to ensure the slice stays readable and valid.
	if s.units[0] != 0 {
		fmt.eprintfln("  read observed non-zero first offset %d", s.units[0])
		return false
	}
	for i in 1 ..< len(s.units) {
		if s.units[i] <= s.units[i - 1] {
			fmt.eprintfln("  read observed non-increasing offsets at %d: %d <= %d", i, s.units[i], s.units[i - 1])
			return false
		}
	}
	s.op = "read"
	s.arg = -1
	s.fail_alloc = false
	return true
}

act_clear :: proc(s: ^Sut, row: q.Row) -> bool {
	if !s.ready {
		fmt.eprintln("  clear before init")
		return false
	}
	arg, fa, ok := read_action_inputs(row)
	if !ok || arg != -1 || fa {
		fmt.eprintfln("  clear expects arg=-1 failAlloc=false, got arg=%d failAlloc=%v", arg, fa)
		return false
	}
	release_owned(s)
	s.op = "clear"
	s.arg = -1
	s.fail_alloc = false
	s.owner = -1
	s.err = .None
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

compare_bool :: proc(ok: ^bool, row: q.Row, name: string, actual: bool) {
	expected, is_bool := row[name].(bool)
	if !is_bool {
		fmt.eprintfln("  field %s: malformed expectation %v", name, row[name])
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %v, actual %v", name, expected, actual)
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
	compare_bool(&ok, row, "failAlloc", s.fail_alloc)
	compare_int(&ok, row, "owner", i64(s.owner))
	compare_units(&ok, row, s.units if s.has_units else nil)
	compare_str(&ok, row, "error", error_name(s.err))
	compare_int(&ok, row, "live", i64(len(s.track.allocation_map)))
	compare_int(&ok, row, "calls", i64(s.calls))
	compare_int(&ok, row, "frees", i64(s.frees))
	compare_int(&ok, row, "successes", i64(s.successes))
	return ok
}

replay_all :: proc(model: q.Model(Sut), backing: runtime.Allocator, fixtures: ^[FIXTURE_COUNT]string) -> int {
	for path in os.args[1:] {
		s: Sut
		sut_init_allocators(&s, backing, fixtures)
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

	// Construct fixture storage outside the SUT tracking allocator.
	oversize_buf, oerr := make([]u8, text.MAX_TEXT_BYTES + 1, base_alloc)
	if oerr != nil {
		fmt.eprintln("failed to allocate oversize fixture:", oerr)
		os.exit(3)
	}
	for &b in oversize_buf {
		b = 'a'
	}
	invalid_ff := [1]u8{0xFF}
	fixtures := [FIXTURE_COUNT]string {
		0 = "",
		1 = "abc",
		2 = "a😀b",
		3 = "e\u0301x",
		4 = string(invalid_ff[:]),
		5 = "\n",
		6 = "a\x00b",
		7 = "🇯🇵",
		8 = string(oversize_buf),
	}

	harness_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&harness_track, base_alloc)
	context.allocator = mem.tracking_allocator(&harness_track)

	model := q.Model(Sut) {
		selector = "op",
		actions  = {
			"init"  = act_init,
			"load"  = act_load,
			"read"  = act_read,
			"clear" = act_clear,
		},
		matches  = matches,
	}
	code := replay_all(model, base_alloc, &fixtures)
	delete(model.actions)

	if len(harness_track.allocation_map) > 0 || len(harness_track.bad_free_array) > 0 {
		fmt.eprintfln("harness memory error: %d leaked allocations, %d bad frees", len(harness_track.allocation_map), len(harness_track.bad_free_array))
		for _, entry in harness_track.allocation_map {
			fmt.eprintfln("  harness leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&harness_track)
	delete(oversize_buf, base_alloc)
	os.exit(code)
}
