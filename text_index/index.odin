package gekko_text_index

// Strict UTF-8 validation and UTF-8/UTF-16 index tables. See text/Index.lean
// for the conversion invariants.

import "base:runtime"
import "core:math"
import "core:unicode/utf8"

MAX_TEXT_BYTES :: 1 << 24

// Keep the renderer cases so text.Error retains the same type and values.
Error :: enum {
	None,
	Invalid_UTF8, // text or family is not strictly valid UTF-8
	Hard_Break, // LF, VT, FF, CR, NEL, LS or PS in single-line text
	Bad_Size, // nonfinite or nonpositive font size
	Bad_Input, // nonfinite coordinate, color, scale or clip, or a nil argument
	Too_Large, // length, dimension or product not representable or beyond limits
	Allocation, // the supplied allocator failed
	Native, // Core Text, Core Foundation or Core Graphics returned a failure
	Inconsistent_Ranges, // native composed-character ranges were not contiguous or aligned
	Stale_Scale, // sprite was rasterized for a different target scale
	Not_Ready, // renderer, painter, sprite or line is not initialized
	Metal, // a Metal resource or command failed
}

finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// ---------------------------------------------------------------------------------
// Validation

// True for strictly valid UTF-8: no overlongs, no surrogates, nothing above U+10FFFF,
// no truncated sequences. An encoded U+FFFD (3 bytes) and NUL are valid.
utf8_strict_valid :: proc(s: string) -> bool {
	i := 0
	for i < len(s) {
		r, w := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			return false
		}
		i += w
	}
	return true
}

is_hard_break :: proc(r: rune) -> bool {
	switch r {
	case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029:
		return true
	}
	return false
}

// Validates `text` for single-line shaping. Assumes nothing about its length.
validate_line_text :: proc(text: string) -> Error {
	if len(text) > MAX_TEXT_BYTES {
		return .Too_Large
	}
	i := 0
	for i < len(text) {
		r, w := utf8.decode_rune_in_string(text[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {
			return .Invalid_UTF8
		}
		if is_hard_break(r) {
			return .Hard_Break
		}
		i += w
	}
	return .None
}

// ---------------------------------------------------------------------------------
// Prefix tables

// bytes[k] and units[k] are the UTF-8 byte offset and UTF-16 unit offset of the start
// of scalar k; both have scalar_count+1 entries, start at 0 and end with the totals.
// Both columns are strictly increasing because every scalar has positive width in both.
Index_Table :: struct {
	allocator: runtime.Allocator,
	bytes:     []int,
	units:     []int,
}

// Builds a validated single-line table. Hard breaks are rejected.
index_table_init :: proc(t: ^Index_Table, text: string, allocator := context.allocator) -> Error {
	return index_table_build(t, text, false, allocator)
}

// Builds a strictly validated table that also permits hard breaks. Each scalar,
// including each half of CRLF, has its own byte and UTF-16 boundary.
index_table_init_multiline :: proc(t: ^Index_Table, text: string, allocator := context.allocator) -> Error {
	return index_table_build(t, text, true, allocator)
}

@(private)
index_table_build :: proc(t: ^Index_Table, text: string, multiline: bool, allocator: runtime.Allocator) -> Error {
	if t == nil {
		return .Bad_Input
	}
	t^ = {}
	if multiline {
		if len(text) > MAX_TEXT_BYTES {
			return .Too_Large
		}
		if !utf8_strict_valid(text) {
			return .Invalid_UTF8
		}
	} else if err := validate_line_text(text); err != .None {
		return err
	}
	count := 0
	{
		i := 0
		for i < len(text) {
			_, w := utf8.decode_rune_in_string(text[i:])
			i += w
			count += 1
		}
	}
	bytes, berr := make([]int, count + 1, allocator)
	if berr != nil {
		return .Allocation
	}
	units, uerr := make([]int, count + 1, allocator)
	if uerr != nil {
		delete(bytes, allocator)
		return .Allocation
	}
	i := 0
	k := 0
	u := 0
	for i < len(text) {
		r, w := utf8.decode_rune_in_string(text[i:])
		bytes[k] = i
		units[k] = u
		i += w
		u += 2 if r >= 0x10000 else 1
		k += 1
	}
	bytes[count] = i
	units[count] = u
	t.allocator = allocator
	t.bytes = bytes
	t.units = units
	return .None
}

index_table_destroy :: proc(t: ^Index_Table) {
	if t == nil {
		return
	}
	if t.bytes != nil {
		delete(t.bytes, t.allocator)
	}
	if t.units != nil {
		delete(t.units, t.allocator)
	}
	t^ = {}
}

// Count comparisons for the index and caret mapping tests.
when ODIN_TEST {
	@(thread_local)
	comparisons: int
}

// Index of the last entry of the nondecreasing column `col` (col[0] == 0) that is <= v.
// v is clamped to be nonnegative, so the result is always a valid index.
rank_in :: proc(col: []int, offset: int) -> int {
	v := max(offset, 0)
	lo, hi := 0, len(col)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		when ODIN_TEST {
			comparisons += 1
		}
		if col[mid] <= v {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return max(lo - 1, 0)
}

// Total conversions. Negative input is 0; input past the end is the end; an interior
// position inside a scalar rounds down to the start of that scalar.
table_byte_to_utf16 :: proc(t: ^Index_Table, b: int) -> int {
	if t == nil || len(t.bytes) == 0 {
		return 0
	}
	return t.units[rank_in(t.bytes, b)]
}

table_utf16_to_byte :: proc(t: ^Index_Table, u: int) -> int {
	if t == nil || len(t.units) == 0 {
		return 0
	}
	return t.bytes[rank_in(t.units, u)]
}

// Scalar index whose UTF-16 start is exactly u.
scalar_for_unit :: proc(t: ^Index_Table, u: int) -> (k: int, ok: bool) {
	if t == nil || len(t.units) == 0 {
		return 0, false
	}
	k = rank_in(t.units, u)
	return k, t.units[k] == u && u >= 0
}
