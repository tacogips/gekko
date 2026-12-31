// Cursor and scroll over equal-height rows. Separate from Owner.
package gekko_popup

import "core:math"

List :: struct {count, cursor: int, scroll: f64} // cursor -1: none
List_Spec :: struct {row_height, pad: f64, wrap: bool} // pad: free space above and below the rows
Move :: enum u8 {Up, Down, Home, End, Page_Up, Page_Down}

list_reset :: proc "contextless" (l: ^List, count: int, cursor := 0) {
	n := max(count, 0)
	l^ = {count = n, cursor = clamp(cursor, -1, n - 1)}
}

// list_height is the height to pass to place.
list_height :: proc "contextless" (s: List_Spec, count: int) -> f64 {
	return f64(max(count, 0)) * s.row_height + 2 * s.pad
}

@(private)
list_enabled :: proc "contextless" (l: List, disabled: []bool, i: int) -> bool {
	return i >= 0 && i < l.count && !(i < len(disabled) && disabled[i])
}

@(private)
list_limit :: proc "contextless" (l: List, s: List_Spec, box: Rect) -> f64 {
	return max(list_height(s, l.count) - box.h, 0)
}

// list_row returns the whole row and its part inside the padded interior.
list_row :: proc "contextless" (l: List, s: List_Spec, box: Rect, i: int) -> (row, visible: Rect, ok: bool) {
	if i < 0 || i >= l.count {return}
	row = {box.x, box.y + s.pad + f64(i) * s.row_height - l.scroll, box.w, s.row_height}
	a, b := max(row.y, box.y + s.pad), min(row.y + row.h, box.y + box.h - s.pad)
	if !(b > a) {return row, {}, false}
	return row, {box.x, a, box.w, b - a}, true
}

list_at :: proc "contextless" (l: List, s: List_Spec, box: Rect, x, y: f64) -> int {
	if l.count <= 0 || !(s.row_height > 0) || !contains(box, x, y) {return -1}
	if y < box.y + s.pad || y >= box.y + box.h - s.pad {return -1}
	i := math.floor((y - box.y - s.pad + l.scroll) / s.row_height)
	if !(i >= 0 && i < f64(l.count)) {return -1}
	return int(i)
}

// list_part is row + 1, or 0 for no row or a disabled one.
list_part :: proc "contextless" (l: List, s: List_Spec, box: Rect, disabled: []bool, x, y: f64) -> Part {
	i := list_at(l, s, box, x, y)
	return Part(i + 1) if list_enabled(l, disabled, i) else 0
}

@(private)
list_scan :: proc "contextless" (l: List, disabled: []bool, from, step: int) -> int {
	for i := from; i >= 0 && i < l.count; i += step {
		if list_enabled(l, disabled, i) {return i}
	}
	return -1
}

@(private)
list_page :: proc "contextless" (s: List_Spec, box: Rect, count: int) -> int {
	interior := box.h - 2 * s.pad
	if !(s.row_height > 0 && interior > 0 && in_limit(interior)) {return 1}
	n := math.floor(interior / s.row_height + EPS)
	if !(n >= 1) {return 1}
	if n >= f64(count) {return max(count, 1)}
	return int(n)
}

list_move :: proc "contextless" (l: ^List, s: List_Spec, box: Rect, disabled: []bool, m: Move) -> (changed: bool) {
	old := l^
	first := list_scan(l^, disabled, 0, 1)
	last := list_scan(l^, disabled, l.count - 1, -1)
	if first < 0 {return false}
	at := l.cursor
	scroll_step := f64(0)
	switch m {
	case .Home:
		at = first
	case .End:
		at = last
	case .Up, .Down:
		down := m == .Down
		if at >= l.count {
			at = last
		} else if at < 0 {
			at = first if down else last
		} else {
			step := 1 if down else -1
			n := list_scan(l^, disabled, at + step, step)
			if n < 0 {
				if s.wrap {
					n = first if down else last
				} else {
					n = at if list_enabled(l^, disabled, at) else (last if down else first)
				}
			}
			at = n
		}
	case .Page_Up, .Page_Down:
		down := m == .Page_Down
		page := list_page(s, box, l.count)
		if at >= l.count {
			at = last
		} else if at < 0 {
			at = first if down else last
		} else if down {
			if at >= last {
				at = last
			} else {
				target := last if page >= last - at else at + page
				at = list_scan(l^, disabled, target, 1)
				scroll_step = f64(page) * s.row_height
			}
		} else {
			if at <= first {
				at = first
			} else {
				target := first if page >= at - first else at - page
				at = list_scan(l^, disabled, target, -1)
				scroll_step = -f64(page) * s.row_height
			}
		}
	}
	l.cursor = at
	if scroll_step != 0 && s.row_height > 0 && in_limit(scroll_step) {
		l.scroll += scroll_step
	}
	interior, row_top := box.h - 2 * s.pad, f64(at) * s.row_height
	if row_top + s.row_height > l.scroll + interior {l.scroll = row_top + s.row_height - interior}
	if row_top < l.scroll {l.scroll = row_top}
	l.scroll = clamp(l.scroll, 0, list_limit(l^, s, box))
	return l^ != old
}

list_hover :: proc "contextless" (l: ^List, s: List_Spec, box: Rect, disabled: []bool, x, y: f64) -> (changed: bool) {
	i := list_at(l^, s, box, x, y)
	if !list_enabled(l^, disabled, i) || i == l.cursor {return false}
	l.cursor = i
	return true
}

list_scroll :: proc "contextless" (l: ^List, s: List_Spec, box: Rect, down: f64) -> (changed: bool) {
	if !in_limit(down) {return false}
	next := clamp(l.scroll + down, 0, list_limit(l^, s, box))
	if next == l.scroll {return false}
	l.scroll = next
	return true
}
