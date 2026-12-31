#+test
package gekko_popup

import "core:testing"

@(private = "file")
BOX :: Rect{8, 8, 184, 184}
@(private = "file")
SPEC :: List_Spec{28, 6, true}

@(test)
list_geometry :: proc(t: ^testing.T) {
	l: List
	list_reset(&l, 7)
	testing.expect_value(t, l.cursor, 0)
	testing.expect_value(t, list_height(SPEC, 7), 208)
	testing.expect(t, list_move(&l, SPEC, BOX, nil, .End))
	testing.expect_value(t, l.scroll, 24)
	_, visible, ok := list_row(l, SPEC, BOX, 6)
	testing.expect(t, ok)
	testing.expect_value(t, visible, Rect{8, 158, 184, 28})
	_, _, ok = list_row(l, SPEC, BOX, 7)
	testing.expect(t, !ok)
	testing.expect(t, list_scroll(&l, SPEC, BOX, -1000))
	testing.expect_value(t, l.scroll, 0)
	testing.expect(t, list_scroll(&l, SPEC, BOX, 1000) && l.scroll == 24 && !list_scroll(&l, SPEC, BOX, 1))
	list_scroll(&l, SPEC, BOX, -1000)
	testing.expect_value(t, list_at(l, SPEC, BOX, 10, 14), 0)
	testing.expect_value(t, list_at(l, SPEC, BOX, 10, 13.9), -1)
	testing.expect_value(t, list_at(l, SPEC, BOX, 200, 14), -1)
	testing.expect(t, list_hover(&l, SPEC, BOX, nil, 10, 43))
	testing.expect_value(t, l.cursor, 1)
	testing.expect(t, !list_hover(&l, SPEC, BOX, nil, 10, 43), "cursor is already 1")
}

@(test)
list_moves_and_wraps :: proc(t: ^testing.T) {
	for wrap in ([2]bool{true, false}) {
		s := List_Spec{28, 6, wrap}
		l: List
		list_reset(&l, 3, 2)
		list_move(&l, s, BOX, nil, .Down)
		testing.expect_value(t, l.cursor, 0 if wrap else 2)
		list_reset(&l, 3, 0)
		list_move(&l, s, BOX, nil, .Up)
		testing.expect_value(t, l.cursor, 2 if wrap else 0)
		list_reset(&l, 3, -1)
		list_move(&l, s, BOX, nil, .Down)
		testing.expect_value(t, l.cursor, 0)
		list_reset(&l, 3, -1)
		list_move(&l, s, BOX, nil, .Up)
		testing.expect_value(t, l.cursor, 2)
		list_reset(&l, 3)
		l.cursor = 9
		list_move(&l, s, BOX, nil, .Down)
		testing.expect_value(t, l.cursor, 2)
		list_reset(&l, 0)
		testing.expect_value(t, l.cursor, -1)
		for m in Move {testing.expect(t, !list_move(&l, s, BOX, nil, m))}
	}
}

@(test)
list_skips_disabled_rows :: proc(t: ^testing.T) {
	disabled := []bool{true, false, true, false}
	l: List
	list_reset(&l, 4)
	for want in ([3]int{1, 3, 1}) {
		testing.expect(t, list_move(&l, SPEC, BOX, disabled, .Down))
		testing.expect_value(t, l.cursor, want)
	}
	testing.expect(t, list_move(&l, SPEC, BOX, disabled, .Up))
	testing.expect_value(t, l.cursor, 3)
	testing.expect_value(t, list_part(l, SPEC, BOX, disabled, 10, 15), Part(0))
	testing.expect_value(t, list_part(l, SPEC, BOX, disabled, 10, 43), Part(2))
	testing.expect(t, !list_hover(&l, SPEC, BOX, disabled, 10, 15))
	all := []bool{true, true, true, true}
	before := l
	for m in Move {testing.expect(t, !list_move(&l, SPEC, BOX, all, m))}
	testing.expect_value(t, l, before)
}

// Emaki list_nav.step_index, restated.
@(private = "file")
step_index :: proc(current, n: int, forward: bool) -> int {
	if n <= 0 {return -1}
	if current < 0 {return 0 if forward else n - 1}
	if current >= n {return n - 1}
	return min(current + 1, n - 1) if forward else max(current - 1, 0)
}

@(test)
list_matches_list_nav :: proc(t: ^testing.T) {
	for n in 0 ..< 5 {
		for current in -1 ..< 7 {
			for forward in ([2]bool{false, true}) {
				l := List{count = n, cursor = current}
				list_move(&l, {28, 6, false}, BOX, nil, .Down if forward else .Up)
				if n > 0 {
					testing.expect_value(t, l.cursor, step_index(current, n, forward))
				} else {
					testing.expect_value(t, l.cursor, current)
				}
			}
		}
	}
}

@(test)
list_page_moves :: proc(t: ^testing.T) {
	// 264 - 2*6 = 252 interior; 252 / 28 = 9 visible rows per page.
	box := Rect{0, 0, 200, 264}
	for wrap in ([2]bool{false, true}) {
		s := List_Spec{row_height = 28, pad = 6, wrap = wrap}
		l: List
		list_reset(&l, 20, 0)
		// Page down advances by 9 rows and scrolls by one page.
		testing.expect(t, list_move(&l, s, box, nil, .Page_Down))
		testing.expect_value(t, l.cursor, 9)
		testing.expect_value(t, l.scroll, 252)
		// Next page down lands on 18; scroll clamps to list_limit = (20-9)*28 = 308.
		testing.expect(t, list_move(&l, s, box, nil, .Page_Down))
		testing.expect_value(t, l.cursor, 18)
		testing.expect_value(t, l.scroll, 308)
		// Next page down clamps to the last row (19); does not wrap even when wrap is true.
		testing.expect(t, list_move(&l, s, box, nil, .Page_Down))
		testing.expect_value(t, l.cursor, 19)
		testing.expect_value(t, l.scroll, 308)
		// At last row with cursor visible, page down is a no-op.
		testing.expect(t, !list_move(&l, s, box, nil, .Page_Down))
		testing.expect_value(t, l.cursor, 19)

		// Page up steps back by 9 rows and keeps the cursor visible.
		testing.expect(t, list_move(&l, s, box, nil, .Page_Up))
		testing.expect_value(t, l.cursor, 10)
		testing.expect_value(t, l.scroll, 56)
		testing.expect(t, list_move(&l, s, box, nil, .Page_Up))
		testing.expect_value(t, l.cursor, 1)
		testing.expect_value(t, l.scroll, 0)
		// Page up clamps at first row (0), never wrapping.
		testing.expect(t, list_move(&l, s, box, nil, .Page_Up))
		testing.expect_value(t, l.cursor, 0)
		testing.expect_value(t, l.scroll, 0)
		testing.expect(t, !list_move(&l, s, box, nil, .Page_Up))

		// No-cursor and out-of-range cursor match Up/Down conventions.
		list_reset(&l, 20, -1)
		testing.expect(t, list_move(&l, s, box, nil, .Page_Down))
		testing.expect_value(t, l.cursor, 0)
		list_reset(&l, 20, -1)
		testing.expect(t, list_move(&l, s, box, nil, .Page_Up))
		testing.expect_value(t, l.cursor, 19)
		list_reset(&l, 20, 0)
		l.cursor = 99
		testing.expect(t, list_move(&l, s, box, nil, .Page_Up))
		testing.expect_value(t, l.cursor, 19)
	}
}

@(test)
list_page_disabled_and_edges :: proc(t: ^testing.T) {
	// BOX interior is 172; 172 / 28 = 6 rows per page.
	disabled := [16]bool{}
	disabled[0] = true
	disabled[7] = true
	disabled[8] = true
	disabled[15] = true
	l: List
	list_reset(&l, len(disabled), -1)
	testing.expect(t, list_move(&l, SPEC, BOX, disabled[:], .Page_Down))
	testing.expect_value(t, l.cursor, 1)
	// 1 + 6 = 7 (disabled), 8 (disabled) -> lands on 9.
	testing.expect(t, list_move(&l, SPEC, BOX, disabled[:], .Page_Down))
	testing.expect_value(t, l.cursor, 9)
	// 9 + 6 = 15 (disabled), last enabled is 14 -> lands on 14.
	testing.expect(t, list_move(&l, SPEC, BOX, disabled[:], .Page_Down))
	testing.expect_value(t, l.cursor, 14)
	testing.expect(t, !list_move(&l, SPEC, BOX, disabled[:], .Page_Down))
	// 14 - 6 = 8 (disabled), 7 (disabled) -> lands on 6.
	testing.expect(t, list_move(&l, SPEC, BOX, disabled[:], .Page_Up))
	testing.expect_value(t, l.cursor, 6)
	// 6 - 6 = 0 (disabled), first enabled is 1 -> lands on 1.
	testing.expect(t, list_move(&l, SPEC, BOX, disabled[:], .Page_Up))
	testing.expect_value(t, l.cursor, 1)
	testing.expect(t, !list_move(&l, SPEC, BOX, disabled[:], .Page_Up))

	// Degenerate box smaller than one row still advances by one row.
	tiny := Rect{0, 0, 100, 16}
	list_reset(&l, 5, 0)
	testing.expect(t, list_move(&l, SPEC, tiny, nil, .Page_Down))
	testing.expect_value(t, l.cursor, 1)
	testing.expect(t, list_move(&l, SPEC, tiny, nil, .Page_Up))
	testing.expect_value(t, l.cursor, 0)
}
