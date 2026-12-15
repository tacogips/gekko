package main

// Differential vector runner for the production readback helpers in gputest/readback.odin.
// It computes the exact rows that gputest/Readback.lean prints, from the very helpers the
// native call sites use, so Lean, Odin and the independent Python generator can be compared.
//
//   vectors --keys KEYS                   print one ROW per key to stdout (KEYS: "limit<TAB>w<TAB>h" lines)
//   vectors --expect FILE [--keys KEYS]   compare FILE (ROW lines) with the production rows
//
// Exit codes: 0 match, 2 decoded mismatch, 3 decode rejection (malformed rows, duplicate or
// missing keys, extra fields), 1 execution failure. A mismatch names the key, the field, the
// expected value and the actual value.
//
// Columns: ROW limit w h axis_ok decision row stride staged packed last_staged last_packed
//          staged_fit_exact staged_fit_short packed_fit_exact packed_fit_short

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import gt "../"

COLUMNS :: [?]string {
	"limit", "w", "h", "axis_ok", "decision", "row", "stride", "staged", "packed", "last_staged", "last_packed",
	"staged_fit_exact", "staged_fit_short", "packed_fit_exact", "packed_fit_short",
}

Row :: struct {
	cells: [15]string, // decimal text or the decision name; owned by the row allocator
}

Key :: struct {
	limit, w, h: int,
}

b2i :: proc(b: bool) -> int {
	return 1 if b else 0
}

// Cells of the production row for one key. Absent fields are -1.
production_cells :: proc(k: Key, a: ^[15]string, allocator := context.allocator) {
	plan := gt.plan_readback(k.w, k.h, k.limit)
	decision := [gt.Readback_Decision]string {
		.Invalid = "invalid",
		.Add     = "add",
		.Height  = "height",
		.Ok      = "ok",
	}
	has_row := plan.decision == .Height || plan.decision == .Ok
	is_ok := plan.decision == .Ok
	opt :: proc(present: bool, v: int, allocator: mem.Allocator) -> string {
		return fmt.aprintf("%d", v if present else -1, allocator = allocator)
	}
	a[0] = fmt.aprintf("%d", k.limit, allocator = allocator)
	a[1] = fmt.aprintf("%d", k.w, allocator = allocator)
	a[2] = fmt.aprintf("%d", k.h, allocator = allocator)
	a[3] = fmt.aprintf("%d", b2i(gt.axis_ok(k.w, k.h)), allocator = allocator)
	a[4] = strings.clone(decision[plan.decision], allocator)
	a[5] = opt(has_row, plan.row, allocator)
	a[6] = opt(has_row, plan.stride, allocator)
	a[7] = opt(is_ok, plan.staged, allocator)
	a[8] = opt(is_ok, plan.packed, allocator)
	a[9] = opt(is_ok, gt.last_pixel_offset(k.w, k.h, plan.stride), allocator)
	a[10] = opt(is_ok, gt.last_pixel_offset(k.w, k.h, plan.row), allocator)
	a[11] = opt(is_ok, b2i(gt.capacity_fits(plan.staged, plan.staged)), allocator)
	a[12] = opt(is_ok, b2i(gt.capacity_fits(plan.staged - 1, plan.staged)), allocator)
	a[13] = opt(is_ok, b2i(gt.capacity_fits(plan.packed, plan.packed)), allocator)
	a[14] = opt(is_ok, b2i(gt.capacity_fits(plan.packed - 1, plan.packed)), allocator)
}

free_cells :: proc(a: ^[15]string) {
	for s in a {delete(s)}
}

// Strict decimal: optional single '-', no '+', no leading zeros, no spaces.
parse_dec :: proc(s: string) -> (v: int, ok: bool) {
	if len(s) == 0 || s == "-" {return 0, false}
	digits := s[1:] if s[0] == '-' else s
	if len(digits) == 0 || (len(digits) > 1 && digits[0] == '0') {return 0, false}
	for c in digits {
		if c < '0' || c > '9' {return 0, false}
	}
	if s == "-0" {return 0, false}
	n, parsed := strconv.parse_i64_of_base(s, 10)
	return int(n), parsed
}

// Reads a KEYS file: "limit<TAB>w<TAB>h" per line; a ROW line is also accepted (its first
// three cells), so the Lean output can be used directly as the key list.
read_keys :: proc(path: string) -> (keys: [dynamic]Key, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return nil, false
	}
	defer delete(data)
	seen := make(map[Key]bool)
	defer delete(seen)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 {continue}
		cells, _ := strings.split(line, "\t", context.temp_allocator)
		if len(cells) > 0 && cells[0] == "ROW" {cells = cells[1:]}
		if len(cells) < 3 {
			fmt.eprintfln("ITF decode error: key row needs limit, w and h: %q", line)
			delete(keys)
			return nil, false
		}
		limit, o1 := parse_dec(cells[0])
		w, o2 := parse_dec(cells[1])
		h, o3 := parse_dec(cells[2])
		if !o1 || !o2 || !o3 {
			fmt.eprintfln("key decode error: %q", line)
			delete(keys)
			return nil, false
		}
		k := Key{limit, w, h}
		if k in seen {
			fmt.eprintfln("duplicate key (%d,%d,%d)", limit, w, h)
			delete(keys)
			return nil, false
		}
		seen[k] = true
		append(&keys, k)
	}
	free_all(context.temp_allocator)
	return keys, true
}

print_rows :: proc(keys: []Key) {
	for k in keys {
		cells: [15]string
		production_cells(k, &cells)
		line := strings.join(cells[:], "\t")
		fmt.printfln("ROW\t%s", line)
		delete(line)
		free_cells(&cells)
	}
}

// Decodes strict expected rows. Any malformed row is a decode rejection.
Expected :: struct {
	key:   Key,
	cells: [15]string, // borrowed slices of `text`
}

decode_expected :: proc(text: string, rows: ^[dynamic]Expected) -> bool {
	seen := make(map[Key]bool)
	defer delete(seen)
	t := text
	for line in strings.split_lines_iterator(&t) {
		if len(line) == 0 {continue}
		cells := strings.split(line, "\t", context.temp_allocator)
		if len(cells) != 16 || cells[0] != "ROW" {
			fmt.eprintfln("ITF decode error: expected ROW with 15 cells, got %d cells: %q", len(cells), line)
			return false
		}
		e: Expected
		for i in 0 ..< 15 {e.cells[i] = cells[i + 1]}
		limit, o1 := parse_dec(e.cells[0])
		w, o2 := parse_dec(e.cells[1])
		h, o3 := parse_dec(e.cells[2])
		if !o1 || !o2 || !o3 {
			fmt.eprintfln("ITF decode error: bad key in %q", line)
			return false
		}
		for i in 3 ..< 15 {
			if i == 4 {
				switch e.cells[4] {
				case "invalid", "add", "height", "ok":
				case:
					fmt.eprintfln("ITF decode error: bad decision %q", e.cells[4])
					return false
				}
			} else if _, ok := parse_dec(e.cells[i]); !ok {
				fmt.eprintfln("ITF decode error: bad numeric cell %d in %q", i, line)
				return false
			}
		}
		e.key = Key{limit, w, h}
		if e.key in seen {
			fmt.eprintfln("ITF decode error: duplicate key (%d,%d,%d)", limit, w, h)
			return false
		}
		seen[e.key] = true
		append(rows, e)
	}
	return true
}

run_expect :: proc(path: string, keys_path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 1
	}
	defer delete(data)
	rows: [dynamic]Expected
	defer delete(rows)
	if !decode_expected(string(data), &rows) {
		free_all(context.temp_allocator)
		return 3
	}
	if len(rows) == 0 {
		fmt.eprintln("ITF decode error: no rows")
		return 3
	}
	if keys_path != "" {
		keys, ok := read_keys(keys_path)
		if !ok {return 3}
		defer delete(keys)
		want := make(map[Key]bool)
		defer delete(want)
		for k in keys {want[k] = true}
		have := make(map[Key]bool)
		defer delete(have)
		for r in rows {have[r.key] = true}
		for k in keys {
			if k not_in have {
				fmt.eprintfln("ITF decode error: missing key (%d,%d,%d)", k.limit, k.w, k.h)
				return 3
			}
		}
		for r in rows {
			if r.key not_in want {
				fmt.eprintfln("ITF decode error: extra key (%d,%d,%d)", r.key.limit, r.key.w, r.key.h)
				return 3
			}
		}
	}
	names := COLUMNS
	mismatches := 0
	for r in rows {
		cells: [15]string
		production_cells(r.key, &cells)
		for i in 3 ..< 15 {
			if cells[i] != r.cells[i] {
				fmt.eprintfln(
					"MISMATCH key=(%d,%d,%d) field=%s expected=%s actual=%s",
					r.key.limit, r.key.w, r.key.h, names[i], r.cells[i], cells[i],
				)
				mismatches += 1
			}
		}
		free_cells(&cells)
	}
	free_all(context.temp_allocator)
	if mismatches > 0 {return 2}
	fmt.printfln("MATCH %d rows", len(rows))
	return 0
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	args := os.args
	keys_path, expect_path: string
	i := 1
	for i < len(args) {
		switch args[i] {
		case "--keys":
			if i + 1 >= len(args) {os.exit(1)}
			keys_path = args[i + 1]
			i += 2
		case "--expect":
			if i + 1 >= len(args) {os.exit(1)}
			expect_path = args[i + 1]
			i += 2
		case:
			fmt.eprintfln("unknown argument %q", args[i])
			os.exit(1)
		}
	}

	code := 1
	switch {
	case expect_path != "":
		code = run_expect(expect_path, keys_path)
	case keys_path != "":
		keys, ok := read_keys(keys_path)
		if ok {
			print_rows(keys[:])
			code = 0
		} else {
			code = 3
		}
		delete(keys)
	case:
		fmt.eprintfln("usage: %s --keys KEYS | --expect FILE [--keys KEYS]", args[0])
		code = 1
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 1
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
