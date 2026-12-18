#+build darwin
#+test
package gekko_text

// Independent regression tests for caret_boundaries (see
// text/boundaries/design.md and text/boundaries/tests.md). The public
// consumer in text/boundaries/consumer runs the same matrix as a standalone
// binary in debug and speed modes; these tests run inside `odin test text`
// against the unchanged line_init + line_stops oracle.
// Every case runs under a tracking allocator and must leave zero leaks and
// zero bad frees. Cases where the oracle itself fails closed with
// Inconsistent_Ranges (a combining mark after a regional-indicator pair)
// must fail identically through the public API and are counted separately,
// never silently skipped.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
cb_check_mem :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, name: string) {
	testing.expectf(t, len(track.allocation_map) == 0, "%s leaked %d allocations", name, len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "%s had %d bad frees", name, len(track.bad_free_array))
}

// True when both paths succeeded and matched every offset.
@(private = "file")
cb_expect_equiv :: proc(
	t: ^testing.T,
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	name: string,
	s: string,
) -> bool {
	line: Line
	if lerr := line_init(&line, s, "", 16.0, alloc); lerr != .None {
		if lerr != .Inconsistent_Ranges {
			testing.expectf(t, false, "%s oracle line_init err=%v s=%q", name, lerr, s)
			return false
		}
		line_destroy(&line)
		units_b, uerr_b := caret_boundaries(s, alloc)
		testing.expectf(t, uerr_b == .Inconsistent_Ranges && units_b == nil, "%s both-fail want Inconsistent_Ranges got=%v non_nil=%v s=%q", name, uerr_b, units_b != nil, s)
		cb_check_mem(t, track, name)
		return false
	}
	units, uerr := caret_boundaries(s, alloc)
	if !testing.expectf(t, uerr == .None, "%s caret_boundaries err=%v", name, uerr) {
		line_destroy(&line)
		return false
	}
	stops := line_stops(&line)
	if !testing.expectf(t, len(units) == len(stops), "%s len got=%d want=%d", name, len(units), len(stops)) {
		delete(units, alloc)
		line_destroy(&line)
		cb_check_mem(t, track, name)
		return false
	}
	for i in 0 ..< len(units) {
		testing.expectf(t, units[i] == stops[i].utf16_offset, "%s index=%d got=%d want=%d", name, i, units[i], stops[i].utf16_offset)
	}
	delete(units, alloc)
	line_destroy(&line)
	cb_check_mem(t, track, name)
	return true
}

@(test)
boundaries_equivalent_named_matrix :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Case :: struct {
		name: string,
		s:    string,
	}
	cases := [?]Case {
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
	equiv := 0
	for c in cases {
		if cb_expect_equiv(t, &track, alloc, c.name, c.s) {
			equiv += 1
		}
	}
	// Long input grows the native composed list past its initial capacity.
	long_s, lerr := strings.repeat("a😀b", 200, context.temp_allocator)
	testing.expect(t, lerr == .None)
	if cb_expect_equiv(t, &track, alloc, "long_growth", long_s) {
		equiv += 1
	}
	testing.expectf(t, equiv >= 36, "named equivalence cases=%d, want >=36", equiv)
}

@(private = "file")
CB_TOKENS := [?]string {
	"a", "bc", " ", "\u00E9", "e\u0301", "😀", "👍🏽", "🏽",
	"👨\u200D👩\u200D👧", "🇯🇵", "🇺", "🇸", "שלום", "野球",
	"\u0301", "\u200D", "\u200C", "\uFE0F", "1\uFE0F\u20E3",
	"a\x00b", "\uFFFD", "\uFB01", "ffi", "か\u3099",
	"\u1100\u1161", "\u0E01\u0E33", "XYZ", "𠮷",
}

@(private = "file")
Cb_Rng :: struct {
	state: u64,
}

@(private = "file")
cb_rng_next :: proc(r: ^Cb_Rng) -> u64 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return r.state >> 33
}

@(test)
boundaries_generated_equivalence :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	rng := Cb_Rng{state = 0xC0FFEE123456789}
	equiv := 0
	both_fail := 0
	for i in 0 ..< 140 {
		b := strings.builder_make(context.temp_allocator)
		n := 1 + int(cb_rng_next(&rng) % 12)
		for _ in 0 ..< n {
			strings.write_string(&b, CB_TOKENS[int(cb_rng_next(&rng) % u64(len(CB_TOKENS)))])
		}
		s := strings.to_string(b)
		name_buf := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&name_buf, "generated_%03d", i)
		if cb_expect_equiv(t, &track, alloc, strings.to_string(name_buf), s) {
			equiv += 1
		} else {
			both_fail += 1
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, equiv >= 100, "generated equivalence cases=%d, want >=100 (both_fail=%d)", equiv, both_fail)
}

@(test)
boundaries_validation_matrix :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Bad_Case :: struct {
		name: string,
		s:    string,
		want: Error,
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
		{"hard_break_at_end", "abc\n", .Hard_Break},
		{"hard_break_crlf", "\r\n", .Hard_Break},
		{"native_inconsistent_flag_extend", "🇯🇵\u0301", .Inconsistent_Ranges},
	}
	for c in bad {
		units, err := caret_boundaries(c.s, alloc)
		testing.expectf(t, err == c.want && units == nil, "%s want=%v got=%v non_nil=%v", c.name, c.want, err, units != nil)
		cb_check_mem(t, &track, c.name)
	}

	// Exact limit passes validation; one byte over is Too_Large end-to-end.
	exact_buf, eerr := make([]u8, MAX_TEXT_BYTES, context.allocator)
	testing.expect(t, eerr == .None)
	for &b in exact_buf {
		b = 'a'
	}
	testing.expectf(t, validate_line_text(string(exact_buf)) == .None, "exact_limit want=None")
	delete(exact_buf, context.allocator)
	over_buf, oerr := make([]u8, MAX_TEXT_BYTES + 1, context.allocator)
	testing.expect(t, oerr == .None)
	for &b in over_buf {
		b = 'a'
	}
	units2, err2 := caret_boundaries(string(over_buf), alloc)
	delete(over_buf, context.allocator)
	testing.expectf(t, err2 == .Too_Large && units2 == nil, "over_limit want=Too_Large got=%v non_nil=%v", err2, units2 != nil)
	cb_check_mem(t, &track, "over_limit")
}

@(private = "file")
Cb_Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

@(private = "file")
cb_fail_alloc_proc :: proc(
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
	f := (^Cb_Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
boundaries_allocation_failure_sweep :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	long_s, lerr := strings.repeat("a😀e\u0301🇯🇵", 48, context.temp_allocator)
	testing.expect(t, lerr == .None)

	line: Line
	testing.expect_value(t, line_init(&line, long_s, "", 16.0, alloc), Error.None)
	stops := line_stops(&line)
	oracle, oerr := make([]int, len(stops), context.temp_allocator)
	testing.expect(t, oerr == .None)
	for st, i in stops {
		oracle[i] = st.utf16_offset
	}
	line_destroy(&line)
	cb_check_mem(t, &track, "sweep_oracle")

	succeeded := false
	failures := 0
	for limit in 0 ..< 512 {
		fa := Cb_Fail_Alloc{backing = alloc, remaining = limit}
		fail_alloc := runtime.Allocator{procedure = cb_fail_alloc_proc, data = &fa}
		units, err := caret_boundaries(long_s, fail_alloc)
		if err == .None {
			testing.expectf(t, len(units) == len(oracle), "limit=%d success len got=%d want=%d", limit, len(units), len(oracle))
			for i in 0 ..< min(len(units), len(oracle)) {
				testing.expectf(t, units[i] == oracle[i], "limit=%d index=%d got=%d want=%d", limit, i, units[i], oracle[i])
			}
			delete(units, fail_alloc)
			succeeded = true
			break
		}
		failures += 1
		testing.expectf(t, err == .Allocation && units == nil, "limit=%d want=Allocation got=%v non_nil=%v", limit, err, units != nil)
		testing.expectf(t, len(track.allocation_map) == 0, "limit=%d leaked %d", limit, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "limit=%d bad frees", limit)
	}
	testing.expect(t, succeeded, "allocation sweep must reach success within 512 limits")
	testing.expectf(t, failures >= 1, "allocation sweep exercised no failures (attempts=%d)", failures + 1)
}

@(test)
boundaries_malformed_native_ranges :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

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
		tab: Index_Table
		testing.expect_value(t, index_table_init(&tab, "a😀b", alloc), Error.None)
		units, err := caret_stop_units("a😀b", &tab, c.native, alloc)
		index_table_destroy(&tab)
		testing.expectf(t, err == .Inconsistent_Ranges && units == nil, "%s want=Inconsistent_Ranges got=%v non_nil=%v", c.name, err, units != nil)
		cb_check_mem(t, &track, c.name)
	}
	units_nil, err_nil := caret_stop_units("abc", nil, {0, 3}, alloc)
	testing.expectf(t, err_nil == .Bad_Input && units_nil == nil, "nil_table want=Bad_Input got=%v non_nil=%v", err_nil, units_nil != nil)
	cb_check_mem(t, &track, "nil_table")
}

@(test)
boundaries_ownership_and_reuse :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	buf, berr := make([]u8, 6, context.allocator)
	testing.expect(t, berr == .None)
	copy(buf, "a😀b")
	s := string(buf)
	u1, e1 := caret_boundaries(s, alloc)
	testing.expect_value(t, e1, Error.None)
	u2, e2 := caret_boundaries(s, alloc)
	testing.expect_value(t, e2, Error.None)
	if e1 != .None || e2 != .None || len(u1) != 4 || len(u2) != 4 {
		if u1 != nil {
			delete(u1, alloc)
		}
		if u2 != nil {
			delete(u2, alloc)
		}
		delete(buf, context.allocator)
		return
	}
	buf[0] = 'z'
	buf[1] = 'z'
	want := [4]int{0, 1, 3, 4}
	for i in 0 ..< 4 {
		testing.expectf(t, u1[i] == want[i] && u2[i] == want[i], "input_mutation index=%d u1=%d u2=%d want=%d", i, u1[i], u2[i], want[i])
	}
	delete(buf, context.allocator)
	if len(u1) == 4 {
		u1[1] = 99
	}
	testing.expectf(t, len(u2) == 4 && u2[1] == 1, "aliasing u2=%v", u2)
	delete(u1, alloc)
	testing.expectf(t, len(u2) == 4 && u2[0] == 0 && u2[3] == 4, "delete_first u2=%v", u2)
	delete(u2, alloc)

	u3, e3 := caret_boundaries("🇯🇵🇺🇸", alloc)
	testing.expectf(t, e3 == .None && len(u3) == 3 && u3[0] == 0 && u3[1] == 4 && u3[2] == 8, "reuse err=%v units=%v", e3, u3)
	if u3 != nil {
		delete(u3, alloc)
	}
	cb_check_mem(t, &track, "ownership")
}
