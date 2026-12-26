#+build darwin
package gekko_scene_paint

// Pure admission decisions. Nothing here touches Metal, AppKit, the allocator or any
// global. Production calls these procedures directly and the Lean oracle
// (Contract.lean) is compared with the same procedures row by row. See design.md
// "Ordered admission and errors" and "Proof correspondence".

import "base:intrinsics"
import "core:math"
import metal "../metal"
import ui "../ui"

MAX_AXIS :: 16384
STAGING_LIMIT :: 1 << 28
PITCH_ALIGN :: 256
MAX_EFFECTIVE_SCALE :: 64.0
PEN_LIMIT :: 1.0e9

// ---- error classes -------------------------------------------------------------

// Public result of every fallible operation. None is always the zero value.
Error :: enum {
	None,
	Bad_Input,
	Not_Ready,
	Already_Initialized,
	Stale,
	Capacity,
	Allocation,
	Text,
	Metal,
	GPU,
}

// ---- first failing guard ---------------------------------------------------------

// Facts known after each admission stage. A stage fills only the facts it can establish
// (later stages are never evaluated after an earlier failure), so the facts of a rejected
// stage may be all that is set. `native` and `labels` carry the error class already
// chosen by their own ordered procedures (None when they pass).
@(private)
Facts :: struct {
	painter_nil:         bool, // 1
	painter_zero:        bool,
	mode_conflict:       bool,
	scene_nil:           bool, // 2
	scene_not_ready:     bool,
	gen_zero:            bool,
	gen_stale:           bool,
	geometry_bad:        bool, // 3
	clear_bad:           bool,
	capture_dim_bad:     bool, // 4a (capture only)
	capture_layout_over: bool,
	metrics_bad:         bool, // 4b (draw only)
	native:              Error,
	scale_bad:           bool, // 5
	labels_over:         bool,
	project_closed:      bool,
	project_short:       bool,
	project_triangle_bad: bool,
	label_scale:         bool, // 6
	labels:              Error,
}

// The error of the first failing guard in the published order, None when every guard
// passes. The order of the cases is the order of the design table, left to right.
@(private)
first_failure :: proc(f: Facts) -> Error {
	switch {
	case f.painter_nil:
		return .Bad_Input
	case f.painter_zero:
		return .Not_Ready
	case f.mode_conflict:
		return .Not_Ready
	case f.scene_nil:
		return .Bad_Input
	case f.scene_not_ready:
		return .Not_Ready
	case f.gen_zero:
		return .Bad_Input
	case f.gen_stale:
		return .Stale
	case f.geometry_bad:
		return .Bad_Input
	case f.clear_bad:
		return .Bad_Input
	case f.capture_dim_bad:
		return .Bad_Input
	case f.capture_layout_over:
		return .Capacity
	case f.metrics_bad:
		return .Bad_Input
	case f.native != .None:
		return f.native
	case f.scale_bad:
		return .Bad_Input
	case f.labels_over:
		return .Capacity
	case f.project_closed:
		return .Not_Ready
	case f.project_triangle_bad:
		return .Bad_Input
	case f.project_short:
		return .Capacity
	case f.label_scale:
		return .Bad_Input
	case f.labels != .None:
		return f.labels
	}
	return .None
}

// ---- generation ------------------------------------------------------------------

@(private)
Gen_Decision :: enum u8 {
	Accept,
	Zero, // generation 0 is never valid
	Stale, // lower than the published high-water mark
}

// `published` is zero before the first accepted call of a lifetime. Zero is rejected
// before any comparison, equality is accepted (repaint, resize, changed overlays).
@(private)
generation_decide :: proc(published, requested: u64) -> Gen_Decision {
	if requested == 0 {
		return .Zero
	}
	if requested < published {
		return .Stale
	}
	return .Accept
}

// ---- capacity --------------------------------------------------------------------

// Inclusive fixed capacity: zero allows only the empty list.
@(private)
list_fits :: proc(n, capacity: int) -> bool {
	return n >= 0 && capacity >= 0 && n <= capacity
}

// ---- capture layout ----------------------------------------------------------------

@(private)
Layout :: struct {
	stride:      int, // 4 * w, the tight row
	tight_total: int, // stride * h
	pitch:       int, // stride rounded up to 256
	staging:     int, // pitch * h, bounded by STAGING_LIMIT
}

@(private)
Layout_Status :: enum u8 {
	Ok,
	Bad_Axis, // outside 1..16384 (Bad_Input)
	Over, // checked arithmetic overflow or staging above 2^28 (Capacity)
}

// Checked layout of a w x h BGRA capture. Every step uses overflow-checked arithmetic.
@(private)
layout_for :: proc(w, h: int) -> (l: Layout, st: Layout_Status) {
	if w < 1 || w > MAX_AXIS || h < 1 || h > MAX_AXIS {
		return {}, .Bad_Axis
	}
	stride, o1 := intrinsics.overflow_mul(int(4), w)
	tight, o2 := intrinsics.overflow_mul(stride, h)
	padded, o3 := intrinsics.overflow_add(stride, int(PITCH_ALIGN - 1))
	if o1 || o2 || o3 {
		return {}, .Over
	}
	pitch, o4 := intrinsics.overflow_mul(padded / PITCH_ALIGN, int(PITCH_ALIGN))
	staging, o5 := intrinsics.overflow_mul(pitch, h)
	if o4 || o5 || staging > STAGING_LIMIT {
		return {}, .Over
	}
	return Layout{stride = stride, tight_total = tight, pitch = pitch, staging = staging}, .Ok
}

// Pixels of one axis for capture: dim * scale rounded half up, with the product checked
// against [0.5, 16384.5) before any conversion. NaN and infinity fail.
@(private)
capture_axis :: proc(dim, scale: f64) -> (px: int, ok: bool) {
	prod := dim * scale
	if !(prod >= 0.5 && prod < 16384.5) {
		return 0, false
	}
	px = int(math.floor(prod + 0.5))
	return px, px >= 1 && px <= MAX_AXIS
}

// ---- storage plan --------------------------------------------------------------------

@(private)
Plan :: struct {
	quads, draws, slots, active, next, label_slot, staged, index, triangles: int, // byte offsets
	total:                                                  int,
}

@(private)
mul_ok :: proc(a, b: int) -> (int, bool) {
	v, o := intrinsics.overflow_mul(a, b)
	return v, !o
}

@(private)
add_ok :: proc(a, b: int) -> (int, bool) {
	v, o := intrinsics.overflow_add(a, b)
	return v, !o
}

// Aligns `v` up to the power of two `a` with a checked addition.
@(private)
align_ok :: proc(v, a: int) -> (int, bool) {
	t, ok := add_ok(v, a - 1)
	if !ok {
		return 0, false
	}
	return t / a * a, true
}

// Entries of the sprite index: the power of two at least 4 * max_labels, so that the at most
// 2 * max_labels occupied slots load it half or less and a probe sequence always ends. Zero
// without labels. ok is false when that power of two would overflow.
@(private)
index_capacity :: proc(max_labels: int) -> (n: int, ok: bool) {
	if max_labels <= 0 {
		return 0, true
	}
	want, k := mul_ok(4, max_labels)
	if !k {
		return 0, false
	}
	n = 1
	for n < want {
		n, k = mul_ok(n, 2)
		if !k {
			return 0, false
		}
	}
	return n, true
}

// Byte offsets of the disjoint arrays inside the single backing block, each aligned to
// 16. Every count, product, alignment addition and the final sum is checked against signed
// int overflow. ok is false on overflow (Capacity).
@(private)
plan_storage :: proc(header, quad_size, draw_size, slot_size, max_quads, max_labels: int) -> (p: Plan, ok: bool) {
	two_labels, k := mul_ok(2, max_labels)
	if !k {return {}, false}
	next_region :: proc(at: ^int, off: ^int, count, elem: int) -> bool {
		bytes, k1 := mul_ok(count, elem)
		if !k1 {return false}
		start, k2 := align_ok(at^, 16)
		if !k2 {return false}
		end, k3 := add_ok(start, bytes)
		if !k3 {return false}
		off^ = start
		at^ = end
		return true
	}
	cursor := header
	ok = true
	if cursor < 0 {return {}, false}
	if !next_region(&cursor, &p.quads, max_quads, quad_size) {return {}, false}
	if !next_region(&cursor, &p.draws, max_labels, draw_size) {return {}, false}
	if !next_region(&cursor, &p.slots, two_labels, slot_size) {return {}, false}
	if !next_region(&cursor, &p.active, max_labels, size_of(int)) {return {}, false}
	if !next_region(&cursor, &p.next, max_labels, size_of(int)) {return {}, false}
	if !next_region(&cursor, &p.label_slot, max_labels, size_of(int)) {return {}, false}
	if !next_region(&cursor, &p.staged, max_labels, size_of(int)) {return {}, false}
	entries, k5 := index_capacity(max_labels)
	if !k5 {return {}, false}
	if !next_region(&cursor, &p.index, entries, size_of(int)) {return {}, false}
	if !next_region(&cursor, &p.triangles, max_quads, size_of(metal.Triangle)) {return {}, false}
	total, k4 := align_ok(cursor, 16)
	if !k4 {return {}, false}
	p.total = total
	return p, true
}

// ---- label geometry --------------------------------------------------------------------

@(private)
Clip_Result :: enum u8 {
	Ok,
	Skip, // valid but zero area: the label draws nothing
	Bad, // nonfinite, negative extent or unrepresentable endpoints
}

// Converts a ui clip to the metal rectangle used by text placement. The f32 endpoints
// (left + width, top + height, rounded as ui does) are widened separately and the extent is
// their f64 difference.
@(private)
clip_rect :: proc(r: ui.Rect) -> (out: metal.Rect, res: Clip_Result) {
	b, valid := ui.rect_bounds(r)
	if !valid {
		return {}, .Bad
	}
	if !ui.finite(b.x1) || !ui.finite(b.y1) {
		return {}, .Bad
	}
	x0, y0 := f64(b.x0), f64(b.y0)
	x1, y1 := f64(b.x1), f64(b.y1)
	out = metal.Rect{x0, y0, x1 - x0, y1 - y0}
	if !(x1 > x0) || !(y1 > y0) {
		return out, .Skip
	}
	return out, .Ok
}

// The scaled pen must be finite with magnitude below 1e9 on both axes.
@(private)
pen_ok :: proc(baseline, scale: [2]f64) -> bool {
	px := baseline.x * scale.x
	py := baseline.y * scale.y
	return abs(px) < PEN_LIMIT && abs(py) < PEN_LIMIT
}

@(private)
scale_limit_ok :: proc(scale: [2]f64) -> bool {
	return scale.x <= MAX_EFFECTIVE_SCALE && scale.y <= MAX_EFFECTIVE_SCALE
}

@(private)
positive_finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v) && v > 0
}

// Canonical float key component: -0.0 becomes +0.0.
@(private)
canon_f64 :: proc(v: f64) -> f64 {
	if v == 0 {
		return 0
	}
	return v
}

@(private)
canon_f32 :: proc(v: f32) -> f32 {
	if v == 0 {
		return 0
	}
	return v
}
