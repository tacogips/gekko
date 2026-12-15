#+build darwin
#+test
package gputest

import "core:testing"

@(test)
array_diagnostic_is_a_real_two_slice_target :: proc(t: ^testing.T) {
	f: Fixture
	if !testing.expect_value(t, init(&f), Status.Ok) {return}
	defer testing.expect_value(t, destroy(&f), Status.Ok)
	d: Diagnostic_Pass
	testing.expect_value(t, make_diagnostic_pass(&f, &d, {0, 5}, .Array_2D), Status.Bad_Input)
	inject(&f, {texture = 1})
	testing.expect_value(t, make_diagnostic_pass(&f, &d, {7, 5}, .Array_2D), Status.Unavailable)
	if !testing.expect_value(t, make_diagnostic_pass(&f, &d, {7, 5}, .Array_2D), Status.Ok) {return}
	tex := d.texture
	testing.expect(t, tex->textureType() == ._2DArray && tex->arrayLength() == 2)
	testing.expect(t, tex->width() == 7 && tex->height() == 5 && tex->sampleCount() == 1)
	testing.expect(t, tex->pixelFormat() == .BGRA8Unorm && tex->storageMode() == .Private)
	testing.expect(t, .RenderTarget in tex->usage())
	testing.expect_value(t, release_diagnostic_pass(&d), Status.Ok)
	n := native_counts(&f)
	testing.expect_value(t, n.descriptors_made, n.descriptors_freed)
	testing.expect_value(t, n.textures_made, n.textures_released)
}
