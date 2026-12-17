#+build darwin
package gekko_text

// Inline oblique and bold emphasis on ONE shaped line and ONE bitmap. The Core Text line
// is never reshaped or split: each native glyph run is drawn in the same bitmap context in
// maximal glyph subranges of equal effective style (color and flags), so advances,
// kerning, ligatures, bidi order and fallback are exactly those of `rasterize`. Emphasis
// changes ink only. See emphasis/design.md for the invariants, the Lean model in
// emphasis/Emphasis.lean and the Quint model in emphasis/Emphasis.qnt.

import "base:runtime"
import "core:math"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

Emphasis :: enum u8 {
	Oblique,
	Bold,
}

Emphasis_Flags :: bit_set[Emphasis;u8]

// Half-open UTF-8 byte range [from, to) of `line.text` that replaces ALL four default
// color components and BOTH flags. Records must be sorted, disjoint, nonempty and start and
// end on scalar starts. Callers merge intersecting intentions first. Adjacent equal
// records are allowed.
Emphasis_Run :: struct {
	from, to: int,
	rgba:     [4]f32,
	flags:    Emphasis_Flags,
}

// Design parameters (design.md, "Ink and bounds"): synthetic shear and bold displacement.
@(private)
EMPH_SHEAR :: 0.20
@(private)
EMPH_BOLD_MAX :: 1.0
@(private)
EMPH_BOLD_DIV :: 24.0
@(private)
EMPH_EDGE_LIMIT :: 1.0e7
@(private)
EMPH_FLAG_MASK :: u8(3)

// ---------------------------------------------------------------------------------
// Test-only instrumentation, nil in production.

@(private)
Emph_Fault :: enum u8 {
	None,
	Space,
	Measure,
	Geometry,
	Preflight,
	Pixels,
	Draw_Ctx,
	Scratch,
	Late_Mapping,
}

@(private)
Emph_Event_Kind :: enum u8 {
	Acquire,
	Release,
	Fail,
	Publish,
	Return,
}

@(private)
Emph_Resource :: enum u8 {
	None,
	Space,
	Measure_Ctx,
	Pixels,
	Draw_Ctx,
	Scratch,
}

@(private)
Emph_Event :: struct {
	kind:     Emph_Event_Kind,
	resource: Emph_Resource,
	site:     int, // Emph_Fault for Fail, the Error for Return, else 0
}

@(private)
Emph_Probe :: struct {
	force_index_copy: bool,
	fault:            Emph_Fault, // injected failure site
	fault_after:      int, // Late_Mapping: fail the lookup once this many glyphs were inspected
	events:           [dynamic]Emph_Event,
	native_runs:      int,
	glyphs:           int,
	lookup_steps:     int,
	spans:            int, // visible spans drawn
	strikes:          int, // CT.RunDraw calls
	draw_calls:       int,
	scratch_bytes:    int,
	bitmaps:          int,
}

@(private)
emph_event :: proc(p: ^Emph_Probe, kind: Emph_Event_Kind, res: Emph_Resource, site: int = 0) {
	if p != nil {
		append(&p.events, Emph_Event{kind, res, site})
	}
}

@(private)
emph_fault :: proc(p: ^Emph_Probe, f: Emph_Fault) -> bool {
	return p != nil && p.fault == f
}

@(private)
emph_fail :: proc(p: ^Emph_Probe, site: Emph_Fault) {
	emph_event(p, .Fail, .None, int(site))
}

// ---------------------------------------------------------------------------------
// Pure decisions

// Effective style of a glyph or gap.
@(private)
Emph_Style :: struct {
	rgba:  [4]f32,
	flags: Emphasis_Flags,
}

// Raw bits other than the two defined flags are forged.
@(private)
emph_flags_valid :: proc(f: Emphasis_Flags) -> bool {
	return (transmute(u8)f) & ~EMPH_FLAG_MASK == 0
}

@(private)
emph_bold_offset :: proc(size: f64) -> f64 {
	return min(EMPH_BOLD_MAX, size / EMPH_BOLD_DIV)
}

// Per-strike context opacity of a bold span of opacity `a`: two covered strikes compose
// to exactly `a` (1 - (1 - p)^2 = a) so solid stems are not doubled.
@(private)
emph_bold_strike_alpha :: proc(a: f64) -> f64 {
	return a / (1 + math.sqrt(1 - a))
}

@(private)
emph_strike_count :: proc(st: Emph_Style) -> int {
	if .Bold in st.flags {
		return 2
	}
	return 1
}

// Advances a nondecreasing cursor `i` into strictly increasing `col` to test exact membership
// of `offset`, falling back to full binary search if `offset` precedes `col[i]`.
@(private)
emph_is_scalar_from :: proc(col: []int, cursor: ^int, offset: int) -> bool {
	n := len(col)
	if n == 0 || offset < 0 {
		return false
	}
	i := cursor^
	if i >= 0 && i < n && col[i] <= offset {
		if col[i] == offset {
			return true
		}
		if i + 1 < n && col[i + 1] >= offset {
			cursor^ = i + 1
			return col[i + 1] == offset
		}
		lo, hi := i + 1, n
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if col[mid] <= offset {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		idx := max(lo - 1, 0)
		cursor^ = idx
		return col[idx] == offset
	}
	idx := rank_in(col, offset)
	cursor^ = idx
	return col[idx] == offset
}

// Least stop byte offset >= `x` starting from cursor `si`, identical to `stop_ceil_byte`.
@(private)
emph_stop_ceil_from :: proc(stops: []Stop, si: ^int, x: int) -> int {
	n := len(stops)
	if n == 0 {
		return x
	}
	i := si^
	if i >= 0 && i < n && (i == 0 || stops[i - 1].byte_offset < x) {
		if stops[i].byte_offset >= x {
			return stops[i].byte_offset
		}
		if i + 1 < n && stops[i + 1].byte_offset >= x {
			si^ = i + 1
			return stops[i + 1].byte_offset
		}
		lo, hi := i + 1, n
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if stops[mid].byte_offset >= x {
				hi = mid
			} else {
				lo = mid + 1
			}
		}
		si^ = lo
		if lo >= n {
			return x
		}
		return stops[lo].byte_offset
	}
	lo, hi := 0, n
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if stops[mid].byte_offset >= x {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	si^ = lo
	if lo >= n {
		return x
	}
	return stops[lo].byte_offset
}

// Validation of the default, every record and the scale, in design order. Endpoints are
// compared before any arithmetic or indexing. Single pass over `runs` with a monotone cursor
// (and O(1) ASCII fast path when every scalar is one byte).
@(private)
emph_validate :: proc(line: ^Line, rgba: [4]f32, runs: []Emphasis_Run, scale: [2]f64) -> Error {
	if !color_valid(rgba) {
		return .Bad_Input
	}
	bytes := line.table.bytes
	scalars := max(len(bytes) - 1, 0)
	if len(runs) > scalars {
		return .Bad_Input
	}
	if len(runs) > 0 {
		total := len(line.text)
		// Strictly increasing bytes[0..=scalars] with bytes[0]==0 and bytes[scalars]==total
		// implies bytes[k]==k for all k when scalars==total (pure ASCII).
		ascii := len(bytes) - 1 == total && bytes[0] == 0 && bytes[len(bytes) - 1] == total
		prev := 0
		cursor := 0
		for r, i in runs {
			if !color_valid(r.rgba) || !emph_flags_valid(r.flags) {
				return .Bad_Input
			}
			if r.from < 0 || r.to > total || r.from >= r.to || r.from < prev {
				return .Bad_Input
			}
			if !ascii {
				// When r.from == prev on i > 0, prev was already validated as a scalar start.
				if (i == 0 || r.from != prev) && !emph_is_scalar_from(bytes, &cursor, r.from) {
					return .Bad_Input
				}
				if !emph_is_scalar_from(bytes, &cursor, r.to) {
					return .Bad_Input
				}
			}
			prev = r.to
		}
	}
	return emph_scale_check(scale)
}

@(private)
emph_scale_check :: proc(scale: [2]f64) -> Error {
	if !finite(scale.x) || !finite(scale.y) || !(scale.x > 0) || !(scale.y > 0) || scale.x > 64 || scale.y > 64 {
		return .Bad_Input
	}
	return .None
}

// Style of the safe stop whose byte offset is `stop_byte`: the last record starting at or
// before it wins while the stop is below its end. An optional `hint` accelerates sequential
// lookups in O(1) while falling back to the exact binary search for non-sequential offsets.
@(private)
emph_style_at_stop :: proc(
	runs: []Emphasis_Run,
	fallback: [4]f32,
	stop_byte: int,
	hint: ^int = nil,
	steps_out: ^int = nil,
) -> Emph_Style {
	lo := 0
	found := false
	if hint != nil {
		h := hint^
		if h >= 0 && h < len(runs) {
			if runs[h].from <= stop_byte {
				if stop_byte < runs[h].to {
					lo = h + 1
					found = true
				} else if h + 1 < len(runs) && runs[h + 1].from <= stop_byte {
					if stop_byte < runs[h + 1].to {
						lo = h + 2
						found = true
					}
				} else {
					lo = h + 1
					found = true
				}
			} else if h > 0 && runs[h - 1].from <= stop_byte {
				lo = h
				found = true
			} else if h == 0 {
				lo = 0
				found = true
			}
		}
	}
	if !found {
		hi := len(runs)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if runs[mid].from <= stop_byte {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if steps_out != nil {
			steps_out^ += search_steps(len(runs))
		}
	} else if steps_out != nil {
		steps_out^ += 1
	}
	if hint != nil {
		hint^ = max(lo - 1, 0)
	}
	if lo > 0 && stop_byte < runs[lo - 1].to {
		return Emph_Style{runs[lo - 1].rgba, runs[lo - 1].flags}
	}
	return Emph_Style{fallback, {}}
}
// MUTANT_ANCHOR

@(private)
Emph_Map :: struct {
	table:    ^Index_Table,
	stops:    []Stop,
	runs:     []Emphasis_Run,
	fallback: [4]f32,
}

// Effective style of the native glyph whose Core Text source index is `unit` (UTF-16).
@(private)
emph_style_at_unit :: proc(m: ^Emph_Map, unit: int, probe: ^Emph_Probe) -> (st: Emph_Style, err: Error) {
	if m == nil || m.table == nil || len(m.table.units) == 0 || len(m.table.bytes) != len(m.table.units) || len(m.stops) == 0 {
		return {}, .Inconsistent_Ranges
	}
	total16 := m.table.units[len(m.table.units) - 1]
	if unit < 0 || unit >= total16 {
		return {}, .Inconsistent_Ranges
	}
	k, ok := scalar_for_unit(m.table, unit)
	if !ok {
		return {}, .Inconsistent_Ranges
	}
	if probe != nil {
		probe.lookup_steps += search_steps(len(m.table.units)) + search_steps(len(m.stops)) + search_steps(len(m.runs))
	}
	stop := m.stops[stop_floor_byte(m.stops, m.table.bytes[k])]
	return emph_style_at_stop(m.runs, m.fallback, stop.byte_offset), .None
}

// Summary of the effective partition of [0, len(text)) into default gaps and projected
// records, computed without materializing it.
@(private)
Emph_Plan :: struct {
	multi:        bool, // more than one effective color (invisible segments included)
	first:        Emph_Style,
	visible:      bool, // some segment has alpha > 0
	flags:        Emphasis_Flags, // union over visible segments only
	common_alpha: bool,
	alpha:        f32,
}

@(private)
Emph_Mode :: enum u8 { Empty, Uniform, Styled, Emphasized }

@(private)
emph_mode :: proc(plan: Emph_Plan) -> Emph_Mode {
	if !plan.visible {
		return .Empty
	}
	if plan.flags != {} {
		return .Emphasized
	}
	return .Styled if plan.multi else .Uniform
}

@(private)
emph_plan :: proc(line: ^Line, rgba: [4]f32, runs: []Emphasis_Run) -> (p: Emph_Plan) {
	have_first := false
	have_alpha := false
	p.common_alpha = true
	segment :: proc(out: ^Emph_Plan, seen_first, seen_alpha: ^bool, st: Emph_Style) {
		if !seen_first^ {
			out.first = st
			seen_first^ = true
		} else if st.rgba != out.first.rgba {
			out.multi = true
		}
		if st.rgba[3] > 0 {
			out.visible = true
			out.flags += st.flags
			if !seen_alpha^ {
				out.alpha = st.rgba[3]
				seen_alpha^ = true
			} else if st.rgba[3] != out.alpha {
				out.common_alpha = false
			}
		}
	}
	total := len(line.text)
	pos := 0
	si := 0
	prev_to := -1
	prev_pt := 0
	for r in runs {
		pf := prev_pt if r.from == prev_to else emph_stop_ceil_from(line.stops, &si, r.from)
		pt := emph_stop_ceil_from(line.stops, &si, r.to)
		prev_to = r.to
		prev_pt = pt
		if pf >= pt {
			continue
		}
		if pf > pos {
			segment(&p, &have_first, &have_alpha, Emph_Style{rgba, {}})
		}
		segment(&p, &have_first, &have_alpha, Emph_Style{r.rgba, r.flags})
		pos = pt
	}
	if pos < total {
		segment(&p, &have_first, &have_alpha, Emph_Style{rgba, {}})
	}
	return
}

// Union of the typographic box [0, advance] x [-descent, ascent] and a non-null native
// ink rectangle of positive width or height. Malformed native values give .Native.
@(private)
emph_union :: proc(
	advance, ascent, descent: f64,
	ink_null: bool,
	ix, iy, iw, ih: f64,
) -> (
	l, r, b, t: f64,
	err: Error,
) {
	if !finite(advance) || advance < 0 || !finite(ascent) || ascent < 0 || !finite(descent) || descent < 0 {
		return 0, 0, 0, 0, .Native
	}
	l, r = 0, advance
	b, t = -descent, ascent
	if !ink_null {
		if !finite(ix) || !finite(iy) || !finite(iw) || !finite(ih) || iw < 0 || ih < 0 {
			return 0, 0, 0, 0, .Native
		}
		if iw > 0 || ih > 0 {
			rx := ix + iw
			ty := iy + ih
			if !finite(rx) || !finite(ty) {
				return 0, 0, 0, 0, .Native
			}
			l = min(l, ix)
			r = max(r, rx)
			b = min(b, iy)
			t = max(t, ty)
		}
	}
	return
}

// Padded pixel box of the union [l,r] x [b,t] (baseline-relative, y up) for shear `h` and
// bold displacement `d`, with the dimension, stride and byte limits. Precedence: scale
// (.Bad_Input), malformed operands (.Native), then limits (.Too_Large). Every padded edge is
// checked before integer conversion.
@(private)
emph_box :: proc(
	l, r, b, t: f64,
	advance, ascent, descent: f64,
	h, d: f64,
	scale: [2]f64,
	phase_x: f64 = 0,
) -> (
	x0, y0, width, height, stride, nbytes: int,
	err: Error,
) {
	if serr := emph_scale_check(scale); serr != .None {
		return 0, 0, 0, 0, 0, 0, serr
	}
	if !finite(advance) || advance < 0 || !finite(ascent) || ascent < 0 || !finite(descent) || descent < 0 {
		return 0, 0, 0, 0, 0, 0, .Native
	}
	if !finite(h) || h < 0 || !finite(d) || d < 0 {
		return 0, 0, 0, 0, 0, 0, .Native
	}
	if !finite(l) || !finite(r) || !finite(b) || !finite(t) || l > r || b > t {
		return 0, 0, 0, 0, 0, 0, .Native
	}
	lo := l + min(0, h * b)
	hi := r + max(0, h * t) + d
	fx0 := math.floor(lo * scale.x + phase_x) - 1
	fx1 := math.ceil(hi * scale.x + phase_x) + 1
	fy0 := math.floor(-t * scale.y) - 1
	fy1 := math.ceil(-b * scale.y) + 1
	if !(abs(fx0) < EMPH_EDGE_LIMIT) || !(abs(fx1) < EMPH_EDGE_LIMIT) || !(abs(fy0) < EMPH_EDGE_LIMIT) || !(abs(fy1) < EMPH_EDGE_LIMIT) {
		return 0, 0, 0, 0, 0, 0, .Too_Large
	}
	px0, px1, py0, py1 := int(fx0), int(fx1), int(fy0), int(fy1)
	w := px1 - px0
	ht := py1 - py0
	if w < 1 || ht < 1 || w > MAX_BITMAP_DIM || ht > MAX_BITMAP_DIM {
		return 0, 0, 0, 0, 0, 0, .Too_Large
	}
	st := w * 4
	if ht > MAX_BITMAP_BYTES / st {
		return 0, 0, 0, 0, 0, 0, .Too_Large
	}
	return px0, py0, w, ht, st, st * ht, .None
}

// ---------------------------------------------------------------------------------
// Grouping of consecutive glyph styles into maximal equal-style spans, one native run at a
// time. `cursor` is the ordinal of the next glyph.

@(private)
Emph_Span :: struct {
	from, to: int, // glyph ordinals, half open
	style:    Emph_Style,
}

@(private)
Emph_Group :: struct {
	active:  bool,
	pending: bool,
	cursor:  int,
	start:   int,
	key:     Emph_Style,
	spans:   int, // emitted nonempty intervals, invisible ones included
	visible: int, // emitted visible intervals
	strikes: int, // strikes of the visible intervals
}

@(private)
emph_group_reset :: proc(g: ^Emph_Group) {
	g.active = false
	g.pending = false
	g.cursor = 0
	g.start = 0
	g.key = {}
}

@(private)
emph_group_begin :: proc(g: ^Emph_Group) {
	emph_group_reset(g)
	g.active = true
}

@(private)
emph_group_emit :: proc(g: ^Emph_Group, s: Emph_Span) {
	g.spans += 1
	if s.style.rgba[3] > 0 {
		g.visible += 1
		g.strikes += emph_strike_count(s.style)
	}
}

@(private)
emph_group_push :: proc(g: ^Emph_Group, st: Emph_Style) -> (s: Emph_Span, emit: bool) {
	if !g.active {
		return
	}
	ord := g.cursor
	g.cursor += 1
	if !g.pending {
		g.pending = true
		g.start = ord
		g.key = st
		return
	}
	if g.key == st {
		return
	}
	s = Emph_Span{g.start, ord, g.key}
	emit = true
	emph_group_emit(g, s)
	g.start = ord
	g.key = st
	return
}

@(private)
emph_group_finish :: proc(g: ^Emph_Group) -> (s: Emph_Span, emit: bool) {
	if g.active && g.pending {
		s = Emph_Span{g.start, g.cursor, g.key}
		emit = true
		emph_group_emit(g, s)
	}
	emph_group_reset(g)
	return
}

// Discards the pending span.
@(private)
emph_group_abort :: proc(g: ^Emph_Group) {
	emph_group_reset(g)
}

// ---------------------------------------------------------------------------------
// Entry

// Rasterizes `line` with `rgba` as the default style and `runs` overriding color and flags
// on byte ranges of the shaped display string, into one ordinary bitmap suitable for a
// single upload and draw. Runs must be sorted, disjoint, nonempty, in bounds, on scalar
// starts, with finite channels in [0,1] and only defined flag bits, else .Bad_Input (even
// for an invisible or collapsed record; the destination stays zero). A grapheme (or any
// indivisible native glyph) takes the style at its first byte; a record covering only a
// combining mark has no effect. Nil or empty `runs` is exactly `rasterize`; records with no
// visible flag behave exactly as `rasterize_styled`. Oblique shears ink to the right by 0.2
// times the height above the baseline; bold adds a second strike displaced right by
// min(1, size/24) points. Emphasis never changes advances, shaping or the Line; the bitmap
// is padded for the overhang, so its extent, `left` and `top` may exceed the color-only
// bitmap. Visible spans of varying opacity use per-strike opacity a / (1 + sqrt(1 - a)) for
// bold, so mixed-opacity bold fringes are lighter than common-opacity ones. `bm` must be a
// zero or destroyed record, `line` and `runs` are only borrowed for the call and the
// bitmap, allocated with `allocator`, is independent of both.
// phase_x is a physical-pixel offset in the closed range [-0.5, 0.5];
// it defaults to zero and invalid values return .Bad_Input.
rasterize_emphasized :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	runs: []Emphasis_Run,
	scale: [2]f64,
	allocator := context.allocator,
	phase_x: f64 = 0, // fractional device-pixel offset from the snapped pen
) -> Error {
	return emph_impl(bm, line, rgba, runs, scale, allocator, nil, phase_x)
}

@(private)
emph_impl :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	runs: []Emphasis_Run,
	scale: [2]f64,
	allocator: runtime.Allocator,
	probe: ^Emph_Probe,
	phase_x: f64 = 0, // fractional device-pixel offset from the snapped pen
) -> (
	err: Error,
) {
	err = emph_core(bm, line, rgba, runs, scale, allocator, probe, phase_x)
	emph_event(probe, .Return, .None, int(err))
	return
}

@(private)
emph_core :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	runs: []Emphasis_Run,
	scale: [2]f64,
	allocator: runtime.Allocator,
	probe: ^Emph_Probe,
	phase_x: f64 = 0, // fractional device-pixel offset from the snapped pen
) -> (
	err: Error,
) {
	if len(runs) == 0 {
		return rasterize(bm, line, rgba, scale, allocator, phase_x = phase_x)
	}
	if bm == nil {
		return .Bad_Input
	}
	bm^ = {}
	if line == nil {
		return .Bad_Input
	}
	if !line.ready {
		return .Not_Ready
	}
	if !(abs(phase_x) <= 0.5) {
		return .Bad_Input
	}
	if verr := emph_validate(line, rgba, runs, scale); verr != .None {
		return verr
	}

	plan := emph_plan(line, rgba, runs)
	switch emph_mode(plan) {
	case .Empty:
		return rasterize(bm, line, {0, 0, 0, 0}, scale, allocator, phase_x = phase_x)
	case .Uniform:
		return rasterize(bm, line, plan.first.rgba, scale, allocator, phase_x = phase_x)
	case .Styled, .Emphasized:
		// Both use the same span renderer. Only visible flags add shear or a second strike.
	}
	if line.ct_line == nil {
		return .Native
	}

	out := Bitmap {
		allocator = allocator,
		scale     = scale,
	}
	space: CG.ColorSpaceRef
	ctx: CG.ContextRef
	pix_live := false
	defer {
		if ctx != nil {
			CG.ContextFlush(ctx)
			CG.ContextRelease(ctx)
			ctx = nil
			emph_event(probe, .Release, .Draw_Ctx)
		}
		if space != nil {
			CG.ColorSpaceRelease(space)
			space = nil
			emph_event(probe, .Release, .Space)
		}
		if pix_live && err != .None {
			bitmap_destroy(&out)
			pix_live = false
			emph_event(probe, .Release, .Pixels)
		}
	}

	if emph_fault(probe, .Space) {
		emph_fail(probe, .Space)
		return .Native
	}
	space = CG.ColorSpaceCreateDeviceRGB()
	if space == nil {
		emph_fail(probe, .Space)
		return .Native
	}
	emph_event(probe, .Acquire, .Space)

	l, r, b, t, merr := emph_measure(line, space, probe)
	if merr != .None {
		return merr
	}
	shear := EMPH_SHEAR if .Oblique in plan.flags else 0.0
	bold := emph_bold_offset(line.size) if .Bold in plan.flags else 0.0
	metrics := line.metrics
	x0, y0, width, height, stride, nbytes, gerr := emph_box(l, r, b, t, metrics.advance, metrics.ascent, metrics.descent, shear, bold, scale, phase_x)
	if gerr != .None {
		emph_fail(probe, .Geometry)
		return gerr
	}
	array, nruns, max_glyphs, perr := emph_preflight(line)
	if perr != .None {
		emph_fail(probe, .Preflight)
		return perr
	}

	if emph_fault(probe, .Pixels) {
		emph_fail(probe, .Pixels)
		return .Allocation
	}
	pixels, aerr := make([]byte, nbytes, allocator)
	if aerr != nil {
		emph_fail(probe, .Pixels)
		return .Allocation
	}
	pix_live = true
	emph_event(probe, .Acquire, .Pixels)
	if probe != nil {
		probe.bitmaps += 1
	}
	out.pixels = pixels
	out.stride = stride
	out.width = width
	out.height = height
	out.left = x0
	out.top = y0

	if emph_fault(probe, .Draw_Ctx) {
		emph_fail(probe, .Draw_Ctx)
		return .Native
	}
	ctx = CG.BitmapContextCreate(raw_data(pixels), uint(width), uint(height), 8, uint(stride), space, bitmap_info())
	if ctx == nil {
		emph_fail(probe, .Draw_Ctx)
		return .Native
	}
	emph_event(probe, .Acquire, .Draw_Ctx)
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	CG.ContextSetAllowsFontSmoothing(ctx, false)
	CG.ContextSetShouldSmoothFonts(ctx, false)
	CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
	CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(ctx, false)
	CG.ContextTranslateCTM(ctx, CG.Float(f64(-x0) + phase_x), CG.Float(height + y0))
	CG.ContextScaleCTM(ctx, CG.Float(scale.x), CG.Float(scale.y))

	em := Emph_Map {
		table    = &line.table,
		stops    = line.stops,
		runs     = runs,
		fallback = rgba,
	}
	derr := emph_draw_runs(ctx, array, nruns, &em, plan.common_alpha, max_glyphs, bold, allocator, probe)
	CG.ContextFlush(ctx)
	CG.ContextRelease(ctx)
	ctx = nil
	emph_event(probe, .Release, .Draw_Ctx)
	if derr != .None {
		return derr
	}
	CG.ColorSpaceRelease(space)
	space = nil
	emph_event(probe, .Release, .Space)

	// Common opacity: draw opaque, then apply the rounded multiplier once, as rasterize.
	if plan.common_alpha && plan.alpha < 1 {
		alpha := plan.alpha
		for i in 0 ..< len(pixels) {
			pixels[i] = u8(f32(pixels[i]) * alpha + 0.5)
		}
	}
	bm^ = out
	pix_live = false
	emph_event(probe, .Publish, .Pixels)
	return .None
}

// Ink measurement in a scratch context with identity text matrix and pen at zero.
@(private)
emph_measure :: proc(line: ^Line, space: CG.ColorSpaceRef, probe: ^Emph_Probe) -> (l, r, b, t: f64, err: Error) {
	if emph_fault(probe, .Measure) {
		emph_fail(probe, .Measure)
		return 0, 0, 0, 0, .Native
	}
	scratch := CG.BitmapContextCreate(nil, 1, 1, 8, 4, space, bitmap_info())
	if scratch == nil {
		emph_fail(probe, .Measure)
		return 0, 0, 0, 0, .Native
	}
	emph_event(probe, .Acquire, .Measure_Ctx)
	CG.ContextSetAllowsFontSmoothing(scratch, false)
	CG.ContextSetShouldSmoothFonts(scratch, false)
	CG.ContextSetAllowsFontSubpixelPositioning(scratch, true)
	CG.ContextSetShouldSubpixelPositionFonts(scratch, true)
	CG.ContextSetAllowsFontSubpixelQuantization(scratch, false)
	CG.ContextSetShouldSubpixelQuantizeFonts(scratch, false)
	CG.ContextSetTextMatrix(scratch, CG.AffineTransform{1, 0, 0, 1, 0, 0})
	CG.ContextSetTextPosition(scratch, 0, 0)
	ink := CT.LineGetImageBounds(line.ct_line, scratch)
	CG.ContextRelease(scratch)
	emph_event(probe, .Release, .Measure_Ctx)

	ink_null := false
	if CG.RectIsNull(ink) {
		ink_null = true
	}
	m := line.metrics
	l, r, b, t, err = emph_union(
		m.advance,
		m.ascent,
		m.descent,
		ink_null,
		f64(ink.origin.x),
		f64(ink.origin.y),
		f64(ink.size.width),
		f64(ink.size.height),
	)
	if err != .None {
		emph_fail(probe, .Measure)
	}
	return
}

// Counts check before any pixel allocation: native runs and the largest glyph count that
// sizes the single optional index buffer. Returns the borrowed run array and run count so
// `emph_draw_runs` does not query Core Text a second time.
@(private)
emph_preflight :: proc(line: ^Line) -> (array: CF.ArrayRef, nruns, max_glyphs: int, err: Error) {
	array = CT.LineGetGlyphRuns(line.ct_line)
	if array == nil {
		return nil, 0, 0, .Native
	}
	nruns = int(CF.ArrayGetCount(array))
	if nruns < 0 {
		return nil, 0, 0, .Native
	}
	for i in 0 ..< nruns {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(array, CF.Index(i)))
		if run == nil {
			return nil, 0, 0, .Native
		}
		n := int(CT.RunGetGlyphCount(run))
		if n < 0 {
			return nil, 0, 0, .Native
		}
		if n > MAX_BITMAP_BYTES / size_of(CF.Index) {
			return nil, 0, 0, .Too_Large
		}
		max_glyphs = max(max_glyphs, n)
	}
	return array, nruns, max_glyphs, .None
}

// Sequential cursor over `Emph_Map` used by `emph_draw_runs`. Repeated, adjacent and BMP
// indices resolve in O(1); descending or nonmonotone indices fall back to exact binary search.
@(private)
Emph_Cursor :: struct {
	total16:        int,
	unit_is_scalar: bool, // true iff every scalar has UTF-16 length 1 (no surrogate pairs)
	have_unit:      bool,
	last_unit:      int,
	last_k:         int,
	stop_idx:       int,
	have_style:     bool,
	last_stop_byte: int,
	last_style:     Emph_Style,
	run_hint:       int,
}

@(private)
emph_cursor_style :: proc(m: ^Emph_Map, cur: ^Emph_Cursor, unit: int, probe: ^Emph_Probe) -> (st: Emph_Style, err: Error) {
	if unit < 0 || unit >= cur.total16 {
		return {}, .Inconsistent_Ranges
	}
	if cur.have_unit && unit == cur.last_unit {
		if probe != nil {
			probe.lookup_steps += 1
		}
		return cur.last_style, .None
	}
	units := m.table.units
	k: int
	if cur.unit_is_scalar {
		k = unit
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else if cur.have_unit && cur.last_k + 1 < len(units) && units[cur.last_k + 1] == unit {
		k = cur.last_k + 1
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else if cur.have_unit && cur.last_k > 0 && units[cur.last_k - 1] == unit {
		k = cur.last_k - 1
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else {
		ok: bool
		k, ok = scalar_for_unit(m.table, unit)
		if !ok {
			return {}, .Inconsistent_Ranges
		}
		if probe != nil {
			probe.lookup_steps += search_steps(len(units))
		}
	}
	b := m.table.bytes[k]
	stops := m.stops
	si := cur.stop_idx
	if si >= 0 && si < len(stops) && stops[si].byte_offset <= b && (si + 1 >= len(stops) || b < stops[si + 1].byte_offset) {
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else if si >= -1 && si + 1 < len(stops) && stops[si + 1].byte_offset <= b && (si + 2 >= len(stops) || b < stops[si + 2].byte_offset) {
		si += 1
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else if si > 0 && si < len(stops) && stops[si - 1].byte_offset <= b && b < stops[si].byte_offset {
		si -= 1
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else {
		si = stop_floor_byte(stops, b)
		if probe != nil {
			probe.lookup_steps += search_steps(len(stops))
		}
	}
	cur.stop_idx = si
	stop_byte := stops[si].byte_offset
	if cur.have_style && stop_byte == cur.last_stop_byte {
		st = cur.last_style
		if probe != nil {
			probe.lookup_steps += 1
		}
	} else {
		steps_ptr := &probe.lookup_steps if probe != nil else nil
		st = emph_style_at_stop(m.runs, m.fallback, stop_byte, &cur.run_hint, steps_ptr)
		cur.have_style = true
		cur.last_stop_byte = stop_byte
		cur.last_style = st
	}
	cur.have_unit = true
	cur.last_unit = unit
	cur.last_k = k
	return st, .None
}

// Draws every native run in order, splitting each into maximal glyph subranges of equal
// effective style. Each glyph is inspected once. Never merges across runs.
@(private)
emph_draw_runs :: proc(
	ctx: CG.ContextRef,
	array: CF.ArrayRef,
	nruns: int,
	em: ^Emph_Map,
	common_alpha: bool,
	max_glyphs: int,
	bold_dx: f64,
	allocator: runtime.Allocator,
	probe: ^Emph_Probe,
) -> Error {
	if array == nil || nruns < 0 {
		return .Native
	}
	if probe != nil {
		probe.native_runs += nruns
	}
	if em == nil || em.table == nil || len(em.table.units) == 0 || len(em.table.bytes) != len(em.table.units) || len(em.stops) == 0 {
		return .Inconsistent_Ranges
	}
	units := em.table.units
	total16 := units[len(units) - 1]
	cur := Emph_Cursor {
		total16        = total16,
		unit_is_scalar = total16 >= 0 && len(units) - 1 == total16 && units[0] == 0 && units[len(units) - 1] == total16,
	}

	grp: Emph_Group
	buffer: []CF.Index
	defer {
		if buffer != nil {
			delete(buffer, allocator)
			buffer = nil
			emph_event(probe, .Release, .Scratch)
		}
		if probe != nil {
			probe.spans += grp.visible
			probe.strikes += grp.strikes
		}
	}

	for i in 0 ..< nruns {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(array, CF.Index(i)))
		if run == nil {
			return .Native
		}
		n := int(CT.RunGetGlyphCount(run))
		if n < 0 {
			return .Native
		}
		if n == 0 {
			continue
		}
		if n > max_glyphs {
			return .Too_Large
		}
		indices: [^]CF.Index
		if probe == nil || !probe.force_index_copy {
			indices = ([^]CF.Index)(CT.RunGetStringIndicesPtr(run))
		}
		if indices == nil {
			if buffer == nil {
				if emph_fault(probe, .Scratch) {
					emph_fail(probe, .Scratch)
					return .Allocation
				}
				b, berr := make([]CF.Index, max_glyphs, allocator)
				if berr != nil {
					emph_fail(probe, .Scratch)
					return .Allocation
				}
				buffer = b
				emph_event(probe, .Acquire, .Scratch)
				if probe != nil {
					probe.scratch_bytes += max_glyphs * size_of(CF.Index)
				}
			}
			CT.RunGetStringIndices(run, CF.Range{0, CF.Index(n)}, raw_data(buffer))
			indices = raw_data(buffer)
		}

		emph_group_begin(&grp)
		for g in 0 ..< n {
			if probe != nil && probe.fault == .Late_Mapping && probe.glyphs >= probe.fault_after {
				emph_fail(probe, .Late_Mapping)
				emph_group_abort(&grp)
				return .Inconsistent_Ranges
			}
			st, serr := emph_cursor_style(em, &cur, int(indices[g]), probe)
			if serr != .None {
				emph_fail(probe, .Late_Mapping)
				emph_group_abort(&grp)
				return serr
			}
			if probe != nil {
				probe.glyphs += 1
			}
			if span, emit := emph_group_push(&grp, st); emit {
				emph_paint_span(ctx, run, span, common_alpha, bold_dx, probe)
			}
		}
		if span, emit := emph_group_finish(&grp); emit {
			emph_paint_span(ctx, run, span, common_alpha, bold_dx, probe)
		}
	}
	return .None
}

// Draws glyphs [from, to) of `run` in the span's style, one strike for regular and
// oblique, two for bold. Invisible spans draw nothing. Every strike is wrapped in its own
// graphics state, so neither transform nor color leaks to the next span. The foreground is
// opaque so intrinsic color glyphs keep their colors; varying opacity is the context alpha.
@(private)
emph_paint_span :: proc(ctx: CG.ContextRef, run: CT.RunRef, s: Emph_Span, common_alpha: bool, bold_dx: f64, probe: ^Emph_Probe) {
	st := s.style
	if s.to <= s.from || !(st.rgba[3] > 0) {
		return
	}
	strikes := 1 + int(.Bold in st.flags)
	k := EMPH_SHEAR if .Oblique in st.flags else 0.0
	d := bold_dx if .Bold in st.flags else 0.0
	strike_alpha := CG.Float(1)
	if !common_alpha {
		a := f64(st.rgba[3])
		if strikes == 2 {
			a = emph_bold_strike_alpha(a)
		}
		strike_alpha = CG.Float(a)
	}
	rg := CF.Range{CF.Index(s.from), CF.Index(s.to - s.from)}
	cr, cg, cb := CG.Float(st.rgba[0]), CG.Float(st.rgba[1]), CG.Float(st.rgba[2])
	for i in 0 ..< strikes {
		offset := d if i == 1 else 0.0
		CG.ContextSaveGState(ctx)
		CG.ContextSetRGBFillColor(ctx, cr, cg, cb, 1)
		if !common_alpha {
			CG.ContextSetAlpha(ctx, strike_alpha)
		}
		if k != 0 || offset != 0 {
			CG.ContextConcatCTM(ctx, CG.AffineTransform{1, 0, CG.Float(k), 1, CG.Float(offset), 0})
		}
		CG.ContextSetTextMatrix(ctx, CG.AffineTransform{1, 0, 0, 1, 0, 0})
		CG.ContextSetTextPosition(ctx, 0, 0)
		CT.RunDraw(run, ctx, rg)
		CG.ContextRestoreGState(ctx)
		if probe != nil {
			probe.draw_calls += 1
		}
	}
}
