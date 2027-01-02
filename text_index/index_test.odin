#+test
package gekko_text_index

import "core:testing"
import "core:unicode/utf8"

@(private = "file")
SAMPLES := [?]string {
	"",
	"abc",
	"a\x00b",
	"a😀b",
	"𠮷野 Lean",
	"éx", // decomposed accent
	"🇯🇵🇺🇸",
	"🇯🇵🇺",
	"👍🏽!",
	"👨‍👩‍👧x",
	"1️⃣z",
	"\xef\xbf\xbd", // encoded U+FFFD is valid
	"שלום abc",
	"野球",
	"ffi fl  ",
}

// Independent reference: walk scalars and keep the last prefix pair <= input.
@(private = "file")
lin_b2u :: proc(text: string, offset: int) -> int {
	b := max(offset, 0)
	bo, u := 0, 0
	for r in text {
		w := utf8.rune_size(r)
		if bo + w > b {
			break
		}
		bo += w
		u += 2 if r >= 0x10000 else 1
	}
	return u
}

@(private = "file")
lin_u2b :: proc(text: string, offset: int) -> int {
	u := max(offset, 0)
	bo, un := 0, 0
	for r in text {
		w := utf8.rune_size(r)
		n := 2 if r >= 0x10000 else 1
		if un + n > u {
			break
		}
		bo += w
		un += n
	}
	return bo
}

@(test)
index_matches_linear_scan :: proc(t: ^testing.T) {
	for s in SAMPLES {
		tab: Index_Table
		err := index_table_init(&tab, s)
		if !testing.expectf(t, err == .None, "init %q: %v", s, err) {
			continue
		}
		defer index_table_destroy(&tab)
		for b in -2 ..= len(s) + 2 {
			got := table_byte_to_utf16(&tab, b)
			want := lin_b2u(s, b)
			testing.expectf(t, got == want, "%q byte %d: got %d want %d", s, b, got, want)
		}
		total := tab.units[len(tab.units) - 1]
		for u in -2 ..= total + 2 {
			got := table_utf16_to_byte(&tab, u)
			want := lin_u2b(s, u)
			testing.expectf(t, got == want, "%q unit %d: got %d want %d", s, u, got, want)
		}
		// Extremes clamp.
		testing.expect_value(t, table_byte_to_utf16(&tab, max(int)), total)
		testing.expect_value(t, table_byte_to_utf16(&tab, min(int)), 0)
		testing.expect_value(t, table_utf16_to_byte(&tab, max(int)), len(s))
		testing.expect_value(t, table_utf16_to_byte(&tab, min(int)), 0)
	}
}

@(test)
index_known_values :: proc(t: ^testing.T) {
	tab: Index_Table
	testing.expect_value(t, index_table_init(&tab, "a😀b"), Error.None)
	// Bytes 1..5 are UTF-16 units 1..3; byte 3 and unit 2 are inside the emoji.
	testing.expect_value(t, table_byte_to_utf16(&tab, 1), 1)
	testing.expect_value(t, table_byte_to_utf16(&tab, 5), 3)
	testing.expect_value(t, table_byte_to_utf16(&tab, 3), 1)
	testing.expect_value(t, table_utf16_to_byte(&tab, 2), 1)
	testing.expect_value(t, table_utf16_to_byte(&tab, 3), 5)
	index_table_destroy(&tab)

	testing.expect_value(t, index_table_init(&tab, "𠮷野 Lean"), Error.None)
	// The L starts at UTF-16 unit 4 and byte 8.
	testing.expect_value(t, table_utf16_to_byte(&tab, 4), 8)
	testing.expect_value(t, table_byte_to_utf16(&tab, 8), 4)
	index_table_destroy(&tab)
}

@(test)
index_table_is_strictly_increasing :: proc(t: ^testing.T) {
	for s in SAMPLES {
		tab: Index_Table
		if index_table_init(&tab, s) != .None {
			testing.fail_now(t, "init failed")
		}
		defer index_table_destroy(&tab)
		testing.expect_value(t, tab.bytes[0], 0)
		testing.expect_value(t, tab.units[0], 0)
		testing.expect_value(t, tab.bytes[len(tab.bytes) - 1], len(s))
		for i in 1 ..< len(tab.bytes) {
			testing.expectf(t, tab.bytes[i] > tab.bytes[i - 1], "%q bytes not increasing at %d", s, i)
			testing.expectf(t, tab.units[i] > tab.units[i - 1], "%q units not increasing at %d", s, i)
		}
	}
}

@(test)
validation_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, validate_line_text("plain"), Error.None)
	testing.expect_value(t, validate_line_text("nul\x00inside"), Error.None)
	testing.expect_value(t, validate_line_text("\xef\xbf\xbd"), Error.None)
	testing.expect_value(t, validate_line_text(""), Error.None)

	bad := [?]string {
		"\xff",
		"\xc0\x80", // overlong NUL
		"\xed\xa0\x80", // UTF-16 surrogate encoded
		"\xf4\x90\x80\x80", // above U+10FFFF
		"\xe3\x81", // truncated
		"a\x80b", // stray continuation
	}
	for s in bad {
		testing.expectf(t, validate_line_text(s) == .Invalid_UTF8, "%q should be invalid", s)
		testing.expectf(t, !utf8_strict_valid(s), "%q should not be strictly valid", s)
		tab: Index_Table
		testing.expect(t, index_table_init(&tab, s) == .Invalid_UTF8)
	}

	breaks := [?]string{"a\nb", "a\x0bb", "a\x0cb", "a\rb", "a\u0085b", "a b", "a b", "\r\n"}
	for s in breaks {
		testing.expectf(t, validate_line_text(s) == .Hard_Break, "%q should be a hard break", s)
	}
}

@(test)
multiline_index_boundaries_and_validation :: proc(t: ^testing.T) {
	s := "日\n\v\f\r\u0085\u2028\u2029😀\x00�"
	tab: Index_Table
	err := index_table_init_multiline(&tab, s)
	if testing.expectf(t, err == .None, "multiline init: %v", err) {
		for b in -1 ..= len(s) + 1 {
			testing.expect_value(t, table_byte_to_utf16(&tab, b), lin_b2u(s, b))
		}
		for u in -1 ..= tab.units[len(tab.units)-1] + 1 {
			testing.expect_value(t, table_utf16_to_byte(&tab, u), lin_u2b(s, u))
		}
		index_table_destroy(&tab)
	}
	testing.expect_value(t, index_table_init(&tab, s), Error.Hard_Break)
	invalid_inputs := [?]string{"\xc0\x80", "\xe2\x82", "\xed\xa0\x80", "\xf4\x90\x80\x80"}
	for invalid in invalid_inputs {
		testing.expect_value(t, index_table_init_multiline(&tab, invalid), Error.Invalid_UTF8)
	}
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
scalar_lookup_rejects_surrogate_interior :: proc(t: ^testing.T) {
	table: Index_Table
	if !testing.expect_value(t, index_table_init(&table, "a😀b"), Error.None) {
		return
	}
	defer index_table_destroy(&table)
	_, exact := scalar_for_unit(&table, 2)
	testing.expect(t, !exact, "a surrogate interior is not a scalar start")
}

@(test)
index_lookup_counts_comparisons :: proc(t: ^testing.T) {
	value: [1024]byte
	for &b in value {
		b = 'a'
	}
	table: Index_Table
	if !testing.expect_value(t, index_table_init(&table, string(value[:])), Error.None) {
		return
	}
	defer index_table_destroy(&table)
	comparisons = 0
	testing.expect_value(t, table_byte_to_utf16(&table, 511), 511)
	testing.expect(t, comparisons > 0)
}
