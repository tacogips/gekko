#+build darwin
package gekko_text

// Batched Core Text caret position lookup on a borrowed CTLine.
// See text/positions/design.md for contract, proof scope, ownership and ABI rules.

import "base:intrinsics"
import "core:c"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Minimum number of requested stops before using single-pass CTLineEnumerateCaretOffsets.
// Tuned from paired alternating measurements in text/positions/bench.
@(private)
CARET_ENUM_MIN_REQUESTS :: 32

@(private = "file")
MAX_POS_INDEX :: i64(max(int)) when size_of(int) <= size_of(CF.Index) else i64(max(CF.Index))

// State of one logical edge (leading or trailing) collected for a requested stop.
Position_Edge_State :: enum u8 {
	Absent    = 0,
	Single    = 1,
	Duplicate = 2,
}

// Scalar lookup callback used by Position_Collector during finalization.
// Returns (primary, secondary, ok) for a parent UTF-16 index.
Position_Lookup_Proc :: proc(ctx: rawptr, parent_index: CF.Index) -> (primary: f64, secondary: f64, ok: bool)

// Deterministic collector that stages per-stop edge state inside an unpublished
// `[]Stop` slice with zero separate scratch allocations. All borrowed slices and
// pointers must remain valid until `position_collector_finish` returns.
Position_Collector :: struct {
	base:       int,
	span:       int,
	units:      []int,
	stops:      []Stop,
	first_unit: int,
	contiguous: bool,
	poisoned:   bool,
}

@(private = "file")
Caret_Block_Descriptor :: struct {
	reserved:       uint,
	size:           uint,
	copy_helper:    proc "c" (dst, src: rawptr),
	dispose_helper: proc "c" (src: rawptr),
	signature:      cstring,
}

@(private = "file")
Caret_Block :: struct {
	isa:        ^intrinsics.objc_class,
	flags:      u32,
	reserved:   u32,
	invoke:     proc "c" (blk: ^Caret_Block, offset: c.double, char_index: CF.Index, leading_edge: c.bool, stop: ^c.bool),
	descriptor: ^Caret_Block_Descriptor,
	collector:  ^Position_Collector,
}

@(private = "file")
caret_block_descriptor := Caret_Block_Descriptor {
	reserved = 0,
	size     = size_of(Caret_Block),
}

foreign import libSystem "system:System"
@(private = "file")
foreign libSystem {
	_NSConcreteStackBlock: intrinsics.objc_class
}

@(private = "file")
finite_f64_raw :: proc "contextless" (v: f64) -> bool {
	bits := transmute(u64)v
	return (bits & 0x7FF0_0000_0000_0000) != 0x7FF0_0000_0000_0000
}

@(private)
validate_line_range :: proc(rng: CF.Range) -> (base: int, span: int, err: Error) {
	if rng.location < 0 || rng.length < 0 {
		return 0, 0, .Inconsistent_Ranges
	}
	loc64 := i64(rng.location)
	len64 := i64(rng.length)
	if loc64 > MAX_POS_INDEX || len64 > MAX_POS_INDEX {
		return 0, 0, .Too_Large
	}
	if len64 > MAX_POS_INDEX - loc64 {
		return 0, 0, .Too_Large
	}
	return int(loc64), int(len64), .None
}

@(private)
validate_stop_count :: proc(count: int) -> Error {
	if count < 0 {
		return .Bad_Input
	}
	if count > max(int) / size_of(Stop) {
		return .Too_Large
	}
	return .None
}

@(private)
validate_local_units :: proc(units: []int, span: int) -> Error {
	if span < 0 {
		return .Inconsistent_Ranges
	}
	prev := -1
	for u in units {
		if u < 0 || u > span || u <= prev {
			return .Bad_Input
		}
		prev = u
	}
	return .None
}

// Initializes `c` to collect caret edge events for parent range [base, base+span)
// and sorted line-local requested `units`, staging state in unpublished `stops`.
// Both `units` and `stops` are borrowed for the lifetime of `c`.
position_collector_init :: proc(
	c: ^Position_Collector,
	base: int,
	span: int,
	units: []int,
	stops: []Stop,
) -> Error {
	if c == nil || len(stops) != len(units) {
		return .Bad_Input
	}
	if base < 0 || span < 0 {
		return .Inconsistent_Ranges
	}
	if i64(base) > MAX_POS_INDEX || i64(span) > MAX_POS_INDEX || i64(span) > MAX_POS_INDEX - i64(base) {
		return .Too_Large
	}
	if uerr := validate_local_units(units, span); uerr != .None {
		return uerr
	}
	for &st in stops {
		st = {}
	}
	first := 0
	contiguous := false
	if len(units) > 0 {
		first = units[0]
		contiguous = (units[len(units) - 1] - first) == len(units) - 1
	}
	c^ = Position_Collector {
		base       = base,
		span       = span,
		units      = units,
		stops      = stops,
		first_unit = first,
		contiguous = contiguous,
		poisoned   = false,
	}
	return .None
}

@(private = "file")
position_collector_push_raw :: proc "contextless" (
	c: ^Position_Collector,
	parent_index: CF.Index,
	leading: bool,
	offset: f64,
) {
	if c == nil {
		return
	}
	if !finite_f64_raw(offset) {
		c.poisoned = true
		return
	}
	b := CF.Index(c.base)
	end := CF.Index(c.base + c.span)
	if parent_index < b || parent_index >= end {
		c.poisoned = true
		return
	}
	if len(c.units) == 0 {
		return
	}
	delta := int(parent_index - b)
	u := delta if leading else delta + 1

	slot := -1
	if c.contiguous {
		if u >= c.first_unit {
			idx := u - c.first_unit
			if idx < len(c.units) {
				slot = idx
			}
		}
	} else {
		lo, hi := 0, len(c.units)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if c.units[mid] < u {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(c.units) && c.units[lo] == u {
			slot = lo
		}
	}
	if slot < 0 {
		return
	}

	st := &c.stops[slot]
	if leading {
		state := st.byte_offset & 3
		if state == 0 {
			st.byte_offset = (st.byte_offset &~ 3) | 1
			st.primary = offset
		} else {
			st.byte_offset = (st.byte_offset &~ 3) | 2
		}
	} else {
		state := (st.byte_offset >> 2) & 3
		if state == 0 {
			st.byte_offset = (st.byte_offset &~ (3 << 2)) | (1 << 2)
			st.secondary = offset
		} else {
			st.byte_offset = (st.byte_offset &~ (3 << 2)) | (2 << 2)
		}
	}
}

// Records one caret edge event into `c`. Out-of-range parent indices or nonfinite
// offsets set `c.poisoned` and are ignored; valid subsequent events still update slots
// while `c.poisoned` remains sticky.
position_collector_push :: proc(
	c: ^Position_Collector,
	parent_index: CF.Index,
	leading: bool,
	offset: f64,
) {
	position_collector_push_raw(c, parent_index, leading, offset)
}

// Reads the staged edge state for slot `index` prior to `position_collector_finish`.
position_collector_slot :: proc(
	c: ^Position_Collector,
	index: int,
	leading: bool,
) -> (
	state: Position_Edge_State,
	offset: f64,
	ok: bool,
) {
	if c == nil || index < 0 || index >= len(c.stops) {
		return .Absent, 0, false
	}
	st := c.stops[index]
	bits := (st.byte_offset & 3) if leading else ((st.byte_offset >> 2) & 3)
	switch bits {
	case 0:
		return .Absent, 0, true
	case 1:
		return .Single, st.primary if leading else st.secondary, true
	case:
		return .Duplicate, 0, true
	}
}

// Finalizes all staged stops in input order. Accepts strictly interior boundaries
// when the stream is unpoisoned and both logical edges recorded a single identical
// finite f64 bit pattern; otherwise issues one `direct_lookup` call for `base + u`.
// When `table != nil`, resolves `byte_offset` via `scalar_for_unit` and `table.bytes`.
// Overwrites every field of `c.stops[i]`; on error the caller must discard `c.stops`.
position_collector_finish :: proc(
	c: ^Position_Collector,
	direct_ctx: rawptr,
	direct_lookup: Position_Lookup_Proc,
	table: ^Index_Table = nil,
) -> Error {
	if c == nil || direct_lookup == nil || len(c.stops) != len(c.units) {
		return .Bad_Input
	}
	for u, i in c.units {
		byte_off := 0
		if table != nil {
			k, ok := scalar_for_unit(table, u)
			if !ok {
				return .Inconsistent_Ranges
			}
			byte_off = table.bytes[k]
		}

		st := c.stops[i]
		lead_state := st.byte_offset & 3
		trail_state := (st.byte_offset >> 2) & 3

		accepted := false
		p, s: f64
		if !c.poisoned && u > 0 && u < c.span && lead_state == 1 && trail_state == 1 {
			if transmute(u64)st.primary == transmute(u64)st.secondary &&
			   finite_f64_raw(st.primary) {
				accepted = true
				p = st.primary
				s = st.primary
			}
		}

		if !accepted {
			lp, ls, ok := direct_lookup(direct_ctx, CF.Index(c.base + u))
			if !ok || !finite_f64_raw(lp) || !finite_f64_raw(ls) {
				return .Native
			}
			p = lp
			s = ls
		}

		c.stops[i] = Stop {
			byte_offset   = byte_off,
			utf16_offset  = u,
			primary       = p,
			secondary     = s,
			has_secondary = abs(s - p) > 1e-6,
		}
	}
	return .None
}

@(private = "file")
caret_block_invoke :: proc "c" (
	blk: ^Caret_Block,
	offset: c.double,
	char_index: CF.Index,
	leading_edge: c.bool,
	stop: ^c.bool,
) {
	_ = stop
	if blk == nil {
		return
	}
	position_collector_push_raw(blk.collector, char_index, bool(leading_edge), f64(offset))
}

@(private)
direct_ct_lookup :: proc(ctx: rawptr, parent_index: CF.Index) -> (f64, f64, bool) {
	line := CT.LineRef(ctx)
	secondary: CG.Float = 0
	primary := CT.LineGetOffsetForStringIndex(line, parent_index, &secondary)
	return f64(primary), f64(secondary), true
}

// Conservative eligibility check for single-pass CTLineEnumerateCaretOffsets.
// Rejects non-positive spans, missing runs, runs with negative or out-of-line string
// ranges, non-identity run text matrices, or active vertical forms.
@(private)
line_eligible_for_enumeration :: proc(line: CT.LineRef, base: int, span: int) -> bool {
	if line == nil || span <= 0 {
		return false
	}
	runs := CT.LineGetGlyphRuns(line)
	if runs == nil {
		return false
	}
	run_count := CF.ArrayGetCount(runs)
	if run_count <= 0 {
		return false
	}
	b := CF.Index(base)
	end := CF.Index(base + span)
	cursor := b
	for i := CF.Index(0); i < run_count; i += 1 {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(runs, i))
		if run == nil {
			return false
		}
		rr := CT.RunGetStringRange(run)
		if rr.location < 0 || rr.length <= 0 {
			return false
		}
		if rr.location != cursor || rr.location > end || rr.length > end - rr.location {
			return false
		}
		cursor += rr.length
		status := CT.RunGetStatus(run)
		if .HasNonIdentityMatrix in status {
			return false
		}
		attrs := CT.RunGetAttributes(run)
		if attrs == nil {
			return false
		}
		{
			if CF.DictionaryGetValue(attrs, rawptr(CT.kGlyphInfoAttributeName)) != nil {
				return false
			}
			vform := CF.DictionaryGetValue(attrs, rawptr(CT.kVerticalFormsAttributeName))
			if vform != nil {
				if CF.GetTypeID(CF.TypeRef(vform)) == CF.BooleanGetTypeID() {
					if CF.BooleanGetValue(CF.BooleanRef(vform)) != false {
						return false
					}
				} else {
					return false
				}
			}
		}
	}
	return cursor == end
}

@(private)
fill_caret_positions_direct :: proc(
	base: int,
	units: []int,
	stops: []Stop,
	table: ^Index_Table,
	direct_ctx: rawptr,
	direct_lookup: Position_Lookup_Proc,
) -> Error {
	for u, i in units {
		byte_off := 0
		if table != nil {
			k, ok := scalar_for_unit(table, u)
			if !ok {
				return .Inconsistent_Ranges
			}
			byte_off = table.bytes[k]
		}
		p, s, ok := direct_lookup(direct_ctx, CF.Index(base + u))
		if !ok || !finite_f64_raw(p) || !finite_f64_raw(s) {
			return .Native
		}
		stops[i] = Stop {
			byte_offset   = byte_off,
			utf16_offset  = u,
			primary       = p,
			secondary     = s,
			has_secondary = abs(s - p) > 1e-6,
		}
	}
	return .None
}

// Shared private fill routine used by `caret_positions` and `build_stops`.
// Caller must already have validated `line != nil`, `[base, base+span)` within
// signed bounds, `units` strictly increasing in `[0, span]`, and `len(stops) == len(units)`.
@(private)
fill_caret_positions :: proc(
	line: CT.LineRef,
	provenance: Line_Provenance,
	base: int,
	span: int,
	units: []int,
	stops: []Stop,
	table: ^Index_Table,
	direct_ctx: rawptr,
	direct_lookup: Position_Lookup_Proc,
) -> Error {
	if len(units) == 0 {
		return .None
	}
	if provenance != .Source || len(units) < CARET_ENUM_MIN_REQUESTS || !line_eligible_for_enumeration(line, base, span) {
		return fill_caret_positions_direct(base, units, stops, table, direct_ctx, direct_lookup)
	}

	collector: Position_Collector
	if ierr := position_collector_init(&collector, base, span, units, stops); ierr != .None {
		return ierr
	}

	blk := Caret_Block {
		isa        = &_NSConcreteStackBlock,
		flags      = 0,
		reserved   = 0,
		invoke     = caret_block_invoke,
		descriptor = &caret_block_descriptor,
		collector  = &collector,
	}
	CT.LineEnumerateCaretOffsets(
		line,
		(^Objc_Block(proc "c" (offset: c.double, charIndex: CF.Index, leadingEdge: c.bool, stop: ^c.bool)))(&blk),
	)

	return position_collector_finish(&collector, direct_ctx, direct_lookup, table)
}

// Computes caret positions for sorted line-local UTF-16 boundaries `units` on an
// already-shaped borrowed Core Text `line`, including typesetter lines whose string
// range starts at a nonzero parent offset.
//
// `line` and `units` are borrowed for this call only (`line` is never retained or
// released). `Stop.utf16_offset` reports the requested line-local offset; `Stop.byte_offset`
// is set to 0 because a bare `CTLine` has no UTF-8 byte table (join by ordinal).
// On success returns an exact-length slice owned by the caller (release once with
// `delete(stops, allocator)`), or `nil, .None` when `units` is empty on a valid line.
// On error releases all owned storage and returns `nil`.
// Source attests that the line represents the original, untransformed source
// range. Callers must use Unknown for truncated, justified, or substituted
// lines, or whenever that provenance cannot be established.
Line_Provenance :: enum { Unknown, Source }

caret_positions :: proc(
	line: CT.LineRef,
	units: []int,
	allocator := context.allocator,
	provenance: Line_Provenance = .Unknown,
) -> (
	stops: []Stop,
	err: Error,
) {
	if line == nil {
		return nil, .Bad_Input
	}
	rng := CT.LineGetStringRange(line)
	base, span, rerr := validate_line_range(rng)
	if rerr != .None {
		return nil, rerr
	}
	if cerr := validate_stop_count(len(units)); cerr != .None {
		return nil, cerr
	}
	if uerr := validate_local_units(units, span); uerr != .None {
		return nil, uerr
	}
	if len(units) == 0 {
		return nil, .None
	}

	out, aerr := make([]Stop, len(units), allocator)
	if aerr != nil {
		return nil, .Allocation
	}
	if ferr := fill_caret_positions(line, provenance, base, span, units, out, nil, rawptr(line), direct_ct_lookup); ferr != .None {
		delete(out, allocator)
		return nil, ferr
	}
	return out, .None
}
