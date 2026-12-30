#+build darwin
package gekko_text

// Single-line shaping with Core Text, metrics, UTF-8/UTF-16 conversion, safe caret
// positions and hit testing. A Line owns its Core Text objects and tables; see
// design.md for units and ownership.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"
import NS "core:sys/darwin/Foundation"

Affinity :: enum u8 {
	Primary,
	Secondary,
}

// Logical points. ascent and descent are positive distances from the baseline.
Metrics :: struct {
	advance:             f64, // includes trailing spaces
	ascent:              f64,
	descent:             f64,
	leading:             f64, // native leading
	trailing_whitespace: f64, // width of trailing whitespace, already part of advance
	height:              f64, // ascent + descent + max(0, leading)
}

// One legal caret position. x values are relative to the line pen origin, in points.
Stop :: struct {
	byte_offset:   int,
	utf16_offset:  int,
	primary:       f64,
	secondary:     f64,
	has_secondary: bool, // secondary differs from primary (bidi boundary)
}

Caret :: struct {
	byte_offset:  int,
	utf16_offset: int,
	x:            f64, // points from the pen origin
	affinity:     Affinity, // the affinity actually used
}

// Never shallow-copy a Line; keep it at a stable address and call line_destroy.
Line :: struct {
	allocator: runtime.Allocator,
	text:      string, // owned copy of the input
	family:    string, // owned; the family Core Text actually resolved
	size:      f64,
	metrics:   Metrics,
	table:     Index_Table,
	stops:     []Stop, // increasing in logical order
	font:      CT.FontRef,
	ct_line:   CT.LineRef, // nil for empty text
	cf_string: CF.StringRef,
	ready:     bool,
	weight:    Weight,
}

@(private)
release :: proc(ref: rawptr) {
	if ref != nil {
		CF.Release(ref)
	}
}

@(private)
cf_to_string :: proc(s: CF.StringRef, allocator: runtime.Allocator) -> (out: string, err: Error) {
	if s == nil {
		return "", .Native
	}
	n := CF.StringGetLength(s)
	enc := CF.StringEncoding(CF.StringBuiltInEncodings.UTF8)
	needed: CF.Index
	converted := CF.StringGetBytes(s, CF.Range{0, n}, enc, 0, false, nil, 0, &needed)
	if converted != n || needed < 0 {
		return "", .Native
	}
	buf, aerr := make([]byte, int(needed), allocator)
	if aerr != nil {
		return "", .Allocation
	}
	if needed > 0 {
		used: CF.Index
		converted = CF.StringGetBytes(s, CF.Range{0, n}, enc, 0, false, raw_data(buf), needed, &used)
		if converted != n || used != needed {
			delete(buf, allocator)
			return "", .Native
		}
	}
	return string(buf), .None
}

@(private)
cf_string_from_utf8 :: proc(s: string) -> CF.StringRef {
	dummy: [1]u8
	ptr: ^CF.UInt8 = (^CF.UInt8)(&dummy[0])
	if len(s) > 0 {
		ptr = (^CF.UInt8)(raw_data(s))
	}
	return CF.StringCreateWithBytes(nil, ptr, CF.Index(len(s)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
}

@(private)
create_regular_font :: proc(family: string, size: f64) -> CT.FontRef {
	when TEXT_COUNT_WORK {
		work_fonts += 1
	}
	if len(family) == 0 {
		return CT.FontCreateUIFontForLanguage(.System, CG.Float(size), nil)
	}
	fam := cf_string_from_utf8(family)
	if fam == nil {
		return nil
	}
	defer release(rawptr(fam))
	keys := [1]rawptr{rawptr(CT.kFontFamilyNameAttribute)}
	vals := [1]rawptr{rawptr(fam)}
	dict := CF.DictionaryCreate(
		nil,
		&keys[0],
		&vals[0],
		1,
		&CF.kTypeDictionaryKeyCallBacks,
		&CF.kTypeDictionaryValueCallBacks,
	)
	if dict == nil {
		return nil
	}
	defer release(rawptr(dict))
	desc := CT.FontDescriptorCreateWithAttributes(dict)
	if desc == nil {
		return nil
	}
	defer release(rawptr(desc))
	return CT.FontCreateWithFontDescriptor(desc, CG.Float(size), nil)
}

// Shapes one unwrapped line. `line` must be a zero record (or a destroyed one).
// `text` and `family` are borrowed only during this call. An empty family selects the
// system UI font; line.family reports what was actually resolved. On error nothing is
// retained and `line` is reset.
line_init :: proc(
	line: ^Line,
	text: string,
	family: string,
	size_pt: f64,
	allocator := context.allocator,
	weight := Weight.Regular,
) -> (
	err: Error,
) {
	if line == nil {
		return .Bad_Input
	}
	line^ = {}
	if weight > .Bold {return .Bad_Input}
	if !finite(size_pt) || !(size_pt > 0) || size_pt > MAX_FONT_SIZE {
		return .Bad_Size
	}
	if len(family) > MAX_FAMILY_BYTES {
		return .Too_Large
	}
	if !utf8_strict_valid(family) {
		return .Invalid_UTF8
	}
	if verr := validate_line_text(text); verr != .None {
		return verr
	}

	line.allocator = allocator
	line.size = size_pt
	defer if err != .None {
		line_destroy(line)
	}

	cloned, cerr := strings.clone(text, allocator)
	if cerr != nil {
		return .Allocation
	}
	line.text = cloned

	if terr := index_table_init(&line.table, line.text, allocator); terr != .None {
		return terr
	}
	total16 := line.table.units[len(line.table.units) - 1]

	line.cf_string = cf_string_from_utf8(line.text)
	if line.cf_string == nil {
		return .Native
	}
	if int(CF.StringGetLength(line.cf_string)) != total16 {
		return .Inconsistent_Ranges
	}

	line.font = create_font(family, size_pt, weight)
	if line.font == nil {
		return .Native
	}
	if weight != .Regular {line.weight = resolved_weight(line.font)}
	fam_ref := CT.FontCopyFamilyName(line.font)
	if fam_ref == nil {
		return .Native
	}
	name, nerr := cf_to_string(fam_ref, allocator)
	release(rawptr(fam_ref))
	if nerr != .None {
		return nerr
	}
	line.family = name

	if serr := line_shape(line, total16); serr != .None {
		return serr
	}
	line.ready = true
	return .None
}

// Shapes a line whose text, table, cf_string and font are set: metrics, then stops.
@(private)
line_shape :: proc(line: ^Line, total16: int) -> Error {
	if merr := measure_shape(line, total16); merr != .None {
		return merr
	}
	return build_stops(line, total16)
}

// The CTLine and metrics of line.cf_string in line.font.
@(private)
measure_shape :: proc(line: ^Line, total16: int) -> Error {
	if total16 == 0 {
		// Empty text: font metrics, zero advance, one stop at zero, no CTLine.
		line.metrics = Metrics {
			advance = 0,
			ascent  = f64(CT.FontGetAscent(line.font)),
			descent = f64(CT.FontGetDescent(line.font)),
			leading = f64(CT.FontGetLeading(line.font)),
		}
	} else {
		if aerr := make_ct_line(line, total16); aerr != .None {
			return aerr
		}
		asc, desc, lead: CG.Float
		width := CT.LineGetTypographicBounds(line.ct_line, &asc, &desc, &lead)
		line.metrics = Metrics {
			advance             = f64(width),
			ascent              = f64(asc),
			descent             = f64(desc),
			leading             = f64(lead),
			trailing_whitespace = f64(CT.LineGetTrailingWhitespaceWidth(line.ct_line)),
		}
	}
	m := &line.metrics
	if !finite(m.advance) || !finite(m.ascent) || !finite(m.descent) || !finite(m.leading) || !finite(m.trailing_whitespace) {
		return .Native
	}
	if m.advance < 0 || m.ascent < 0 || m.descent < 0 || m.trailing_whitespace < 0 {
		return .Native
	}
	m.height = m.ascent + m.descent + max(0, m.leading)
	return .None
}

@(private)
make_ct_line :: proc(line: ^Line, total16: int) -> Error {
	mutable := CF.AttributedStringCreateMutable(nil, 0)
	if mutable == nil {
		return .Native
	}
	defer release(rawptr(mutable))
	CF.AttributedStringReplaceString(mutable, CF.Range{0, 0}, line.cf_string)
	// Verify the length before any attribute range is applied; CF traps on bad ranges.
	if int(CF.AttributedStringGetLength(mutable)) != total16 {
		return .Inconsistent_Ranges
	}
	whole := CF.Range{0, CF.Index(total16)}
	CF.AttributedStringSetAttribute(mutable, whole, CT.kFontAttributeName, rawptr(line.font))
	CF.AttributedStringSetAttribute(mutable, whole, CT.kForegroundColorFromContextAttributeName, rawptr(CF.kBooleanTrue))
	frozen := CF.AttributedStringCreateCopy(nil, mutable)
	if frozen == nil {
		return .Native
	}
	defer release(rawptr(frozen))
	line.ct_line = CT.LineCreateWithAttributedString(frozen)
	if line.ct_line == nil {
		return .Native
	}
	return .None
}

// Native composed-character boundaries in UTF-16 units, including 0 and the total.
@(private)
native_boundaries :: proc(s: CF.StringRef, total16: int, allocator: runtime.Allocator) -> (out: []int, err: Error) {
	list, lerr := make([dynamic]int, 0, 16, allocator)
	if lerr != nil {
		return nil, .Allocation
	}
	_, aerr := append(&list, 0)
	if aerr != nil {
		delete(list)
		return nil, .Allocation
	}
	idx := 0
	for idx < total16 {
		r := CF.StringGetRangeOfComposedCharactersAtIndex(s, CF.Index(idx))
		length := int(r.length)
		if int(r.location) != idx || length <= 0 || idx + length > total16 {
			delete(list)
			return nil, .Inconsistent_Ranges
		}
		idx += length
		_, aerr = append(&list, idx)
		if aerr != nil {
			delete(list)
			return nil, .Allocation
		}
	}
	result, rerr := make([]int, len(list), allocator)
	if rerr != nil {
		delete(list)
		return nil, .Allocation
	}
	copy(result, list[:])
	delete(list)
	return result, .None
}

@(private)
build_stops :: proc(line: ^Line, total16: int) -> Error {
	alloc := line.allocator
	if total16 == 0 {
		stops, serr := make([]Stop, 1, alloc)
		if serr != nil {
			return .Allocation
		}
		line.stops = stops
		return .None
	}
	native, nerr := native_boundaries(line.cf_string, total16, alloc)
	if nerr != .None {
		return nerr
	}
	defer delete(native, alloc)
	units, uerr := caret_stop_units(line.text, &line.table, native, alloc)
	if uerr != .None {
		return uerr
	}
	defer delete(units, alloc)

	stops, serr := make([]Stop, len(units), alloc)
	if serr != nil {
		return .Allocation
	}
	k := 0
	for u, i in units {
		ok: bool
		k, ok = advance_to_unit(&line.table, k, u)
		if !ok {
			delete(stops, alloc)
			return .Inconsistent_Ranges
		}
		stops[i] = Stop{byte_offset = line.table.bytes[k], utf16_offset = u, primary = UNPLACED}
	}
	if one_pass_is_exact(line) && !place_from_runs(line, stops) {
		place_stops(line.ct_line, stops)
	}
	// Whatever the one pass does not give: the end of the line, stops next to characters
	// whose two edges disagree, and every stop of a line that is not plain left to right.
	for &stop in stops {
		if stop.primary != UNPLACED {
			continue
		}
		secondary: CG.Float
		when ODIN_TEST {
			mapping_work.offset_queries += 1
		}
		primary := CT.LineGetOffsetForStringIndex(line.ct_line, CF.Index(stop.utf16_offset), &secondary)
		p, s := f64(primary), f64(secondary)
		stop.primary = p
		stop.secondary = s
		stop.has_secondary = abs(s - p) > 1e-6
	}
	// Every stop, however it was placed.
	for stop in stops {
		if !finite(stop.primary) || !finite(stop.secondary) {
			delete(stops, alloc)
			return .Native
		}
	}
	line.stops = stops
	return .None
}

// Tests set it to n to give the n-th stop (from 1) a NaN position in the one-pass run fill.
when ODIN_TEST {
	@(private, thread_local)
	non_finite_stop: int
}

// Marks a stop that has no position yet. No caret offset is this far left.
@(private = "file")
UNPLACED :: min(f64)

// Whether the one-pass edges are the per-index values for this line. They are not for a line
// with a soft hyphen or a direction control, a run that is not plain left to right in logical
// order, or a system font line that opens with full-width punctuation, whose start Core Text
// trims.
@(private = "file")
one_pass_is_exact :: proc(line: ^Line) -> bool {
	for r in line.text {
		switch r {
		case '\u00AD', '\u061C', '\u200E', '\u200F', '\u202A' ..= '\u202E', '\u2066' ..= '\u2069':
			return false
		}
	}
	if strings.has_prefix(line.family, ".") { // the system UI fonts
		first, _ := utf8.decode_rune_in_string(line.text)
		switch first {
		case '\u2018', '\u201C', '\u3008' ..= '\u301F', '\uFF08', '\uFF3B', '\uFF5B', '\uFF5F':
			return false
		}
	}
	runs := CT.LineGetGlyphRuns(line.ct_line)
	if runs == nil {
		return false
	}
	for r in 0 ..< int(CF.ArrayGetCount(runs)) {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(runs, CF.Index(r)))
		if run == nil || CT.RunGetStatus(run) != {} {
			return false
		}
	}
	return true
}

@(private = "file")
RUN_CHUNK :: 64 // glyphs copied at a time, on the stack

// The cheap form of the pass, for ASCII lines with one glyph per byte and no shaped advance:
// there a glyph's position is its caret offset and the last glyph ends the line. A tab may
// widen. False, with no stop written, for any other line. No caret query is made: the first
// one on a line, like place_stops, makes Core Text compute every edge at several times the
// cost of shaping the line.
@(private = "file")
place_from_runs :: proc(line: ^Line, stops: []Stop) -> bool {
	count := len(line.text)
	if len(stops) != count + 1 {
		return false
	}
	for i in 0 ..< count {
		if c := line.text[i]; (c < 0x20 && c != '\t') || c >= 0x7F {
			return false
		}
	}
	runs := CT.LineGetGlyphRuns(line.ct_line)
	// Two passes: decide first, so that nothing is written for a line that does not qualify.
	for write in ([2]bool{false, true}) {
		at := 0
		for r in 0 ..< int(CF.ArrayGetCount(runs)) {
			run := CT.RunRef(CF.ArrayGetValueAtIndex(runs, CF.Index(r)))
			font := CT.FontRef(CF.DictionaryGetValue(CT.RunGetAttributes(run), rawptr(CT.kFontAttributeName)))
			total := int(CT.RunGetGlyphCount(run))
			if font == nil || total > count - at {
				return false
			}
			for first := 0; first < total; first += RUN_CHUNK {
				n := min(RUN_CHUNK, total - first)
				range := CF.Range{CF.Index(first), CF.Index(n)}
				if write {
					points: [RUN_CHUNK]CG.Point
					CT.RunGetPositions(run, range, &points[0])
					advances: [RUN_CHUNK]CG.Size
					CT.RunGetAdvances(run, range, &advances[0])
					for g in 0 ..< n {
						x := f64(points[g].x)
						when ODIN_TEST {
							if at + 1 == non_finite_stop {
								x = math.nan_f64()
							}
						}
						stops[at].primary = x
						stops[at].secondary = x
						at += 1
						if at == count {
							end := x + f64(advances[g].width)
							stops[count].primary = end
							stops[count].secondary = end
						}
					}
					continue
				}
				indices: [RUN_CHUNK]CF.Index
				glyphs: [RUN_CHUNK]CG.Glyph
				shaped, nominal: [RUN_CHUNK]CG.Size
				CT.RunGetStringIndices(run, range, &indices[0])
				CT.RunGetGlyphs(run, range, &glyphs[0])
				CT.RunGetAdvances(run, range, &shaped[0])
				CT.FontGetAdvancesForGlyphs(font, .Default, &glyphs[0], &nominal[0], CF.Index(n))
				for g in 0 ..< n {
					if int(indices[g]) != at || (shaped[g].width != nominal[g].width && line.text[at] != '\t') {
						return false
					}
					at += 1
				}
			}
		}
		if at != count {
			return false
		}
	}
	return true
}

@(private = "file")
Placement :: struct {
	stops:    []Stop,
	next:     int, // first stop not yet passed
	trailing: f64, // trailing edge of the character before
}

// The block ABI literal of a caret edge callback. It is written out because
// intrinsics.objc_block in a program that also uses Foundation's blocks leaves an
// undefined symbol at link time with -o:speed.
@(private = "file")
Caret_Block :: struct {
	isa:             ^intrinsics.objc_class,
	flags, reserved: i32,
	invoke:          proc "c" (block: ^Caret_Block, offset: f64, index: CF.Index, leading: bool, stop: ^bool),
	descriptor:      ^Caret_Descriptor,
	state:           ^Placement,
}

@(private = "file")
Caret_Descriptor :: struct {
	reserved, size: uint,
}

@(private = "file")
caret_descriptor := Caret_Descriptor{size = size_of(Caret_Block)}

@(private = "file")
place_edge :: proc "c" (block: ^Caret_Block, offset: f64, index: CF.Index, leading: bool, stop: ^bool) {
	state := block.state
	if !leading {
		state.trailing = offset
		return
	}
	for state.next < len(state.stops) && state.stops[state.next].utf16_offset < int(index) {
		state.next += 1
	}
	if state.next >= len(state.stops) {
		return
	}
	at := &state.stops[state.next]
	// Before the first character the trailing edge is zero.
	if at.utf16_offset == int(index) && at.primary == UNPLACED && offset == state.trailing {
		at.primary = offset
		at.secondary = offset
	}
}

// Gives stops their x from one enumeration of the line's caret edges. A stop is placed only
// where the leading edge of its character meets the trailing edge of the one before, which is
// where the value is the one the per-index query returns.
@(private = "file")
place_stops :: proc(ct_line: CT.LineRef, stops: []Stop) {
	state := Placement{stops = stops}
	// lifetime: the block and `state` are on this stack; Core Text calls the block only
	// during this call and keeps no reference.
	edges := Caret_Block{isa = &NS._NSConcreteStackBlock, invoke = place_edge, descriptor = &caret_descriptor, state = &state}
	CT.LineEnumerateCaretOffsets(ct_line, auto_cast &edges)
}

// The scalar at or after `from` whose UTF-16 start is exactly u. Caret stops increase, so a
// whole line advances the cursor at most once per scalar. ok is false when no scalar from there
// starts at u: inside a scalar, past the end or before `from`.
@(private)
advance_to_unit :: proc(t: ^Index_Table, from, u: int) -> (k: int, ok: bool) {
	k = from
	if k < 0 || k >= len(t.units) {
		return 0, false
	}
	for k + 1 < len(t.units) && t.units[k] < u {
		k += 1
		when ODIN_TEST {
			mapping_work.advances += 1
		}
	}
	return k, t.units[k] == u
}

// Releases everything the line owns and resets the record. Safe on a zero record and
// after a failed line_init.
line_destroy :: proc(line: ^Line) {
	if line == nil {
		return
	}
	release(rawptr(line.ct_line))
	release(rawptr(line.font))
	release(rawptr(line.cf_string))
	allocator := line.allocator
	if line.stops != nil {
		delete(line.stops, allocator)
	}
	index_table_destroy(&line.table)
	if len(line.text) > 0 {
		delete(line.text, allocator)
	}
	if len(line.family) > 0 {
		delete(line.family, allocator)
	}
	line^ = {}
}

// ---------------------------------------------------------------------------------
// Queries. All borrow an immutable line.

line_metrics :: proc(line: ^Line) -> Metrics {
	if line == nil {
		return {}
	}
	return line.metrics
}

// Caret positions in logical order. The slice is owned by the line. Nil for a nil line.
line_stops :: proc(line: ^Line) -> []Stop {
	if line == nil {
		return nil
	}
	return line.stops
}

// Total conversions against the exact string the line was shaped from. A nil line
// converts everything to 0.
byte_to_utf16 :: proc(line: ^Line, b: int) -> int {
	if line == nil {
		return 0
	}
	return table_byte_to_utf16(&line.table, b)
}

utf16_to_byte :: proc(line: ^Line, u: int) -> int {
	if line == nil {
		return 0
	}
	return table_utf16_to_byte(&line.table, u)
}

// Index of the last stop whose byte offset is <= b (b clamped to >= 0).
@(private)
stop_floor_byte :: proc(stops: []Stop, offset: int) -> int {
	lo, hi := 0, len(stops)
	b := max(offset, 0)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if stops[mid].byte_offset <= b {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return max(lo - 1, 0)
}

@(private)
stop_floor_utf16 :: proc(stops: []Stop, offset: int) -> int {
	lo, hi := 0, len(stops)
	u := max(offset, 0)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if stops[mid].utf16_offset <= u {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return max(lo - 1, 0)
}

// Caret at a byte offset. The offset is clamped to the line and floored to the
// preceding safe stop. Secondary affinity falls back to primary at positions that have
// no alternate. x is in points from the pen origin.
caret_at :: proc(line: ^Line, byte_offset: int, affinity: Affinity = .Primary) -> (c: Caret, err: Error) {
	if line == nil {
		return {}, .Bad_Input
	}
	if !line.ready || len(line.stops) == 0 {
		return {}, .Not_Ready
	}
	s := line.stops[stop_floor_byte(line.stops, byte_offset)]
	c = Caret {
		byte_offset  = s.byte_offset,
		utf16_offset = s.utf16_offset,
		x            = s.primary,
		affinity     = .Primary,
	}
	if affinity == .Secondary && s.has_secondary {
		c.x = s.secondary
		c.affinity = .Secondary
	}
	return c, .None
}

// Index of the stop whose UTF-16 offset is exactly `h`, or -1. Negative, out-of-range
// and interior (unsafe) offsets are ignored, never floored to a neighbouring stop.
@(private)
safe_hint :: proc(stops: []Stop, h: int) -> int {
	if len(stops) == 0 || h < 0 || h > stops[len(stops) - 1].utf16_offset {
		return -1
	}
	i := stop_floor_utf16(stops, h)
	if stops[i].utf16_offset != h {
		return -1
	}
	return i
}

// Nearest legal caret to x (points from the pen origin). Outside positions choose the
// visual extreme. Ties prefer the stop Core Text suggests, then primary affinity, then
// the smaller byte offset. Nonfinite x is rejected.
hit_test :: proc(line: ^Line, x: f64) -> (c: Caret, err: Error) {
	if line == nil || !finite(x) {
		return {}, .Bad_Input
	}
	if !line.ready || len(line.stops) == 0 {
		return {}, .Not_Ready
	}
	stops := line.stops

	lo_pos := math.INF_F64
	hi_pos := -math.INF_F64
	for s in stops {
		lo_pos = min(lo_pos, s.primary)
		hi_pos = max(hi_pos, s.primary)
		if s.has_secondary {
			lo_pos = min(lo_pos, s.secondary)
			hi_pos = max(hi_pos, s.secondary)
		}
	}
	target := clamp(x, lo_pos, hi_pos)

	best := math.INF_F64
	for s in stops {
		best = min(best, abs(s.primary - target))
		if s.has_secondary {
			best = min(best, abs(s.secondary - target))
		}
	}
	eps := 1e-9 * max(1.0, abs(target))

	hint := -1
	if line.ct_line != nil {
		h := int(CT.LineGetStringIndexForPosition(line.ct_line, CG.Point{CG.Float(x), 0}))
		hint = safe_hint(stops, h)
	}

	found := false
	choice: Caret
	choice_hint := false
	consider :: proc(
		found: ^bool,
		choice: ^Caret,
		choice_hint: ^bool,
		s: Stop,
		pos: f64,
		aff: Affinity,
		is_hint: bool,
	) {
		better := false
		if !found^ {
			better = true
		} else if is_hint != choice_hint^ {
			better = is_hint
		} else if aff != choice.affinity {
			better = aff == .Primary
		} else if s.byte_offset < choice.byte_offset {
			better = true
		}
		if better {
			found^ = true
			choice^ = Caret {
				byte_offset  = s.byte_offset,
				utf16_offset = s.utf16_offset,
				x            = pos,
				affinity     = aff,
			}
			choice_hint^ = is_hint
		}
	}
	for s, i in stops {
		if abs(s.primary - target) <= best + eps {
			consider(&found, &choice, &choice_hint, s, s.primary, .Primary, i == hint)
		}
		if s.has_secondary && abs(s.secondary - target) <= best + eps {
			consider(&found, &choice, &choice_hint, s, s.secondary, .Secondary, i == hint)
		}
	}
	if !found {
		return {}, .Inconsistent_Ranges
	}
	return choice, .None
}

// ---------------------------------------------------------------------------------
// Placement helpers (logical points, y down)

// Baseline y of a line centered in a box of `height` whose top is `top`.
baseline_y :: proc(m: Metrics, top, height: f64) -> f64 {
	return top + (height - m.ascent - m.descent) / 2 + m.ascent
}

// Pen x that centers the advance on `center_x`.
centered_pen_x :: proc(m: Metrics, center_x: f64) -> f64 {
	return center_x - m.advance / 2
}

// Label box height is 1.25 times the font size.
label_height :: proc(size_pt: f64) -> f64 {
	return 1.25 * size_pt
}

// Device pixels per logical point for a target, from actual extents.
scale_for_target :: proc(logical_w, logical_h: f64, pixel_w, pixel_h: int) -> (s: [2]f64, ok: bool) {
	if !finite(logical_w) || !finite(logical_h) || !(logical_w > 0) || !(logical_h > 0) {
		return {}, false
	}
	if pixel_w <= 0 || pixel_h <= 0 {
		return {}, false
	}
	s = {f64(pixel_w) / logical_w, f64(pixel_h) / logical_h}
	if !finite(s.x) || !finite(s.y) || !(s.x > 0) || !(s.y > 0) {
		return {}, false
	}
	return s, true
}
