#+build darwin
package main

// Public importing consumer for linear caret stop intersection (text/sweep/design.md).
//
// Imports only the public `gekko_text` API from outside package `gekko_text`.
// Compares every legal UTF-16 caret offset from `caret_boundaries` against
// `line_init` + `line_stops` across named cases (empty, NUL, Japanese, RTL, flags,
// ZWJ, modifiers, combining marks, ligatures, long dense lines) and >=120
// independent deterministic combinations. Also checks sparse native stops via
// public `index_table_init` + `caret_stop_units` against an independent public
// `scalar_for_unit` + `glue_allowed` oracle, exercises invalid native lists,
// allocation-failure sweeps, and ownership/reuse under a tracking allocator.
//
// Emits exactly once, only after all assertions and cleanup succeed with zero
// measured leaks and zero bad frees:
//   SWEEP_EQUIVALENT cases=N leaks=0 bad_frees=0
// Exit codes: 0 ok, 1 assertion/equivalence failure, 3 memory error.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import text "../.."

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

check_mem :: proc(track: ^mem.Tracking_Allocator, label: string) {
	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaks != 0 || bad != 0 {
		die(3, "MEM_ERR case=%s leaks=%d bad_frees=%d", label, leaks, bad)
	}
}

expect_equiv :: proc(
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	name: string,
	s: string,
) -> bool {
	line: text.Line
	if lerr := text.line_init(&line, s, "", 16.0, alloc); lerr != .None {
		if lerr != .Inconsistent_Ranges {
			die(1, "EQUIV_ORACLE_ERR case=%s err=%v s=%q", name, lerr, s)
		}
		text.line_destroy(&line)
		units_b, uerr_b := text.caret_boundaries(s, alloc)
		if uerr_b != .Inconsistent_Ranges || units_b != nil {
			die(1, "EQUIV_BOTH_FAIL_MISMATCH case=%s want=Inconsistent_Ranges got=%v non_nil=%v", name, uerr_b, units_b != nil)
		}
		check_mem(track, name)
		return false
	}
	units, uerr := text.caret_boundaries(s, alloc)
	if uerr != .None {
		text.line_destroy(&line)
		die(1, "EQUIV_CALL_ERR case=%s err=%v", name, uerr)
	}
	stops := text.line_stops(&line)
	if len(units) != len(stops) {
		fmt.eprintfln("EQUIV_MISMATCH_LEN case=%s got=%d want=%d", name, len(units), len(stops))
		delete(units, alloc)
		text.line_destroy(&line)
		os.exit(1)
	}
	for i in 0 ..< len(units) {
		if units[i] != stops[i].utf16_offset {
			fmt.eprintfln("EQUIV_MISMATCH_VAL case=%s index=%d got=%d want=%d", name, i, units[i], stops[i].utf16_offset)
			delete(units, alloc)
			text.line_destroy(&line)
			os.exit(1)
		}
	}
	delete(units, alloc)
	text.line_destroy(&line)
	check_mem(track, name)
	return true
}

// Independent public-API reference using `scalar_for_unit` + `glue_allowed`.
ref_rank_stops :: proc(
	s: string,
	tab: ^text.Index_Table,
	native: []int,
	alloc: runtime.Allocator,
) -> (
	units: []int,
	err: text.Error,
) {
	count := len(tab.units) - 1
	allowed, gerr := text.glue_allowed(s, count, alloc)
	if gerr != .None {
		return nil, gerr
	}
	defer delete(allowed, alloc)
	out, oerr := make([dynamic]int, 0, len(native), alloc)
	if oerr != nil {
		return nil, .Allocation
	}
	defer delete(out)
	for u in native {
		k, ok := text.scalar_for_unit(tab, u)
		if !ok {
			return nil, .Inconsistent_Ranges
		}
		if allowed[k] {
			_, aerr := append(&out, u)
			if aerr != nil {
				return nil, .Allocation
			}
		}
	}
	res, rerr := make([]int, len(out), alloc)
	if rerr != nil {
		return nil, .Allocation
	}
	copy(res, out[:])
	return res, .None
}

Case :: struct {
	name: string,
	s:    string,
}

NAMED_CASES := [?]Case {
	{"empty", ""},
	{"ascii", "abc"},
	{"space", " "},
	{"nul_inside", "a\x00b"},
	{"nul_only", "\x00"},
	{"encoded_fffd", "\uFFFD"},
	{"emoji_mid", "a😀b"},
	{"emoji_combining", "a😀\u0301b"},
	{"supplementary", "𠮷野"},
	{"decomposed", "e\u0301x"},
	{"combining_multiple", "a\u0301\u0308b"},
	{"japanese_kanji", "日本語のテキスト表示とカーソル境界計算。"},
	{"kana_dakuten", "か\u3099き\u3099く\u3099け\u3099こ\u3099x"},
	{"emoji_modifier", "👍🏽!"},
	{"emoji_modifier_alone", "🏽a"},
	{"zwj_family", "👨\u200D👩\u200D👧x"},
	{"zwj_trailing", "a\u200Db"},
	{"zwj_leading", "\u200Da"},
	{"zwnj", "a\u200Cb"},
	{"variation_selector", "\u2708\uFE0Fx"},
	{"variation_selector_alone", "\uFE0Fa"},
	{"keycap", "1\uFE0F\u20E3z"},
	{"flags_two", "🇯🇵🇺🇸"},
	{"flag_odd", "🇯🇵🇺"},
	{"ri_single", "🇯a"},
	{"ri_three", "🇦🇧🇨x"},
	{"rtl_hebrew", "שלום abc"},
	{"rtl_arabic", "مرحبا abc"},
	{"mixed_scripts", "abc שלום مرحبا 野球 😀xyz"},
	{"ligature_precomposed", "\uFB01le"},
	{"ligature_ascii", "ffi fl  "},
	{"hangul_jamo", "\u1100\u1161\u11A8x"},
	{"thai_combining", "\u0E01\u0E33x"},
	{"devanagari", "\u0915\u094D\u0937x"},
	{"trailing_space", "abc  "},
	{"leading_space", "  abc"},
	{"lone_combining", "\u0301a"},
}

TOKENS := [?]string {
	"a", "bc", " ", "\u00E9", "e\u0301", "😀", "👍🏽", "🏽",
	"👨\u200D👩\u200D👧", "🇯🇵", "🇺", "🇸", "שלום", "مرحبا", "日本語",
	"\u0301", "\u200D", "\u200C", "\uFE0F", "1\uFE0F\u20E3",
	"a\x00b", "\uFFFD", "\uFB01", "ffi", "か\u3099",
	"\u1100\u1161", "\u0E01\u0E33", "XYZ", "𠮷",
}

Rng :: struct {
	state: u64,
}

rng_next :: proc(r: ^Rng) -> u64 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return r.state >> 33
}

section_equivalence :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) -> int {
	cases := 0
	for c in NAMED_CASES {
		if expect_equiv(track, alloc, c.name, c.s) {
			cases += 1
		}
	}

	// Long dense lines (ASCII, Japanese, emoji).
	long_ascii, e1 := strings.repeat("The quick brown fox jumps over the lazy dog 0123456789! ", 32, context.temp_allocator)
	if e1 != nil {
		die(1, "SETUP_ERR long_ascii")
	}
	if expect_equiv(track, alloc, "long_ascii", long_ascii) {
		cases += 1
	}
	long_jp, e2 := strings.repeat("日本語か\u3099き\u3099漢字テスト", 32, context.temp_allocator)
	if e2 != nil {
		die(1, "SETUP_ERR long_jp")
	}
	if expect_equiv(track, alloc, "long_jp", long_jp) {
		cases += 1
	}
	long_emoji, e3 := strings.repeat("a😀b🇯🇵🇺🇸", 64, context.temp_allocator)
	if e3 != nil {
		die(1, "SETUP_ERR long_emoji")
	}
	if expect_equiv(track, alloc, "long_emoji", long_emoji) {
		cases += 1
	}
	free_all(context.temp_allocator)

	// 120 independent deterministic generated cases.
	rng := Rng{state = 0x517CC1B727220A95}
	for i in 0 ..< 120 {
		b := strings.builder_make(context.temp_allocator)
		n := 1 + int(rng_next(&rng) % 12)
		for _ in 0 ..< n {
			strings.write_string(&b, TOKENS[int(rng_next(&rng) % u64(len(TOKENS)))])
		}
		s := strings.to_string(b)
		name := fmt.tprintf("generated_%03d", i)
		if expect_equiv(track, alloc, name, s) {
			cases += 1
		}
		free_all(context.temp_allocator)
	}
	return cases
}

section_sparse_stops :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	texts := [?]string {
		"abcdefghij",
		"a😀\u0301b🇯🇵🇺🇸e\u0301x",
		"日本語のテキスト表示とカーソル境界計算。か\u3099き\u3099",
		"👨\u200D👩\u200D👧👍🏽1\uFE0F\u20E3𠮷野",
	}
	strides := [?]int{2, 3, 5, 11}
	for s, ti in texts {
		tab: text.Index_Table
		if terr := text.index_table_init(&tab, s, alloc); terr != .None {
			die(1, "SPARSE_INIT_ERR text=%d err=%v", ti, terr)
		}
		for stride in strides {
			native := make([dynamic]int, 0, len(tab.units), context.temp_allocator)
			append(&native, 0)
			for idx := stride; idx < len(tab.units) - 1; idx += stride {
				append(&native, tab.units[idx])
			}
			if len(tab.units) > 1 {
				append(&native, tab.units[len(tab.units) - 1])
			}
			got, gerr := text.caret_stop_units(s, &tab, native[:], alloc)
			if gerr != .None {
				text.index_table_destroy(&tab)
				die(1, "SPARSE_CALL_ERR text=%d stride=%d err=%v", ti, stride, gerr)
			}
			want, werr := ref_rank_stops(s, &tab, native[:], alloc)
			if werr != .None {
				delete(got, alloc)
				text.index_table_destroy(&tab)
				die(1, "SPARSE_REF_ERR text=%d stride=%d err=%v", ti, stride, werr)
			}
			if len(got) != len(want) {
				delete(got, alloc)
				delete(want, alloc)
				text.index_table_destroy(&tab)
				die(1, "SPARSE_LEN_MISMATCH text=%d stride=%d got=%d want=%d", ti, stride, len(got), len(want))
			}
			for i in 0 ..< len(got) {
				if got[i] != want[i] {
					delete(got, alloc)
					delete(want, alloc)
					text.index_table_destroy(&tab)
					die(1, "SPARSE_VAL_MISMATCH text=%d stride=%d idx=%d got=%d want=%d", ti, stride, i, got[i], want[i])
				}
			}
			delete(got, alloc)
			delete(want, alloc)
			free_all(context.temp_allocator)
		}
		text.index_table_destroy(&tab)
		check_mem(track, "sparse")
	}
}

section_malformed_and_alloc :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	tab: text.Index_Table
	s := "a😀\u0301b"
	if terr := text.index_table_init(&tab, s, alloc); terr != .None {
		die(1, "MALFORMED_INIT_ERR err=%v", terr)
	}
	bad := [?][]int {
		nil,
		{},
		{1, 5},
		{0, 4},
		{0, 2, 5},
		{0, 1, 1, 5},
		{0, 3, 3, 5},
		{0, 4, 3, 5},
		{0, -1, 5},
		{0, 6, 5},
		{0, min(int), 5},
		{0, max(int), 5},
	}
	for b, idx in bad {
		u, err := text.caret_stop_units(s, &tab, b, alloc)
		if err != .Inconsistent_Ranges || u != nil {
			text.index_table_destroy(&tab)
			die(1, "MALFORMED_MISMATCH idx=%d want=Inconsistent_Ranges got=%v non_nil=%v", idx, err, u != nil)
		}
	}
	text.index_table_destroy(&tab)
	check_mem(track, "malformed")

	// Nil and empty table checks.
	if u, err := text.caret_stop_units(s, nil, {0, 5}, alloc); err != .Bad_Input || u != nil {
		die(1, "NIL_TABLE_MISMATCH got=%v non_nil=%v", err, u != nil)
	}
	empty_tab: text.Index_Table
	if u, err := text.caret_stop_units(s, &empty_tab, {0, 5}, alloc); err != .Inconsistent_Ranges || u != nil {
		die(1, "EMPTY_TABLE_MISMATCH got=%v non_nil=%v", err, u != nil)
	}
	check_mem(track, "nil_empty_table")

	// Allocation-failure sweep through public caret_boundaries.
	long_s, lerr := strings.repeat("a😀e\u0301日本語", 24, context.temp_allocator)
	if lerr != nil {
		die(1, "ALLOC_SWEEP_SETUP_ERR")
	}
	succeeded := false
	for limit in 0 ..< 256 {
		fa := Fail_Alloc{backing = alloc, remaining = limit}
		falloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
		units, err := text.caret_boundaries(long_s, falloc)
		if err == .None {
			if len(units) < 2 || units[0] != 0 {
				delete(units, falloc)
				die(1, "ALLOC_SWEEP_BAD_RESULT limit=%d", limit)
			}
			delete(units, falloc)
			check_mem(track, "alloc_sweep_success")
			succeeded = true
			break
		}
		if err != .Allocation || units != nil {
			die(1, "ALLOC_SWEEP_ERR limit=%d want=Allocation got=%v non_nil=%v", limit, err, units != nil)
		}
		check_mem(track, "alloc_sweep_fail")
	}
	free_all(context.temp_allocator)
	if !succeeded {
		die(1, "ALLOC_SWEEP_NO_SUCCESS")
	}
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	cases := section_equivalence(&track, alloc)
	section_sparse_stops(&track, alloc)
	section_malformed_and_alloc(&track, alloc)

	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	if leaks != 0 || bad_frees != 0 {
		die(3, "MEM_ERR case=final leaks=%d bad_frees=%d", leaks, bad_frees)
	}
	if cases < 100 {
		die(1, "CASE_COUNT_TOO_LOW cases=%d", cases)
	}
	fmt.printfln("SWEEP_EQUIVALENT cases=%d leaks=0 bad_frees=0", cases)
}
