#+test
package svg_image_tests

import "../../image_codec"
import "../../image_codec/svg"
import "core:testing"

IMSHOW :: #load("files/matplotlib_imshow.svg", string)
HATCH :: #load("files/matplotlib_hatch.svg", string)

compare_matplotlib :: proc(t: ^testing.T, source, png: string, inside_mean, inside_fraction: f64, inside_max: int) {
	got, err := svg.decode(transmute([]u8)source, {box = {504, 360}})
	testing.expect_value(t, err, image_codec.Error.None)
	if err != .None {return}
	defer image_codec.destroy(&got)
	want, png_err := image_codec.decode(transmute([]u8)png, {})
	testing.expect_value(t, png_err, image_codec.Error.None)
	if png_err != .None {return}
	defer image_codec.destroy(&want)
	testing.expect(t, got.width == 504 && got.height == 360 && got.width == want.width && got.height == want.height)
	if got.width != 504 || got.height != 360 || len(got.data) != len(want.data) {return}
	total, above, inner_total, inner_above, peak: int
	for value, i in got.data {
		diff := abs(int(value)-int(want.data[i]))
		total += diff
		if diff > 32 {above += 1}
		x, y := (i/4)%504, (i/4)/504
		if x >= 121 && x < 396 && y >= 45 && y < 319 {
			inner_total += diff
			peak = max(peak, diff)
			if diff > 32 {inner_above += 1}
		}
	}
	inner_channels :: (396-121)*(319-45)*4
	testing.expectf(t, f64(total)/f64(len(got.data)) <= 1.6, "whole image mean %f", f64(total)/f64(len(got.data)))
	testing.expectf(t, f64(above)/f64(len(got.data)) <= 0.016, "whole image fraction %f", f64(above)/f64(len(got.data)))
	testing.expectf(t, f64(inner_total)/inner_channels <= inside_mean, "plot interior mean %f", f64(inner_total)/inner_channels)
	testing.expectf(t, f64(inner_above)/inner_channels <= inside_fraction, "plot interior fraction %f", f64(inner_above)/inner_channels)
	testing.expectf(t, peak <= inside_max, "plot interior maximum %d", peak)
}

@(test)
matplotlib_picture :: proc(t: ^testing.T) {
	compare_matplotlib(t, IMSHOW, #load("files/matplotlib_imshow.want.png", string), 0.3, 0, 16)
}

@(test)
matplotlib_hatch :: proc(t: ^testing.T) {
	compare_matplotlib(t, HATCH, #load("files/matplotlib_hatch.want.png", string), 0.6, 0.006, 255)
}
