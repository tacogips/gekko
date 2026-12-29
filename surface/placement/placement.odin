package gekko_surface_placement

// Integer placement of a source rectangle on a pixel grid. No platform import.
// Placement.lean proves the contract and the tests in tests/surface_region compare these
// procedures with the Lean rows. Production calls the same procedures.

import "core:math"

// Largest device-space edge on either side of zero. Offsets below it are exact in the shader's f32.
EDGE_LIMIT :: 1 << 23

// Half-open pixel range: lo <= p < hi.
Range :: struct {
	lo, hi: int,
}

// The first pixel whose center is not left of a logical edge, not limited to the target.
// False for a non-finite edge or one beyond EDGE_LIMIT. Requires length > 0 and pixels > 0.
snap :: proc(edge, length: f64, pixels: int) -> (px: int, ok: bool) {
	scaled := (edge / length) * f64(pixels)
	// Written so NaN fails.
	if !(scaled >= -EDGE_LIMIT && scaled <= EDGE_LIMIT) {
		return 0, false
	}
	return int(math.ceil(scaled - 0.5)), true
}

// One axis is drawn without scaling when the extents differ by at most one pixel. That
// admits a source rounded either way from a fractional extent, at every position.
exact :: proc(dest, source: int) -> bool {
	return dest - source <= 1 && source - dest <= 1
}

// The pixels shared by a rectangle and a clip that already lies in the target.
// Empty when hi <= lo.
cover :: proc(bounds, clip: Range) -> Range {
	return {max(bounds.lo, clip.lo), min(bounds.hi, clip.hi)}
}
