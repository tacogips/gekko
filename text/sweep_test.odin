#+test
package gekko_text

// Unit, equivalence, negative, allocator-failure and executable cursor-advance
// bound tests for the linear caret_stop_units intersection in text/index.odin.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
Sweep_Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

@(private = "file")
sweep_fail_alloc_proc :: proc(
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
	f := (^Sweep_Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Independent rank-based oracle matching the original binary-search algorithm.
@(private = "file")
oracle_rank_caret_stop_units :: proc(
	text: string,
	table: ^Index_Table,
	native: []int,
	allocator: runtime.Allocator,
) -> (
	units: []int,
	err: Error,
) {
	if table == nil {
		return nil, .Bad_Input
	}
	if len(table.units) == 0 || len(native) == 0 {
		return nil, .Inconsistent_Ranges
	}
	count := len(table.units) - 1
	total := table.units[count]
	if native[0] != 0 || native[len(native) - 1] != total {
		return nil, .Inconsistent_Ranges
	}
	allowed, gerr := glue_allowed(text, count, allocator)
	if gerr != .None {
		return nil, gerr
	}
	defer delete(allowed, allocator)

	out, oerr := make([dynamic]int, 0, len(native), allocator)
	if oerr != nil {
		return nil, .Allocation
	}
	defer delete(out)

	prev := -1
	for u in native {
		if u <= prev {
			return nil, .Inconsistent_Ranges
		}
		k, ok := scalar_for_unit(table, u)
		if !ok {
			return nil, .Inconsistent_Ranges
		}
		prev = u
		if allowed[k] {
			_, aerr := append(&out, u)
			if aerr != nil {
				return nil, .Allocation
			}
		}
	}
	result, rerr := make([]int, len(out), allocator)
	if rerr != nil {
		return nil, .Allocation
	}
	copy(result, out[:])
	return result, .None
}

@(private = "file")
expect_units_equal :: proc(t: ^testing.T, label: string, got, want: []int) {
	if !testing.expectf(t, len(got) == len(want), "%s len mismatch: got %v want %v", label, got, want) {
		return
	}
	for i in 0 ..< len(want) {
		testing.expectf(t, got[i] == want[i], "%s[%d]: got %d want %d (got=%v want=%v)", label, i, got[i], want[i], got, want)
	}
}

@(test)
caret_sweep_matches_rank_oracle :: proc(t: ^testing.T) {
	samples := [?]string {
		"",
		"a",
		"abc",
		"a\x00b",
		"a😀b",
		"a😀\u0301b",
		"e\u0301x",
		"か\u3099き\u309Ax",
		"🇯🇵🇺🇸",
		"🇯🇵🇺",
		"👍🏽!",
		"👨\u200D👩\u200D👧x",
		"1\uFE0F\u20E3z",
		"𠮷野",
		"שלום abc",
		"مرحبا abc",
		"\uFFFD",
		"日本語のテキスト表示とカーソル境界計算。",
	}

	// Dense, sparse-even, sparse-endpoints, and deterministic subsets.
	state := u64(0x9E3779B97F4A7C15)
	next_rng :: proc(s: ^u64) -> u64 {
		s^ = s^ * 6364136223846793005 + 1442695040888963407
		return s^ >> 33
	}

	for s in samples {
		tab: Index_Table
		if !testing.expect_value(t, index_table_init(&tab, s), Error.None) {
			continue
		}
		defer index_table_destroy(&tab)

		// 1. Dense (all scalar prefixes).
		got, gerr := caret_stop_units(s, &tab, tab.units, context.allocator)
		want, werr := oracle_rank_caret_stop_units(s, &tab, tab.units, context.allocator)
		testing.expect_value(t, gerr, werr)
		if gerr == .None && werr == .None {
			expect_units_equal(t, s, got, want)
		}
		delete(got)
		delete(want)

		// 2. Endpoints-only sparse native list (when non-empty).
		if len(tab.units) >= 2 {
			endpoints := [2]int{0, tab.units[len(tab.units) - 1]}
			got2, gerr2 := caret_stop_units(s, &tab, endpoints[:], context.allocator)
			want2, werr2 := oracle_rank_caret_stop_units(s, &tab, endpoints[:], context.allocator)
			testing.expect_value(t, gerr2, werr2)
			if gerr2 == .None && werr2 == .None {
				expect_units_equal(t, "endpoints", got2, want2)
			}
			delete(got2)
			delete(want2)
		}

		// 3. Deterministic sparse subsets.
		if len(tab.units) >= 3 {
			for trial in 0 ..< 8 {
				sub := make([dynamic]int, 0, len(tab.units))
				append(&sub, 0)
				for idx in 1 ..< len(tab.units) - 1 {
					if next_rng(&state) % 3 == 0 {
						append(&sub, tab.units[idx])
					}
				}
				append(&sub, tab.units[len(tab.units) - 1])
				got3, gerr3 := caret_stop_units(s, &tab, sub[:], context.allocator)
				want3, werr3 := oracle_rank_caret_stop_units(s, &tab, sub[:], context.allocator)
				testing.expect_value(t, gerr3, werr3)
				if gerr3 == .None && werr3 == .None {
					expect_units_equal(t, fmt.tprintf("subset_%d", trial), got3, want3)
				}
				delete(got3)
				delete(want3)
				delete(sub)
			}
		}
	}

	// Long dense line equivalence check.
	long_s, lerr := strings.repeat("a😀日本e\u0301", 64, context.allocator)
	testing.expect(t, lerr == nil)
	defer delete(long_s)
	tab_long: Index_Table
	testing.expect_value(t, index_table_init(&tab_long, long_s), Error.None)
	defer index_table_destroy(&tab_long)
	got_long, gerr_long := caret_stop_units(long_s, &tab_long, tab_long.units, context.allocator)
	want_long, werr_long := oracle_rank_caret_stop_units(long_s, &tab_long, tab_long.units, context.allocator)
	testing.expect_value(t, gerr_long, werr_long)
	if gerr_long == .None && werr_long == .None {
		expect_units_equal(t, "long_dense", got_long, want_long)
	}
	delete(got_long)
	delete(want_long)
}

@(test)
caret_sweep_invalid_inputs_fail_closed :: proc(t: ^testing.T) {
	// 1. Nil table -> Bad_Input.
	u_nil, e_nil := caret_stop_units("abc", nil, {0, 3}, context.allocator)
	testing.expect_value(t, e_nil, Error.Bad_Input)
	testing.expect(t, u_nil == nil)

	// 2. Empty table.units -> Inconsistent_Ranges.
	empty_tab: Index_Table
	u_etab, e_etab := caret_stop_units("abc", &empty_tab, {0, 3}, context.allocator)
	testing.expect_value(t, e_etab, Error.Inconsistent_Ranges)
	testing.expect(t, u_etab == nil)

	// 3. Invalid native slices on "a😀\u0301b" (units = [0, 1, 3, 4, 5], masked at k=2 -> u=3).
	text_masked := "a😀\u0301b"
	tab: Index_Table
	testing.expect_value(t, index_table_init(&tab, text_masked), Error.None)
	defer index_table_destroy(&tab)

	Bad_Native :: struct {
		name:   string,
		native: []int,
	}
	bad_cases := [?]Bad_Native {
		{"nil_native", nil},
		{"empty_native", {}},
		{"wrong_start_pos", {1, 5}},
		{"wrong_start_neg", {-1, 5}},
		{"wrong_start_min_int", {min(int), 5}},
		{"wrong_end_short", {0, 4}},
		{"wrong_end_over", {0, 6}},
		{"wrong_end_max_int", {0, max(int)}},
		{"surrogate_interior", {0, 2, 5}},
		{"duplicate_zero", {0, 0, 5}},
		{"duplicate_accepted", {0, 1, 1, 5}},
		{"duplicate_masked", {0, 3, 3, 5}},
		{"duplicate_end", {0, 1, 4, 5, 5}},
		{"descending", {0, 4, 3, 5}},
		{"descending_after_masked", {0, 3, 1, 5}},
		{"negative_interior", {0, -1, 5}},
		{"min_int_interior", {0, min(int), 5}},
		{"max_int_interior", {0, max(int), 5}},
		{"min_then_max_interior", {0, min(int), max(int), 5}},
		{"exhaustion_past_total", {0, 6, 5}},
		{"exhaustion_far_past_total", {0, 1000, 5}},
	}

	for c in bad_cases {
		u, err := caret_stop_units(text_masked, &tab, c.native, context.allocator)
		testing.expectf(t, err == .Inconsistent_Ranges, "%s: expected Inconsistent_Ranges, got %v", c.name, err)
		testing.expectf(t, u == nil, "%s: expected nil slice on error", c.name)
	}

	// 4. Masked surrogate interior from Lean vector 5 ("😀\u0301", units = [0, 2, 3], masked at k=1 -> u=2).
	tab_sur: Index_Table
	testing.expect_value(t, index_table_init(&tab_sur, "😀\u0301"), Error.None)
	defer index_table_destroy(&tab_sur)
	u_sur, e_sur := caret_stop_units("😀\u0301", &tab_sur, {0, 1, 3}, context.allocator)
	testing.expect_value(t, e_sur, Error.Inconsistent_Ranges)
	testing.expect(t, u_sur == nil)

	// 5. Empty text invalid native lists.
	tab_empty: Index_Table
	testing.expect_value(t, index_table_init(&tab_empty, ""), Error.None)
	defer index_table_destroy(&tab_empty)
	bad_empty := [?]Bad_Native {
		{"empty_text_empty_native", {}},
		{"empty_text_dup_zero", {0, 0}},
		{"empty_text_wrong_end", {0, 1}},
		{"empty_text_wrong_start", {1}},
		{"empty_text_neg", {-1}},
		{"empty_text_neg_inside", {0, -1, 0}},
	}
	for c in bad_empty {
		u, err := caret_stop_units("", &tab_empty, c.native, context.allocator)
		testing.expectf(t, err == .Inconsistent_Ranges, "%s: expected Inconsistent_Ranges, got %v", c.name, err)
		testing.expectf(t, u == nil, "%s: expected nil slice on error", c.name)
	}
}

@(test)
caret_sweep_allocation_failures :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	s := "a😀\u0301b🇯🇵🇺🇸e\u0301x"
	tab: Index_Table
	testing.expect_value(t, index_table_init(&tab, s, context.allocator), Error.None)
	defer index_table_destroy(&tab)

	want, werr := oracle_rank_caret_stop_units(s, &tab, tab.units, context.allocator)
	testing.expect_value(t, werr, Error.None)
	defer delete(want)

	// Sweep allocation limits 0, 1, 2, ... through success on valid input.
	// Expect failures for glue_allowed (0), out (1), final result copy (2), then success at 3.
	succeeded := false
	fail_count := 0
	for limit in 0 ..< 32 {
		fa := Sweep_Fail_Alloc{backing = talloc, remaining = limit}
		falloc := runtime.Allocator{procedure = sweep_fail_alloc_proc, data = &fa}
		units, err := caret_stop_units(s, &tab, tab.units, falloc)
		if err == .None {
			expect_units_equal(t, "alloc_sweep_success", units, want)
			delete(units, falloc)
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			succeeded = true
			break
		}
		testing.expectf(t, err == .Allocation, "limit=%d: expected Allocation, got %v", limit, err)
		testing.expectf(t, units == nil, "limit=%d: expected nil on Allocation failure", limit)
		testing.expectf(t, len(track.allocation_map) == 0, "limit=%d: leaked %d blocks", limit, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "limit=%d: %d bad frees", limit, len(track.bad_free_array))
		fail_count += 1
	}
	testing.expect(t, succeeded)
	testing.expectf(t, fail_count >= 3, "expected at least 3 failing allocation sites (allowed, out, result), got %d", fail_count)

	// Failure precedence: Allocation propagates even when a later candidate would be invalid.
	bad_native := [3]int{0, 2, tab.units[len(tab.units) - 1]}
	for limit in 0 ..< 2 {
		fa := Sweep_Fail_Alloc{backing = talloc, remaining = limit}
		falloc := runtime.Allocator{procedure = sweep_fail_alloc_proc, data = &fa}
		units, err := caret_stop_units(s, &tab, bad_native[:], falloc)
		testing.expectf(t, err == .Allocation, "precedence limit=%d: expected Allocation, got %v", limit, err)
		testing.expect(t, units == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
	// Once glue_allowed and out succeed (limit=2), the scan rejects the invalid candidate
	// cleanly with Inconsistent_Ranges and zero leaks before final result allocation.
	{
		fa := Sweep_Fail_Alloc{backing = talloc, remaining = 2}
		falloc := runtime.Allocator{procedure = sweep_fail_alloc_proc, data = &fa}
		units, err := caret_stop_units(s, &tab, bad_native[:], falloc)
		testing.expect_value(t, err, Error.Inconsistent_Ranges)
		testing.expect(t, units == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(test)
caret_sweep_advance_bounds :: proc(t: ^testing.T) {
	when SWEEP_COUNT_ADVANCES {
		checked := 0

		// 1. Empty string: 0 advances.
		{
			tab: Index_Table
			testing.expect_value(t, index_table_init(&tab, ""), Error.None)
			defer index_table_destroy(&tab)
			u, err := caret_stop_units("", &tab, {0}, context.allocator)
			testing.expect_value(t, err, Error.None)
			delete(u)
			testing.expect_value(t, sweep_last_advances, 0)
			checked += 1
		}

		// 2. Long dense ASCII + Japanese + emoji: exact n advances (<= len(units)-1).
		{
			long_s, lerr := strings.repeat("a😀日本e\u0301", 64, context.allocator)
			testing.expect(t, lerr == nil)
			defer delete(long_s)
			tab: Index_Table
			testing.expect_value(t, index_table_init(&tab, long_s), Error.None)
			defer index_table_destroy(&tab)

			u_dense, err_dense := caret_stop_units(long_s, &tab, tab.units, context.allocator)
			testing.expect_value(t, err_dense, Error.None)
			delete(u_dense)
			testing.expect_value(t, sweep_last_advances, len(tab.units) - 1)
			testing.expect(t, sweep_last_advances <= len(tab.units) - 1)
			checked += 1

			// 3. Sparse scan (endpoints only) on the same long string: still <= len(units)-1.
			sparse := [2]int{0, tab.units[len(tab.units) - 1]}
			u_sparse, err_sparse := caret_stop_units(long_s, &tab, sparse[:], context.allocator)
			testing.expect_value(t, err_sparse, Error.None)
			delete(u_sparse)
			testing.expect_value(t, sweep_last_advances, len(tab.units) - 1)
			testing.expect(t, sweep_last_advances <= len(tab.units) - 1)
			checked += 1
		}

		// 4. Failing scans on "a😀\u0301b" (len(tab.units) == 5): always <= len(tab.units).
		{
			s := "a😀\u0301b"
			tab: Index_Table
			testing.expect_value(t, index_table_init(&tab, s), Error.None)
			defer index_table_destroy(&tab)

			// Partial sparse success: [0, 4, 5] -> 4 advances.
			u_sp, err_sp := caret_stop_units(s, &tab, {0, 4, 5}, context.allocator)
			testing.expect_value(t, err_sp, Error.None)
			delete(u_sp)
			testing.expect_value(t, sweep_last_advances, 4)
			checked += 1

			// Surrogate interior gap: [0, 2, 5] -> stops at cursor 2 (<= 5).
			u_gap, err_gap := caret_stop_units(s, &tab, {0, 2, 5}, context.allocator)
			testing.expect_value(t, err_gap, Error.Inconsistent_Ranges)
			testing.expect(t, u_gap == nil)
			testing.expect_value(t, sweep_last_advances, 2)
			testing.expect(t, sweep_last_advances <= len(tab.units))
			checked += 1

			// Exhaustion: [0, 6, 5] -> reaches cursor 5 == len(tab.units).
			u_exh, err_exh := caret_stop_units(s, &tab, {0, 6, 5}, context.allocator)
			testing.expect_value(t, err_exh, Error.Inconsistent_Ranges)
			testing.expect(t, u_exh == nil)
			testing.expect_value(t, sweep_last_advances, len(tab.units))
			testing.expect(t, sweep_last_advances <= len(tab.units))
			checked += 1

			// Extreme max(int): exhausts at len(tab.units).
			u_max, err_max := caret_stop_units(s, &tab, {0, max(int), 5}, context.allocator)
			testing.expect_value(t, err_max, Error.Inconsistent_Ranges)
			testing.expect(t, u_max == nil)
			testing.expect_value(t, sweep_last_advances, len(tab.units))
			checked += 1

			// Duplicate masked: [0, 3, 3, 5] -> 2 advances, then rejects on duplicate.
			u_dup, err_dup := caret_stop_units(s, &tab, {0, 3, 3, 5}, context.allocator)
			testing.expect_value(t, err_dup, Error.Inconsistent_Ranges)
			testing.expect(t, u_dup == nil)
			testing.expect_value(t, sweep_last_advances, 2)
			testing.expect(t, sweep_last_advances <= len(tab.units))
			checked += 1

			// Negative interior: [0, -1, 5] -> 0 advances.
			u_neg, err_neg := caret_stop_units(s, &tab, {0, -1, 5}, context.allocator)
			testing.expect_value(t, err_neg, Error.Inconsistent_Ranges)
			testing.expect(t, u_neg == nil)
			testing.expect_value(t, sweep_last_advances, 0)
			checked += 1

			// Header rejection: nil table -> 0 advances.
			u_hdr, err_hdr := caret_stop_units(s, nil, {0, 5}, context.allocator)
			testing.expect_value(t, err_hdr, Error.Bad_Input)
			testing.expect(t, u_hdr == nil)
			testing.expect_value(t, sweep_last_advances, 0)
			checked += 1
		}

		fmt.printfln("SWEEP_ADVANCE_COUNTERS_OK checked=%d", checked)
	}
}
