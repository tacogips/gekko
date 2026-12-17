#+build darwin
package gekko_text

// Syntax colors on ONE shaped line and ONE bitmap. The Core Text line is never reshaped
// or split: each native glyph run is drawn in the same bitmap context in maximal glyph
// subranges of equal effective color, so advances, ligatures, bidi order and fallback
// fonts are exactly those of `rasterize`. See styled-docs/design.md for the invariants
// and Styled.lean for the proved range projection.

import "base:runtime"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Half-open UTF-8 byte range [from, to) of the display string owned by `line.text`
// (after any tab expansion or wrapping the editor performed) painted with straight
// normalized `rgba`, replacing all four default components. Runs must be sorted,
// disjoint and nonempty, and both endpoints must be scalar starts.
Color_Run :: struct {
	from, to: int,
	rgba:     [4]f32,
}

// Test-only instrumentation, nil in production. Counts are independent of machine speed.
@(private)
Styled_Probe :: struct {
	force_index_copy: bool, // never use the direct string-index pointer
	native_runs:      int,
	glyphs:           int, // glyphs inspected for style (each exactly once)
	lookup_steps:     int, // upper bound on binary-search steps spent on styles
	spans:            int, // maximal equal-color spans of visible glyphs
	draw_calls:       int, // CT.RunDraw calls
	scratch_bytes:    int, // bytes of temporary storage requested
	bitmaps:          int, // destination bitmaps allocated
}

// Borrowed view used to map a native glyph's string index to its effective color.
@(private)
Style_Map :: struct {
	table:    ^Index_Table,
	stops:    []Stop,
	runs:     []Color_Run,
	fallback: [4]f32,
}

@(private)
color_valid :: proc(c: [4]f32) -> bool {
	for v in c {
		if !(v >= 0 && v <= 1) { // also false for NaN
			return false
		}
	}
	return true
}

// Upper bound on the iterations of a binary search over n entries.
@(private)
search_steps :: proc(n: int) -> int {
	steps := 1
	for v := n; v > 0; v >>= 1 {
		steps += 1
	}
	return steps
}

@(private)
is_scalar_start :: proc(t: ^Index_Table, byte_offset: int) -> bool {
	if t == nil || len(t.bytes) == 0 || byte_offset < 0 {
		return false
	}
	return t.bytes[rank_in(t.bytes, byte_offset)] == byte_offset
}

// Least stop byte offset >= x. x must be in [0, last stop].
@(private)
stop_ceil_byte :: proc(stops: []Stop, x: int) -> int {
	lo, hi := 0, len(stops)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if stops[mid].byte_offset >= x {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	if lo >= len(stops) {
		return x
	}
	return stops[lo].byte_offset
}

// Color of the safe stop whose byte offset is `stop_byte`: the last run starting at or
// before it wins only while the stop is below its end. This equals membership in the
// runs projected up to stops (Styled.lean, ceil_key).
@(private)
color_at_stop :: proc(runs: []Color_Run, fallback: [4]f32, stop_byte: int) -> [4]f32 {
	lo, hi := 0, len(runs)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if runs[mid].from <= stop_byte {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo > 0 && stop_byte < runs[lo - 1].to {
		return runs[lo - 1].rgba
	}
	return fallback
}

// Effective color of the native glyph whose Core Text source index is `unit` (UTF-16).
// The unit must be an exact scalar start inside the line; anything else is an impossible
// native mapping. The glyph inherits the style of the safe stop at or before its scalar.
@(private)
style_at_unit :: proc(m: ^Style_Map, unit: int, probe: ^Styled_Probe) -> (c: [4]f32, err: Error) {
	if m == nil || m.table == nil || len(m.table.units) == 0 || len(m.stops) == 0 {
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
	return color_at_stop(m.runs, m.fallback, stop.byte_offset), .None
}

// Checks the default and every run before anything is allocated or any shortcut is
// taken. Endpoints are compared before any arithmetic or indexing.
@(private)
styled_validate :: proc(line: ^Line, rgba: [4]f32, runs: []Color_Run) -> Error {
	if !color_valid(rgba) {
		return .Bad_Input
	}
	scalars := max(len(line.table.bytes) - 1, 0)
	if len(runs) > scalars { 	// nonempty disjoint runs cannot outnumber scalars
		return .Bad_Input
	}
	total := len(line.text)
	prev := 0
	for r in runs {
		if !color_valid(r.rgba) {
			return .Bad_Input
		}
		if r.from < 0 || r.to > total || r.from >= r.to || r.from < prev {
			return .Bad_Input
		}
		if !is_scalar_start(&line.table, r.from) || !is_scalar_start(&line.table, r.to) {
			return .Bad_Input
		}
		prev = r.to
	}
	return .None
}

// Summary of the effective partition of [0, len(text)) into default gaps and projected
// runs, computed without materializing the projection.
@(private)
Styled_Plan :: struct {
	multi_color:      bool, // more than one effective color
	first:         [4]f32,
	visible:       bool, // some segment has alpha > 0
	common_alpha:  bool, // all visible segments share one alpha
	alpha:         f32,
}

@(private)
styled_plan :: proc(line: ^Line, rgba: [4]f32, runs: []Color_Run) -> (p: Styled_Plan) {
	have_first := false
	have_alpha := false
	p.common_alpha = true
	segment :: proc(out: ^Styled_Plan, seen_first, seen_alpha: ^bool, c: [4]f32) {
		if !seen_first^ {
			out.first = c
			seen_first^ = true
		} else if c != out.first {
			out.multi_color = true
		}
		if c[3] > 0 {
			out.visible = true
			if !seen_alpha^ {
				out.alpha = c[3]
				seen_alpha^ = true
			} else if c[3] != out.alpha {
				out.common_alpha = false
			}
		}
	}
	total := len(line.text)
	pos := 0
	for r in runs {
		pf := stop_ceil_byte(line.stops, r.from)
		pt := stop_ceil_byte(line.stops, r.to)
		if pf >= pt {
			continue
		}
		if pf > pos {
			segment(&p, &have_first, &have_alpha, rgba)
		}
		segment(&p, &have_first, &have_alpha, r.rgba)
		pos = pt
	}
	if pos < total {
		segment(&p, &have_first, &have_alpha, rgba)
	}
	return
}

// Rasterizes `line` with `rgba` as the default color and `runs` overriding colors on
// byte ranges of the shaped display string, into one ordinary bitmap suitable for a
// single upload and draw. Runs must be sorted, disjoint, nonempty, in bounds and on
// scalar starts, else .Bad_Input. A grapheme (or any indivisible native glyph) takes
// the color at its first byte; a run covering only a combining mark has no effect.
// Empty `runs` is exactly `rasterize`. `bm` must be a zero record; `line` and `runs`
// are only borrowed for the call, and the bitmap is independent of both.
// phase_x is a physical-pixel offset in the closed range [-0.5, 0.5];
// it defaults to zero and invalid values return .Bad_Input.
rasterize_styled :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	runs: []Color_Run,
	scale: [2]f64,
	allocator := context.allocator,
	phase_x: f64 = 0, // fractional device-pixel offset from the snapped pen
) -> Error {
	return rasterize_styled_impl(bm, line, rgba, runs, scale, allocator, nil, phase_x)
}

@(private)
rasterize_styled_impl :: proc(
	bm: ^Bitmap,
	line: ^Line,
	rgba: [4]f32,
	runs: []Color_Run,
	scale: [2]f64,
	allocator: runtime.Allocator,
	probe: ^Styled_Probe,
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
	if verr := styled_validate(line, rgba, runs); verr != .None {
		return verr
	}
	if !finite(scale.x) || !finite(scale.y) || !(scale.x > 0) || !(scale.y > 0) || scale.x > 64 || scale.y > 64 {
		return .Bad_Input
	}

	plan := styled_plan(line, rgba, runs)
	if !plan.visible {
		return rasterize(bm, line, {0, 0, 0, 0}, scale, allocator, phase_x = phase_x)
	}
	if !plan.multi_color {
		return rasterize(bm, line, plan.first, scale, allocator, phase_x = phase_x)
	}
	if line.ct_line == nil {
		return .Native
	}

	bm.allocator = allocator
	bm.scale = scale
	defer if err != .None {
		bitmap_destroy(bm)
	}

	space := CG.ColorSpaceCreateDeviceRGB()
	if space == nil {
		return .Native
	}
	defer CG.ColorSpaceRelease(space)

	x0, y0, width, height, gerr := raster_geometry(line, space, scale, phase_x)
	if gerr != .None {
		return gerr
	}
	stride := width * 4
	pixels, perr := make([]byte, stride * height, allocator)
	if perr != nil {
		return .Allocation
	}
	if probe != nil {
		probe.bitmaps += 1
	}
	bm.pixels = pixels
	bm.stride = stride
	bm.width = width
	bm.height = height
	bm.left = x0
	bm.top = y0

	ctx := CG.BitmapContextCreate(raw_data(pixels), uint(width), uint(height), 8, uint(stride), space, bitmap_info())
	if ctx == nil {
		return .Native
	}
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

	sm := Style_Map {
		table    = &line.table,
		stops    = line.stops,
		runs     = runs,
		fallback = rgba,
	}
	common := plan.common_alpha
	derr := draw_styled_runs(ctx, line, &sm, common, allocator, probe)
	CG.ContextFlush(ctx)
	CG.ContextRelease(ctx)
	if derr != .None {
		return derr
	}

	// Common opacity: draw opaque, then apply the rounded multiplier once, as rasterize.
	if common && plan.alpha < 1 {
		alpha := plan.alpha
		for i in 0 ..< len(pixels) {
			pixels[i] = u8(f32(pixels[i]) * alpha + 0.5)
		}
	}
	return .None
}

// Draws every native run in order, splitting each into maximal glyph subranges of equal
// effective color. Each glyph is inspected once. The text matrix and pen are reset for
// every call so the run's own line-relative glyph positions apply unchanged.
@(private)
draw_styled_runs :: proc(
	ctx: CG.ContextRef,
	line: ^Line,
	sm: ^Style_Map,
	common_alpha: bool,
	allocator: runtime.Allocator,
	probe: ^Styled_Probe,
) -> Error {
	array := CT.LineGetGlyphRuns(line.ct_line)
	if array == nil {
		return .Native
	}
	nruns := int(CF.ArrayGetCount(array))
	if nruns < 0 {
		return .Native
	}
	if probe != nil {
		probe.native_runs += nruns
	}

	// Count prepass: the largest native run sizes the single optional index buffer.
	max_glyphs := 0
	for i in 0 ..< nruns {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(array, CF.Index(i)))
		if run == nil {
			return .Native
		}
		n := int(CT.RunGetGlyphCount(run))
		if n < 0 {
			return .Native
		}
		if n > MAX_BITMAP_BYTES / size_of(CF.Index) {
			return .Too_Large
		}
		max_glyphs = max(max_glyphs, n)
	}

	buffer: []CF.Index
	defer if buffer != nil {
		delete(buffer, allocator)
	}

	for i in 0 ..< nruns {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(array, CF.Index(i)))
		n := int(CT.RunGetGlyphCount(run))
		if n == 0 {
			continue
		}
		indices: [^]CF.Index
		if probe == nil || !probe.force_index_copy {
			indices = ([^]CF.Index)(CT.RunGetStringIndicesPtr(run))
		}
		if indices == nil {
			if buffer == nil {
				b, berr := make([]CF.Index, max_glyphs, allocator)
				if berr != nil {
					return .Allocation
				}
				buffer = b
				if probe != nil {
					probe.scratch_bytes += max_glyphs * size_of(CF.Index)
				}
			}
			CT.RunGetStringIndices(run, CF.Range{0, CF.Index(n)}, raw_data(buffer))
			indices = raw_data(buffer)
		}

		span_start := 0
		span_color: [4]f32
		for g in 0 ..< n {
			c, serr := style_at_unit(sm, int(indices[g]), probe)
			if serr != .None {
				return serr
			}
			if probe != nil {
				probe.glyphs += 1
			}
			if g == 0 {
				span_color = c
			} else if c != span_color {
				paint_span(ctx, run, span_start, g, span_color, common_alpha, probe)
				span_start = g
				span_color = c
			}
		}
		paint_span(ctx, run, span_start, n, span_color, common_alpha, probe)
	}
	return .None
}

// Draws glyphs [from, to) of `run` in `c`; invisible spans draw nothing. The foreground
// is opaque so intrinsic color glyphs keep their native colors; varying opacity is the
// context alpha (also applied to those glyphs), common opacity is applied afterwards.
@(private)
paint_span :: proc(ctx: CG.ContextRef, run: CT.RunRef, from, to: int, c: [4]f32, common_alpha: bool, probe: ^Styled_Probe) {
	if to <= from || !(c[3] > 0) {
		return
	}
	CG.ContextSaveGState(ctx)
	CG.ContextSetRGBFillColor(ctx, CG.Float(c[0]), CG.Float(c[1]), CG.Float(c[2]), 1)
	if !common_alpha {
		CG.ContextSetAlpha(ctx, CG.Float(c[3]))
	}
	CG.ContextSetTextMatrix(ctx, CG.AffineTransform{1, 0, 0, 1, 0, 0})
	CG.ContextSetTextPosition(ctx, 0, 0)
	CT.RunDraw(run, ctx, CF.Range{CF.Index(from), CF.Index(to - from)})
	CG.ContextRestoreGState(ctx)
	if probe != nil {
		probe.spans += 1
		probe.draw_calls += 1
	}
}
