#+build darwin
package gekko_text

// Where one line of plain text must break. A shaped window gives a first guess from
// its caret positions; real measurements of prefixes decide, because a prefix shaped
// alone can have another width than the same characters inside a longer line.

import "core:unicode/utf8"

Fit :: struct {
	end:     int,  // where the line must break; > 0 for nonempty text
	space:   int,  // start of the last white space in text[:end], or -1
	after:   int,  // end of that white space, or -1
	advance: f64,  // measured width of text[:end]
	whole:   bool, // end == len(text)
	over:    bool, // the first cluster alone is wider than the width
}

@(private)
FIT_MIN_WINDOW :: 16
@(private)
FIT_MAX_WINDOW :: 256

// White space a line may break at, without the no-break spaces.
@(private)
breaking_space :: proc(r: rune) -> bool {
	switch r {
	case 0x09, 0x20, 0x1680, 0x2000 ..= 0x2006, 0x2008 ..= 0x200A, 0x205F, 0x3000:
		return true
	}
	return false
}

// The bytes of the first n scalars. Invalid bytes count as one scalar each, so
// that the window contains them and shaping it reports them.
@(private)
window_bytes :: proc(text: string, n: int) -> int {
	i := 0
	for _ in 0 ..< n {
		if i >= len(text) {
			break
		}
		_, w := utf8.decode_rune_in_string(text[i:])
		i += w
	}
	return i
}

// The end of the first line of `text` in `font` no wider than `width` points: a
// grapheme cluster boundary such that the text up to it fits (unless it is a single
// cluster that is wider) and one more cluster does not. Creates no font and keeps
// nothing allocated. Only the examined window is validated, so a hard break or
// invalid UTF-8 further on is reported by the call that reaches it.
fit :: proc(text: string, font: ^Font, width: f64, allocator := context.allocator) -> (result: Fit, err: Error) {
	if font == nil || !font.ready {
		return {}, .Not_Ready
	}
	if !finite(width) || !(width > 0) {
		return {}, .Bad_Input
	}
	if len(text) == 0 {
		return {space = -1, after = -1, whole = true}, .None
	}
	scalars := clamp(int(min(width / font.size * 4, FIT_MAX_WINDOW)), FIT_MIN_WINDOW, FIT_MAX_WINDOW)
	for {
		bytes := window_bytes(text, scalars)
		found, done := fit_window(text, bytes, font, width, allocator) or_return
		if done {
			return found, .None
		}
		scalars *= 4
	}
}

// done is false when the window was too short to hold the answer.
@(private)
fit_window :: proc(text: string, bytes: int, font: ^Font, width: f64, allocator := context.allocator) -> (result: Fit, done: bool, err: Error) {
	when TEXT_COUNT_WORK {
		work_windows += 1
	}
	line: Line
	line_init_font(&line, text[:bytes], font, allocator) or_return
	defer line_destroy(&line)
	stops := line_stops(&line)
	short := bytes < len(text)
	if short {
		stops = stops[:len(stops) - 1] // that cluster may continue past the window
	}
	if len(stops) < 2 {
		return {}, false, .None
	}

	// The guess is the last stop whose caret is within the width.
	guess := 1
	for s, i in stops {
		if abs(s.primary - stops[0].primary) <= width {
			guess = max(i, 1)
		}
	}

	// lo fits and hi does not; len(stops) stands for "past the last stop".
	lo, hi := 0, len(stops)
	lo_advance, first_advance := 0.0, 0.0
	probe, step, direction := guess, 1, 0
	galloping := true
	for {
		m := font_measure(font, text[:stops[probe].byte_offset]) or_return
		fits := m.advance <= width
		if fits {
			lo, lo_advance = probe, m.advance
		} else {
			hi = probe
			if probe == 1 {
				first_advance = m.advance
			}
		}
		if hi - lo <= 1 {
			break
		}
		if direction == 0 {
			direction = 1 if fits else -1
		} else if galloping {
			galloping = fits == (direction > 0)
			step *= 2
		}
		next := lo + step if direction > 0 else hi - step
		if !galloping || next <= lo || next >= hi {
			galloping = false
			next = lo + (hi - lo) / 2
		}
		probe = next
	}
	if short && lo == len(stops) - 1 {
		return {}, false, .None
	}

	last := max(lo, 1)
	result = {
		end     = stops[last].byte_offset,
		space   = -1,
		after   = -1,
		advance = lo_advance if lo > 0 else first_advance,
		over    = lo == 0,
	}
	result.whole = result.end == len(text)
	for i in 0 ..< last {
		r, _ := utf8.decode_rune_in_string(text[stops[i].byte_offset:])
		if breaking_space(r) {
			result.space, result.after = stops[i].byte_offset, stops[i + 1].byte_offset
		}
	}
	return result, true, .None
}
