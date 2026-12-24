#+build darwin
#+test
package image_codec_device_tests

// The upload helper, checked by drawing 1:1 through images into a gputest target.

import "core:testing"
import NS "core:sys/darwin/Foundation"
import codec "../../../image_codec"
import "../../../gpu"
import "../../../gputest"
import "../../../image_codec/texture"
import "../../../images"
import fx "../fixtures"

@(test)
texture_upload :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	W, H :: 16, 12
	pixels := fx.noise(W * H * 4, context.temp_allocator)
	data := fx.rgba_png(W, H, pixels, context.temp_allocator)

	fixture: gputest.Fixture
	if !testing.expect_value(t, gputest.init(&fixture), gputest.Status.Ok) {return}
	defer testing.expect_value(t, gputest.destroy(&fixture), gputest.Status.Ok)
	device := gpu.borrow_device(gputest.renderer(&fixture))
	painter, painter_err := images.painter_create(device)
	if !testing.expect_value(t, painter_err, images.Error.None) {return}
	defer images.painter_destroy(&painter)

	bgra, bgra_err := codec.decode(data, {layout = {channels = .BGRA}})
	testing.expect_value(t, bgra_err, codec.Error.None)
	defer codec.destroy(&bgra)
	refused, _, refused_err := texture.upload(device, bgra)
	testing.expect_value(t, refused_err, images.Error.Unsupported)
	testing.expect(t, refused == nil)
	empty, _, empty_err := texture.upload(device, {})
	testing.expect_value(t, empty_err, images.Error.Bad_Input)
	testing.expect(t, empty == nil)

	for alpha_mode in ([?]codec.Alpha{.Premultiplied, .Straight}) {
		image, err := codec.decode(data, {layout = {alpha = alpha_mode}})
		testing.expect_value(t, err, codec.Error.None)
		defer codec.destroy(&image)
		uploaded, alpha, upload_err := texture.upload(device, image)
		if !testing.expect_value(t, upload_err, images.Error.None) {return}
		defer gpu.release_texture(&uploaded)
		testing.expect_value(t, alpha, alpha_mode == .Premultiplied ? images.Alpha.Premultiplied : images.Alpha.Straight)

		color: gputest.Color
		command: gputest.Command
		if !testing.expect_value(t, gputest.make_color(&fixture, &color, {W, H}, .Shared), gputest.Status.Ok) {return}
		defer testing.expect_value(t, gputest.release_color(&color), gputest.Status.Ok)
		if !testing.expect_value(t, gputest.begin(&fixture, &command, &color, {W, H}), gputest.Status.Ok) {return}
		encoder, open_status := gputest.open(&command, .Clear, {0, 0, 0, 1})
		testing.expect_value(t, open_status, gputest.Status.Ok)
		draws := [1]images.Draw{{texture = uploaded, bounds = {0, 0, W, H}, clip = {0, 0, W, H}, alpha = alpha}}
		testing.expect_value(t, images.emit_draws(&painter, encoder, gputest.target(&color), {W, H}, draws[:]), images.Error.None)
		testing.expect_value(t, gputest.end(&command), gputest.Status.Ok)
		testing.expect_value(t, gputest.commit(&command), gputest.Status.Ok)
		status := gputest.wait(&command)
		for status == .Pending {status = gputest.wait(&command)}
		testing.expect_value(t, status, gputest.Status.Ok)
		out, taken := gputest.take_bgra(&command)
		defer delete(out)
		testing.expect_value(t, taken, gputest.Status.Ok)
		testing.expect_value(t, gputest.close(&command), gputest.Status.Ok)
		if !testing.expect_value(t, len(out), W * H * 4) {return}
		// Over opaque black the result is the premultiplied colour, exactly. A straight
		// source gives the same bytes: unpremultiplying and multiplying again with these
		// roundings returns every premultiplied value.
		bad := 0
		for i := 0; i < len(out); i += 4 {
			a := u32(pixels[i + 3])
			want := [4]int{int((u32(pixels[i + 2]) * a + 127) / 255), int((u32(pixels[i + 1]) * a + 127) / 255), int((u32(pixels[i]) * a + 127) / 255), 255}
			for c in 0 ..< 4 {
				if int(out[i + c]) != want[c] {
					bad += 1
					break
				}
			}
		}
		testing.expectf(t, bad == 0, "%v: %d uploaded pixels differ", alpha_mode, bad)
	}
}
