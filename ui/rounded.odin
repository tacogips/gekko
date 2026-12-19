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

// A clockwise sweep from twelve o'clock. Coordinates are relative to the
// centre in backing pixels, with y increasing downwards.
Sweep :: struct {
	dx, dy: f64,
	major, full, empty: bool,
}

clockwise_sweep :: proc(turn: f64) -> Sweep {
	if !(turn > 0) { return Sweep{empty = true} }
	if turn >= 1 { return Sweep{full = true} }
	a := turn * (2*math.PI)
	return Sweep{dx = math.sin(a), dy = -math.cos(a), major = turn > 0.5}
}

sweep_contains :: proc(s: Sweep, x, y: f64) -> bool {
	if s.full || s.empty { return s.full }
	before_end := x*s.dy >= y*s.dx
	if s.major { return x >= 0 || before_end }
	return x >= 0 && before_end
}

// The half-open radial span [first,end) is mirrored across the centre.
// Boundary pixels carry fractional coverage, all others are solid.
Ring_Row :: struct {
	first, end: int,
	inner, outer: f32,
}

ring_row :: proc(radius, stroke, row: int) -> (Ring_Row, bool) {
	if stroke < 1 || stroke > radius || radius > 16384 || row < 0 || row >= 2*radius { return {}, false }
	j := min(row,2*radius-row-1)
	outside, ok := corner_row(radius,j)
	if !ok { return {}, false }
	span := Ring_Row{end = radius-outside.inset, inner = 1, outer = outside.edge}
	if j >= stroke {
		inside, valid := corner_row(radius-stroke,j-stroke)
		if !valid { return {}, false }
		span.first = radius-stroke-inside.inset-1
		span.inner = 1-inside.edge
	}
	return span, true
}
