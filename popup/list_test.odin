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
