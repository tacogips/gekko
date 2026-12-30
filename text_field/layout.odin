#+build darwin
package gekko_text_field

// Painted rows and the geometry derived from them. Painting, hit testing and
// candidate rectangles use one layout procedure and one spec. A multi-line layout
// shapes bounded pieces, never a whole paragraph.

import "core:math"
import "core:strings"
import "core:unicode/utf8"
import ime "../ime"
import tx "../text"

Layout_Spec :: struct {
	box:               ime.Rect, // top-left view points
	family:            string,
	size, line_height: f64,
	weight:            tx.Weight,
}

// Bytes without the break; view points after scrolling.
Row :: struct {
	lo, hi:        int,
	x, top, width: f64,
}

@(private)
PIECE_BYTES :: 128

@(private)
RIGHT_MARGIN :: 2.0

@(private)
Row_Stop :: struct {
	byte: int,
	x:    f64, // from the row start
}

@(private)
Layout_State :: struct {
	has_spec:           bool,
	spec:               Layout_Spec, // family owned
	built:              bool,
	built_rev:          u64,
	rows:               [dynamic]Row,
	first:              [dynamic]int, // index of each row's first stop
	stops:              [dynamic]Row_Stop,
	scroll_x, scroll_y: f64,
	scrolled:           bool, // the host scrolled; do not follow the caret
}

@(private)
layout_destroy :: proc(f: ^Field) {
	delete(f.view.rows)
	delete(f.view.first)
	delete(f.view.stops)
	delete(f.view.spec.family, f.allocator)
	f.view = {}
}

@(private)
decode :: proc(s: string) -> (rune, int) {
	return utf8.decode_rune_in_string(s)
}

@(private)
Build :: struct {
	rows:  [dynamic]Row,
	first: [dynamic]int,
	stops: [dynamic]Row_Stop,
}

@(private)
build_free :: proc(b: ^Build) {
	delete(b.rows)
	delete(b.first)
	delete(b.stops)
}

@(private)
shape_error :: proc(e: tx.Error) -> Error {
	return .Allocation if e == .Allocation else .Layout
}

// Initializes the line of one row or of one wrapping candidate.
@(private)
shape_line :: proc(f: ^Field, line: ^tx.Line, value: string, spec: Layout_Spec) -> tx.Error {
	when TEXT_FIELD_COUNT_WORK {
		work.row_shapes += 1
	}
	return tx.line_init(line, value, spec.family, spec.size, f.allocator, spec.weight)
}

// Records the shaped line of text[lo:hi] as one row.
@(private)
record_row :: proc(b: ^Build, line: ^tx.Line, lo, hi: int) -> Error {
	if _, e := append(&b.first, len(b.stops)); e != nil {
		return .Allocation
	}
	if _, e := append(&b.rows, Row{lo = lo, hi = hi, width = line.metrics.advance}); e != nil {
		return .Allocation
	}
	for s in tx.line_stops(line) {
		if _, e := append(&b.stops, Row_Stop{lo + s.byte_offset, s.primary}); e != nil {
			return .Allocation
		}
	}
	return .None
}

// The byte where the row starting at `lo` ends, within the paragraph ending at `end`.
// Greedy: the last stop after a space that fits, else the last stop that fits, and
// always at least one stop. `line` must be zero. When the whole rest of the paragraph
// fits, it is left shaped for text[lo:hi] and the caller records and destroys it.
@(private)
wrap_row :: proc(f: ^Field, value: string, stops: []int, lo, end: int, spec: Layout_Spec, line: ^tx.Line) -> (hi: int, err: Error) {
	piece := PIECE_BYTES
	for {
		cut := end
		if end - lo > piece {
			cut = stop_before(stops, lo + piece + 1)
			if cut <= lo {
				cut = min(stop_after(stops, lo), end)
			}
		}
		if e := shape_line(f, line, value[lo:cut], spec); e != .None {
			tx.line_destroy(line)
			return 0, shape_error(e)
		}
		fit, space := lo, lo
		all := true
		for s in tx.line_stops(line) {
			at := lo + s.byte_offset
			if at == lo {
				continue
			}
			if s.primary > spec.box.w {
				all = false
				break
			}
			fit = at
			r, _ := utf8.decode_last_rune_in_string(value[lo:at])
			if r == ' ' || r == 0x3000 {
				space = at
			}
		}
		if all && cut == end {
			return end, .None
		}
		tx.line_destroy(line)
		if all {
			piece *= 2
			continue
		}
		if space > lo {
			return space, .None
		}
		if fit > lo {
			return fit, .None
		}
		return min(stop_after(stops, lo), end), .None
	}
}

// Appends the row that starts at `lo` and returns where it ends.
@(private)
add_row :: proc(f: ^Field, b: ^Build, value: string, stops: []int, lo, end: int, spec: Layout_Spec) -> (hi: int, err: Error) {
	line: tx.Line
	defer tx.line_destroy(&line) // safe on a zero line
	hi = end
	if lo < end {
		hi = wrap_row(f, value, stops, lo, end, spec, &line) or_return
	}
	if !line.ready {
		if e := shape_line(f, &line, value[lo:hi], spec); e != .None {
			return 0, shape_error(e)
		}
	}
	return hi, record_row(b, &line, lo, hi)
}

@(private)
build_rows :: proc(f: ^Field, b: ^Build, spec: Layout_Spec) -> Error {
	value := text(f)
	if !f.config.multiline {
		line: tx.Line
		defer tx.line_destroy(&line)
		if e := shape_line(f, &line, value, spec); e != .None {
			return shape_error(e)
		}
		return record_row(b, &line, 0, len(value))
	}
	stops, ok := caret_stops(value, f.allocator)
	if !ok {
		return .Allocation
	}
	defer delete(stops)
	para := 0
	for {
		end := paragraph_end_from(value, para)
		lo := para
		for {
			hi := add_row(f, b, value, stops[:], lo, end, spec) or_return
			if hi >= end {
				break
			}
			lo = hi
		}
		step := break_at(value, end)
		if step == 0 {
			return .None
		}
		para = end + step
	}
}

// Builds rows aside and swaps them in only when complete.
@(private)
rebuild :: proc(f: ^Field, spec: Layout_Spec) -> Error {
	b: Build
	b.rows.allocator = f.allocator
	b.first.allocator = f.allocator
	b.stops.allocator = f.allocator
	if e := build_rows(f, &b, spec); e != .None {
		build_free(&b)
		return e
	}
	old := Build{f.view.rows, f.view.first, f.view.stops}
	build_free(&old)
	f.view.rows, f.view.first, f.view.stops = b.rows, b.first, b.stops
	f.view.built = true
	f.view.built_rev = f.text_rev
	return .None
}

// Rows match the text, rebuilding from the stored spec if needed.
@(private)
ensure_rows :: proc(f: ^Field) -> bool {
	ok, _ := ensure_rows_result(f)
	return ok
}

@(private)
ensure_rows_result :: proc(f: ^Field) -> (bool, Error) {
	if !f.view.has_spec {
		return false, .None
	}
	if f.view.built && f.view.built_rev == f.text_rev {
		return true, .None
	}
	if e := rebuild(f, f.view.spec); e != .None {
		return false, e
	}
	layout_follow(f)
	return true, .None
}

@(private)
row_index :: proc(f: ^Field, b: int) -> int {
	found := 0
	for row, i in f.view.rows {
		if row.lo > b {
			break
		}
		found = i
	}
	return found
}

@(private)
row_stops :: proc(f: ^Field, i: int) -> []Row_Stop {
	end := len(f.view.stops) if i + 1 >= len(f.view.first) else f.view.first[i + 1]
	return f.view.stops[f.view.first[i]:end]
}

// x of byte `b` from the start of row i.
@(private)
row_x :: proc(f: ^Field, i, b: int) -> f64 {
	x := 0.0
	for s in row_stops(f, i) {
		if s.byte > b {
			break
		}
		x = s.x
	}
	return x
}

// Moves the offsets just far enough to show the caret, then places the rows.
@(private)
layout_follow :: proc(f: ^Field) {
	v := &f.view
	if !v.built || v.built_rev != f.text_rev || len(v.rows) == 0 {
		return
	}
	box, lh := v.spec.box, v.spec.line_height
	_, caret := selection(f)
	i := row_index(f, caret)
	if !f.config.multiline {
		visible := max(box.w - RIGHT_MARGIN, 0)
		x := row_x(f, 0, caret)
		if !v.scrolled {
			if x - v.scroll_x > visible {
				v.scroll_x = x - visible
			}
			if x - v.scroll_x < 0 {
				v.scroll_x = x
			}
		}
		v.scroll_x = clamp(v.scroll_x, 0, max(v.rows[0].width - visible, 0))
		v.scroll_y = 0
	} else {
		if !v.scrolled {
			if f64(i) * lh - v.scroll_y < 0 {
				v.scroll_y = f64(i) * lh
			}
			if f64(i + 1) * lh - v.scroll_y > box.h {
				v.scroll_y = f64(i + 1) * lh - box.h
			}
		}
		v.scroll_y = clamp(v.scroll_y, 0, max(f64(len(v.rows)) * lh - box.h, 0))
		v.scroll_x = 0
	}
	place_rows(f)
}

@(private)
place_rows :: proc(f: ^Field) {
	v := &f.view
	for &row, i in v.rows {
		row.x = v.spec.box.x - v.scroll_x
		row.top = v.spec.box.y - v.scroll_y + f64(i) * v.spec.line_height
	}
}

@(private)
spec_valid :: proc(s: Layout_Spec) -> bool {
	if s.weight > .Bold {return false}
	return ime.rect_valid(s.box) && s.box.w > 0 && s.box.h > 0 && tx.finite(s.size) && s.size > 0 && tx.finite(s.line_height) && s.line_height > 0
}

layout :: proc(f: ^Field, spec: Layout_Spec) -> Error {
	if e := busy(f); e != .None {
		return e
	}
	if !spec_valid(spec) {
		return .Layout
	}
	// Painting calls this every frame: unchanged rows are not shaped again.
	old := f.view.spec
	if f.view.has_spec && f.view.built && f.view.built_rev == f.text_rev && old.box == spec.box &&
	   old.family == spec.family && old.size == spec.size && old.line_height == spec.line_height && old.weight == spec.weight {
		layout_follow(f)
		return .None
	}
	family, err := strings.clone(spec.family, f.allocator)
	if err != nil {
		return .Allocation
	}
	stored := spec
	stored.family = family
	if e := rebuild(f, stored); e != .None {
		delete(family, f.allocator)
		return e
	}
	before_x, before_y, had := f.view.scroll_x, f.view.scroll_y, f.view.has_spec
	// Compared before the old family is freed.
	respecified := !had || old.box != spec.box || old.family != spec.family || old.size != spec.size ||
		old.line_height != spec.line_height || old.weight != spec.weight
	delete(f.view.spec.family, f.allocator)
	f.view.spec = stored
	f.view.has_spec = true
	layout_follow(f)
	if active(f) && (respecified || before_x != f.view.scroll_x || before_y != f.view.scroll_y) {
		ime.invalidate_coordinates(f.session.view)
	}
	return .None
}

// Borrowed until the next edit, layout or scroll.
rows :: proc(f: ^Field) -> []Row {
	if !ensure_rows(f) {
		return nil
	}
	return f.view.rows[:]
}

@(private)
row_of :: proc(f: ^Field, b: int) -> (Row, bool) {
	if !ensure_rows(f) {
		return {}, false
	}
	return f.view.rows[row_index(f, b)], true
}

caret_rect :: proc(f: ^Field) -> (ime.Rect, bool) {
	if !ensure_rows(f) {
		return {}, false
	}
	_, caret := selection(f)
	i := row_index(f, caret)
	row := f.view.rows[i]
	return ime.Rect{row.x + row_x(f, i, caret), row.top, 1, f.view.spec.line_height}, true
}

span_rects :: proc(f: ^Field, lo, hi: int, out: []ime.Rect) -> int {
	if !ensure_rows(f) {
		return 0
	}
	n := 0
	for row, i in f.view.rows {
		if n == len(out) {
			break
		}
		a, b := max(lo, row.lo), min(hi, row.hi)
		if a >= b {
			continue
		}
		x0, x1 := row_x(f, i, a), row_x(f, i, b)
		out[n] = {row.x + min(x0, x1), row.top, abs(x1 - x0), f.view.spec.line_height}
		n += 1
	}
	return n
}

hit :: proc(f: ^Field, x, y: f64) -> (int, bool) {
	if !tx.finite(x) || !tx.finite(y) || !ensure_rows(f) {
		return 0, false
	}
	top := f.view.spec.box.y - f.view.scroll_y
	i := int(clamp(math.floor((y - top) / f.view.spec.line_height), 0, f64(len(f.view.rows) - 1)))
	local := x - f.view.rows[i].x
	best, at := math.INF_F64, f.view.rows[i].lo
	for s in row_stops(f, i) {
		if d := abs(s.x - local); d < best {
			best, at = d, s.byte
		}
	}
	return at, true
}

// The caret position one row up or down, keeping the starting column.
@(private)
vertical :: proc(f: ^Field, stops: []int, caret: int, down: bool) -> (target: int, column: f64) {
	value := text(f)
	end := len(value)
	if !ensure_rows(f) {
		lo, _ := paragraph_bounds(value, caret)
		n := 0
		for s in stops {
			if s > lo && s <= caret {
				n += 1
			}
		}
		other: int
		if down {
			_, hi := paragraph_bounds(value, caret)
			if hi == end {
				return end, 0
			}
			other = hi + break_at(value, hi)
		} else {
			if lo == 0 {
				return 0, 0
			}
			other, _ = paragraph_bounds(value, lo - 1)
		}
		at := other
		_, hi := paragraph_bounds(value, other)
		for _ in 0 ..< n {
			if at < hi {
				at = stop_after(stops, at)
			}
		}
		return at, 0
	}
	i := row_index(f, caret)
	column = f.column if f.has_column else row_x(f, i, caret)
	j := i + 1 if down else i - 1
	if j < 0 {
		return 0, column
	}
	if j >= len(f.view.rows) {
		return end, column
	}
	row := f.view.rows[j]
	soft := j + 1 < len(f.view.rows) && f.view.rows[j + 1].lo == row.hi
	best := math.INF_F64
	target = row.lo
	for s in row_stops(f, j) {
		// The end of a soft-wrapped row belongs to the next row.
		if soft && s.byte >= row.hi {
			continue
		}
		if d := abs(s.x - column); d < best {
			best, target = d, s.byte
		}
	}
	return
}

scroll :: proc(f: ^Field, dx, dy: f64) -> bool {
	if !tx.finite(dx) || !tx.finite(dy) || !ensure_rows(f) {
		return false
	}
	before_x, before_y := f.view.scroll_x, f.view.scroll_y
	f.view.scrolled = true
	f.view.scroll_x += 0 if f.config.multiline else dx
	f.view.scroll_y += dy if f.config.multiline else 0
	layout_follow(f)
	if f.view.scroll_x == before_x && f.view.scroll_y == before_y {
		return false
	}
	if active(f) {
		ime.invalidate_coordinates(f.session.view)
	}
	return true
}

press :: proc(f: ^Field, x, y: f64, extend: bool) -> bool {
	if busy(f) != .None {
		return false
	}
	f.in_use += 1
	defer f.in_use -= 1
	if resolve_now(f, f.config.resolve) != .None {
		return false
	}
	at, ok := hit(f, x, y)
	if !ok {
		return false
	}
	anchor, _ := selection(f)
	return set_selection(f, anchor if extend else at, at) == .None
}

drag :: proc(f: ^Field, x, y: f64) -> bool {
	if busy(f) != .None || composing(f) {
		return false
	}
	at, ok := hit(f, x, y)
	if !ok {
		return false
	}
	f.in_use += 1
	defer f.in_use -= 1
	anchor, _ := selection(f)
	return set_selection(f, anchor, at) == .None
}

release :: proc(f: ^Field) {
	history_seal(&f.history)
}

// ---------------------------------------------------------------------------------
// Native geometry

// The first row of the range in screen points, clamped into the box.
@(private)
session_caret :: proc(user: rawptr, v: ime.View, lo, hi: int) -> (rect: ime.Rect, actual_hi: int, ok: bool) {
	f := (^Field)(user)
	if !ensure_rows(f) {
		return {}, 0, false
	}
	i := row_index(f, lo)
	row := f.view.rows[i]
	box, lh := f.view.spec.box, f.view.spec.line_height
	end := min(hi, row.hi)
	if hi > lo && end <= lo {
		// The range starts on a hard break: cover that break.
		_, w := decode(v.text[lo:])
		end = lo + w
	}
	x0 := row.x + row_x(f, i, lo)
	x1 := row.x + row_x(f, i, min(end, row.hi))
	left := clamp(min(x0, x1), box.x, box.x + max(box.w - 1, 0))
	right := clamp(max(x0, x1), left + 1, max(box.x + box.w, left + 1))
	top := clamp(row.top, box.y, box.y + max(box.h - lh, 0))
	screen, sok := ime.view_to_screen(f.session.view, {left, top, right - left, lh})
	if !sok {
		return {}, 0, false
	}
	return screen, end, true
}

@(private)
session_hit :: proc(user: rawptr, v: ime.View, p: ime.Point) -> (offset: int, ok: bool) {
	f := (^Field)(user)
	local, lok := ime.screen_to_view(f.session.view, p)
	if !lok {
		return 0, false
	}
	return hit(f, local.x, local.y)
}
