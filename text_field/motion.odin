#+build darwin
package gekko_text_field

// Caret stops, paragraphs and words over UTF-8 bytes.

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import ime "../ime"
import tx "../text"
@(require) import "vendor:darwin/AppKit" // the NSAttributedString word-break category

// Byte length of the hard break starting at i, or 0. CRLF is one break.
@(private)
break_at :: proc(s: string, i: int) -> int {
	if i >= len(s) {
		return 0
	}
	r, w := utf8.decode_rune_in_string(s[i:])
	if !tx.is_hard_break(r) {
		return 0
	}
	if r == '\r' && i + 1 < len(s) && s[i + 1] == '\n' {
		return 2
	}
	return w
}

// End (without the break) of the paragraph that starts at `from`.
@(private)
paragraph_end_from :: proc(s: string, from: int) -> int {
	i := from
	for i < len(s) {
		if break_at(s, i) > 0 {
			return i
		}
		_, w := utf8.decode_rune_in_string(s[i:])
		i += w
	}
	return len(s)
}

@(private)
paragraph_bounds :: proc(s: string, at: int) -> (lo, hi: int) {
	when TEXT_FIELD_COUNT_WORK {
		work.paragraph_calls += 1
	}
	for {
		hi = paragraph_end_from(s, lo)
		next := hi + break_at(s, hi)
		if next == hi || at < next {
			return
		}
		lo = next
	}
}

// Every caret stop of `value`, ascending, from 0 to len(value). The caller frees it.
@(private)
caret_stops :: proc(value: string, allocator: runtime.Allocator) -> (stops: [dynamic]int, ok: bool) {
	stops.allocator = allocator
	when TEXT_FIELD_COUNT_WORK {
		work.stop_builds += 1
	}
	if reserve(&stops, 16) != nil {
		return stops, false
	}
	lo := 0
	for {
		hi := paragraph_end_from(value, lo)
		part := value[lo:hi]
		units, err := tx.caret_boundaries(part, allocator)
		if err != .None {
			delete(stops)
			return {}, false
		}
		unit, k := 0, 0
		for r, i in part {
			if k < len(units) && units[k] == unit {
				if _, e := append(&stops, lo + i); e != nil {
					delete(units, allocator)
					delete(stops)
					return {}, false
				}
				k += 1
			}
			unit += 2 if r >= 0x10000 else 1
		}
		delete(units, allocator)
		if _, e := append(&stops, hi); e != nil {
			delete(stops)
			return {}, false
		}
		step := break_at(value, hi)
		if step == 0 {
			return stops, true
		}
		lo = hi + step
	}
}

// Index of the first stop that is at least `b` (strictly above `b` with `above`), or
// len(stops). `stops` is strictly ascending.
@(private)
stop_bound :: proc(stops: []int, b: int, above: bool) -> int {
	lo, hi := 0, len(stops)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		when TEXT_FIELD_COUNT_WORK {
			work.stop_comparisons += 1
		}
		if stops[mid] < b || (above && stops[mid] == b) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// The last stop below `b`, or 0.
@(private)
stop_before :: proc(stops: []int, b: int) -> int {
	i := stop_bound(stops, b, false)
	return stops[i - 1] if i > 0 else 0
}

// The first stop above `b`, or the last stop.
@(private)
stop_after :: proc(stops: []int, b: int) -> int {
	return stops[min(stop_bound(stops, b, true), len(stops) - 1)]
}

@(private)
is_stop :: proc(stops: []int, b: int) -> bool {
	for s in stops {
		if s == b {
			return true
		}
	}
	return false
}

// [lo, hi] widened to caret stops of `value`; a collapsed selection moves forward.
@(private)
snap_selection :: proc(value: string, lo, hi: int, allocator: runtime.Allocator) -> (a, b: int, ok: bool) {
	stops, sok := caret_stops(value, allocator)
	if !sok {
		return 0, 0, false
	}
	defer delete(stops)
	b = hi if is_stop(stops[:], hi) else stop_after(stops[:], hi)
	a = b if lo == hi else (lo if is_stop(stops[:], lo) else stop_before(stops[:], lo))
	return a, b, true
}

// AppKit word movement from byte `from`, snapped to a caret stop in the direction of
// travel.
@(private)
word_stop :: proc(value: string, stops: []int, from: int, forward: bool) -> int {
	if len(value) == 0 {
		return 0
	}
	range, ok := ime.bytes_to_range(value, from, from)
	if !ok {
		return from
	}
	NS.scoped_autoreleasepool()
	str := NS.String.alloc()->initWithBytes(raw_data(value), NS.UInteger(len(value)), NS.UTF8StringEncoding)
	if str == nil {
		return from
	}
	defer (^NS.Object)(str)->release()
	attributed := NS.AttributedString.alloc()->initWithString(str)
	if attributed == nil {
		return from
	}
	defer (^NS.Object)(attributed)->release()
	unit := uint(intrinsics.objc_send(NS.UInteger, attributed, "nextWordFromIndex:forward:", NS.UInteger(range.location), NS.BOOL(forward)))
	// The result is a UTF-16 index and may fall inside a surrogate pair.
	at, u := 0, uint(0)
	for r, i in value {
		if u >= unit {
			break
		}
		u += 2 if r >= 0x10000 else 1
		_, w := utf8.decode_rune_in_string(value[i:])
		at = i + w
	}
	if is_stop(stops, at) {
		return at
	}
	return stop_after(stops, at) if forward else stop_before(stops, at)
}
