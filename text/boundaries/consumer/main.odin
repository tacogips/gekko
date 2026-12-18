#+build darwin
package main

// Independent public-consumer regression suite for text/boundaries/design.md.
//
// Compares the public gekko_text.caret_boundaries against the unchanged
// line_init + line_stops oracle (every offset, plus length) for a named matrix
// (empty, NUL, kana combining dakuten, emoji modifiers, ZWJ/ZWNJ, variation
// selectors, flags, RTL, mixed scripts, ligatures, Hangul Jamo, Thai,
// Devanagari, a long native-list-growing input) and >=100 deterministic
// generated token combinations. It also exercises the validation matrix
// (invalid UTF-8, all seven hard breaks, encoded U+FFFD, the exact byte
// limit at the validation step, and over-limit through the public API),
// malformed native ranges fed to caret_stop_units, an allocator-failure
// sweep at every allocation/resize limit through success on a long input,
// and ownership/reuse (two live results, input mutation after return).
// Every path is tracked: any leak or bad free is a memory error.
//
// Prints exactly once, only after all assertions and cleanup succeed:
//   CARET_EQUIVALENT cases=N leaks=0 bad_frees=0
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

check_mem :: proc(track: ^mem.Tracking_Allocator, case_name: string) {
	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaks != 0 || bad != 0 {
		die(3, "MEM_ERR case=%s leaks=%d bad_frees=%d", case_name, leaks, bad)
	}
}

// Returns true when both paths succeeded and matched. When the oracle
// itself fails closed with Inconsistent_Ranges (pre-existing line_init
// behavior, e.g. a combining mark after a regional-indicator pair, where
// the native composed range is not scalar-aligned), the public API must
// fail identically with nil and zero leaks; that agreement is counted
// separately by the caller and is not an equivalence case.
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
			die(1, "EQUIV_BOTH_FAIL_MISMATCH case=%s want=Inconsistent_Ranges got=%v non_nil=%v s=%q", name, uerr_b, units_b != nil, s)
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
	{"supplementary", "𠮷野"},
	{"decomposed", "e\u0301x"},
	{"combining_multiple", "a\u0301\u0308b"},
	{"kana_dakuten", "か\u3099き\u309Ax"},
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
	{"mixed_scripts", "abc שלום 野球 😀xyz"},
	{"ligature_precomposed", "\uFB01le"},
	{"ligature_ascii", "ffi fl  "},
	{"hangul_jamo", "\u1100\u1161\u11A8x"},
	{"thai_combining", "\u0E01\u0E33x"},
	{"devanagari", "\u0915\u094D\u0937x"},
	{"trailing_space", "abc  "},
	{"leading_space", "  abc"},
	{"japanese", "野球テスト"},
	{"lone_combining", "\u0301a"},
}

TOKENS := [?]string {
	"a", "bc", " ", "\u00E9", "e\u0301", "😀", "👍🏽", "🏽",
	"👨\u200D👩\u200D👧", "🇯🇵", "🇺", "🇸", "שלום", "野球",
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

section_equivalence :: proc(
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	both_fail: ^int,
) -> int {
	cases := 0
	for c in NAMED_CASES {
		if expect_equiv(track, alloc, c.name, c.s) {
			cases += 1
		} else {
			both_fail^ += 1
		}
	}
	// Long input: the native composed list grows well past its initial capacity.
	long_s, lerr := strings.repeat("a😀b", 500, context.temp_allocator)
	if lerr != nil {
		die(1, "EQUIV_SETUP_ERR case=long_growth")
	}
	if expect_equiv(track, alloc, "long_growth", long_s) {
		cases += 1
	} else {
		both_fail^ += 1
	}
	free_all(context.temp_allocator)

	rng := Rng{state = 0xC0FFEE123456789}
	for i in 0 ..< 140 {
		b := strings.builder_make(context.temp_allocator)
		n := 1 + int(rng_next(&rng) % 12)
		for _ in 0 ..< n {
			strings.write_string(&b, TOKENS[int(rng_next(&rng) % u64(len(TOKENS)))])
		}
		s := strings.to_string(b)
		name_buf := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&name_buf, "generated_%03d", i)
		if expect_equiv(track, alloc, strings.to_string(name_buf), s) {
			cases += 1
		} else {
			both_fail^ += 1
		}
		free_all(context.temp_allocator)
	}
	return cases
}

section_validation :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	Bad_Case :: struct {
		name: string,
		s:    string,
		want: text.Error,
	}
	bad := [?]Bad_Case {
		{"invalid_ff", "\xff", .Invalid_UTF8},
		{"invalid_overlong_nul", "\xc0\x80", .Invalid_UTF8},
		{"invalid_surrogate", "\xed\xa0\x80", .Invalid_UTF8},
		{"invalid_above_max", "\xf4\x90\x80\x80", .Invalid_UTF8},
		{"invalid_truncated", "\xe3\x81", .Invalid_UTF8},
		{"invalid_stray_continuation", "a\x80b", .Invalid_UTF8},
		{"invalid_truncated_emoji", "\xf0\x9f\x98", .Invalid_UTF8},
		{"invalid_after_prefix", "abc\xffdef", .Invalid_UTF8},
		{"hard_break_lf", "a\nb", .Hard_Break},
		{"hard_break_vt", "a\x0bb", .Hard_Break},
		{"hard_break_ff", "a\x0cb", .Hard_Break},
		{"hard_break_cr", "a\rb", .Hard_Break},
		{"hard_break_nel", "a\u0085b", .Hard_Break},
		{"hard_break_ls", "a\u2028b", .Hard_Break},
		{"hard_break_ps", "a\u2029b", .Hard_Break},
		{"native_inconsistent_flag_extend", "🇯🇵\u0301", .Inconsistent_Ranges},
		{"hard_break_at_end", "abc\n", .Hard_Break},
		{"hard_break_crlf", "\r\n", .Hard_Break},
	}
	for c in bad {
		units, err := text.caret_boundaries(c.s, alloc)
		if err != c.want || units != nil {
			die(1, "VALIDATION_MISMATCH case=%s want=%v got=%v non_nil=%v", c.name, c.want, err, units != nil)
		}
		check_mem(track, c.name)
	}

	// Exact byte limit: accepted by the validation step that runs first in
	// caret_boundaries (an end-to-end call at 2^24 scalars is dominated by
	// the prefix tables, so the limit step itself is asserted here).
	exact_buf, eerr := make([]u8, text.MAX_TEXT_BYTES, context.allocator)
	if eerr != nil {
		die(1, "VALIDATION_SETUP_ERR case=exact_limit")
	}
	for &b in exact_buf {
		b = 'a'
	}
	if verr := text.validate_line_text(string(exact_buf)); verr != .None {
		delete(exact_buf, context.allocator)
		die(1, "VALIDATION_MISMATCH case=exact_limit want=None got=%v", verr)
	}
	delete(exact_buf, context.allocator)
	// Over limit: rejected end-to-end by the public API with nil retained.
	over_buf, oerr := make([]u8, text.MAX_TEXT_BYTES + 1, context.allocator)
	if oerr != nil {
		die(1, "VALIDATION_SETUP_ERR case=over_limit")
	}
	for &b in over_buf {
		b = 'a'
	}
	units2, err2 := text.caret_boundaries(string(over_buf), alloc)
	delete(over_buf, context.allocator)
	if err2 != .Too_Large || units2 != nil {
		die(1, "VALIDATION_MISMATCH case=over_limit want=Too_Large got=%v non_nil=%v", err2, units2 != nil)
	}
	check_mem(track, "over_limit")
}

section_malformed :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	Mal_Case :: struct {
		name:   string,
		native: []int,
	}
	cases := [?]Mal_Case {
		{"nil_native", nil},
		{"empty_native", {}},
		{"first_not_zero", {1, 3, 4}},
		{"last_not_total", {0, 1, 3}},
		{"duplicate", {0, 1, 1, 4}},
		{"duplicate_end", {0, 1, 3, 4, 4}},
		{"decreasing", {0, 4, 2, 4}},
		{"misaligned_surrogate", {0, 1, 2, 4}},
		{"negative_inside", {0, -1, 4}},
		{"past_total", {0, 1, 3, 5}},
	}
	for c in cases {
		tab: text.Index_Table
		if terr := text.index_table_init(&tab, "a😀b", alloc); terr != .None {
			die(1, "MALFORMED_SETUP_ERR case=%s err=%v", c.name, terr)
		}
		units, err := text.caret_stop_units("a😀b", &tab, c.native, alloc)
		text.index_table_destroy(&tab)
		if err != .Inconsistent_Ranges || units != nil {
			die(1, "MALFORMED_MISMATCH case=%s want=Inconsistent_Ranges got=%v non_nil=%v", c.name, err, units != nil)
		}
		check_mem(track, c.name)
	}
	units_nil, err_nil := text.caret_stop_units("abc", nil, {0, 3}, alloc)
	if err_nil != .Bad_Input || units_nil != nil {
		die(1, "MALFORMED_MISMATCH case=nil_table want=Bad_Input got=%v non_nil=%v", err_nil, units_nil != nil)
	}
	check_mem(track, "nil_table")
}

section_alloc_sweep :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	long_s, lerr := strings.repeat("a😀e\u0301🇯🇵", 48, context.temp_allocator)
	if lerr != nil {
		die(1, "ALLOC_SWEEP_SETUP_ERR")
	}
	// Oracle offsets from the unchanged line path, copied to temp storage.
	line: text.Line
	if lerr2 := text.line_init(&line, long_s, "", 16.0, alloc); lerr2 != .None {
		die(1, "ALLOC_SWEEP_ORACLE_ERR err=%v", lerr2)
	}
	stops := text.line_stops(&line)
	oracle, oerr := make([]int, len(stops), context.temp_allocator)
	if oerr != nil {
		text.line_destroy(&line)
		die(1, "ALLOC_SWEEP_SETUP_ERR oracle")
	}
	for s_stop, i in stops {
		oracle[i] = s_stop.utf16_offset
	}
	text.line_destroy(&line)
	check_mem(track, "alloc_sweep_oracle")

	succeeded := false
	attempts := 0
	for limit in 0 ..< 512 {
		attempts += 1
		fa := Fail_Alloc{backing = alloc, remaining = limit}
		fail_alloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
		units, err := text.caret_boundaries(long_s, fail_alloc)
		if err == .None {
			if len(units) != len(oracle) {
				die(1, "ALLOC_SWEEP_MISMATCH_LEN limit=%d got=%d want=%d", limit, len(units), len(oracle))
			}
			for i in 0 ..< len(units) {
				if units[i] != oracle[i] {
					die(1, "ALLOC_SWEEP_MISMATCH_VAL limit=%d index=%d got=%d want=%d", limit, i, units[i], oracle[i])
				}
			}
			delete(units, fail_alloc)
			succeeded = true
			break
		}
		if err != .Allocation || units != nil {
			die(1, "ALLOC_SWEEP_MISMATCH limit=%d want=Allocation got=%v non_nil=%v", limit, err, units != nil)
		}
		check_mem(track, "alloc_sweep")
	}
	free_all(context.temp_allocator)
	if !succeeded {
		die(1, "ALLOC_SWEEP_NO_SUCCESS attempts=%d", attempts)
	}
	fmt.printfln("SWEEP_OK attempts=%d", attempts)
}

section_ownership :: proc(track: ^mem.Tracking_Allocator, alloc: runtime.Allocator) {
	buf, berr := make([]u8, 6, context.allocator)
	if berr != nil {
		die(1, "OWNERSHIP_SETUP_ERR")
	}
	copy(buf, "a😀b")
	s := string(buf)
	u1, e1 := text.caret_boundaries(s, alloc)
	if e1 != .None {
		die(1, "OWNERSHIP_MISMATCH case=first_call err=%v", e1)
	}
	u2, e2 := text.caret_boundaries(s, alloc)
	if e2 != .None {
		delete(u1, alloc)
		die(1, "OWNERSHIP_MISMATCH case=second_call err=%v", e2)
	}
	// Input mutation after return must not disturb either retained result.
	buf[0] = 'z'
	buf[1] = 'z'
	want := [4]int{0, 1, 3, 4}
	for i in 0 ..< 4 {
		if u1[i] != want[i] || u2[i] != want[i] {
			die(1, "OWNERSHIP_MISMATCH case=input_mutation index=%d u1=%d u2=%d want=%d", i, u1[i], u2[i], want[i])
		}
	}
	delete(buf, context.allocator)
	// Mutating one live result must not disturb the other.
	u1[1] = 99
	if u2[1] != 1 {
		die(1, "OWNERSHIP_MISMATCH case=aliasing u2=%d want=1", u2[1])
	}
	delete(u1, alloc)
	if u2[0] != 0 || u2[3] != 4 {
		die(1, "OWNERSHIP_MISMATCH case=delete_first")
	}
	delete(u2, alloc)
	// Reuse after cleanup.
	u3, e3 := text.caret_boundaries("🇯🇵🇺🇸", alloc)
	if e3 != .None || len(u3) != 3 || u3[0] != 0 || u3[1] != 4 || u3[2] != 8 {
		die(1, "OWNERSHIP_MISMATCH case=reuse err=%v units=%v", e3, u3)
	}
	delete(u3, alloc)
	check_mem(track, "ownership")
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	both_fail := 0
	cases := section_equivalence(&track, alloc, &both_fail)
	fmt.printfln("BOTH_FAIL cases=%d", both_fail)
	section_validation(&track, alloc)
	section_malformed(&track, alloc)
	section_alloc_sweep(&track, alloc)
	section_ownership(&track, alloc)

	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	if leaks != 0 || bad_frees != 0 {
		die(3, "MEM_ERR case=final leaks=%d bad_frees=%d", leaks, bad_frees)
	}
	fmt.printfln("CARET_EQUIVALENT cases=%d leaks=0 bad_frees=0", cases)
}
