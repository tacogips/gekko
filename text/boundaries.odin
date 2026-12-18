#+build darwin
package gekko_text

// Native UTF-16 caret boundary offsets without shaping, fonts or Core Text layout.
// See text/boundaries/design.md for ownership, equivalence and proof scope.

import CF "core:sys/darwin/CoreFoundation"

// Computes legal logical UTF-16 caret stop offsets for one single-line UTF-8 string
// without creating a font or shaping a Core Text line.
//
// `text` is borrowed for the duration of the call. On success, returns an independent
// strictly increasing slice starting at 0 and ending at the UTF-16 length (for empty
// input, `[0]`), allocated with `allocator`. The caller owns the returned slice and
// must release it once with `delete(units, allocator)` while `allocator` stays alive.
// On failure, returns nil and retains no allocations or Core Foundation objects.
caret_boundaries :: proc(
	text: string,
	allocator := context.allocator,
) -> (
	units: []int,
	err: Error,
) {
	table: Index_Table
	if terr := index_table_init(&table, text, allocator); terr != .None {
		return nil, terr
	}
	defer index_table_destroy(&table)

	total16 := table.units[len(table.units) - 1]
	cf := cf_string_from_utf8(text)
	if cf == nil {
		return nil, .Native
	}
	defer release(rawptr(cf))
	if int(CF.StringGetLength(cf)) != total16 {
		return nil, .Inconsistent_Ranges
	}

	native, nerr := native_boundaries(cf, total16, allocator)
	if nerr != .None {
		return nil, nerr
	}
	defer delete(native, allocator)

	return caret_stop_units(text, &table, native, allocator)
}
