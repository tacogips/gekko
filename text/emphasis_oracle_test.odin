#+build darwin
#+test
package gekko_text

// Style lookup against an independent linear oracle, and direct emph_union edge cases.
// The oracle shares no code with emph_style_at_stop: it scans every record for every query.

import "core:math"
import "core:testing"

// Compare the stateful UTF-16 cursor with a linear scalar and stop scan.
@(test)
emphasis_cursor_matches_linear_oracle :: proc(t: ^testing.T) {
	bytes := [?]int{0, 1, 5, 6, 8, 9}
	units := [?]int{0, 1, 3, 4, 5, 6}
	table := Index_Table{bytes = bytes[:], units = units[:]}
	stops := [?]Stop{{byte_offset = 0}, {byte_offset = 1}, {byte_offset = 5}, {byte_offset = 8}, {byte_offset = 9}}
	runs := [?]Emphasis_Run{{1, 5, {1, 0, 0, 1}, {.Bold}}, {6, 8, {0, 1, 0, 1}, {.Oblique}}, {8, 9, {0, 0, 1, 1}, {.Oblique, .Bold}}}
	fallback := [4]f32{0.25, 0.5, 0.75, 1}
	m := Emph_Map{table = &table, stops = stops[:], runs = runs[:], fallback = fallback}
	cur := Emph_Cursor{total16 = 6, stop_idx = -1}
	queries := [?]int{0, 1, 1, 3, 4, 5, 4, 3, 1, 0, 5, 2, -1, 6, max(int), 3, 2, 3}
	for unit in queries {
		k := -1
		for u, i in units[:len(units)-1] {
			if u == unit { k = i; break }
		}
		got, err := emph_cursor_style(&m, &cur, unit, nil)
		direct, direct_err := emph_style_at_unit(&m, unit, nil)
		if k < 0 {
			testing.expectf(t, err == .Inconsistent_Ranges && direct_err == .Inconsistent_Ranges, "invalid unit %d", unit)
		} else {
			b := 0
			for stop in stops {
				if stop.byte_offset <= bytes[k] { b = stop.byte_offset }
			}
			want := et_linear_style(runs[:], fallback, b)
			testing.expectf(t, err == .None && direct_err == .None && got == want && direct == want, "unit %d: cursor %v direct %v want %v", unit, got, direct, want)
		}
	}
	// All single-unit scalars use a separate fast path.
	ascii := [?]int{0, 1, 2, 3}
	ascii_table := Index_Table{bytes = ascii[:], units = ascii[:]}
	ascii_stops := [?]Stop{{byte_offset = 0}, {byte_offset = 1}, {byte_offset = 2}, {byte_offset = 3}}
	am := Emph_Map{table = &ascii_table, stops = ascii_stops[:], runs = runs[:], fallback = fallback}
	ac := Emph_Cursor{total16 = 3, unit_is_scalar = true, stop_idx = -1}
	for unit in ([?]int{0, 1, 2, 2, 1, 0, 3, -1, 2}) {
		got, err := emph_cursor_style(&am, &ac, unit, nil)
		if unit < 0 || unit >= 3 {
			testing.expect(t, err == .Inconsistent_Ranges, "ascii invalid unit")
		} else {
			testing.expectf(t, err == .None && got == et_linear_style(runs[:], fallback, unit), "ascii unit %d", unit)
		}
	}
}

@(private)
et_linear_style :: proc(runs: []Emphasis_Run, fallback: [4]f32, stop_byte: int) -> Emph_Style {
	for r in runs {
		if r.from <= stop_byte && stop_byte < r.to {
			return Emph_Style{r.rgba, r.flags}
		}
	}
	return Emph_Style{fallback, {}}
}

@(private)
et_query_style :: proc(t: ^testing.T, runs: []Emphasis_Run, fallback: [4]f32, hint: ^int, b: int, checked: ^int) {
	got := emph_style_at_stop(runs, fallback, b, hint)
	want := et_linear_style(runs, fallback, b)
	testing.expectf(t, got == want, "stop %d: got %v want %v", b, got, want)
	checked^ += 1
}

// Ascending, descending, repeated, leading-gap, nonmonotone and out-of-range byte offsets, all
// sharing one hint exactly as a draw call does, must equal a linear scan for every query.
@(test)
emphasis_style_lookup_matches_linear_oracle :: proc(t: ^testing.T) {
	red := [4]f32{1, 0, 0, 1}
	blue := [4]f32{0, 0, 1, 1}
	clear := [4]f32{0, 0, 0, 0}
	runs := [?]Emphasis_Run {
		{2, 4, red, {.Bold}},
		{4, 5, blue, {.Oblique}},
		{7, 9, red, {.Oblique, .Bold}},
		{12, 13, clear, {}},
		{13, 15, red, {.Bold}},
	}
	fallback := [4]f32{0.25, 0.5, 0.75, 1}
	hint := 0
	checked := 0
	for b in -2 ..= 18 {
		et_query_style(t, runs[:], fallback, &hint, b, &checked)
	}
	for b := 18; b >= -2; b -= 1 {
		et_query_style(t, runs[:], fallback, &hint, b, &checked)
	}
	jumps := [?]int{0, 0, 1, 1, 3, 3, 3, 6, 6, 5, 5, 4, 100, 0, 12, 12, 13, 14, 14, 15, 8, 2}
	for b in jumps {
		et_query_style(t, runs[:], fallback, &hint, b, &checked)
	}
	seed: u32 = 12345
	for _ in 0 ..< 2000 {
		seed = seed * 1664525 + 1013904223
		et_query_style(t, runs[:], fallback, &hint, int((seed >> 8) % 24) - 4, &checked)
	}
	for b in -1 ..= 16 {
		got := emph_style_at_stop(runs[:], fallback, b)
		testing.expectf(t, got == et_linear_style(runs[:], fallback, b), "hintless stop %d", b)
		got0 := emph_style_at_stop(nil, fallback, b, &hint)
		testing.expectf(t, got0 == Emph_Style{fallback, {}}, "empty runs stop %d", b)
	}
	testing.expect(t, checked > 2000, "queries executed")
}

@(test)
emphasis_union_edge_cases :: proc(t: ^testing.T) {
	inf := math.inf_f64(1)
	nan := math.nan_f64()
	big := max(f64)
	// No ink: just the typographic box.
	l, r, b, tp, err := emph_union(10, 8, 2, true, 0, 0, 0, 0)
	testing.expect(t, err == .None && l == 0 && r == 10 && b == -2 && tp == 8, "typographic box only")
	// Ink beyond every side widens the box.
	l, r, b, tp, err = emph_union(10, 8, 2, false, -3, -5, 20, 20)
	testing.expect(t, err == .None && l == -3 && r == 17 && b == -5 && tp == 15, "ink widens all sides")
	// Ink inside the box leaves it alone; a zero-size ink rectangle is ignored.
	l, r, b, tp, err = emph_union(10, 8, 2, false, 1, -1, 2, 2)
	testing.expect(t, err == .None && l == 0 && r == 10 && b == -2 && tp == 8, "inner ink")
	l, r, b, tp, err = emph_union(10, 8, 2, false, 100, 100, 0, 0)
	testing.expect(t, err == .None && r == 10 && tp == 8, "empty ink ignored")
	// Malformed metrics and ink are native errors; nonfinite sums are caught.
	bad := [?][8]f64 {
		{nan, 8, 2, 0, 0, 0, 0, 0},
		{-1, 8, 2, 0, 0, 0, 0, 0},
		{10, inf, 2, 0, 0, 0, 0, 0},
		{10, 8, -0.5, 0, 0, 0, 0, 0},
		{10, 8, 2, 0, nan, 0, 1, 1},
		{10, 8, 2, 0, 0, 0, -1, 1},
		{10, 8, 2, 0, 0, 0, 1, inf},
		{10, 8, 2, 0, big, 0, big, 1},
		{10, 8, 2, 0, 0, big, 1, big},
	}
	for c, i in bad {
		_, _, _, _, e := emph_union(c[0], c[1], c[2], c[3] != 0, c[4], c[5], c[6], c[7])
		testing.expectf(t, e == .Native, "malformed case %d: %v", i, e)
	}
}
