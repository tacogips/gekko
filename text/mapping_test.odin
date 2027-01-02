#+build darwin
#+test
package gekko_text

import "core:log"
import "core:strings"
import "core:testing"

// Mapping the caret stops of a line to scalars walks the table once instead of searching it
// for every stop.
@(test)
line_stops_map_in_one_pass :: proc(t: ^testing.T) {
	for n in ([3]int{1024, 2048, 4096}) {
		value := strings.repeat("a", n, context.temp_allocator)
		line: Line
		mapping_work = {}
		reset_index_comparisons()
		if !testing.expect_value(t, line_init(&line, value, "", 16), Error.None) {
			return
		}
		got := mapping_work
		comparisons := index_comparisons()
		log.infof("%d characters: %d rank comparisons, %d advances", n, comparisons, got.advances)
		testing.expect_value(t, comparisons, 0)
		testing.expectf(t, got.advances <= n, "%d characters: %d advances", n, got.advances)
		testing.expectf(t, got.advances >= n - 1, "%d characters: the counter did not count", n)
		testing.expect_value(t, len(line_stops(&line)), n + 1)
		line_destroy(&line)
	}
}

@(test)
line_stop_offsets_agree_with_the_table :: proc(t: ^testing.T) {
	for value in ([]string{"a😀b", "こんにちはカナ漢字", "e\u0301x👨\u200D👩\u200D👧 שלום abc", "が\u3099😀\u0301z"}) {
		line: Line
		if !testing.expect_value(t, line_init(&line, value, "", 16), Error.None) {
			return
		}
		defer line_destroy(&line)
		stops := line_stops(&line)
		for stop, i in stops {
			testing.expect_value(t, stop.byte_offset, table_utf16_to_byte(&line.table, stop.utf16_offset))
			testing.expect_value(t, stop.utf16_offset, table_byte_to_utf16(&line.table, stop.byte_offset))
			testing.expect(t, i == 0 || stop.utf16_offset > stops[i - 1].utf16_offset)
		}
		testing.expect_value(t, stops[len(stops) - 1].byte_offset, len(value))
	}
}

// Only an exact scalar start at or after the cursor is accepted.
@(test)
caret_cursor_rejects_inconsistent_units :: proc(t: ^testing.T) {
	table: Index_Table
	testing.expect_value(t, index_table_init(&table, "a😀b"), Error.None)
	defer index_table_destroy(&table)
	k, ok := advance_to_unit(&table, 0, 3)
	testing.expect(t, ok && k == 2)
	for bad in ([][2]int{{0, 2}, {2, 1}, {0, 5}, {0, -1}, {4, 4}, {-1, 0}}) {
		_, ok = advance_to_unit(&table, bad[0], bad[1])
		testing.expectf(t, !ok, "from %d to unit %d", bad[0], bad[1])
	}
}
