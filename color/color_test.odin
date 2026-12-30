#+test
package gekko_color

import "core:math"
import "core:testing"

@(test)
hsla_known_values :: proc(t: ^testing.T) {
	white := [4]f32{1, 1, 1, 0.5}
	testing.expect_value(t, hsla_to_rgba({0, 0, 1, 0.5}), white)
	testing.expect_value(t, hsla_to_rgba({0.3, 0, 1, 0.5}), white)
	// These binary-exact hues hit all six sectors.
	sectors := [6][4]f32{
		{1, 0, 0, 1}, {0.5, 1, 0, 1}, {0, 1, 0.25, 1},
		{0, 1, 1, 1}, {0.5, 0, 1, 1}, {1, 0, 0.75, 1},
	}
	hues := [6]f32{0, 0.25, 0.375, 0.5, 0.75, 0.875}
	for want, sector in sectors {
		h := hues[sector]
		testing.expect_value(t, hsla_to_rgba({h, 1, 0.5, 1}), want)
	}
}

@(test)
hsla_wraps_and_clamps :: proc(t: ^testing.T) {
	nan := math.nan_f32()
	red := [4]f32{1, 0, 0, 1}
	hues := [?]f32{0, 1, nan, math.inf_f32(1), math.inf_f32(-1)}
	for h in hues {
		testing.expect_value(t, hsla_to_rgba({h, 1, 0.5, 1}), red)
	}
	testing.expect_value(t, hsla_to_rgba({1.25, 1, 0.5, 1}), hsla_to_rgba({0.25, 1, 0.5, 1}))
	testing.expect_value(t, hsla_to_rgba({-0.25, 1, 0.5, 1}), hsla_to_rgba({0.75, 1, 0.5, 1}))
	testing.expect_value(t, hsla_to_rgba({0, -1, 2, 2}), [4]f32{1, 1, 1, 1})
	testing.expect_value(t, hsla_to_rgba({0, 2, -1, -1}), [4]f32{})
	testing.expect_value(t, hsla_to_rgba({0, nan, 0.5, 1}), [4]f32{0.5, 0.5, 0.5, 1})
	testing.expect_value(t, hsla_to_rgba({0, 1, nan, nan}), [4]f32{})
}
