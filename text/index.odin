package gekko_text

// Pure CPU part of the text package: errors, strict UTF-8 validation, the
// UTF-8 <-> UTF-16 prefix tables and the caret-stop glue rules. Nothing in this file
// touches Apple frameworks, so it can be tested without fonts or a GPU.
// The conversion invariants are proved over Nat in Index.lean.

import "base:runtime"
import "core:math"
import "core:unicode/utf8"

MAX_TEXT_BYTES :: 1 << 24
MAX_FAMILY_BYTES :: 1024
MAX_FONT_SIZE :: 4096.0
MAX_BITMAP_DIM :: 16384
MAX_BITMAP_BYTES :: 1 << 28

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

error_string :: proc(e: Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Invalid_UTF8:
		return "invalid UTF-8"
	case .Hard_Break:
		return "hard line break in single-line text"
	case .Bad_Size:
		return "font size must be finite and positive"
	case .Bad_Input:
		return "invalid argument"
	case .Too_Large:
		return "size or length out of range"
	case .Allocation:
		return "allocation failed"
	case .Native:
		return "native text system failure"
	case .Inconsistent_Ranges:
		return "inconsistent native composed-character ranges"
	case .Stale_Scale:
		return "sprite scale does not match target scale"
	case .Not_Ready:
		return "object not initialized"
	case .Metal:
		return "Metal failure"
	}
	return "unknown"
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

// Work of mapping caret stops to scalars, for the cost tests. Counted in test builds only.
@(private, thread_local)
mapping_work: struct {
	comparisons, advances: int,
	offset_queries: int, // stops that asked Core Text for their offset
}

// Index of the last entry of the nondecreasing column `col` (col[0] == 0) that is <= v.
// v is clamped to be nonnegative, so the result is always a valid index.
rank_in :: proc(col: []int, offset: int) -> int {
	v := max(offset, 0)
	lo, hi := 0, len(col)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		when ODIN_TEST {
			mapping_work.comparisons += 1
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

// ---------------------------------------------------------------------------------
// Caret-stop glue rules

@(private)
EXTEND_RANGES := [?][2]rune {
	{0x0300, 0x036F},
	{0x0483, 0x0489},
	{0x0591, 0x05BD},
	{0x05BF, 0x05BF},
	{0x05C1, 0x05C2},
	{0x05C4, 0x05C5},
	{0x05C7, 0x05C7},
	{0x0610, 0x061A},
	{0x064B, 0x065F},
	{0x0670, 0x0670},
	{0x06D6, 0x06DC},
	{0x06DF, 0x06E4},
	{0x06E7, 0x06E8},
	{0x06EA, 0x06ED},
	{0x0900, 0x0903},
	{0x093A, 0x093C},
	{0x093E, 0x094F},
	{0x0E31, 0x0E31},
	{0x0E34, 0x0E3A},
	{0x0E47, 0x0E4E},
	{0x1AB0, 0x1AFF},
	{0x1DC0, 0x1DFF},
	{0x200C, 0x200D}, // ZWNJ, ZWJ
	{0x20D0, 0x20FF}, // combining marks for symbols, includes the keycap U+20E3
	{0x3099, 0x309A},
	{0xFE00, 0xFE0F}, // variation selectors
	{0xFE20, 0xFE2F},
	{0x1F3FB, 0x1F3FF}, // emoji modifiers
	{0xE0020, 0xE007F}, // tags
	{0xE0100, 0xE01EF}, // variation selectors supplement
}

@(private)
ZWJ :: rune(0x200D)

// Scalars that never start a caret stop on their own.
is_extend :: proc(r: rune) -> bool {
	for rg in EXTEND_RANGES {
		if r >= rg[0] && r <= rg[1] {
			return true
		}
	}
	return false
}

is_regional_indicator :: proc(r: rune) -> bool {
	return r >= 0x1F1E6 && r <= 0x1F1FF
}

// allowed[k] says whether the boundary before scalar k may be a caret stop under the
// conservative glue rules: not before an extender, not after a ZWJ and not inside a
// regional-indicator pair counted from the start of the run. allowed[0] and
// allowed[count] are always true. `text` must be valid and `count` its scalar count.
glue_allowed :: proc(text: string, count: int, allocator: runtime.Allocator) -> (allowed: []bool, err: Error) {
	a, aerr := make([]bool, count + 1, allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	for &v in a {
		v = true
	}
	prev := rune(0)
	ri_pos := 0 // position of `prev` inside its regional-indicator run
	i := 0
	k := 0
	for i < len(text) && k < count {
		r, w := utf8.decode_rune_in_string(text[i:])
		if k > 0 {
			glue := false
			if is_extend(r) || prev == ZWJ {
				glue = true
			} else if is_regional_indicator(r) && is_regional_indicator(prev) {
				glue = ri_pos % 2 == 0
			}
			if glue {
				a[k] = false
			}
		}
		if is_regional_indicator(r) && k > 0 && is_regional_indicator(prev) {
			ri_pos += 1
		} else {
			ri_pos = 0
		}
		prev = r
		i += w
		k += 1
	}
	return a, .None
}

@(private)
SWEEP_COUNT_ADVANCES :: #config(SWEEP_COUNT_ADVANCES, false)

when SWEEP_COUNT_ADVANCES {
	@(private)
	sweep_last_advances: int
}

@(private)
Sweep_Step :: enum u8 {
	Advance,
	Hit,
	Reject,
}

// Validates table and native endpoint preconditions before any allocation.
@(private)
caret_sweep_check_header :: proc(table: ^Index_Table, native: []int) -> (count: int, err: Error) {
	if table == nil {
		return 0, .Bad_Input
	}
	if len(table.units) == 0 || len(native) == 0 {
		return 0, .Inconsistent_Ranges
	}
	count = len(table.units) - 1
	total := table.units[count]
	if native[0] != 0 || native[len(native) - 1] != total {
		return 0, .Inconsistent_Ranges
	}
	return count, .None
}

// Performs one checked comparison between native offset `u` (strictly greater than
// previous accepted offset `prev`) and `units[cursor]`. Uses ordinary checked reads
// and direct signed comparisons without arithmetic on untrusted offsets.
@(private)
caret_sweep_compare :: #force_inline proc(units: []int, cursor: int, prev: int, u: int) -> Sweep_Step {
	if u <= prev || cursor < 0 || cursor >= len(units) {
		return .Reject
	}
	cur := units[cursor]
	if cur < u {
		return .Advance
	}
	if cur == u {
		return .Hit
	}
	return .Reject
}

// Intersects the native composed-character boundaries (UTF-16 units, strictly
// increasing, from 0 to the total) with the glue rules using a monotone cursor
// over `table.units`. The result always contains 0 and the total. Fails closed
// when the native list is not strictly ordered or not aligned with scalar starts.
caret_stop_units :: proc(
	text: string,
	table: ^Index_Table,
	native: []int,
	allocator: runtime.Allocator,
) -> (
	units: []int,
	err: Error,
) {
	when SWEEP_COUNT_ADVANCES {
		sweep_last_advances = 0
	}
	count, herr := caret_sweep_check_header(table, native)
	if herr != .None {
		return nil, herr
	}
	allowed, gerr := glue_allowed(text, count, allocator)
	if gerr != .None {
		return nil, gerr
	}
	defer delete(allowed, allocator)

	out, oerr := make([dynamic]int, 0, len(native), allocator)
	if oerr != nil {
		return nil, .Allocation
	}
	defer delete(out)

	tunits := table.units
	k := 0
	prev := -1
	for u in native {
		step_loop: for {
			switch caret_sweep_compare(tunits, k, prev, u) {
			case .Advance:
				k += 1
				when SWEEP_COUNT_ADVANCES {
					sweep_last_advances += 1
				}
			case .Hit:
				prev = u
				if allowed[k] {
					_, aerr := append(&out, u)
					if aerr != nil {
						return nil, .Allocation
					}
				}
				break step_loop
			case .Reject:
				return nil, .Inconsistent_Ranges
			}
		}
	}
	result, rerr := make([]int, len(out), allocator)
	if rerr != nil {
		return nil, .Allocation
	}
	copy(result, out[:])
	return result, .None
}
