#+build darwin
package gekko_surface

// Pure signed-integer decisions. surface/Geometry.lean proves each one; the Odin tests compare
// these exact procedures with the Lean evaluation row by row (SURFACE_GEOMETRY_ORACLE). The
// production paths call them directly, so there is no second copy of any decision.

import NS "core:sys/darwin/Foundation"

// Conservative per-axis descriptor guard. It is not a promise that allocation succeeds.
MAX_DIM :: 16384

// A pixel size. Both axes are signed so a negative request is representable and rejected.
Size :: [2]int

// extent_valid: both dimensions lie in 1 ..= MAX_DIM.
@(private)
extent_valid :: proc(w, h: int) -> bool {
	return w >= 1 && w <= MAX_DIM && h >= 1 && h <= MAX_DIM
}

@(private)
Resize :: enum {
	Reject,
	Reuse,
	Allocate,
}

// resize_decision: an invalid request is rejected before any equality test. A valid request
// reuses iff a texture is live and equal on both axes, otherwise it allocates.
@(private)
resize_decision :: proc(live: bool, cur, req: Size) -> Resize {
	if !extent_valid(req.x, req.y) {
		return .Reject
	}
	if live && cur.x == req.x && cur.y == req.y {
		return .Reuse
	}
	return .Allocate
}

// composition_valid: the source is a valid extent and the requested size and the actual
// attachment each agree with it on both axes (so pairwise with each other).
@(private)
composition_valid :: proc(src, want, actual: Size) -> bool {
	return extent_valid(src.x, src.y) &&
		want.x == src.x &&
		want.y == src.y &&
		actual.x == src.x &&
		actual.y == src.y
}

// probe_valid: a valid extent and 0 <= x < w and 0 <= y < h. After acceptance x + 1 <= w and
// y + 1 <= h hold without evaluating any unchecked addition.
@(private)
probe_valid :: proc(w, h, x, y: int) -> bool {
	return extent_valid(w, h) && x >= 0 && x < w && y >= 0 && y < h
}

// raw_extent_ok guards the unsigned attachment extents before any conversion to int.
@(private)
raw_extent_ok :: proc(w, h: NS.UInteger) -> bool {
	return w <= NS.UInteger(MAX_DIM) && h <= NS.UInteger(MAX_DIM)
}
