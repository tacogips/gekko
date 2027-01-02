#+test
package gekko_text

import "core:testing"

// All scalar boundaries as native boundaries: the glue rules alone decide.
@(private = "file")
stops_for :: proc(t: ^testing.T, s: string) -> (units: []int, ok: bool) {
	tab: Index_Table
	if err := index_table_init(&tab, s); err != .None {
		testing.expectf(t, false, "init %q: %v", s, err)
		return nil, false
	}
	defer index_table_destroy(&tab)
	out, err := caret_stop_units(s, &tab, tab.units, context.allocator)
	if !testing.expectf(t, err == .None, "caret_stop_units %q: %v", s, err) {
		return nil, false
	}
	return out, true
}

@(private = "file")
expect_stops :: proc(t: ^testing.T, s: string, want: []int) {
	got, ok := stops_for(t, s)
	if !ok {
		return
	}
	defer delete(got)
	if !testing.expectf(t, len(got) == len(want), "%q stops: got %v want %v", s, got, want) {
		return
	}
	for v, i in want {
		testing.expectf(t, got[i] == v, "%q stops: got %v want %v", s, got, want)
	}
}

@(test)
caret_glue_rules :: proc(t: ^testing.T) {
	expect_stops(t, "", {0})
	expect_stops(t, "abc", {0, 1, 2, 3})
	expect_stops(t, "a😀b", {0, 1, 3, 4}) // surrogate pair is never split
	expect_stops(t, "野球", {0, 1, 2})
	expect_stops(t, "éx", {0, 2, 3}) // combining mark stays with its base
	expect_stops(t, "🇯🇵🇺🇸", {0, 4, 8}) // flags pair from the start of the run
	expect_stops(t, "🇯🇵🇺", {0, 4, 6})
	expect_stops(t, "👍🏽!", {0, 4, 5}) // emoji modifier
	expect_stops(t, "👨‍👩‍👧x", {0, 8, 9}) // ZWJ family: 3 emoji * 2 units + 2 joiners
	expect_stops(t, "1️⃣z", {0, 3, 4}) // keycap
}

@(test)
caret_stops_fail_closed :: proc(t: ^testing.T) {
	tab: Index_Table
	testing.expect_value(t, index_table_init(&tab, "a😀b"), Error.None)
	defer index_table_destroy(&tab)

	// A native boundary inside the surrogate pair is not a scalar start.
	_, err := caret_stop_units("a😀b", &tab, {0, 1, 2, 4}, context.allocator)
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	// Not strictly increasing.
	_, err = caret_stop_units("a😀b", &tab, {0, 1, 1, 4}, context.allocator)
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	// Missing outer boundaries.
	_, err = caret_stop_units("a😀b", &tab, {1, 3, 4}, context.allocator)
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	_, err = caret_stop_units("a😀b", &tab, {0, 1, 3}, context.allocator)
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
	_, err = caret_stop_units("a😀b", &tab, nil, context.allocator)
	testing.expect_value(t, err, Error.Inconsistent_Ranges)
}
