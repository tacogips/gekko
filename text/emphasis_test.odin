#+build darwin
#+test
package gekko_text

// Tests for rasterize_emphasized (text/emphasis.odin): pure decisions against hand-derived
// and Lean vectors, grouping and lifecycle replay against the Quint model, validation and
// precedence, byte-for-byte compatibility with rasterize_styled, shaping stability,
// allocation failures and bounded work. Pixel, alpha, overhang and Metal checks live in
// emphasis_ink_test.odin.
//
// Every test here runs under a bare `odin test text`. check.py additionally compiles with
// -define:EMPHASIS_REQUIRE_EXTERNAL=true and supplies EMPHASIS_VECTOR_INPUT,
// EMPHASIS_VECTOR_OUTPUT and EMPHASIS_TRACE_MANIFEST; then the generated Lean vectors and
// every listed trace are executed too and a missing or malformed input fails the test.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

EMPHASIS_REQUIRE_EXTERNAL :: #config(EMPHASIS_REQUIRE_EXTERNAL, false)

// ---------------------------------------------------------------------------------
// Shared helpers

@(private = "file")
ET_RED :: [4]f32{1, 0, 0, 1}
@(private = "file")
ET_BLUE :: [4]f32{0, 0, 1, 1}
@(private = "file")
ET_CLEAR :: [4]f32{0, 0, 0, 0}

// Counting allocator over the heap that can fail the n-th request and tracks live blocks.
@(private)
Et_Alloc :: struct {
	calls:   int,
	fail_at: int, // 1-based request number to fail, 0 never
	live:    int,
	frees:   int,
}

@(private)
et_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	s := (^Et_Alloc)(data)
	heap := runtime.heap_allocator()
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		s.calls += 1
		if s.fail_at > 0 && s.calls == s.fail_at {
			return nil, .Out_Of_Memory
		}
		p, err := heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			s.live += 1
		}
		return p, err
	case .Free:
		if old_memory != nil {
			s.live -= 1
			s.frees += 1
		}
	case .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.fail_at > 0 && s.calls == s.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
et_allocator :: proc(s: ^Et_Alloc) -> runtime.Allocator {
	return runtime.Allocator{procedure = et_alloc_proc, data = s}
}

@(private)
et_zero :: proc(bm: ^Bitmap) -> bool {
	return bm.pixels == nil && bm.width == 0 && bm.height == 0 && bm.stride == 0 && bm.left == 0 && bm.top == 0 && bm.scale == [2]f64{}
}

@(private)
et_same :: proc(a, b: ^Bitmap) -> bool {
	if a.width != b.width || a.height != b.height || a.stride != b.stride || a.left != b.left || a.top != b.top || a.scale != b.scale || len(a.pixels) != len(b.pixels) {
		return false
	}
	for i in 0 ..< len(a.pixels) {
		if a.pixels[i] != b.pixels[i] {
			return false
		}
	}
	return true
}

@(private)
et_premultiplied :: proc(bm: ^Bitmap) -> bool {
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			o := y * bm.stride + 4 * x
			a := bm.pixels[o + 3]
			if bm.pixels[o] > a || bm.pixels[o + 1] > a || bm.pixels[o + 2] > a {
				return false
			}
		}
	}
	return true
}

@(private)
et_line :: proc(t: ^testing.T, line: ^Line, text: string, size: f64 = 24) -> bool {
	err := line_init(line, text, "", size)
	return testing.expectf(t, err == .None, "line_init(%q): %v", text, err)
}

// Observable shaping state of a line: stops, carets for both affinities, a hit sweep and
// the native identity.
@(private)
Et_Glyph :: struct {
	run: int,
	font: rawptr,
	id: CG.Glyph,
	x, y: f64,
	unit: int,
}

@(private)
Et_Snap :: struct {
	glyphs: [dynamic]Et_Glyph,
	prefix: [dynamic][2]int,
	stops:   []Stop,
	carets:  [dynamic]Caret,
	hits:    [dynamic]Caret,
	metrics: Metrics,
	ct_line: rawptr,
	font:    rawptr,
}

@(private)
et_snap :: proc(line: ^Line) -> (s: Et_Snap) {
	for b, i in line.table.bytes {
		append(&s.prefix, [2]int{b, line.table.units[i]})
	}
	if line.ct_line != nil {
		runs := CT.LineGetGlyphRuns(line.ct_line)
		for r in 0 ..< int(CF.ArrayGetCount(runs)) {
			run := CT.RunRef(CF.ArrayGetValueAtIndex(runs, CF.Index(r)))
			font := CF.DictionaryGetValue(CT.RunGetAttributes(run), rawptr(CT.kFontAttributeName))
			for i in 0 ..< int(CT.RunGetGlyphCount(run)) {
				span := CF.Range{CF.Index(i), 1}
				id: CG.Glyph
				pos: CG.Point
				unit: CF.Index
				CT.RunGetGlyphs(run, span, &id)
				CT.RunGetPositions(run, span, &pos)
				CT.RunGetStringIndices(run, span, &unit)
				append(&s.glyphs, Et_Glyph{r, font, id, f64(pos.x), f64(pos.y), int(unit)})
			}
		}
	}
	s.stops = make([]Stop, len(line.stops))
	copy(s.stops, line.stops)
	for st in line.stops {
		c1, e1 := caret_at(line, st.byte_offset, .Primary)
		c2, e2 := caret_at(line, st.byte_offset, .Secondary)
		append(&s.carets, c1 if e1 == .None else Caret{byte_offset = -1})
		append(&s.carets, c2 if e2 == .None else Caret{byte_offset = -1})
	}
	w := line.metrics.advance
	for i in 0 ..= 16 {
		h, he := hit_test(line, w * f64(i) / 16 - 1)
		append(&s.hits, h if he == .None else Caret{byte_offset = -1})
	}
	s.metrics = line.metrics
	s.ct_line = rawptr(line.ct_line)
	s.font = rawptr(line.font)
	return
}

@(private)
et_snap_destroy :: proc(s: ^Et_Snap) {
	delete(s.glyphs)
	delete(s.prefix)
	delete(s.stops)
	delete(s.carets)
	delete(s.hits)
}

@(private)
et_snap_equal :: proc(a, b: ^Et_Snap) -> bool {
	if len(a.glyphs) != len(b.glyphs) || len(a.prefix) != len(b.prefix) {return false}
	for g, i in a.glyphs {
		if g != b.glyphs[i] {return false}
	}
	for pair, i in a.prefix {
		if pair != b.prefix[i] {return false}
	}
	if len(a.stops) != len(b.stops) || len(a.carets) != len(b.carets) || len(a.hits) != len(b.hits) {
		return false
	}
	for i in 0 ..< len(a.stops) {
		if a.stops[i] != b.stops[i] {
			return false
		}
	}
	for i in 0 ..< len(a.carets) {
		if a.carets[i] != b.carets[i] {
			return false
		}
	}
	for i in 0 ..< len(a.hits) {
		if a.hits[i] != b.hits[i] {
			return false
		}
	}
	return a.metrics == b.metrics && a.ct_line == b.ct_line && a.font == b.font
}

// Records over the stop intervals, cycling through four flag sets and two colors. Every
// `skip_every`th interval (0 = none) is left to the default.
@(private)
et_runs_from_stops :: proc(line: ^Line, skip_every: int) -> []Emphasis_Run {
	flag_sets := [4]Emphasis_Flags{{}, {.Oblique}, {.Bold}, {.Oblique, .Bold}}
	out := make([dynamic]Emphasis_Run)
	for i in 0 ..< len(line.stops) - 1 {
		if skip_every > 0 && i % skip_every == skip_every - 1 {
			continue
		}
		append(
			&out,
			Emphasis_Run {
				from = line.stops[i].byte_offset,
				to = line.stops[i + 1].byte_offset,
				rgba = ET_RED if i % 2 == 0 else ET_BLUE,
				flags = flag_sets[i % 4],
			},
		)
	}
	return out[:]
}

// ---------------------------------------------------------------------------------
// Vector adapter. Rows are `IN <kind> <id> k=v ...` and produce `OUT <kind> <id> k=v ...`.

@(private)
et_err_code :: proc(e: Error) -> int {
	#partial switch e {
	case .None:
		return 0
	case .Bad_Input:
		return 1
	case .Too_Large:
		return 2
	case .Native:
		return 3
	}
	return 9
}

@(private)
et_kv :: proc(fields: []string, key: string) -> (value: string, ok: bool) {
	prefix := fmt.tprintf("%s=", key)
	for f in fields {
		if strings.has_prefix(f, prefix) {
			return f[len(prefix):], true
		}
	}
	return "", false
}

@(private)
et_int :: proc(fields: []string, key: string) -> (v: int, ok: bool) {
	s, found := et_kv(fields, key)
	if !found {
		return 0, false
	}
	return strconv.parse_int(s, 10)
}

// Exact dyadic operand n/1024, replaced by a nonfinite value when tagged.
@(private)
et_operand :: proc(fields: []string, key: string, tag_field, tag_kind: string) -> (v: f64, ok: bool) {
	n := et_int(fields, key) or_return
	if tag_field == key {
		switch tag_kind {
		case "nan":
			return math.nan_f64(), true
		case "inf":
			return math.inf_f64(1), true
		case "ninf":
			return math.inf_f64(-1), true
		}
		return 0, false
	}
	return f64(n) / 1024.0, true
}

@(private)
et_row_box :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	tag, _ := et_kv(fields, "tag")
	tag_field, tag_kind := "", ""
	if tag != "none" {
		parts := strings.split(tag, ":", context.temp_allocator)
		if len(parts) != 2 {
			return false
		}
		tag_field, tag_kind = parts[0], parts[1]
	}
	l := et_operand(fields, "l", tag_field, tag_kind) or_return
	r := et_operand(fields, "r", tag_field, tag_kind) or_return
	b := et_operand(fields, "b", tag_field, tag_kind) or_return
	t := et_operand(fields, "t", tag_field, tag_kind) or_return
	adv := et_operand(fields, "adv", tag_field, tag_kind) or_return
	asc := et_operand(fields, "asc", tag_field, tag_kind) or_return
	desc := et_operand(fields, "desc", tag_field, tag_kind) or_return
	h := et_operand(fields, "h", tag_field, tag_kind) or_return
	d := et_operand(fields, "d", tag_field, tag_kind) or_return
	sx := et_operand(fields, "sx", tag_field, tag_kind) or_return
	sy := et_operand(fields, "sy", tag_field, tag_kind) or_return
	x0, y0, w, ht, stride, nbytes, err := emph_box(l, r, b, t, adv, asc, desc, h, d, {sx, sy})
	fmt.sbprintf(out, "OUT box %s err=%d x0=%d y0=%d w=%d h=%d stride=%d bytes=%d\n", id, et_err_code(err), x0, y0, w, ht, stride, nbytes)
	return true
}

// Style table shared with Vectors.lean and Emphasis.qnt.
@(private)
et_style :: proc(id: int) -> Emph_Style {
	switch id {
	case 0:
		return {{0, 0, 0, 0}, {}}
	case 1:
		return {{1, 0, 0, 1}, {}}
	case 2:
		return {{1, 0, 0, 1}, {.Oblique}}
	case 3:
		return {{1, 0, 0, 1}, {.Oblique, .Bold}}
	case 4:
		return {{0, 0, 1, 0.5}, {.Bold}}
	case 5:
		return {{0, 0, 0, 0}, {.Oblique, .Bold}}
	}
	return {{0, 1, 0, 1}, {.Bold}}
}

@(private)
et_color_id :: proc(c: [4]f32) -> int {
	if c == ([4]f32{0, 0, 0, 0}) {
		return 0
	}
	if c == ([4]f32{1, 0, 0, 1}) {
		return 1
	}
	if c == ([4]f32{0, 1, 0, 1}) {
		return 2
	}
	if c == ([4]f32{0, 0, 1, 0.5}) {
		return 3
	}
	return -1
}

@(private)
et_style_id :: proc(s: Emph_Style) -> int {
	for i in 0 ..< 7 {
		if et_style(i) == s {
			return i
		}
	}
	return -1
}

@(private)
et_sty :: proc(s: Emph_Style) -> string {
	return fmt.tprintf("%d.%d", et_color_id(s.rgba), transmute(u8)s.flags)
}

@(private)
et_ids :: proc(s: string) -> (ids: [dynamic]int, ok: bool) {
	if len(s) == 0 {
		return ids, true
	}
	for p in strings.split(s, ",", context.temp_allocator) {
		v, pok := strconv.parse_int(p, 10)
		if !pok {
			return ids, false
		}
		append(&ids, v)
	}
	return ids, true
}

@(private)
et_row_grp :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	seq, found := et_kv(fields, "seq")
	if !found {
		return false
	}
	ids := et_ids(seq) or_return
	defer delete(ids)
	g: Emph_Group
	emph_group_begin(&g)
	spans := make([dynamic]Emph_Span, context.temp_allocator)
	for sid in ids {
		if s, emit := emph_group_push(&g, et_style(sid)); emit {
			append(&spans, s)
		}
	}
	if s, emit := emph_group_finish(&g); emit {
		append(&spans, s)
	}
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for s, i in spans {
		if i > 0 {
			strings.write_string(&b, ";")
		}
		fmt.sbprintf(&b, "%d-%d:%s", s.from, s.to, et_sty(s.style))
	}
	fmt.sbprintf(out, "OUT grp %s n=%d spans=%s strikes=%d\n", id, len(spans), strings.to_string(b), g.strikes)
	return true
}

@(private)
et_row_proj :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	length := et_int(fields, "len") or_return
	def_id := et_int(fields, "def") or_return
	stops_s, f1 := et_kv(fields, "stops")
	runs_s, f2 := et_kv(fields, "runs")
	if !f1 || !f2 {
		return false
	}
	stop_ids := et_ids(stops_s) or_return
	defer delete(stop_ids)
	runs := make([dynamic]Emphasis_Run, context.temp_allocator)
	if len(runs_s) > 0 {
		for part in strings.split(runs_s, ";", context.temp_allocator) {
			a := strings.split(part, ":", context.temp_allocator)
			rg := strings.split(a[0], "-", context.temp_allocator)
			if len(a) != 2 || len(rg) != 2 {
				return false
			}
			lo, ok1 := strconv.parse_int(rg[0], 10)
			hi, ok2 := strconv.parse_int(rg[1], 10)
			sid, ok3 := strconv.parse_int(a[1], 10)
			if !ok1 || !ok2 || !ok3 {
				return false
			}
			st := et_style(sid)
			append(&runs, Emphasis_Run{lo, hi, st.rgba, st.flags})
		}
	}
	stops := make([]Stop, len(stop_ids), context.temp_allocator)
	for s, i in stop_ids {
		stops[i] = Stop {
			byte_offset = s,
		}
	}
	line := Line {
		text  = strings.repeat("x", length, context.temp_allocator),
		stops = stops,
	}
	dflt := et_style(def_id)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for s, i in stop_ids {
		if i > 0 {
			strings.write_string(&b, ",")
		}
		strings.write_string(&b, et_sty(emph_style_at_stop(runs[:], dflt.rgba, s)))
	}
	p := emph_plan(&line, dflt.rgba, runs[:])
	fmt.sbprintf(
		out,
		"OUT proj %s styles=%s vis=%d multi=%d flags=%d mode=%d common=%d first=%s\n",
		id,
		strings.to_string(b),
		int(p.visible),
		int(p.multi),
		transmute(u8)p.flags,
		int(emph_mode(p)),
		int(p.common_alpha),
		et_sty(p.first),
	)
	return true
}

@(private)
et_row_flags :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	bits := et_int(fields, "bits") or_return
	fmt.sbprintf(out, "OUT flags %s ok=%d\n", id, int(emph_flags_valid(transmute(Emphasis_Flags)u8(bits))))
	return true
}

@(private)
et_row_range :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	prev := et_int(fields, "prev") or_return
	lo := et_int(fields, "lo") or_return
	hi := et_int(fields, "hi") or_return
	bits := et_int(fields, "bits") or_return
	line := Line{text = "A😀e\u0301日"}
	if index_table_init(&line.table, line.text) != .None {
		return false
	}
	defer index_table_destroy(&line.table)
	color := et_style(1).rgba
	runs := [2]Emphasis_Run{{0, prev, color, {}}, {lo, hi, color, transmute(Emphasis_Flags)u8(bits)}}
	first := 1 if prev == 0 else 0
	err := emph_validate(&line, color, runs[first:], {1, 1})
	fmt.sbprintf(out, "OUT range %s err=%d\n", id, int(err))
	return true
}

@(private)
et_row_unit :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	unit := et_int(fields, "unit") or_return
	table: Index_Table
	if index_table_init(&table, "A😀e\u0301日") != .None {
		return false
	}
	defer index_table_destroy(&table)
	stops := [?]Stop{
		{byte_offset = 0}, {byte_offset = 1}, {byte_offset = 5},
		{byte_offset = 8}, {byte_offset = 11},
	}
	runs := [?]Emphasis_Run{
		{1, 5, et_style(3).rgba, {.Bold, .Oblique}},
		{5, 6, et_style(2).rgba, {.Oblique}},
		{6, 8, et_style(4).rgba, {.Bold}},
		{8, 11, et_style(6).rgba, {.Bold}},
	}
	m := Emph_Map{&table, stops[:], runs[:], et_style(1).rgba}
	style, err := emph_style_at_unit(&m, unit, nil)
	fmt.sbprintf(out, "OUT unit %s err=%d style=%s\n", id, int(err), et_sty(style))
	return true
}

@(private)
et_row_union :: proc(id: string, fields: []string, out: ^strings.Builder) -> bool {
	tag := et_kv(fields, "tag") or_return
	width := et_int(fields, "w") or_return
	height := et_int(fields, "h") or_return
	x, y, w, h := f64(-3), f64(-4), f64(width), f64(height)
	switch tag {
	case "finite":
	case "sumX":
		x, w = max(f64), max(f64)
	case "sumY":
		y, h = max(f64), max(f64)
	case "null", "nan":
		x = math.nan_f64()
	case:
		return false
	}
	l, r, b, t, err := emph_union(10, 8, 2, tag == "null", x, y, w, h)
	edges := [4]f64{l, r, b, t}
	for edge in edges {
		if !finite(edge) || edge < -100 || edge > 100 || edge != f64(int(edge)) {
			return false
		}
	}
	fmt.sbprintf(out, "OUT union %s err=%d l=%d r=%d b=%d t=%d\n", id, int(err), int(l), int(r), int(b), int(t))
	return true
}

// Evaluates every `IN` row of `data` and appends the `OUT` rows. Returns the row count.
@(private)
et_eval_rows :: proc(data: string, out: ^strings.Builder) -> (rows: int, ok: bool) {
	text := data
	for line in strings.split_lines_iterator(&text) {
		if !strings.has_prefix(line, "IN ") {
			continue
		}
		fields := strings.split(line, " ", context.temp_allocator)
		if len(fields) < 4 {
			return rows, false
		}
		kind, id, rest := fields[1], fields[2], fields[3:]
		row_ok := false
		switch kind {
		case "box":
			row_ok = et_row_box(id, rest, out)
		case "grp":
			row_ok = et_row_grp(id, rest, out)
		case "proj":
			row_ok = et_row_proj(id, rest, out)
		case "range":
			row_ok = et_row_range(id, rest, out)
		case "unit":
			row_ok = et_row_unit(id, rest, out)
		case "union":
			row_ok = et_row_union(id, rest, out)
		case "flags":
			row_ok = et_row_flags(id, rest, out)
		}
		if !row_ok {
			return rows, false
		}
		rows += 1
	}
	return rows, true
}

@(test)
emphasis_vectors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Built-in rows with hand-derived answers (padding, caps, precedence, grouping).
	builtin := `IN box 1 l=0 r=10240 b=-3072 t=12288 adv=10240 asc=12288 desc=3072 h=256 d=0 sx=1024 sy=1024 tag=none
IN box 2 l=0 r=10240 b=-3072 t=12288 adv=10240 asc=12288 desc=3072 h=0 d=0 sx=0 sy=1024 tag=none
IN box 3 l=0 r=16776192 b=-1024 t=1024 adv=1024 asc=1024 desc=1024 h=0 d=0 sx=1024 sy=1024 tag=none
IN box 4 l=0 r=10240 b=-1024 t=1024 adv=-1 asc=1024 desc=1024 h=0 d=0 sx=1024 sy=1024 tag=none
IN box 5 l=0 r=10240 b=-1024 t=1024 adv=10240 asc=1024 desc=1024 h=0 d=0 sx=1024 sy=1024 tag=h:nan
IN grp 6 seq=1,1,2,2,5,5,1
IN grp 7 seq=
IN flags 8 bits=4
IN flags 9 bits=3
`
	builder: strings.Builder
	strings.builder_init(&builder, context.temp_allocator)
	rows, ok := et_eval_rows(builtin, &builder)
	if !testing.expect(t, ok && rows == 9, "built-in vector rows evaluate") {
		return
	}
	got := strings.to_string(builder)
	want := [?]string {
		"OUT box 1 err=0 x0=-2 y0=-13 w=16 h=17 stride=64 bytes=1088\n",
		"OUT box 2 err=1 x0=0 y0=0 w=0 h=0 stride=0 bytes=0\n",
		"OUT box 3 err=2 x0=0 y0=0 w=0 h=0 stride=0 bytes=0\n",
		"OUT box 4 err=3 x0=0 y0=0 w=0 h=0 stride=0 bytes=0\n",
		"OUT box 5 err=3 x0=0 y0=0 w=0 h=0 stride=0 bytes=0\n",
		"OUT grp 6 n=4 spans=0-2:1.0;2-4:1.1;4-6:0.3;6-7:1.0 strikes=3\n",
		"OUT grp 7 n=0 spans= strikes=0\n",
		"OUT flags 8 ok=0\n",
		"OUT flags 9 ok=1\n",
	}
	for w in want {
		testing.expectf(t, strings.contains(got, w), "missing built-in row %q in:\n%s", w, got)
	}

	// Exact width cap: 16384 accepted, 16385 rejected, with strict neighbors.
	_, _, w1, _, _, _, e1 := emph_box(0, 16382, -1, 1, 16382, 1, 1, 0, 0, {1, 1})
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, w1, 16384)
	_, _, _, _, _, _, e2 := emph_box(0, 16383, -1, 1, 16383, 1, 1, 0, 0, {1, 1})
	testing.expect_value(t, e2, Error.Too_Large)
	// Zero padding equals the one-pixel padded plain box.
	x0, y0, w, h, _, _, e3 := emph_box(0, 3, -1, 2, 3, 2, 1, 0, 0, {2, 2})
	testing.expect_value(t, e3, Error.None)
	testing.expect_value(t, x0, -1)
	testing.expect_value(t, y0, -5)
	testing.expect_value(t, w, 8)
	testing.expect_value(t, h, 8)

	in_path := os.get_env_alloc("EMPHASIS_VECTOR_INPUT", context.temp_allocator)
	out_path := os.get_env_alloc("EMPHASIS_VECTOR_OUTPUT", context.temp_allocator)
	required := EMPHASIS_REQUIRE_EXTERNAL
	if in_path == "" && out_path == "" && !required {
		fmt.println("emphasis vectors: built-in rows evaluated (no Lean vectors supplied)")
		return
	}
	if !testing.expect(t, in_path != "" && out_path != "", "EMPHASIS_VECTOR_INPUT and EMPHASIS_VECTOR_OUTPUT must be set together (run text/emphasis/check.py)") {
		return
	}
	data, read_err := os.read_entire_file(in_path, context.temp_allocator)
	if !testing.expectf(t, read_err == nil && len(data) > 0, "reading %s failed or empty", in_path) {
		return
	}
	ext: strings.Builder
	strings.builder_init(&ext, context.temp_allocator)
	n, eok := et_eval_rows(string(data), &ext)
	if !testing.expect(t, eok && n > 0, "malformed or empty external vector rows") {
		return
	}
	werr := os.write_entire_file(out_path, transmute([]byte)strings.to_string(ext))
	testing.expectf(t, werr == nil, "writing %s failed", out_path)
	fmt.printfln("emphasis vectors: %d external rows evaluated", n)
}

// ---------------------------------------------------------------------------------
// Replay of grouping and lifecycle steps against the Quint model.
//
// A trace script has one `TRACE <name>` line and then `STEP <i> op=<op> arg=<n> arg2=<n>`
// lines (check.py flattens the ITF states). The adapter executes the REAL helpers and the
// REAL private implementation and prints the observed state as `OBS <name> <i> k=v ...`.

@(private)
Et_Replay :: struct {
	grp:     Emph_Group,
	spans:   [dynamic]Emph_Span, // emitted by the real helper, cumulative
	bm:      Bitmap,
	alloc:   Et_Alloc,
	line:    Line,
	runs:    []Emphasis_Run,
	events:  [dynamic]Emph_Event,
	res:     int,
	direct:  bool, // native index pointers available on the fixture
}

@(private)
et_replay_init :: proc(t: ^testing.T, r: ^Et_Replay) -> bool {
	if !et_line(t, &r.line, "Hello, wide world", 32) {
		return false
	}
	// Alternating styles over the first seven stops make several spans on the one run.
	flag_sets := [4]Emphasis_Flags{{.Oblique}, {.Bold}, {}, {.Oblique, .Bold}}
	runs := make([dynamic]Emphasis_Run)
	for i in 0 ..< 8 {
		append(&runs, Emphasis_Run{r.line.stops[i].byte_offset, r.line.stops[i + 1].byte_offset, ET_RED, flag_sets[i % 4]})
	}
	r.runs = runs[:]
	// Capability of the fixture: do native runs expose a direct index pointer?
	probe: Emph_Probe
	probe.events.allocator = context.allocator
	bm: Bitmap
	err := emph_impl(&bm, &r.line, ET_BLUE, r.runs, {1, 1}, context.allocator, &probe)
	r.direct = true
	for e in probe.events {
		if e.resource == .Scratch {
			r.direct = false
		}
	}
	delete(probe.events)
	bitmap_destroy(&bm)
	return testing.expectf(t, err == .None, "replay fixture rasterize: %v", err)
}

@(private)
et_replay_destroy :: proc(r: ^Et_Replay) {
	bitmap_destroy(&r.bm)
	delete(r.spans)
	delete(r.events)
	delete(r.runs)
	line_destroy(&r.line)
}

@(private)
et_ev_string :: proc(evs: []Emph_Event) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	kinds := [Emph_Event_Kind]string {
		.Acquire = "A",
		.Release = "R",
		.Fail    = "F",
		.Publish = "P",
		.Return  = "T",
	}
	res_names := [Emph_Resource]string {
		.None        = "none",
		.Space       = "space",
		.Measure_Ctx = "meas",
		.Pixels      = "pix",
		.Draw_Ctx    = "draw",
		.Scratch     = "scr",
	}
	for e, i in evs {
		if i > 0 {
			strings.write_string(&b, ",")
		}
		fmt.sbprintf(&b, "%s.%s.%d", kinds[e.kind], res_names[e.resource], e.site)
	}
	return strings.to_string(b)
}

@(private)
et_replay_state :: proc(r: ^Et_Replay, name: string, step: int, op: string, out: ^strings.Builder) {
	sp: strings.Builder
	strings.builder_init(&sp, context.temp_allocator)
	for s, i in r.spans {
		if i > 0 {
			strings.write_string(&sp, ";")
		}
		fmt.sbprintf(&sp, "%d-%d:%d", s.from, s.to, et_style_id(s.style))
	}
	fmt.sbprintf(
		out,
		"OBS %s %d op=%s active=%d cursor=%d pend=%d start=%d key=%d spans=%s strikes=%d owner=%d res=%d events=%s\n",
		name,
		step,
		op,
		int(r.grp.active),
		r.grp.cursor,
		int(r.grp.pending),
		r.grp.start,
		et_style_id(r.grp.key) if r.grp.pending else 0,
		strings.to_string(sp),
		r.grp.strikes,
		int(r.bm.pixels != nil),
		r.res,
		et_ev_string(r.events[:]),
	)
}

@(private)
et_replay_step :: proc(t: ^testing.T, r: ^Et_Replay, op: string, arg, arg2: int) -> bool {
	clear(&r.events)
	switch op {
	case "init":
		bitmap_destroy(&r.bm)
		r.grp = {}
		clear(&r.spans)
		r.res = 0
	case "begin_run":
		emph_group_begin(&r.grp)
	case "push":
		if s, emit := emph_group_push(&r.grp, et_style(arg)); emit {
			append(&r.spans, s)
		}
	case "finish":
		if s, emit := emph_group_finish(&r.grp); emit {
			append(&r.spans, s)
		}
	case "abort":
		emph_group_abort(&r.grp)
	case "rasterize":
		if !testing.expect(t, r.bm.pixels == nil, "replay precondition: zero destination") {
			return false
		}
		copy_mode := arg == 1
		if !copy_mode && !r.direct {
			testing.expect(t, false, "trace assumes native index pointers, which this fixture does not expose")
			return false
		}
		probe: Emph_Probe
		probe.force_index_copy = copy_mode
		probe.fault = Emph_Fault(arg2)
		probe.fault_after = 2
		err := emph_impl(&r.bm, &r.line, ET_BLUE, r.runs, {1, 1}, et_allocator(&r.alloc), &probe)
		r.res = int(err)
		for e in probe.events {
			append(&r.events, e)
		}
		delete(probe.events)
		// Allocator ground truth: a published bitmap holds exactly one live block.
		if !testing.expectf(t, r.alloc.live == int(r.bm.pixels != nil), "live blocks %d after %v", r.alloc.live, err) {
			return false
		}
	case "destroy":
		before := r.alloc.live
		bitmap_destroy(&r.bm)
		if before - r.alloc.live == 1 {
			append(&r.events, Emph_Event{.Release, .Pixels, 0})
		}
		r.res = 0
		if !testing.expectf(t, r.alloc.live == 0, "live blocks %d after destroy", r.alloc.live) {
			return false
		}
	case:
		testing.expectf(t, false, "unknown trace op %q", op)
		return false
	}
	return true
}

// Executes one script file and appends OBS rows. Returns steps executed.
@(private)
et_replay_script :: proc(t: ^testing.T, data: string, out: ^strings.Builder) -> (steps: int, ok: bool) {
	r: Et_Replay
	if !et_replay_init(t, &r) {
		return 0, false
	}
	defer et_replay_destroy(&r)
	name := ""
	text := data
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "TRACE ") {
			name = strings.trim_space(line[6:])
			continue
		}
		if !strings.has_prefix(line, "STEP ") {
			continue
		}
		fields := strings.split(line, " ", context.temp_allocator)
		if len(fields) < 5 {
			return steps, false
		}
		idx, ok1 := strconv.parse_int(fields[1], 10)
		op, _ := et_kv(fields[2:], "op")
		arg, ok2 := et_int(fields[2:], "arg")
		arg2, ok3 := et_int(fields[2:], "arg2")
		if !ok1 || !ok2 || !ok3 || name == "" {
			return steps, false
		}
		if !et_replay_step(t, &r, op, arg, arg2) {
			return steps, false
		}
		et_replay_state(&r, name, idx, op, out)
		steps += 1
	}
	return steps, true
}

@(test)
emphasis_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Built-in directed script: grouping, abort, success, copy, early and late failures,
	// retry and double destroy. Expected rows are asserted here independently of Quint.
	script := `TRACE builtin
STEP 0 op=init arg=0 arg2=0
STEP 1 op=begin_run arg=0 arg2=0
STEP 2 op=push arg=2 arg2=0
STEP 3 op=push arg=2 arg2=0
STEP 4 op=push arg=3 arg2=0
STEP 5 op=abort arg=0 arg2=0
STEP 6 op=begin_run arg=0 arg2=0
STEP 7 op=push arg=1 arg2=0
STEP 8 op=push arg=4 arg2=0
STEP 9 op=finish arg=0 arg2=0
STEP 10 op=rasterize arg=1 arg2=0
STEP 11 op=destroy arg=0 arg2=0
STEP 12 op=destroy arg=0 arg2=0
STEP 13 op=rasterize arg=1 arg2=8
STEP 14 op=rasterize arg=1 arg2=7
STEP 15 op=rasterize arg=1 arg2=6
STEP 16 op=rasterize arg=1 arg2=5
STEP 17 op=rasterize arg=1 arg2=2
STEP 18 op=rasterize arg=1 arg2=1
STEP 19 op=rasterize arg=1 arg2=0
STEP 20 op=destroy arg=0 arg2=0
`
	builder: strings.Builder
	strings.builder_init(&builder, context.temp_allocator)
	steps, ok := et_replay_script(t, script, &builder)
	if !testing.expect(t, ok && steps == 21, "built-in replay executes every step") {
		return
	}
	got := strings.to_string(builder)
	// The grouping steps: abort drops the pending block, finish emits it, spans accumulate.
	for want in ([?]string {
			"OBS builtin 4 op=push active=1 cursor=3 pend=1 start=2 key=3 spans=0-2:2 strikes=1 ",
			"OBS builtin 5 op=abort active=0 cursor=0 pend=0 start=0 key=0 spans=0-2:2 strikes=1 ",
			"OBS builtin 9 op=finish active=0 cursor=0 pend=0 start=0 key=0 spans=0-2:2;0-1:1;1-2:4 strikes=4 ",
		}) {
		testing.expectf(t, strings.contains(got, want), "missing %q in\n%s", want, got)
	}
	// Late failure after two glyphs: scratch freed before the context, the context before the
	// space and the space before the pixels, nothing published.
	testing.expect(
		t,
		strings.contains(got, "events=A.space.0,A.meas.0,R.meas.0,A.pix.0,A.draw.0,A.scr.0,F.none.8,R.scr.0,R.draw.0,R.space.0,R.pix.0,T.none.8"),
		"late failure events",
	)
	testing.expect(
		t,
		strings.contains(got, "events=A.space.0,A.meas.0,R.meas.0,A.pix.0,A.draw.0,A.scr.0,R.scr.0,R.draw.0,R.space.0,P.pix.0,T.none.0"),
		"copy success events",
	)

	path := os.get_env_alloc("EMPHASIS_TRACE_MANIFEST", context.temp_allocator)
	if path == "" && !EMPHASIS_REQUIRE_EXTERNAL {
		fmt.println("emphasis replay: built-in script replayed (no trace manifest supplied)")
		return
	}
	if !testing.expect(t, path != "", "EMPHASIS_TRACE_MANIFEST is required (run text/emphasis/check.py)") {
		return
	}
	// Only trace IDs cross the manifest boundary. Both files live beside it.
	dir := os.dir(path)
	if dir == "" {dir = "."}
	mdata, merr := os.read_entire_file(path, context.temp_allocator)
	if !testing.expectf(t, merr == nil && len(mdata) > 0, "manifest %s unreadable or empty", path) {
		return
	}
	total, scripts := 0, 0
	seen_ids := make(map[string]bool, context.temp_allocator)
	mtext := string(mdata)
	for entry in strings.split_lines_iterator(&mtext) {
		if entry == "" {continue}
		for ch in entry {
			valid := 'A' <= ch && ch <= 'Z' || 'a' <= ch && ch <= 'z' ||
			         '0' <= ch && ch <= '9' || ch == '_' || ch == '-'
			if !testing.expectf(t, valid, "malformed trace ID %q", entry) {return}
		}
		if !testing.expectf(t, !seen_ids[entry], "repeated trace ID %q", entry) {return}
		seen_ids[entry] = true
		script_path := fmt.tprintf("%s/%s.script", dir, entry)
		observed := fmt.tprintf("%s/%s.obs", dir, entry)
		sdata, serr := os.read_entire_file(script_path, context.temp_allocator)
		if !testing.expectf(t, serr == nil && len(sdata) > 0, "script %s unreadable or empty", script_path) {
			return
		}
		ob: strings.Builder
		strings.builder_init(&ob, context.temp_allocator)
		n, sok := et_replay_script(t, string(sdata), &ob)
		if !testing.expectf(t, sok && n > 0, "script %s failed after %d steps", script_path, n) {
			return
		}
		werr := os.write_entire_file(observed, transmute([]byte)strings.to_string(ob))
		if !testing.expectf(t, werr == nil, "writing %s failed", observed) {
			return
		}
		total += n
		scripts += 1
	}
	testing.expect(t, scripts > 0 && total > 0, "no traces replayed")
	fmt.printfln("emphasis replay: %d traces, %d steps", scripts, total)
}

// ---------------------------------------------------------------------------------
// Validation, precedence, compatibility

@(test)
emphasis_validation_matrix :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "Ab é", 24) {return}
	defer line_destroy(&line)
	n := len(line.text)
	good := Emphasis_Run{0, 1, ET_RED, {.Bold}}
	nan := math.nan_f32()
	inf := math.inf_f32(1)
	forged4 := transmute(Emphasis_Flags)u8(4)
	forged80 := transmute(Emphasis_Flags)u8(0x80)

	bad_runs := [?][]Emphasis_Run {
		{good, {1, 1, ET_RED, {}}}, // empty
		{good, {2, 1, ET_RED, {}}}, // reversed
		{good, {0, 2, ET_RED, {}}}, // overlapping
		{{2, 3, ET_RED, {}}, good}, // unordered
		{{-1, 1, ET_RED, {}}}, // negative
		{{0, n + 1, ET_RED, {}}}, // past end
		{{0, n - 1, ET_RED, {}}}, // continuation byte end (inside the two-byte é)
		{{n - 1, n, ET_RED, {}}}, // continuation byte start
		{good, {1, 2, {nan, 0, 0, 1}, {}}}, // NaN channel
		{good, {1, 2, {0, inf, 0, 1}, {}}}, // infinite channel
		{good, {1, 2, {0, -inf, 0, 1}, {}}}, // negative infinite channel
		{good, {1, 2, {0, 0, 2, 1}, {}}}, // out of range
		{good, {1, 2, {0, 0, 0, -0.5}, {}}},
		{good, {1, 2, ET_RED, forged4}}, // forged bits
		{good, {1, 2, ET_RED, forged80}},
		{good, {1, 2, ET_CLEAR, forged4}}, // invisible but still malformed
		{{0, 1, ET_RED, {}}, {1, 2, ET_RED, {}}, {2, 3, ET_RED, {}}, {3, 4, ET_RED, {}}, {4, 5, ET_RED, {}}, {5, 6, ET_RED, {}}}, // more than the scalars
	}
	for runs, i in bad_runs {
		counter: Et_Alloc
		bm: Bitmap
		err := rasterize_emphasized(&bm, &line, ET_BLUE, runs, {1, 1}, et_allocator(&counter))
		testing.expectf(t, err == .Bad_Input, "case %d: %v", i, err)
		testing.expectf(t, et_zero(&bm), "case %d: destination not zero", i)
		testing.expectf(t, counter.calls == 0, "case %d: allocated before validation", i)
	}

	// Default and scale validation, every combination reports .Bad_Input and allocates nothing.
	scales := [?][2]f64{{0, 1}, {1, 0}, {-1, 1}, {64.0000001, 1}, {1, 65}, {math.nan_f64(), 1}, {1, math.inf_f64(1)}, {-math.inf_f64(1), 1}, {1, -math.inf_f64(1)}}
	for s, i in scales {
		counter: Et_Alloc
		bm: Bitmap
		err := rasterize_emphasized(&bm, &line, ET_BLUE, {good}, s, et_allocator(&counter))
		testing.expectf(t, err == .Bad_Input && counter.calls == 0, "scale case %d: %v", i, err)
	}
	for d, i in ([?][4]f32{{nan, 0, 0, 1}, {0, 0, 0, 2}, {-1, 0, 0, 1}}) {
		bm: Bitmap
		err := rasterize_emphasized(&bm, &line, d, {good}, {1, 1})
		testing.expectf(t, err == .Bad_Input, "default case %d: %v", i, err)
	}
	// Scale 64 is accepted on the unemphasized path with no pixels beyond the caps.
	bm64: Bitmap
	err64 := rasterize_emphasized(&bm64, &line, ET_BLUE, {{0, 1, ET_RED, {}}}, {64, 64})
	testing.expectf(t, err64 == .None || err64 == .Too_Large, "scale 64: %v", err64)
	bitmap_destroy(&bm64)

	// Precedence: nil output, nil line, unready line, then runs.
	runs_bad := []Emphasis_Run{{2, 1, ET_RED, {}}}
	testing.expect_value(t, rasterize_emphasized(nil, &line, ET_BLUE, runs_bad, {1, 1}), Error.Bad_Input)
	bm_a: Bitmap
	testing.expect_value(t, rasterize_emphasized(&bm_a, nil, ET_BLUE, runs_bad, {1, 1}), Error.Bad_Input)
	unready: Line
	testing.expect_value(t, rasterize_emphasized(&bm_a, &unready, ET_BLUE, runs_bad, {1, 1}), Error.Not_Ready)
	testing.expect_value(t, rasterize_emphasized(&bm_a, &unready, ET_BLUE, nil, {1, 1}), Error.Not_Ready)
	testing.expect_value(t, rasterize_emphasized(&bm_a, nil, ET_BLUE, nil, {1, 1}), Error.Bad_Input)
	testing.expect(t, et_zero(&bm_a), "failed calls leave a zero destination")
	// Combined errors: bad default+scale+runs stay Bad_Input; an unready line wins over them.
	testing.expect_value(t, rasterize_emphasized(&bm_a, &line, {nan, 0, 0, 1}, runs_bad, {0, 1}), Error.Bad_Input)
	testing.expect_value(t, rasterize_emphasized(&bm_a, &unready, {nan, 0, 0, 1}, runs_bad, {0, 1}), Error.Not_Ready)
	// A destroyed line is no longer ready.
	gone: Line
	if et_line(t, &gone, "Ab", 24) {
		line_destroy(&gone)
		testing.expect_value(t, rasterize_emphasized(&bm_a, &gone, ET_BLUE, runs_bad, {1, 1}), Error.Not_Ready)
	}
	testing.expect(t, et_zero(&bm_a), "combined failures leave a zero destination")

	// Inputs are unchanged by a failure.
	keep := [?]Emphasis_Run{good, {1, 1, ET_RED, {}}}
	copy_runs := keep
	bm_b: Bitmap
	rasterize_emphasized(&bm_b, &line, ET_BLUE, keep[:], {1, 1})
	testing.expect(t, keep == copy_runs, "records unchanged")

	// Nonempty runs on empty text are out of range; empty runs on empty text are fine.
	empty: Line
	if et_line(t, &empty, "", 24) {
		defer line_destroy(&empty)
		bm_e: Bitmap
		testing.expect_value(t, rasterize_emphasized(&bm_e, &empty, ET_BLUE, {{0, 1, ET_RED, {.Bold}}}, {1, 1}), Error.Bad_Input)
		testing.expect(t, et_zero(&bm_e), "empty text with runs leaves a zero destination")
		testing.expect_value(t, rasterize_emphasized(&bm_e, &empty, ET_BLUE, {{0, 0, ET_RED, {}}}, {1, 1}), Error.Bad_Input)
	}

	// A whitespace-only emphasized line is valid and keeps its typographic extent.
	blank: Line
	if et_line(t, &blank, "   ", 24) {
		defer line_destroy(&blank)
		bm_p, bm_w: Bitmap
		defer bitmap_destroy(&bm_p)
		defer bitmap_destroy(&bm_w)
		testing.expect_value(t, rasterize_emphasized(&bm_p, &blank, ET_BLUE, nil, {1, 1}), Error.None)
		testing.expect_value(t, rasterize_emphasized(&bm_w, &blank, ET_BLUE, {{0, 3, ET_RED, {.Oblique, .Bold}}}, {1, 1}), Error.None)
		testing.expectf(t, bm_w.width >= bm_p.width && bm_w.height >= bm_p.height && bm_w.width > 0 && bm_w.height > 0,
			"whitespace extent %dx%d vs plain %dx%d", bm_w.width, bm_w.height, bm_p.width, bm_p.height)
	}

	// Combined errors: bad scale or default is reported before oversized geometry.
	huge: Line
	if et_line(t, &huge, "WWWWW", 4000) {
		defer line_destroy(&huge)
		bm_h: Bitmap
		testing.expect_value(t, rasterize_emphasized(&bm_h, &huge, ET_BLUE, {{0, 5, ET_RED, {.Oblique}}}, {0, 2}), Error.Bad_Input)
		testing.expect_value(t, rasterize_emphasized(&bm_h, &huge, {nan, 0, 0, 1}, {{0, 5, ET_RED, {.Oblique}}}, {2, 2}), Error.Bad_Input)
		testing.expect_value(t, rasterize_emphasized(&bm_h, &huge, ET_BLUE, {{0, 6, ET_RED, {.Oblique}}}, {2, 2}), Error.Bad_Input)
		testing.expect(t, et_zero(&bm_h), "precedence failures leave a zero destination")
	}

	// Oversized geometry reports .Too_Large before any pixel allocation.
	if et_line(t, &huge, "WWWWW", 4000) {
		defer line_destroy(&huge)
		counter: Et_Alloc
		probe: Emph_Probe
		bm_c: Bitmap
		err := emph_impl(&bm_c, &huge, ET_BLUE, {{0, 5, ET_RED, {.Oblique}}}, {2, 2}, et_allocator(&counter), &probe)
		testing.expectf(t, err == .Too_Large, "huge: %v", err)
		testing.expect(t, counter.calls == 0 && probe.bitmaps == 0 && et_zero(&bm_c), "no allocation for oversized geometry")
		delete(probe.events)
	}
}

@(test)
emphasis_matches_styled_and_plain :: proc(t: ^testing.T) {
	texts := [?]string{"Hello world", "  spaced  ", "a\x00b", "日本語 Ab", "trailing   ", "éx", "office"}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	dflt := [4]f32{0.2, 0.4, 0.6, 0.75}
	palette := [?][4]f32{ET_RED, {0, 1, 0, 1}, ET_BLUE, {1, 1, 0, 0.5}, ET_CLEAR}
	for text in texts {
		line: Line
		if !et_line(t, &line, text) {continue}
		defer line_destroy(&line)
		for scale in scales {
			// Empty and nil records are exactly rasterize.
			plain: Bitmap
			defer bitmap_destroy(&plain)
			testing.expect_value(t, rasterize(&plain, &line, dflt, scale), Error.None)
			for runs, ci in ([?][]Emphasis_Run{nil, {}}) {
				got: Bitmap
				defer bitmap_destroy(&got)
				testing.expect_value(t, rasterize_emphasized(&got, &line, dflt, runs, scale), Error.None)
				testing.expectf(t, et_same(&plain, &got), "%q empty case %d differs", text, ci)
			}
			// Color-only records, with and without invisible flags, equal rasterize_styled.
			if len(line.stops) < 2 {continue}
			for skip in 0 ..< 3 {
				ems := make([dynamic]Emphasis_Run, context.temp_allocator)
				cols := make([dynamic]Color_Run, context.temp_allocator)
				for i in 0 ..< len(line.stops) - 1 {
					if skip > 0 && i % skip == skip - 1 {continue}
					c := palette[i % len(palette)]
					flags := Emphasis_Flags{}
					if c[3] == 0 {
						flags = {.Oblique, .Bold} // flags on transparent runs are ignored
					}
					from, to := line.stops[i].byte_offset, line.stops[i + 1].byte_offset
					append(&ems, Emphasis_Run{from, to, c, flags})
					append(&cols, Color_Run{from, to, c})
				}
				if len(ems) == 0 {continue}
				want, got: Bitmap
				defer bitmap_destroy(&want)
				defer bitmap_destroy(&got)
				we := rasterize_styled(&want, &line, dflt, cols[:], scale)
				ge := rasterize_emphasized(&got, &line, dflt, ems[:], scale)
				testing.expectf(t, we == ge, "%q skip %d: styled %v emphasized %v", text, skip, we, ge)
				testing.expectf(t, et_same(&want, &got), "%q skip %d scale %v differs from rasterize_styled", text, skip, scale)
			}
			free_all(context.temp_allocator)
		}
	}
}

@(test)
emphasis_collapsed_mark_has_no_effect :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "éx", 32) {return}
	defer line_destroy(&line)
	// Stops 0, 3, 4. [1,3) covers only the combining mark and disappears; byte 2 is invalid.
	testing.expect_value(t, len(line.stops), 3)
	collapsed := []Emphasis_Run{{1, 3, ET_RED, {.Oblique, .Bold}}}
	plain, got: Bitmap
	defer bitmap_destroy(&plain)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&plain, &line, ET_BLUE, {1, 1}), Error.None)
	testing.expect_value(t, rasterize_emphasized(&got, &line, ET_BLUE, collapsed, {1, 1}), Error.None)
	testing.expect(t, et_same(&plain, &got), "collapsed record leaves the plain bitmap")
	mid := []Emphasis_Run{{2, 3, ET_RED, {}}}
	bad: Bitmap
	testing.expect_value(t, rasterize_emphasized(&bad, &line, ET_BLUE, mid, {1, 1}), Error.Bad_Input)
	// The base owns the whole cluster: [0,1) bold covers base and mark.
	whole := []Emphasis_Run{{0, 1, ET_RED, {.Bold}}}
	bold, bolder: Bitmap
	defer bitmap_destroy(&bold)
	defer bitmap_destroy(&bolder)
	testing.expect_value(t, rasterize_emphasized(&bold, &line, ET_BLUE, whole, {1, 1}), Error.None)
	both := []Emphasis_Run{{0, 3, ET_RED, {.Bold}}}
	testing.expect_value(t, rasterize_emphasized(&bolder, &line, ET_BLUE, both, {1, 1}), Error.None)
	testing.expect(t, et_same(&bold, &bolder), "mark follows its base")
}

// ---------------------------------------------------------------------------------
// Shaping stability, allocation failures, bounded work

@(test)
emphasis_shaping_stable :: proc(t: ^testing.T) {
	texts := [?]string {
		"AVAVAV To Ty",
		"office fi ffl",
		"é ä x",
		"日本語テキスト Ab",
		"🇯🇵 👍🏽 👨‍👩‍👧 ok",
		"abc שלום def",
		"مرحبا abc",
	}
	for text in texts {
		line: Line
		if !et_line(t, &line, text, 28) {continue}
		defer line_destroy(&line)
		before := et_snap(&line)
		defer et_snap_destroy(&before)
		runs := et_runs_from_stops(&line, 5)
		defer delete(runs)
		plain, bm: Bitmap
		defer bitmap_destroy(&plain)
		defer bitmap_destroy(&bm)
		testing.expect_value(t, rasterize(&plain, &line, ET_BLUE, {2, 2}), Error.None)
		err := rasterize_emphasized(&bm, &line, ET_BLUE, runs, {2, 2})
		testing.expectf(t, err == .None, "%q: %v", text, err)
		after := et_snap(&line)
		defer et_snap_destroy(&after)
		testing.expectf(t, et_snap_equal(&before, &after), "%q: shaping changed after success", text)
		if err == .None {
			testing.expectf(t, et_premultiplied(&bm), "%q: not premultiplied", text)
			// Padding only grows the box, outward on both sides.
			testing.expectf(t, bm.left <= plain.left && bm.left + bm.width >= plain.left + plain.width, "%q: horizontal box", text)
			testing.expectf(t, bm.top == plain.top && bm.height == plain.height, "%q: vertical box", text)
		}
		// A failure after a draw leaves the line untouched and the destination zero.
		probe: Emph_Probe
		fail: Bitmap
		ferr := emph_impl(&fail, &line, ET_BLUE, runs, {2, 2}, context.allocator, &probe)
		_ = ferr
		delete(probe.events)
		bitmap_destroy(&fail)
		probe = {}
		probe.fault = .Late_Mapping
		probe.fault_after = 2
		lerr := emph_impl(&fail, &line, ET_BLUE, runs, {2, 2}, context.allocator, &probe)
		testing.expectf(t, lerr == .Inconsistent_Ranges || len(line.stops) < 4, "%q: late failure %v", text, lerr)
		testing.expect(t, et_zero(&fail), "late failure leaves a zero destination")
		delete(probe.events)
		after2 := et_snap(&line)
		defer et_snap_destroy(&after2)
		testing.expectf(t, et_snap_equal(&before, &after2), "%q: shaping changed after failure", text)
	}
}

@(test)
emphasis_allocation_failures :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "Hello world", 28) {return}
	defer line_destroy(&line)
	runs := et_runs_from_stops(&line, 0)
	defer delete(runs)
	for copy_mode in ([?]bool{false, true}) {
		count: Et_Alloc
		probe: Emph_Probe
		probe.force_index_copy = copy_mode
		bm: Bitmap
		err := emph_impl(&bm, &line, ET_BLUE, runs, {1, 1}, et_allocator(&count), &probe)
		delete(probe.events)
		if !testing.expectf(t, err == .None, "baseline copy=%v: %v", copy_mode, err) {continue}
		total := count.calls
		want := 2 if (copy_mode || probe.scratch_bytes > 0) else 1
		testing.expectf(t, total == want, "allocation requests %d, want %d", total, want)
		testing.expect_value(t, count.live, 1)
		bitmap_destroy(&bm)
		testing.expect_value(t, count.live, 0)
		bitmap_destroy(&bm) // double destroy is a no-op
		testing.expect_value(t, count.live, 0)
		for k in 1 ..= total {
			c: Et_Alloc
			c.fail_at = k
			p: Emph_Probe
			p.force_index_copy = copy_mode
			out: Bitmap
			e := emph_impl(&out, &line, ET_BLUE, runs, {1, 1}, et_allocator(&c), &p)
			testing.expectf(t, e == .Allocation, "fail request %d copy=%v: %v", k, copy_mode, e)
			testing.expectf(t, et_zero(&out) && c.live == 0, "fail request %d copy=%v: leaked %d or destination set", k, copy_mode, c.live)
			// Balanced native resources: the event trace folds to nothing live.
			testing.expectf(t, et_balanced(p.events[:]), "fail request %d: unbalanced events %s", k, et_ev_string(p.events[:]))
			delete(p.events)
		}
		// Retry on a clean allocator succeeds after a failure.
		c2: Et_Alloc
		c2.fail_at = 1
		r1: Bitmap
		testing.expect_value(t, rasterize_emphasized(&r1, &line, ET_BLUE, runs, {1, 1}, et_allocator(&c2)), Error.Allocation)
		testing.expect_value(t, rasterize_emphasized(&r1, &line, ET_BLUE, runs, {1, 1}, et_allocator(&c2)), Error.None)
		bitmap_destroy(&r1)
		testing.expect_value(t, c2.live, 0)
	}
	// Late native failures at every site unwind completely.
	sites := [?]Emph_Fault{.Space, .Measure, .Pixels, .Draw_Ctx, .Scratch, .Late_Mapping}
	for site in sites {
		c: Et_Alloc
		p: Emph_Probe
		p.force_index_copy = true
		p.fault = site
		p.fault_after = 2
		out: Bitmap
		e := emph_impl(&out, &line, ET_BLUE, runs, {1, 1}, et_allocator(&c), &p)
		testing.expectf(t, e != .None && et_zero(&out) && c.live == 0, "site %v: %v live %d", site, e, c.live)
		testing.expectf(t, et_balanced(p.events[:]), "site %v: unbalanced events %s", site, et_ev_string(p.events[:]))
		delete(p.events)
	}
}

// True when the event list is a valid, balanced protocol with no acquire after a failure.
@(private)
et_balanced :: proc(evs: []Emph_Event) -> bool {
	live := [Emph_Resource]int{}
	failed := false
	for e in evs {
		switch e.kind {
		case .Acquire:
			if failed || live[e.resource] != 0 {
				return false
			}
			live[e.resource] = 1
		case .Release:
			if live[e.resource] != 1 {
				return false
			}
			live[e.resource] = 0
		case .Fail:
			failed = true
		case .Publish:
			if failed || live[.Pixels] != 1 {
				return false
			}
			live[.Pixels] = 0
		case .Return:
		}
	}
	for r in Emph_Resource {
		if live[r] != 0 {
			return false
		}
	}
	return true
}

@(test)
emphasis_work_is_bounded :: proc(t: ^testing.T) {
	// Thousands of alternating styles, touching equal styles and collapsed marks.
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 600 {
		strings.write_string(&b, "ab" if i % 7 != 0 else "é")
	}
	text := strings.to_string(b)
	line: Line
	if !et_line(t, &line, text, 12) {return}
	defer line_destroy(&line)
	runs := et_runs_from_stops(&line, 3)
	defer delete(runs)
	// Touching identical records are merged into one span per native run.
	same := make([dynamic]Emphasis_Run)
	defer delete(same)
	for i in 0 ..< len(line.stops) - 1 {
		append(&same, Emphasis_Run{line.stops[i].byte_offset, line.stops[i + 1].byte_offset, ET_RED, {.Bold}})
	}
	for rs, which in ([?][]Emphasis_Run{runs, same[:]}) {
		probe: Emph_Probe
		bm: Bitmap
		err := emph_impl(&bm, &line, ET_BLUE, rs, {1, 1}, context.allocator, &probe)
		if !testing.expectf(t, err == .None, "case %d: %v", which, err) {
			delete(probe.events)
			continue
		}
		testing.expectf(t, probe.glyphs > 0 && probe.glyphs <= len(line.stops) * 2, "glyphs inspected once: %d", probe.glyphs)
		testing.expectf(t, probe.draw_calls == probe.strikes && probe.strikes <= 2 * probe.glyphs, "strikes %d draws %d glyphs %d", probe.strikes, probe.draw_calls, probe.glyphs)
		testing.expect_value(t, probe.bitmaps, 1)
		testing.expectf(t, probe.scratch_bytes <= probe.glyphs * size_of(int), "scratch %d", probe.scratch_bytes)
		if which == 1 {
			testing.expectf(t, probe.spans <= probe.native_runs, "identical touching records: %d spans over %d runs", probe.spans, probe.native_runs)
		}
		bitmap_destroy(&bm)
		delete(probe.events)
	}
}

// Work counts for the benchmark lines: normal sparse Latin, dense alternating, Japanese and
// mixed bidi with emoji. Printed as `WORK` rows that check.py records separately from the
// timings of text/emphasis/bench.
@(test)
emphasis_work_report :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Work_Case :: struct {
		name:  string,
		text:  string,
		every: int, // style changes every n stops
	}
	cases := [4]Work_Case {
		{"normal", "The quick brown fox jumps over the lazy dog, again and again and again.", 12},
		{"dense", "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnop", 1},
		{"japanese", "日本語のテキストを強調表示します。日本語のテキストを強調表示します。", 3},
		{"mixed", "abc שלום مرحبا 👍🏽 🇯🇵 é def ghi שלום 😀 xyz jkl mno", 2},
	}
	flag_sets := [4]Emphasis_Flags{{}, {.Oblique}, {.Bold}, {.Oblique, .Bold}}
	for c in cases {
		line: Line
		if !et_line(t, &line, c.text, 16) {continue}
		defer line_destroy(&line)
		runs := make([dynamic]Emphasis_Run, context.temp_allocator)
		for i in 0 ..< len(line.stops) - 1 {
			group := i / c.every
			color := ET_RED if group % 2 == 0 else ET_BLUE
			append(&runs, Emphasis_Run{line.stops[i].byte_offset, line.stops[i + 1].byte_offset, color, flag_sets[group % 4]})
		}
		probe: Emph_Probe
		bm: Bitmap
		err := emph_impl(&bm, &line, ET_BLUE, runs[:], {2, 2}, context.allocator, &probe)
		testing.expectf(t, err == .None, "%s: %v", c.name, err)
		fmt.printfln(
			"WORK %s stops=%d runs=%d native_runs=%d glyphs=%d spans=%d strikes=%d draws=%d lookup_steps=%d scratch_bytes=%d bitmaps=%d bytes=%d",
			c.name,
			len(line.stops) - 1,
			len(runs),
			probe.native_runs,
			probe.glyphs,
			probe.spans,
			probe.strikes,
			probe.draw_calls,
			probe.lookup_steps,
			probe.scratch_bytes,
			probe.bitmaps,
			len(bm.pixels),
		)
		bitmap_destroy(&bm)
		delete(probe.events)
	}
}

// A style change inside an actual ligature cannot create another glyph.
// The lead scalar owns both the color and the two synthetic strikes.
@(test)
emphasis_ligature_owner :: proc(t: ^testing.T) {
	for family in ([?]string{"Hoefler Text", "Palatino", "Baskerville", "Didot", "Times New Roman", "Georgia", ""}) {
		for text in ([?]string{"fi", "fl"}) {
			line: Line
			if line_init(&line, text, family, 64) != .None {continue}
			defer line_destroy(&line)
			before := et_snap(&line)
			defer et_snap_destroy(&before)
			if len(before.glyphs) != 1 {continue}
			g := before.glyphs[0]
			if !testing.expect(t, g.unit == 0 && g.id != 0 && g.font != nil, "valid ligature owner") {return}
			for scale in ([?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}) {
				ref, split: Bitmap
				defer bitmap_destroy(&ref)
				defer bitmap_destroy(&split)
				whole := [?]Emphasis_Run{{0, 2, ET_RED, {.Bold, .Oblique}}}
				parts := [?]Emphasis_Run{{0, 1, ET_RED, {.Bold, .Oblique}}, {1, 2, ET_BLUE, {}}}
				testing.expect_value(t, rasterize_emphasized(&ref, &line, ET_CLEAR, whole[:], scale), Error.None)
				testing.expect_value(t, rasterize_emphasized(&split, &line, ET_CLEAR, parts[:], scale), Error.None)
				testing.expectf(t, len(ref.pixels) > 0 && et_same(&ref, &split), "%s %s %v: split ligature", family, text, scale)
			}
			after := et_snap(&line)
			defer et_snap_destroy(&after)
			testing.expect(t, et_snap_equal(&before, &after), "ligature unchanged")
			return
		}
	}
	testing.expect(t, false, "no confirmed system ligature")
}

@(test)
emphasis_rtl_owner :: proc(t: ^testing.T) {
	line: Line
	if !et_line(t, &line, "abc שלום def", 48) {return}
	defer line_destroy(&line)
	before := et_snap(&line)
	defer et_snap_destroy(&before)
	// ASCII prefix occupies four UTF-16 units. Confirm descending indices
	// in the same native run, with the whole run displaced from the origin.
	first, last := -1, -1
	for g, i in before.glyphs {
		if g.unit == 4 {first = i}
		if g.unit == 7 {last = i}
	}
	if !testing.expect(t, first > last && last >= 0, "descending native glyph indices") {return}
	a, b := before.glyphs[first], before.glyphs[last]
	testing.expect(t, a.run == b.run && a.run > 0 && a.x > b.x && b.x > 0, "offset RTL run")
	for scale in ([?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}) {
		for swap in ([?]bool{false, true}) {
			bm: Bitmap
			defer bitmap_destroy(&bm)
			left, right := ET_BLUE, ET_RED
			if swap {left, right = right, left}
			runs := [?]Emphasis_Run{{4, 6, right, {.Bold}}, {10, 12, left, {.Oblique}}}
			if !testing.expect_value(t, rasterize_emphasized(&bm, &line, ET_CLEAR, runs[:], scale), Error.None) {continue}
			lo, hi := bm.width, -1
			for y in 0 ..< bm.height {
				for x in 0 ..< bm.width {
					o := y * bm.stride + 4*x
					if bm.pixels[o+3] < 192 {continue}
					if (bm.pixels[o+2] > bm.pixels[o]) != swap {
						lo = min(lo, x)
					} else {
						hi = max(hi, x)
					}
				}
			}
			testing.expectf(t, lo < bm.width && hi >= 0 && lo > hi, "RTL order at %v swap %v", scale, swap)
		}
	}
	after := et_snap(&line)
	defer et_snap_destroy(&after)
	testing.expect(t, et_snap_equal(&before, &after), "RTL layout unchanged")
}
