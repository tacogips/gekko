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
