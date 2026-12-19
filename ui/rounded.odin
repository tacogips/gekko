package ui

import "core:math"

// Horizontal coverage of a circular corner in one backing-pixel row.
// The two edges are symmetric. Pixels before inset are clear, the next
// pixel has coverage edge and all interior pixels have full coverage.
// Radius is measured in backing pixels. The caller mirrors the top rows
// at the bottom and emits one full-width body between them.
Corner_Row :: struct {
	inset: int,
	edge: f32,
}

corner_row :: proc(radius, row: int) -> (Corner_Row, bool) {
	if radius <= 0 || radius > 16384 || row < 0 || row >= radius { return {}, false }
	r := f64(radius)
	// Midpoint quadrature averages the circle's inset over the row.
	// Represent the area as whole uncovered pixels and one residual.
	inset: f64
	for i in 0..<8 {
		y := r - f64(row) - (f64(i)+0.5)/8
		inset += (r - math.sqrt((r-y)*(r+y)))/8
	}
	whole := int(inset)
	return {whole, f32(1-(inset-f64(whole)))}, true
}
