package gekko_text

// Caret-stop glue and compatibility names for the text index.

import "base:runtime"
import "core:unicode/utf8"

import "../text_index"

MAX_FAMILY_BYTES :: 1024
MAX_FONT_SIZE :: 4096.0
MAX_BITMAP_DIM :: 16384
MAX_BITMAP_BYTES :: 1 << 28

MAX_TEXT_BYTES :: text_index.MAX_TEXT_BYTES
Error :: text_index.Error
finite :: text_index.finite
utf8_strict_valid :: text_index.utf8_strict_valid
is_hard_break :: text_index.is_hard_break
validate_line_text :: text_index.validate_line_text
Index_Table :: text_index.Index_Table
index_table_init :: text_index.index_table_init
index_table_init_multiline :: text_index.index_table_init_multiline
index_table_destroy :: text_index.index_table_destroy
rank_in :: text_index.rank_in
table_byte_to_utf16 :: text_index.table_byte_to_utf16
table_utf16_to_byte :: text_index.table_utf16_to_byte
scalar_for_unit :: text_index.scalar_for_unit

when ODIN_TEST {
	@(private)
	reset_index_comparisons :: proc() { text_index.comparisons = 0 }

	@(private)
	index_comparisons :: proc() -> int { return text_index.comparisons }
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

// Work of mapping caret stops to scalars, for the cost tests. Counted in test builds only.
@(private, thread_local)
mapping_work: struct {
	advances: int,
	offset_queries: int, // stops that asked Core Text for their offset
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
