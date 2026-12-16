#+build darwin
#+test
package gekko_text

import "core:testing"
import "core:math"

@(test)
fractional_pen :: proc(t: ^testing.T) {
	l: Line
	if !testing.expect(t, line_init(&l, "WXYZ", "Menlo", 17) == .None) {return}
	defer line_destroy(&l)
	red := [4]f32{1,0,0,1}
	blue := [4]f32{0,0,1,1}
	for route in 0..<3 {
		images: [3]Bitmap
		defer for &bm in images {bitmap_destroy(&bm)}
		for phase, i in ([6]f64{-0.5, 0, 0.5, -0.501, 0.501, math.nan_f64()}) {
			invalid: Bitmap
			dst := &invalid
			if i < 3 {dst = &images[i]}
			err: Error
			switch route {
			case 0: err = rasterize(dst, &l, red, {1,1}, phase_x=phase)
			case 1: err = rasterize_styled(dst, &l, red, {{1,3,blue}}, {1,1}, phase_x=phase)
			case 2: err = rasterize_emphasized(dst, &l, red, {{1,3,blue,{.Bold,.Oblique}}}, {1,1}, phase_x=phase)
			}
			if i >= 3 {
				testing.expect(t, err == .Bad_Input && len(dst.pixels) == 0)
				bitmap_destroy(&invalid)
			} else if !testing.expect(t, err == .None) {return}
		}
		a, z := &images[0], &images[2]
		if !testing.expect(t, a.width == z.width && a.height == z.height && a.width > 2 && a.left == z.left) {return}
		ink := 0
		for y in 0..<a.height {
			for x in 0..<a.width-1 {
				at := y*a.stride + 4*x
				if a.pixels[at+3] != 0 {ink += 1}
				for k in 0..<4 {
					if !testing.expect(t, a.pixels[at+k] == z.pixels[at+4+k]) {return}
				}
			}
		}
		testing.expect(t, ink > 10)
	}
}
