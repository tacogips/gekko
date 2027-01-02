#+test
package gekko_text_index

import "core:testing"

@(test)
scalar_offsets_match_prefix_vectors :: proc(t: ^testing.T) {
	// Independent prefix pairs, including a boundary after each malformed byte.
	// strict_end is the last valid prefix before encountering malformed input.
	Case :: struct {
		text: string,
		pairs: [][2]int,
		strict_end: int,
	}
	cases := [?]Case{
		{"", {{0, 0}}, 0},
		{"ABC", {{0, 0}, {1, 1}, {2, 2}, {3, 3}}, 3},
		{"A😀B", {{0, 0}, {1, 1}, {5, 3}, {6, 4}}, 6},
		{"日é\x00\xef\xbf\xbd", {{0, 0}, {3, 1}, {4, 2}, {6, 3}, {7, 4}, {10, 5}}, 10},
		{"A\x80\x80B", {{0, 0}, {1, 1}, {2, 2}, {3, 3}, {4, 4}}, 1},
		{"A\xe2\x82", {{0, 0}, {1, 1}, {2, 2}, {3, 3}}, 1},
		{"\xc0\x80", {{0, 0}, {1, 1}, {2, 2}}, 0},
	}
	for c in cases {
		end := len(c.text)
		total := c.pairs[len(c.pairs) - 1][1]
		testing.expect_value(t, utf16_length(c.text), uint(total))
		testing.expect_value(t, byte_to_utf16(c.text, max(uint)), uint(total))
		testing.expect_value(t, utf16_to_byte(c.text, max(uint)), uint(end))
		offset, overshoot_exact := utf16_to_byte_exact(c.text, max(uint))
		testing.expect(t, offset == 0 && !overshoot_exact)
		for b in 0 ..< end + 2 {
			want := 0
			strict_units := 0
			strict := false
			for pair in c.pairs {
				if pair[0] == b && b <= c.strict_end {
					strict = true
					strict_units = pair[1]
				}
				if pair[0] <= b {want = pair[1]}
			}
			// At an isolated continuation the legacy byte request backs
			// up further than the decoder's replacement boundary.
			if (c.text == "A\x80\x80B" && (b == 1 || b == 2)) ||
			   (c.text == "\xc0\x80" && b == 1) {want = 0}
			if c.text == "A\xe2\x82" && b == 2 {want = 1}
			testing.expect_value(t, byte_to_utf16(c.text, uint(b)), uint(want))
			if b <= end {
				n, ok := utf16_length_checked(c.text[:b])
				testing.expect_value(t, ok, strict)
				testing.expect_value(t, n, strict_units)
			}
		}
		for u in 0 ..< total + 2 {
			want := 0
			exact := false
			for pair in c.pairs {
				if pair[1] <= u {want = pair[0]}
				if pair[1] == u {exact = true}
			}
			testing.expect_value(t, utf16_to_byte(c.text, uint(u)), uint(want))
			got, ok := utf16_to_byte_exact(c.text, uint(u))
			testing.expect_value(t, ok, exact)
			testing.expect_value(t, got, uint(want) if exact else 0)
		}
		if c.strict_end == end {
			table: Index_Table
			if !testing.expect_value(t, index_table_init_multiline(&table, c.text), Error.None) {continue}
			defer index_table_destroy(&table)
			for pair in c.pairs {
				b, u := pair[0], pair[1]
				testing.expect_value(t, byte_to_utf16(c.text, uint(b)), uint(table_byte_to_utf16(&table, b)))
				testing.expect_value(t, utf16_to_byte(c.text, uint(u)), uint(table_utf16_to_byte(&table, u)))
			}
		}
	}
}
