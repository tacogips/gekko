#+build darwin
package gputest

// Checked readback arithmetic shared by color allocation preflight, staging and unpacking.
// Pure integer decisions: no native types, no allocation. gputest/Readback.lean proves the
// same order of guards and gputest/vectors compares this code with Lean and Python.
//
// With M = max(int) the evaluation order is
//     reject w <= 0 or h <= 0                  -> .Invalid
//     reject w > (limit - 255) / 4             -> .Add
//     row = 4 * w ; stride = ((row + 255) / 256) * 256
//     reject h > limit / stride                -> .Height
//     staged = stride * h ; packed = row * h   -> .Ok
// `limit` is constrained to 255 <= limit <= M; production always passes M.

#assert(size_of(int) == 8)

READBACK_LIMIT :: max(int)
READBACK_ALIGN :: 256
AXIS_MAX :: 16384

Readback_Decision :: enum u8 {
	Invalid,
	Add,
	Height,
	Ok,
}

Readback_Plan :: struct {
	decision: Readback_Decision,
	row:      int, // valid for .Height and .Ok
	stride:   int, // valid for .Height and .Ok
	staged:   int, // valid for .Ok
	packed:   int, // valid for .Ok
}

// The composed texture-axis predicate used at every texture boundary.
axis_ok :: proc "contextless" (w, h: int) -> bool {
	return 1 <= w && w <= AXIS_MAX && 1 <= h && h <= AXIS_MAX
}

// Native extents arrive as unsigned NS.UInteger: check the range before narrowing.
native_extent_ok :: proc "contextless" (w, h: u64) -> bool {
	return 1 <= w && w <= AXIS_MAX && 1 <= h && h <= AXIS_MAX
}

plan_readback :: proc "contextless" (w, h: int, limit: int = READBACK_LIMIT) -> (p: Readback_Plan) {
	if limit < 255 || limit > READBACK_LIMIT || w <= 0 || h <= 0 {
		p.decision = .Invalid
		return
	}
	if w > (limit - 255) / 4 {
		p.decision = .Add
		return
	}
	row := 4 * w
	stride := ((row + 255) / 256) * 256
	p.row = row
	p.stride = stride
	if h > limit / stride {
		p.decision = .Height
		return
	}
	p.decision = .Ok
	p.staged = stride * h
	p.packed = row * h
	return
}

// Byte offset of the first channel of the last pixel inside a layout with the given pitch.
last_pixel_offset :: proc "contextless" (w, h, pitch: int) -> int {
	return (h - 1) * pitch + 4 * (w - 1)
}

// True when `capacity` bytes cover `need` bytes.
capacity_fits :: proc "contextless" (capacity, need: int) -> bool {
	return need <= capacity
}

// Compacts staged rows (pitch `plan.stride`) into top-down tightly packed BGRA. Copies
// only row bytes from each y*stride to y*row. Returns false when a slice is too short.
compact_rows :: proc(dst, src: []u8, w, h: int, plan: Readback_Plan) -> bool {
	if plan.decision != .Ok || len(src) < plan.staged || len(dst) < plan.packed {return false}
	for y in 0 ..< h {
		copy(dst[y * plan.row:y * plan.row + plan.row], src[y * plan.stride:y * plan.stride + plan.row])
	}
	return true
}
