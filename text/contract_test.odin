#+build darwin
#+test
package gekko_text

// Contract, boundary and differential tests.
//
// Contract tests port the behaviors listed in design.md ("Rust contracts and client
// responsibilities") to Odin values. Boundary tests sit on the edges of UTF-8, the size
// limits and the scalar width classes. Differential tests compare the package against
// independent reference models written in this file: a linear scan for the prefix tables,
// and a backward-looking formulation of the glue rules. The last group compares Core Text
// line queries with the same references. Only the Core Text group needs fonts.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// ---------------------------------------------------------------------------------
// Reference models

@(private = "file")
Rng :: struct {
	state: u64,
}

@(private = "file")
rng_next :: proc(r: ^Rng) -> u64 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return r.state >> 33
}

@(private = "file")
SCALAR_POOL := [?]rune {
	'a', 'b', ' ', 0x00, 0xE9, 0x0301, 0x0308, 0x4E2D, 0x91CE, 0x1F600, 0x1F468, 0x1F469, 0x1F467,
	0x200D, 0x1F1EF, 0x1F1F5, 0x1F1FA, 0x1F1F8, 0x1F3FD, 0xFE0F, 0x20E3, 0x0031, 0x05E9, 0x05DC,
	0x0627, 0xFFFD, 0x20BB7, 0x10FFFF, 0x7FF, 0x800, 0xFFFF,
}

// Valid, hard-break-free random text of up to `max_len` scalars.
@(private = "file")
random_text :: proc(r: ^Rng, max_len: int) -> string {
	b := strings.builder_make()
	n := int(rng_next(r) % u64(max_len + 1))
	for _ in 0 ..< n {
		strings.write_rune(&b, SCALAR_POOL[int(rng_next(r) % u64(len(SCALAR_POOL)))])
	}
	return strings.to_string(b)
}

@(private = "file")
ref_runes :: proc(text: string) -> [dynamic]rune {
	rs: [dynamic]rune
	for r in text {
		append(&rs, r)
	}
	return rs
}

@(private = "file")
units_of :: proc(r: rune) -> int {
	return 2 if r >= 0x10000 else 1
}

// Floors to the start of the scalar containing byte b; clamps both ends.
@(private = "file")
ref_floor_byte :: proc(text: string, offset: int) -> int {
	b := max(offset, 0)
	at := 0
	for r in text {
		w := utf8.rune_size(r)
		if at + w > b {
			break
		}
		at += w
	}
	return at
}

@(private = "file")
ref_b2u :: proc(text: string, offset: int) -> int {
	b := max(offset, 0)
	at, u := 0, 0
	for r in text {
		w := utf8.rune_size(r)
		if at + w > b {
			break
		}
		at += w
		u += units_of(r)
	}
	return u
}

@(private = "file")
ref_u2b :: proc(text: string, offset: int) -> int {
	u := max(offset, 0)
	at, un := 0, 0
	for r in text {
		n := units_of(r)
		if un + n > u {
			break
		}
		at += utf8.rune_size(r)
		un += n
	}
	return at
}

@(private = "file")
ref_total_units :: proc(text: string) -> int {
	u := 0
	for r in text {
		u += units_of(r)
	}
	return u
}

// Whether the boundary before scalar k is allowed, formulated by looking backwards at the
// length of the regional-indicator run (the package scans forwards with a counter).
@(private = "file")
ref_allowed_scalar :: proc(rs: []rune, k: int) -> bool {
	if k <= 0 || k >= len(rs) {
		return true
	}
	r, p := rs[k], rs[k - 1]
	if is_extend(r) || p == 0x200D {
		return false
	}
	if is_regional_indicator(r) && is_regional_indicator(p) {
		run := 0
		for j := k - 1; j >= 0 && is_regional_indicator(rs[j]); j -= 1 {
			run += 1
		}
		return run % 2 == 0
	}
	return true
}

// allowed[b] for every byte offset b in 0..=len(text): true only at scalar starts that
// pass the reference glue rules (and at the end).
@(private = "file")
ref_stop_bytes :: proc(text: string) -> []bool {
	rs := ref_runes(text)
	defer delete(rs)
	out := make([]bool, len(text) + 1)
	at := 0
	for r, k in rs {
		out[at] = ref_allowed_scalar(rs[:], k)
		at += utf8.rune_size(r)
	}
	out[len(text)] = true
	return out
}

@(private = "file")
Counting_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

@(private = "file")
counting_alloc_proc :: proc(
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
	f := (^Counting_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// ---------------------------------------------------------------------------------
// Contract tests ported from the Rust references

@(test)
contract_range_endpoints_convert_independently :: proc(t: ^testing.T) {
	tab: Index_Table
	if !testing.expect_value(t, index_table_init(&tab, "a😀b"), Error.None) {
		return
	}
	defer index_table_destroy(&tab)

	// input.rs: in `a😀b`, bytes 1..5 are UTF-16 units 1..3.
	testing.expect_value(t, table_byte_to_utf16(&tab, 1), 1)
	testing.expect_value(t, table_byte_to_utf16(&tab, 5), 3)
	// Interior positions round down to the scalar start, in both directions.
	for b in 2 ..= 4 {
		testing.expect_value(t, table_byte_to_utf16(&tab, b), 1)
	}
	testing.expect_value(t, table_utf16_to_byte(&tab, 2), 1)
	// Clamp to the end.
	testing.expect_value(t, table_byte_to_utf16(&tab, 6), 4)
	testing.expect_value(t, table_byte_to_utf16(&tab, 1 << 40), 4)
	testing.expect_value(t, table_utf16_to_byte(&tab, 5), 6)

	// A half-open range converts endpoint by endpoint and stays ordered.
	for s in 0 ..= 7 {
		for e in s ..= 7 {
			us, ue := table_byte_to_utf16(&tab, s), table_byte_to_utf16(&tab, e)
			testing.expectf(t, us <= ue, "range %d..%d reversed: %d..%d", s, e, us, ue)
		}
	}
	// An interior start and end produce the same unit as the scalar start would.
	testing.expect_value(t, table_byte_to_utf16(&tab, 3), table_byte_to_utf16(&tab, 1))
}

@(test)
contract_pdfkit_utf16_ranges :: proc(t: ^testing.T) {
	// ingest/pdfkit_text.rs: in `𠮷野 Lean` the L starts at unit 4 and byte 8.
	text := "𠮷野 Lean"
	tab: Index_Table
	if !testing.expect_value(t, index_table_init(&tab, text), Error.None) {
		return
	}
	defer index_table_destroy(&tab)
	idx := strings.index(text, "L")
	testing.expect_value(t, idx, 8)
	testing.expect_value(t, table_byte_to_utf16(&tab, idx), 4)
	testing.expect_value(t, table_utf16_to_byte(&tab, 4), idx)
	// A match range [4, 8) in units is bytes [8, 12) of "Lean".
	testing.expect_value(t, table_utf16_to_byte(&tab, 8), len(text))
	// Units 1 is inside the supplementary scalar and rounds down to byte 0.
	testing.expect_value(t, table_utf16_to_byte(&tab, 1), 0)
	testing.expect_value(t, table_utf16_to_byte(&tab, 2), 4)
}

@(test)
contract_bukko_and_emaki_placement :: proc(t: ^testing.T) {
	m := Metrics {
		advance = 40,
		ascent  = 12,
		descent = 4,
		height  = 16,
	}
	// knowledge_paint.rs: label box is 1.25 x size; baseline centers ascent + descent.
	testing.expect_value(t, label_height(16), 20.0)
	testing.expect_value(t, baseline_y(m, 10, label_height(16)), 24.0)
	testing.expect_value(t, baseline_y(m, 0, 16), 12.0) // no slack: baseline at ascent
	testing.expect_value(t, centered_pen_x(m, 100), 80.0)
	// Emaki: pointer x minus pen x is line-local, adding the pen back round-trips.
	pen := centered_pen_x(m, 100)
	pointer := 91.5
	testing.expect_value(t, (pointer - pen) + pen, pointer)

	// Scale comes from actual extents, per axis.
	s, ok := scale_for_target(160, 64, 320, 128)
	testing.expect(t, ok)
	testing.expect_value(t, s, [2]f64{2, 2})
	s, ok = scale_for_target(160, 64, 160, 64)
	testing.expect(t, ok)
	testing.expect_value(t, s, [2]f64{1, 1})
	s, ok = scale_for_target(160, 64, 480, 128)
	testing.expect(t, ok)
	testing.expect_value(t, s, [2]f64{3, 2})

	_, ok = scale_for_target(0, 64, 320, 128)
	testing.expect(t, !ok)
	_, ok = scale_for_target(160, -1, 320, 128)
	testing.expect(t, !ok)
	_, ok = scale_for_target(160, 64, 0, 128)
	testing.expect(t, !ok)
	_, ok = scale_for_target(160, 64, 320, -4)
	testing.expect(t, !ok)
	_, ok = scale_for_target(math.nan_f64(), 64, 320, 128)
	testing.expect(t, !ok)
	_, ok = scale_for_target(math.inf_f64(1), 64, 320, 128)
	testing.expect(t, !ok)
}

// ---------------------------------------------------------------------------------
// Boundary tests

@(test)
boundary_utf8_acceptance_edges :: proc(t: ^testing.T) {
	good := [?]string {
		"\x7f", // U+007F
		"\xc2\x80", // U+0080, first two-byte scalar
		"\xdf\xbf", // U+07FF
		"\xe0\xa0\x80", // U+0800, first three-byte scalar
		"\xed\x9f\xbf", // U+D7FF, last before surrogates
		"\xee\x80\x80", // U+E000, first after surrogates
		"\xef\xbf\xbf", // U+FFFF
		"\xf0\x90\x80\x80", // U+10000, first supplementary scalar
		"\xf4\x8f\xbf\xbf", // U+10FFFF
		"\xc2\x86", // U+0086, next to NEL, is not a break
		"\xc2\x84", // U+0084
		"\xe2\x80\xa7", // U+2027, next to LS
		"\xe2\x80\xaa", // U+202A, after PS
		"\t", // tab is not a hard break
		"\x1c\x1d\x1e\x1f", // separators other than the listed breaks
	}
	for s in good {
		testing.expectf(t, validate_line_text(s) == .None, "%q should be accepted", s)
		testing.expectf(t, utf8_strict_valid(s), "%q should be strictly valid", s)
	}
	bad := [?]string {
		"\xed\xa0\x80", // U+D800
		"\xed\xbf\xbf", // U+DFFF
		"\xf4\x90\x80\x80", // U+110000
		"\xf5\x80\x80\x80", // invalid lead
		"\xc0\xaf", // overlong '/'
		"\xc1\xbf", // overlong U+007F
		"\xe0\x80\x80", // overlong
		"\xe0\x9f\xbf", // overlong U+07FF
		"\xf0\x80\x80\x80", // overlong
		"\xf0\x8f\xbf\xbf", // overlong U+FFFF
		"\xf8\x88\x80\x80\x80", // five-byte form
		"\x80", // lone continuation
		"\xe2\x82", // truncated three-byte
		"\xf0\x9f\x98", // truncated four-byte
	}
	for s in bad {
		testing.expectf(t, validate_line_text(s) == .Invalid_UTF8, "%q should be rejected", s)
		testing.expectf(t, !utf8_strict_valid(s), "%q should not be strictly valid", s)
	}
	// Invalid bytes win over a later hard break; a hard break before them is reported.
	testing.expect_value(t, validate_line_text("\xff\n"), Error.Invalid_UTF8)
	testing.expect_value(t, validate_line_text("\n\xff"), Error.Hard_Break)
}

@(test)
boundary_hard_breaks_everywhere :: proc(t: ^testing.T) {
	breaks := [?]rune{0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029}
	for br in breaks {
		testing.expect(t, is_hard_break(br))
		for place in 0 ..< 3 {
			b := strings.builder_make()
			defer strings.builder_destroy(&b)
			// place 0: break + "ab"; 1: "ab" + break; 2: "ab" + break + "ab".
			if place >= 1 {strings.write_string(&b, "ab")}
			strings.write_rune(&b, br)
			if place != 1 {strings.write_string(&b, "ab")}
			s := strings.to_string(b)
			testing.expectf(t, validate_line_text(s) == .Hard_Break, "%q at place %d", s, place)
			tab: Index_Table
			testing.expect(t, index_table_init(&tab, s) == .Hard_Break)
			testing.expect(t, tab.bytes == nil && tab.units == nil)
		}
	}
	// Every other scalar in the low planes is accepted (the break set is exactly seven).
	for i in 0 ..= 0x2100 {
		r := rune(i)
		if is_hard_break(r) {continue}
		b := strings.builder_make()
		strings.write_rune(&b, r)
		s := strings.to_string(b)
		testing.expectf(t, validate_line_text(s) == .None, "U+%04X should be accepted", i)
		strings.builder_destroy(&b)
	}
}

@(test)
boundary_text_length_limit :: proc(t: ^testing.T) {
	// The length check precedes decoding, so NUL padding (valid) exercises it cheaply.
	over := make([]u8, MAX_TEXT_BYTES + 1)
	defer delete(over)
	testing.expect_value(t, validate_line_text(string(over)), Error.Too_Large)
	tab: Index_Table
	testing.expect_value(t, index_table_init(&tab, string(over)), Error.Too_Large)
	testing.expect(t, tab.bytes == nil && tab.units == nil)

	exact := over[:MAX_TEXT_BYTES]
	testing.expect_value(t, validate_line_text(string(exact)), Error.None)
}

@(test)
boundary_single_scalar_width_classes :: proc(t: ^testing.T) {
	cases := [?]struct {
		r:     rune,
		bytes: int,
		units: int,
	} {
		{0x00, 1, 1},
		{0x7F, 1, 1},
		{0x80, 2, 1},
		{0x7FF, 2, 1},
		{0x800, 3, 1},
		{0xD7FF, 3, 1},
		{0xE000, 3, 1},
		{0xFFFF, 3, 1},
		{0x10000, 4, 2},
		{0x10FFFF, 4, 2},
	}
	for c in cases {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_rune(&b, c.r)
		s := strings.to_string(b)
		testing.expectf(t, len(s) == c.bytes, "U+%04X encodes to %d bytes", int(c.r), len(s))
		tab: Index_Table
		if !testing.expect_value(t, index_table_init(&tab, s), Error.None) {
			continue
		}
		testing.expect_value(t, len(tab.bytes), 2)
		testing.expect_value(t, tab.bytes[1], c.bytes)
		testing.expect_value(t, tab.units[1], c.units)
		// Every interior byte rounds down; the end is exact; nothing exceeds the end.
		for b in 0 ..< c.bytes {
			testing.expect_value(t, table_byte_to_utf16(&tab, b), 0)
		}
		testing.expect_value(t, table_byte_to_utf16(&tab, c.bytes), c.units)
		testing.expect_value(t, table_byte_to_utf16(&tab, c.bytes + 1), c.units)
		for u in 0 ..< c.units {
			testing.expect_value(t, table_utf16_to_byte(&tab, u), 0)
		}
		testing.expect_value(t, table_utf16_to_byte(&tab, c.units), c.bytes)
		testing.expect_value(t, table_utf16_to_byte(&tab, c.units + 1), c.bytes)
		index_table_destroy(&tab)
	}
}

@(test)
boundary_empty_and_destroyed_tables_are_total :: proc(t: ^testing.T) {
	tab: Index_Table
	// A zero table (never initialized) answers zero rather than indexing.
	testing.expect_value(t, table_byte_to_utf16(&tab, 5), 0)
	testing.expect_value(t, table_utf16_to_byte(&tab, 5), 0)
	_, ok := scalar_for_unit(&tab, 0)
	testing.expect(t, !ok)

	testing.expect_value(t, index_table_init(&tab, ""), Error.None)
	testing.expect_value(t, len(tab.bytes), 1)
	testing.expect_value(t, len(tab.units), 1)
	testing.expect_value(t, table_byte_to_utf16(&tab, max(int)), 0)
	testing.expect_value(t, table_utf16_to_byte(&tab, min(int)), 0)
	k, ok2 := scalar_for_unit(&tab, 0)
	testing.expect(t, ok2 && k == 0)
	_, ok2 = scalar_for_unit(&tab, 1)
	testing.expect(t, !ok2)
	_, ok2 = scalar_for_unit(&tab, -1)
	testing.expect(t, !ok2)

	// Destroy twice is safe and leaves a zero table.
	index_table_destroy(&tab)
	index_table_destroy(&tab)
	testing.expect(t, tab.bytes == nil && tab.units == nil)

	// A failed init leaves the record zero.
	testing.expect_value(t, index_table_init(&tab, "\xff"), Error.Invalid_UTF8)
	testing.expect(t, tab.bytes == nil && tab.units == nil)
}

@(test)
boundary_rank_function :: proc(t: ^testing.T) {
	col := [?]int{0, 1, 3, 4}
	testing.expect_value(t, rank_in(col[:], min(int)), 0)
	testing.expect_value(t, rank_in(col[:], -1), 0)
	testing.expect_value(t, rank_in(col[:], 0), 0)
	testing.expect_value(t, rank_in(col[:], 1), 1)
	testing.expect_value(t, rank_in(col[:], 2), 1)
	testing.expect_value(t, rank_in(col[:], 3), 2)
	testing.expect_value(t, rank_in(col[:], 4), 3)
	testing.expect_value(t, rank_in(col[:], 5), 3)
	testing.expect_value(t, rank_in(col[:], max(int)), 3)
	one := [?]int{0}
	testing.expect_value(t, rank_in(one[:], 10), 0)
	testing.expect_value(t, rank_in(nil, 10), 0)
}

@(test)
boundary_glue_runs_and_edges :: proc(t: ^testing.T) {
	// Regional-indicator runs pair from the start of each run, and a separator resets it.
	expect_ri :: proc(t: ^testing.T, s: string, want: []int) {
		tab: Index_Table
		if index_table_init(&tab, s) != .None {
			testing.fail_now(t, "init")
		}
		defer index_table_destroy(&tab)
		got, err := caret_stop_units(s, &tab, tab.units, context.allocator)
		defer delete(got)
		testing.expect_value(t, err, Error.None)
		if testing.expectf(t, len(got) == len(want), "%q: got %v want %v", s, got, want) {
			for v, i in want {
				testing.expectf(t, got[i] == v, "%q: got %v want %v", s, got, want)
			}
		}
	}
	expect_ri(t, "🇯", {0, 2})
	expect_ri(t, "🇯🇵🇺", {0, 4, 6})
	expect_ri(t, "🇯🇵🇺🇸🇯", {0, 4, 8, 10})
	expect_ri(t, "🇯a🇵", {0, 2, 3, 5})
	// A ZWJ glues to its base and to whatever follows, even a non-emoji: only 0 and the end.
	expect_ri(t, "a‍b", {0, 3})
	expect_ri(t, "a‍", {0, 2})
	// A leading extender is a stop at 0 only; the boundary after it is allowed.
	expect_ri(t, "́a", {0, 1, 2})
	// Stacked marks stay together.
	expect_ri(t, "é̈x", {0, 3, 4})
}

// ---------------------------------------------------------------------------------
// Differential tests (CPU)

@(test)
differential_random_tables_vs_linear_scan :: proc(t: ^testing.T) {
	rng := Rng {
		state = 0x9E3779B97F4A7C15,
	}
	for iter in 0 ..< 400 {
		text := random_text(&rng, 24)
		defer delete(text)
		tab: Index_Table
		if err := index_table_init(&tab, text); err != .None {
			// Only hard breaks or invalid text can fail; the pool has neither.
			testing.expectf(t, false, "iter %d init %q: %v", iter, text, err)
			continue
		}
		defer index_table_destroy(&tab)
		total := ref_total_units(text)
		testing.expect_value(t, tab.units[len(tab.units) - 1], total)
		testing.expect_value(t, tab.bytes[len(tab.bytes) - 1], len(text))

		for b in -2 ..= len(text) + 2 {
			got, want := table_byte_to_utf16(&tab, b), ref_b2u(text, b)
			testing.expectf(t, got == want, "iter %d %q byte %d: got %d want %d", iter, text, b, got, want)
			// Floor then convert equals convert (rounding is idempotent).
			fb := ref_floor_byte(text, b)
			testing.expectf(t, table_byte_to_utf16(&tab, fb) == got, "iter %d byte %d floor mismatch", iter, b)
		}
		for u in -2 ..= total + 2 {
			got, want := table_utf16_to_byte(&tab, u), ref_u2b(text, u)
			testing.expectf(t, got == want, "iter %d %q unit %d: got %d want %d", iter, text, u, got, want)
		}

		// Lean-model properties: G(F(b)) = floor(b), F(G(u)) = floor(u), exact on stops.
		for b in 0 ..= len(text) {
			f := table_byte_to_utf16(&tab, b)
			g := table_utf16_to_byte(&tab, f)
			testing.expectf(t, g == ref_floor_byte(text, b), "iter %d G(F(%d)) = %d", iter, b, g)
			testing.expectf(t, table_byte_to_utf16(&tab, g) == f, "iter %d F idempotence at %d", iter, b)
		}
		for u in 0 ..= total {
			g := table_utf16_to_byte(&tab, u)
			f := table_byte_to_utf16(&tab, g)
			testing.expectf(t, f <= u && u - f <= 1, "iter %d F(G(%d)) = %d not within one unit", iter, u, f)
			testing.expectf(t, table_utf16_to_byte(&tab, f) == g, "iter %d G idempotence at %d", iter, u)
		}
		// Monotonic.
		for b in 1 ..= len(text) {
			testing.expect(t, table_byte_to_utf16(&tab, b) >= table_byte_to_utf16(&tab, b - 1))
		}
		for u in 1 ..= total {
			testing.expect(t, table_utf16_to_byte(&tab, u) >= table_utf16_to_byte(&tab, u - 1))
		}
	}
}

@(test)
differential_glue_vs_backward_reference :: proc(t: ^testing.T) {
	rng := Rng {
		state = 0xD1B54A32D192ED03,
	}
	for iter in 0 ..< 400 {
		text := random_text(&rng, 20)
		defer delete(text)
		tab: Index_Table
		if index_table_init(&tab, text) != .None {
			testing.expectf(t, false, "iter %d init failed for %q", iter, text)
			continue
		}
		defer index_table_destroy(&tab)
		rs := ref_runes(text)
		defer delete(rs)

		// Native boundaries: a random subset of scalar starts including both ends.
		native: [dynamic]int
		defer delete(native)
		last := len(tab.units) - 1
		for k in 0 ..= last {
			if k == 0 || k == last || rng_next(&rng) % 3 != 0 {
				append(&native, tab.units[k])
			}
		}
		got, err := caret_stop_units(text, &tab, native[:], context.allocator)
		if !testing.expectf(t, err == .None, "iter %d %q: %v", iter, text, err) {
			continue
		}
		defer delete(got)

		// Expected: native boundaries whose scalar index passes the reference rules.
		want: [dynamic]int
		defer delete(want)
		for u in native {
			k := 0
			for tab.units[k] != u {k += 1}
			if ref_allowed_scalar(rs[:], k) {
				append(&want, u)
			}
		}
		if testing.expectf(t, len(got) == len(want), "iter %d %q: got %v want %v", iter, text, got, want) {
			for v, i in want {
				testing.expectf(t, got[i] == v, "iter %d %q: got %v want %v", iter, text, got, want)
			}
		}
		testing.expect(t, got[0] == 0 && got[len(got) - 1] == tab.units[last])
	}
}

@(test)
differential_glue_never_splits_surrogates :: proc(t: ^testing.T) {
	rng := Rng {
		state = 0x2545F4914F6CDD1D,
	}
	for iter in 0 ..< 200 {
		text := random_text(&rng, 16)
		defer delete(text)
		tab: Index_Table
		if index_table_init(&tab, text) != .None {
			continue
		}
		defer index_table_destroy(&tab)
		stops, err := caret_stop_units(text, &tab, tab.units, context.allocator)
		if err != .None {
			testing.expectf(t, false, "iter %d: %v", iter, err)
			continue
		}
		defer delete(stops)
		for u in stops {
			_, ok := scalar_for_unit(&tab, u)
			testing.expectf(t, ok, "iter %d %q: stop %d is inside a scalar", iter, text, u)
			// The byte conversion of a stop is exact (not rounded).
			b := table_utf16_to_byte(&tab, u)
			testing.expect_value(t, table_byte_to_utf16(&tab, b), u)
		}
	}
}

// ---------------------------------------------------------------------------------
// Allocation failure and leak tests (CPU)

@(test)
failing_allocator_unwinds_tables_and_stops :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	text := "a😀b🇯🇵é"
	reached_end := false
	for limit in 0 ..< 16 {
		fa := Counting_Alloc {
			backing   = mem.tracking_allocator(&track),
			remaining = limit,
		}
		alloc := runtime.Allocator {
			procedure = counting_alloc_proc,
			data      = &fa,
		}
		tab: Index_Table
		err := index_table_init(&tab, text, alloc)
		if err == .None {
			stops, serr := caret_stop_units(text, &tab, tab.units, alloc)
			testing.expectf(t, serr == .None || serr == .Allocation, "limit %d: %v", limit, serr)
			if serr == .None {
				reached_end = true
				delete(stops, alloc)
			} else {
				testing.expect(t, stops == nil)
			}
			index_table_destroy(&tab)
		} else {
			testing.expectf(t, err == .Allocation, "limit %d: %v", limit, err)
			testing.expect(t, tab.bytes == nil && tab.units == nil)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "limit %d leaked %d allocations", limit, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
	testing.expect(t, reached_end, "an unconstrained run must complete")
}

@(test)
repeated_table_teardown_leaves_no_allocations :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)
	for _ in 0 ..< 50 {
		tab: Index_Table
		testing.expect_value(t, index_table_init(&tab, "a😀b שלום 👨‍👩‍👧", alloc), Error.None)
		stops, err := caret_stop_units("a😀b שלום 👨‍👩‍👧", &tab, tab.units, alloc)
		testing.expect_value(t, err, Error.None)
		delete(stops, alloc)
		index_table_destroy(&tab)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ---------------------------------------------------------------------------------
// Differential tests against Core Text queries

@(private = "file")
CT_SAMPLES := [?]string {
	"",
	"abc",
	"a😀b",
	"𠮷野 Lean",
	"éx",
	"🇯🇵🇺🇸",
	"👍🏽!",
	"👨‍👩‍👧x",
	"שלום abc",
	"abc שלום def",
	"fi fl  ",
}

@(test)
differential_line_stops_vs_references :: proc(t: ^testing.T) {
	for s in CT_SAMPLES {
		line: Line
		if err := line_init(&line, s, "", 16); !testing.expectf(t, err == .None, "line_init %q: %v", s, err) {
			continue
		}
		defer line_destroy(&line)
		ref_ok := ref_stop_bytes(s)
		defer delete(ref_ok)
		total := ref_total_units(s)

		stops := line_stops(&line)
		if !testing.expectf(t, len(stops) >= 1, "%q has no stops", s) {
			continue
		}
		testing.expect_value(t, stops[0].byte_offset, 0)
		testing.expect_value(t, stops[len(stops) - 1].byte_offset, len(s))
		testing.expect_value(t, stops[len(stops) - 1].utf16_offset, total)
		for st, i in stops {
			testing.expectf(t, ref_ok[st.byte_offset], "%q: stop byte %d is not a reference stop", s, st.byte_offset)
			testing.expectf(t, st.utf16_offset == ref_b2u(s, st.byte_offset), "%q: stop %d utf16 %d", s, st.byte_offset, st.utf16_offset)
			testing.expectf(t, finite(st.primary) && finite(st.secondary), "%q: stop %d not finite", s, i)
			if i > 0 {
				testing.expectf(t, st.byte_offset > stops[i - 1].byte_offset, "%q: stops not increasing", s)
			}
		}

		// caret_at floors to the greatest stop <= clamp(b), and that stop is a reference stop.
		for b in -2 ..= len(s) + 2 {
			c, err := caret_at(&line, b)
			if !testing.expectf(t, err == .None, "%q caret_at(%d): %v", s, b, err) {
				continue
			}
			clamped := min(max(b, 0), len(s))
			want := 0
			for st in stops {
				if st.byte_offset <= clamped {
					want = st.byte_offset
				}
			}
			testing.expectf(t, c.byte_offset == want, "%q caret_at(%d) = %d want %d", s, b, c.byte_offset, want)
			testing.expectf(t, ref_ok[c.byte_offset], "%q caret_at(%d) -> unsafe %d", s, b, c.byte_offset)
			testing.expectf(t, c.utf16_offset == ref_b2u(s, c.byte_offset), "%q caret_at(%d) utf16 %d", s, b, c.utf16_offset)
			testing.expectf(t, finite(c.x), "%q caret_at(%d) x not finite", s, b)
		}

		// Every hit lands on a reference stop with consistent UTF-16 offset.
		m := line_metrics(&line)
		steps := int((m.advance + 20) * 2) + 1
		for i in 0 ..< steps {
			x := -10 + f64(i) * 0.5
			c, err := hit_test(&line, x)
			if !testing.expectf(t, err == .None, "%q hit_test(%v): %v", s, x, err) {
				continue
			}
			testing.expectf(t, ref_ok[c.byte_offset], "%q hit_test(%v) -> unsafe byte %d", s, x, c.byte_offset)
			testing.expectf(t, c.utf16_offset == ref_b2u(s, c.byte_offset), "%q hit_test(%v) utf16 %d", s, x, c.utf16_offset)
		}
	}
}

@(test)
differential_line_conversions_vs_references :: proc(t: ^testing.T) {
	for s in CT_SAMPLES {
		line: Line
		if line_init(&line, s, "", 12) != .None {
			testing.expectf(t, false, "line_init %q", s)
			continue
		}
		defer line_destroy(&line)
		total := ref_total_units(s)
		for b in -2 ..= len(s) + 2 {
			testing.expectf(t, byte_to_utf16(&line, b) == ref_b2u(s, b), "%q byte %d", s, b)
		}
		for u in -2 ..= total + 2 {
			testing.expectf(t, utf16_to_byte(&line, u) == ref_u2b(s, u), "%q unit %d", s, u)
		}
		testing.expect_value(t, byte_to_utf16(&line, max(int)), total)
		testing.expect_value(t, utf16_to_byte(&line, max(int)), len(s))
	}
}

@(test)
boundary_line_rejects_bad_input_without_residue :: proc(t: ^testing.T) {
	bad_sizes := [?]f64{0, -1, math.nan_f64(), math.inf_f64(1), math.inf_f64(-1), MAX_FONT_SIZE * 2}
	for size in bad_sizes {
		line: Line
		err := line_init(&line, "abc", "", size)
		testing.expectf(t, err == .Bad_Size || err == .Too_Large, "size %v: %v", size, err)
		testing.expect(t, !line.ready && line.stops == nil && line.table.bytes == nil)
	}
	{
		line: Line
		testing.expect_value(t, line_init(&line, "a\nb", "", 12), Error.Hard_Break)
		testing.expect(t, !line.ready)
	}
	{
		line: Line
		testing.expect_value(t, line_init(&line, "abc", "\xff", 12), Error.Invalid_UTF8)
		testing.expect(t, !line.ready)
	}
	{
		// A not-ready line fails every query closed.
		line: Line
		_, err := caret_at(&line, 0)
		testing.expect_value(t, err, Error.Not_Ready)
		_, err = hit_test(&line, 0)
		testing.expect(t, err == .Not_Ready || err == .Bad_Input)
	}
	{
		// Extremes of the accepted size range shape.
		line: Line
		testing.expect_value(t, line_init(&line, "Mg", "", 1), Error.None)
		line_destroy(&line)
		testing.expect_value(t, line_init(&line, "Mg", "", MAX_FONT_SIZE), Error.None)
		line_destroy(&line)
	}
}
