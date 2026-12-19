#+build darwin
package main

// Independent regression harness for the linear caret stop intersection
// (text/sweep/design.md), written separately from text/sweep_test.odin and
// text/sweep/consumer/main.odin.
//
// Independence contract: this program never calls scalar_for_unit,
// glue_allowed, rank_in, or any test oracle from the package under test.
// Every expected stop list below is a hard-coded value derived by hand from
// scalar UTF-16 widths (1 for BMP, 2 for supplementary) and the glue rules
// stated in text/index.odin (no stop before an extender, none after a ZWJ,
// none inside an even regional-indicator pair; both endpoints always
// allowed) for the direct caret_stop_units cases, and from the composed
// clusters named in text/boundaries/design.md for the public
// caret_boundaries cases. The two long-line cases use closed-form expected
// sequences (all offsets; every second offset) computed in this file.
//
// Sections run in a fixed order so that each semantic mutant in
// text/sweep/check.py fails at a single named case:
//   1. direct valid (dense_decomposed is the first glue-masked case)
//   2. public caret_boundaries
//   3. invalid inputs (wrong_end_short is first; duplicate_zero is the
//      first duplicate case, after only header-rejected cases)
//   4. allocation-failure sweep + precedence on the direct path
//   5. ownership (result independence from native input and later calls)
//   6. long dense/sparse lines with closed-form expectations
//
// Emits exactly once, only after all checks and cleanup succeed:
//   INDEPENDENT_OK cases=N leaks=0 bad_frees=0
// Exit codes: 0 ok, 1 assertion failure, 3 memory error observed on a
// passing-path cleanup check.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import text "../.."

g_cases: int
g_track: ^mem.Tracking_Allocator

Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

fail_alloc_proc :: proc(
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
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

die :: proc(code: int, format: string, args: ..any) {
	fmt.eprintf(format, ..args)
	fmt.eprint("\n")
	os.exit(code)
}

check_mem_baseline :: proc(track: ^mem.Tracking_Allocator, baseline: int, label: string) {
	if len(track.allocation_map) != baseline || len(track.bad_free_array) != 0 {
		die(3, "IND_MEM_ERR case=%s leaks=%d baseline=%d bad_frees=%d", label, len(track.allocation_map), baseline, len(track.bad_free_array))
	}
}

// Calls caret_stop_units on a fresh table for `s` with hand-supplied
// `native` and compares against the hand-derived `want` list.
expect_direct :: proc(alloc: runtime.Allocator, name: string, s: string, native: []int, want: []int) {
	tab: text.Index_Table
	if err := text.index_table_init(&tab, s, alloc); err != .None {
		die(1, "IND_SETUP_ERR case=%s err=%v", name, err)
	}
	got, gerr := text.caret_stop_units(s, &tab, native, alloc)
	text.index_table_destroy(&tab)
	if gerr != .None {
		check_mem_baseline(g_track, 0, name)
		fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
		die(1, "IND_UNEXPECTED_ERR case=%s err=%v", name, gerr)
	}
	if len(got) != len(want) {
		got_len := len(got)
		delete(got, alloc)
		check_mem_baseline(g_track, 0, name)
		fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
		fmt.eprintfln("IND_MISMATCH_LEN case=%s got=%d want=%d", name, got_len, len(want))
		os.exit(1)
	}
	for i in 0 ..< len(want) {
		if got[i] != want[i] {
			value := got[i]
			delete(got, alloc)
			check_mem_baseline(g_track, 0, name)
			fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
			fmt.eprintfln("IND_MISMATCH_VAL case=%s index=%d got=%d want=%d", name, i, value, want[i])
			os.exit(1)
		}
	}
	delete(got, alloc)
	g_cases += 1
}

// Calls public caret_boundaries and compares against the hard-coded list.
expect_public :: proc(alloc: runtime.Allocator, name: string, s: string, want: []int) {
	got, gerr := text.caret_boundaries(s, alloc)
	if gerr != .None {
		check_mem_baseline(g_track, 0, name)
		fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
		die(1, "IND_UNEXPECTED_ERR case=%s err=%v", name, gerr)
	}
	if len(got) != len(want) {
		got_len := len(got)
		delete(got, alloc)
		check_mem_baseline(g_track, 0, name)
		fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
		fmt.eprintfln("IND_MISMATCH_LEN case=%s got=%d want=%d", name, got_len, len(want))
		os.exit(1)
	}
	for i in 0 ..< len(want) {
		if got[i] != want[i] {
			value := got[i]
			delete(got, alloc)
			check_mem_baseline(g_track, 0, name)
			fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
			fmt.eprintfln("IND_MISMATCH_VAL case=%s index=%d got=%d want=%d", name, i, value, want[i])
			os.exit(1)
		}
	}
	delete(got, alloc)
	g_cases += 1
}

Bad_Case :: struct {
	name:   string,
	native: []int,
}

// Every entry must fail with `want_err` and a nil slice.
expect_invalid_on :: proc(alloc: runtime.Allocator, s: string, tab: ^text.Index_Table, cases: []Bad_Case, want_err: text.Error) {
	for c in cases {
		u, err := text.caret_stop_units(s, tab, c.native, alloc)
		if err != want_err || u != nil {
			if u != nil {
				delete(u, alloc)
			}
			if tab != nil {
				text.index_table_destroy(tab)
			}
			check_mem_baseline(g_track, 0, c.name)
			fmt.eprintln("IND_MEMORY leaks=0 bad_frees=0")
			die(1, "IND_INVALID_ACCEPTED case=%s err=%v want=%v non_nil=%v", c.name, err, want_err, u != nil)
		}
		g_cases += 1
	}
}

Direct_Case :: struct {
	name:   string,
	s:      string,
	native: []int,
	want:   []int,
}

Public_Case :: struct {
	name: string,
	s:    string,
	want: []int,
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)
	g_track = &track

	// Section 1: direct caret_stop_units with hand-derived expectations.
	// Scalar offsets by hand: a=1 wide, emoji/RI/supplementary=2 wide,
	// combining/VS/modifier/keycap/ZWJ=1 wide. Masked boundaries are those
	// before an extender, after a ZWJ, or inside an RI pair (1st-2nd RI).
	// dense_decomposed is the first case containing a masked boundary.
	direct_cases := [?]Direct_Case {
		{"dense_abc", "abc", {0, 1, 2, 3}, {0, 1, 2, 3}},
		{"dense_emoji_mid", "a😀b", {0, 1, 3, 4}, {0, 1, 3, 4}},
		{"dense_decomposed", "e\u0301x", {0, 1, 2, 3}, {0, 2, 3}},
		{"dense_masked_combining", "a😀\u0301b", {0, 1, 3, 4, 5}, {0, 1, 4, 5}},
		{"dense_zwj", "a\u200Db", {0, 1, 2, 3}, {0, 3}},
		{"dense_ri_run", "🇦🇧🇨x", {0, 2, 4, 6, 7}, {0, 4, 6, 7}},
		{"dense_emoji_modifier", "👍🏽!", {0, 2, 4, 5}, {0, 4, 5}},
		{"dense_keycap", "1\uFE0F\u20E3z", {0, 1, 2, 3, 4}, {0, 3, 4}},
		{"dense_dakuten", "か\u3099きx", {0, 1, 2, 3, 4}, {0, 2, 3, 4}},
		{"dense_leading_combining", "\u0301a", {0, 1, 2}, {0, 1, 2}},
		{"dense_leading_zwj", "\u200Da", {0, 1, 2}, {0, 2}},
		{"dense_empty", "", {0}, {0}},
		{"sparse_abc_endpoints", "abc", {0, 3}, {0, 3}},
		{"sparse_decomposed_masked", "e\u0301x", {0, 1, 3}, {0, 3}},
		{"sparse_masked_interior", "a😀\u0301b", {0, 3, 5}, {0, 5}},
		{"sparse_ri_midpoints", "🇦🇧🇨x", {0, 4, 7}, {0, 4, 7}},
		{"sparse_first_stop", "a😀b", {0, 1, 4}, {0, 1, 4}},
	}
	for c in direct_cases {
		expect_direct(alloc, c.name, c.s, c.native, c.want)
	}
	check_mem_baseline(&track, 0, "direct")

	// Section 2: public caret_boundaries, hard-coded from the composed
	// clusters in text/boundaries/design.md and scalar widths.
	public_cases := [?]Public_Case {
		{"pub_empty", "", {0}},
		{"pub_abc", "abc", {0, 1, 2, 3}},
		{"pub_emoji_mid", "a😀b", {0, 1, 3, 4}},
		{"pub_decomposed", "e\u0301x", {0, 2, 3}},
		{"pub_flags", "🇯🇵🇺🇸", {0, 4, 8}},
		{"pub_nul", "a\x00b", {0, 1, 2, 3}},
		{"pub_supplementary", "𠮷野", {0, 2, 3}},
		{"pub_combining_cluster", "a\u0301\u0308b", {0, 3, 4}},
		{"pub_leading_combining", "\u0301a", {0, 1, 2}},
	}
	for c in public_cases {
		expect_public(alloc, c.name, c.s, c.want)
	}
	check_mem_baseline(&track, 0, "public")

	// Section 3: invalid inputs fail closed. Order matters for mutants:
	// wrong_end_short is first (header mutant), duplicate_zero is the first
	// duplicate after only header-rejected entries (duplicate mutant).
	{
		tab: text.Index_Table
		if err := text.index_table_init(&tab, "abc", alloc); err != .None {
			die(1, "IND_SETUP_ERR case=invalid_abc err=%v", err)
		}
		bad_abc := [?]Bad_Case {
			{"wrong_end_short", {0, 2}},
			{"wrong_end_long", {0, 4}},
			{"wrong_start", {1, 3}},
			{"single_wrong_only", {3}},
			{"single_zero_only", {0}},
			{"duplicate_zero", {0, 0, 3}},
			{"duplicate_accepted", {0, 1, 1, 3}},
			{"descending", {0, 2, 1, 3}},
			{"negative_interior", {0, -1, 3}},
			{"min_int_interior", {0, min(int), 3}},
			{"max_int_interior", {0, max(int), 3}},
			{"exhaustion_past_total", {0, 4, 3}},
			{"nil_native", nil},
			{"empty_native", {}},
		}
		expect_invalid_on(alloc, "abc", &tab, bad_abc[:], .Inconsistent_Ranges)
		text.index_table_destroy(&tab)
	}
	{
		tab: text.Index_Table
		if err := text.index_table_init(&tab, "a😀\u0301b", alloc); err != .None {
			die(1, "IND_SETUP_ERR case=invalid_masked err=%v", err)
		}
		bad_masked := [?]Bad_Case {
			{"surrogate_interior", {0, 2, 5}},
			{"surrogate_interior_masked_gap", {0, 1, 2, 5}},
			{"duplicate_masked", {0, 3, 3, 5}},
			{"descending_after_masked", {0, 3, 1, 5}},
		}
		expect_invalid_on(alloc, "a😀\u0301b", &tab, bad_masked[:], .Inconsistent_Ranges)
		text.index_table_destroy(&tab)
	}
	{
		// Three regional indicators: scalar starts 0,2,4,6, total 7.
		// Odd interior offsets 1,3,5 lie inside a supplementary scalar.
		tab: text.Index_Table
		if err := text.index_table_init(&tab, "🇦🇧🇨x", alloc); err != .None {
			die(1, "IND_SETUP_ERR case=invalid_ri err=%v", err)
		}
		bad_ri := [?]Bad_Case {
			{"ri_gap_first", {0, 1, 7}},
			{"ri_gap_second", {0, 3, 7}},
			{"ri_gap_third", {0, 5, 7}},
			{"ri_duplicate_masked", {0, 2, 2, 7}},
		}
		expect_invalid_on(alloc, "🇦🇧🇨x", &tab, bad_ri[:], .Inconsistent_Ranges)
		text.index_table_destroy(&tab)
	}
	{
		tab: text.Index_Table
		if err := text.index_table_init(&tab, "", alloc); err != .None {
			die(1, "IND_SETUP_ERR case=invalid_empty err=%v", err)
		}
		bad_empty := [?]Bad_Case {
			{"empty_duplicate_zero", {0, 0}},
			{"empty_wrong_end", {1}},
		}
		expect_invalid_on(alloc, "", &tab, bad_empty[:], .Inconsistent_Ranges)
		text.index_table_destroy(&tab)
	}
	// Nil table is Bad_Input, empty table is Inconsistent_Ranges.
	nil_table_case := [1]Bad_Case{{"nil_table", {0, 3}}}
	expect_invalid_on(alloc, "abc", nil, nil_table_case[:], .Bad_Input)
	{
		empty_tab: text.Index_Table
		empty_table_case := [1]Bad_Case{{"empty_table", {0, 3}}}
		expect_invalid_on(alloc, "abc", &empty_tab, empty_table_case[:], .Inconsistent_Ranges)
	}
	check_mem_baseline(&track, 0, "invalid")

	// Section 4: allocation-failure sweep + precedence on the direct path.
	// Hand-derived: "e\u0301🇯🇵x" scalar starts 0,1,2,4,6,7; masked at
	// u=1 (before combining) and u=4 (inside the RI pair); dense native
	// therefore yields [0,2,6,7]. The scan allocates glue mask, output
	// buffer, then the exact result, so limits 0 and 1 fail with
	// Allocation even when a later candidate is invalid, while limit 2
	// reaches the scan and reports the invalid candidate.
	{
		s := "e\u0301🇯🇵x"
		want := [4]int{0, 2, 6, 7}
		tab: text.Index_Table
		if err := text.index_table_init(&tab, s, alloc); err != .None {
			die(1, "IND_SETUP_ERR case=alloc_sweep err=%v", err)
		}
		baseline := len(track.allocation_map)
		succeeded := false
		for limit in 0 ..< 64 {
			fa := Fail_Alloc{backing = alloc, remaining = limit}
			falloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
			units, err := text.caret_stop_units(s, &tab, tab.units, falloc)
			if err == .None {
				if len(units) != len(want) {
					fmt.eprintfln("IND_MISMATCH_LEN case=alloc_sweep_success got=%d want=%d", len(units), len(want))
					delete(units, falloc)
					text.index_table_destroy(&tab)
					os.exit(1)
				}
				for i in 0 ..< len(want) {
					if units[i] != want[i] {
						fmt.eprintfln("IND_MISMATCH_VAL case=alloc_sweep_success index=%d got=%d want=%d", i, units[i], want[i])
						delete(units, falloc)
						text.index_table_destroy(&tab)
						os.exit(1)
					}
				}
				delete(units, falloc)
				check_mem_baseline(&track, baseline, "alloc_sweep_success")
				succeeded = true
				break
			}
			if err != .Allocation || units != nil {
				text.index_table_destroy(&tab)
				die(1, "IND_ALLOC_SWEEP_ERR limit=%d want=Allocation got=%v non_nil=%v", limit, err, units != nil)
			}
			check_mem_baseline(&track, baseline, "alloc_sweep_fail")
		}
		if !succeeded {
			text.index_table_destroy(&tab)
			die(1, "IND_ALLOC_SWEEP_NO_SUCCESS")
		}
		g_cases += 1

		// Precedence: Allocation (limits 0,1) masks a later invalid
		// candidate; at limit 2 the scan itself rejects it. Offset 3 is
		// inside the first regional indicator (scalar starts 2 and 4).
		bad_native := [3]int{0, 3, 7}
		for limit in 0 ..< 2 {
			fa := Fail_Alloc{backing = alloc, remaining = limit}
			falloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
			units, err := text.caret_stop_units(s, &tab, bad_native[:], falloc)
			if err != .Allocation || units != nil {
				text.index_table_destroy(&tab)
				die(1, "IND_PRECEDENCE_ERR limit=%d want=Allocation got=%v non_nil=%v", limit, err, units != nil)
			}
			check_mem_baseline(&track, baseline, "alloc_precedence")
		}
		{
			fa := Fail_Alloc{backing = alloc, remaining = 2}
			falloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
			units, err := text.caret_stop_units(s, &tab, bad_native[:], falloc)
			if err != .Inconsistent_Ranges || units != nil {
				text.index_table_destroy(&tab)
				die(1, "IND_PRECEDENCE_SCAN_ERR want=Inconsistent_Ranges got=%v non_nil=%v", err, units != nil)
			}
			check_mem_baseline(&track, baseline, "alloc_precedence_scan")
		}
		g_cases += 1
		text.index_table_destroy(&tab)
	}
	check_mem_baseline(&track, 0, "alloc")

	// Section 5: ownership. A returned slice is an independent copy:
	// mutating the borrowed native list after the call, or mutating the
	// first result, must not affect the other result.
	{
		s := "a😀b"
		want := [4]int{0, 1, 3, 4}
		tab: text.Index_Table
		if err := text.index_table_init(&tab, s, alloc); err != .None {
			die(1, "IND_SETUP_ERR case=ownership err=%v", err)
		}
		native := [4]int{0, 1, 3, 4}
		r1, e1 := text.caret_stop_units(s, &tab, native[:], alloc)
		if e1 != .None {
			text.index_table_destroy(&tab)
			die(1, "IND_UNEXPECTED_ERR case=ownership_first err=%v", e1)
		}
		native[1] = 99
		native2 := [4]int{0, 1, 3, 4}
		r2, e2 := text.caret_stop_units(s, &tab, native2[:], alloc)
		if e2 != .None {
			delete(r1, alloc)
			text.index_table_destroy(&tab)
			die(1, "IND_UNEXPECTED_ERR case=ownership_second err=%v", e2)
		}
		r1[0] = 999
		owned_ok := len(r1) == 4 && r1[1] == 1 && r1[2] == 3 && r1[3] == 4
		for i in 0 ..< 4 {
			if r2[i] != want[i] {
				owned_ok = false
			}
		}
		delete(r1, alloc)
		delete(r2, alloc)
		text.index_table_destroy(&tab)
		if !owned_ok {
			die(1, "IND_OWNERSHIP_ERR case=ownership")
		}
		g_cases += 1
	}
	check_mem_baseline(&track, 0, "ownership")

	// Section 6: long lines against closed-form expectations computed
	// here, not by any production helper.
	{
		long_ascii, lerr := strings.repeat("a", 4096, context.temp_allocator)
		if lerr != nil {
			die(1, "IND_SETUP_ERR case=long_ascii_repeat")
		}
		tab: text.Index_Table
		if err := text.index_table_init(&tab, long_ascii, alloc); err != .None {
			die(1, "IND_SETUP_ERR case=long_ascii err=%v", err)
		}
		got, gerr := text.caret_stop_units(long_ascii, &tab, tab.units, alloc)
		if gerr != .None {
			text.index_table_destroy(&tab)
			die(1, "IND_UNEXPECTED_ERR case=long_ascii_dense err=%v", gerr)
		}
		long_ok := len(got) == 4097
		for i in 0 ..< len(got) {
			if got[i] != i {
				long_ok = false
			}
		}
		delete(got, alloc)
		if !long_ok {
			text.index_table_destroy(&tab)
			die(1, "IND_MISMATCH_SEQ case=long_ascii_dense want=0..4096")
		}
		g_cases += 1

		sparse := [2]int{0, 4096}
		got2, gerr2 := text.caret_stop_units(long_ascii, &tab, sparse[:], alloc)
		text.index_table_destroy(&tab)
		if gerr2 != .None || len(got2) != 2 || got2[0] != 0 || got2[1] != 4096 {
			if got2 != nil {
				delete(got2, alloc)
			}
			die(1, "IND_MISMATCH_SEQ case=long_ascii_sparse err=%v", gerr2)
		}
		delete(got2, alloc)
		g_cases += 1
		free_all(context.temp_allocator)
	}
	{
		// 1024 repetitions of e + combining acute: scalar starts are
		// 0..2048 step 1, odd boundaries masked, so the dense result is
		// exactly 0,2,4,...,2048 (1025 entries).
		long_comb, lerr := strings.repeat("e\u0301", 1024, context.temp_allocator)
		if lerr != nil {
			die(1, "IND_SETUP_ERR case=long_combining_repeat")
		}
		tab: text.Index_Table
		if err := text.index_table_init(&tab, long_comb, alloc); err != .None {
			die(1, "IND_SETUP_ERR case=long_combining err=%v", err)
		}
		got, gerr := text.caret_stop_units(long_comb, &tab, tab.units, alloc)
		text.index_table_destroy(&tab)
		if gerr != .None {
			die(1, "IND_UNEXPECTED_ERR case=long_combining_dense err=%v", gerr)
		}
		comb_ok := len(got) == 1025
		for i in 0 ..< len(got) {
			if got[i] != 2 * i {
				comb_ok = false
			}
		}
		delete(got, alloc)
		if !comb_ok {
			die(1, "IND_MISMATCH_SEQ case=long_combining_dense want=even_0..2048")
		}
		g_cases += 1
		free_all(context.temp_allocator)
	}
	check_mem_baseline(&track, 0, "long")

	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	if leaks != 0 || bad_frees != 0 {
		die(3, "IND_MEM_ERR case=final leaks=%d bad_frees=%d", leaks, bad_frees)
	}
	if g_cases < 40 {
		die(1, "IND_CASE_COUNT_TOO_LOW cases=%d", g_cases)
	}
	fmt.printfln("INDEPENDENT_OK cases=%d leaks=0 bad_frees=0", g_cases)
}

