#+test
package ui

import "core:testing"
import "core:math"

@(test)
corner_preserves_area_and_monotonic_coverage :: proc(t: ^testing.T) {
	for radius in ([6]int{1, 2, 6, 12, 24, 48}) {
		area, previous := 0.0, 0.0
		for i in 0..<radius {
			row, ok := corner_row(radius, i)
			testing.expect(t, ok && row.inset >= 0 && row.inset < radius && row.edge > 0 && row.edge <= 1)
			width := f64(radius-row.inset-1)+f64(row.edge)
			testing.expect(t, width >= previous && width <= f64(radius))
			previous = width
			area += width
		}
		testing.expect(t, math.abs(area - math.PI*f64(radius*radius)/4) < 0.05)
	}
	for x in ([4][2]int{{0,0},{1,-1},{1,1},{16385,0}}) {
		_, ok := corner_row(x[0], x[1])
		testing.expect(t, !ok)
	}
}

@(test)
ring_coverage_and_clockwise_quadrants :: proc(t: ^testing.T) {
	for n in 0..=4 {
		s := clockwise_sweep(f64(n)/4)
		for point,i in ([4][2]f64{{1,-1},{1,1},{-1,1},{-1,-1}}) {
			testing.expect(t,sweep_contains(s,point.x,point.y) == (i < n))
		}
	}
	for stroke in 1..=24 {
		area: f64
		for row in 0..<48 {
			a, ok := ring_row(24,stroke,row)
			b, _ := ring_row(24,stroke,47-row)
			testing.expect(t,ok && a == b && a.first >= 0 && a.first < a.end && a.end <= 24)
			area += 2*(f64(a.end-a.first-2)+f64(a.inner)+f64(a.outer))
		}
		testing.expect(t,math.abs(area-math.PI*f64(stroke*(48-stroke))) < 0.2)
	}
	for arg in ([4][3]int{{0,1,0},{10,0,0},{10,11,0},{10,1,20}}) {
		_,ok := ring_row(arg.x,arg.y,arg.z)
		testing.expect(t,!ok)
	}
}
