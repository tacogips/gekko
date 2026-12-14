package gekko_paths

// Public value types of the GPU vector path pipeline. Pure data: no Metal types, so
// validation and geometry can be tested without a GPU. See design.md.

import "core:math"

Point :: [2]f64

// The complete input language. Control points come first, the endpoint last.
Verb :: enum u8 {
	Move, // p[0]
	Line, // p[0]
	Quadratic, // p[0] control, p[1] end
	Cubic, // p[0], p[1] controls, p[2] end
	Close,
}

Command :: struct {
	verb: Verb,
	p:    [3]Point,
}

Fill_Rule :: enum u8 {
	Even_Odd,
	Nonzero,
}

Cap_Style :: enum u8 {
	Butt,
	Square,
	Round,
}

Join_Style :: enum u8 {
	Miter,
	Bevel,
	Round,
}

Fill_Style :: struct {
	rule: Fill_Rule,
}

// `dash` is borrowed during `prepare` only. An empty slice is solid. An odd count repeats
// twice. `phase` may be negative or exceed the cycle.
Stroke_Style :: struct {
	width:       f64,
	cap:         Cap_Style,
	join:        Join_Style,
	miter_limit: f64,
	dash:        []f64,
	phase:       f64,
}

Style :: union {
	Fill_Style,
	Stroke_Style,
}

fill_style :: proc(rule := Fill_Rule.Even_Odd) -> Style {
	return Fill_Style{rule = rule}
}

// Butt caps, miter joins, limit 4, solid, phase zero.
stroke_style :: proc(width := 1.0) -> Stroke_Style {
	return Stroke_Style{width = width, cap = .Butt, join = .Miter, miter_limit = 4}
}

// Logical extent in points paired with the physical extent of the attachment. Points are
// absolute, top left origin, y down.
Target :: struct {
	logical: [2]f64,
	pixels:  [2]int,
}

Error :: enum {
	None,
	Not_Ready, // painter, prepared object or renderer is not initialized
	Bad_Input, // nonfinite or invalid commands, style, color, clip or arguments
	Unsupported_Target, // target extent, scale, attachment format or layout unsupported
	Limit, // a documented resource limit was exceeded
	Allocation, // the supplied allocator failed
	Metal, // a Metal resource or command failed, or devices do not match
	Already_Initialized, // a live owner cannot be initialized twice
}

error_string :: proc(e: Error) -> string {
	switch e {
	case .None:
		return "ok"
	case .Not_Ready:
		return "not ready"
	case .Bad_Input:
		return "bad input"
	case .Unsupported_Target:
		return "unsupported target"
	case .Limit:
		return "limit exceeded"
	case .Allocation:
		return "allocation failed"
	case .Metal:
		return "metal failure"
	case .Already_Initialized:
		return "already initialized"
	}
	return "unknown"
}

// Inclusive ceilings. `DEFAULT_LIMITS` are the design values; tests inject smaller ones
// through `Painter.limits` to exercise each guard at the limit and one over.
Limits :: struct {
	target_axis:      int,
	coord_abs:        f64, // absolute scaled coordinate including stroke expansion
	commands:         int,
	dash_entries:     int,
	curve_depth:      int,
	curve_nodes:      int,
	dash_transitions: int,
	edges:            int, // generated directed edges before horizontal removal
	band_refs:        int,
	band_refs_each:   int,
	scratch_bytes:    int,
	buffer_bytes:     int,
	draws:            int,
	sample_tests:     u64,
}

MAX_CURVE_DEPTH :: 24
BAND_HEIGHT :: 8
SAMPLES_PER_PIXEL :: 16

DEFAULT_LIMITS :: Limits {
	target_axis      = 16384,
	coord_abs        = 65536,
	commands         = 65536,
	dash_entries     = 256,
	curve_depth      = MAX_CURVE_DEPTH,
	curve_nodes      = 262144,
	dash_transitions = 262144,
	edges            = 262144,
	band_refs        = 1048576,
	band_refs_each   = 8192,
	scratch_bytes    = 32 << 20,
	buffer_bytes     = 16 << 20,
	draws            = 4096,
	sample_tests     = 1 << 30,
}

// Physical pixel tolerance for flattening and arc approximation.
FLAT_TOLERANCE :: 1.0 / 16.0
// Points closer than this in physical pixels are duplicates.
MIN_EDGE_PIXELS :: 1e-6
MIN_SCALE :: 1e-6
MAX_SCALE :: 1e6

@(private)
finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// Number of 8 pixel bands covering `height` rows (the last band may be partial).
band_count_for :: proc(height: int) -> int {
	return (height + BAND_HEIGHT - 1) / BAND_HEIGHT
}

// Band index of a pixel row, or -1 when the row is outside the target.
band_of_row :: proc(row, height: int) -> int {
	if row < 0 || row >= height {return -1}
	return row / BAND_HEIGHT
}
