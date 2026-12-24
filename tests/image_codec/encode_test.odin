#+build darwin
#+test
package image_codec_tests


import "core:image/jpeg"
import "core:math"
import "core:testing"
import codec "../../image_codec"
import fx "fixtures"

// A view over a padded copy of tightly packed RGBA pixels, in the wanted channel order.
@(private = "file")
padded_view :: proc(rgba: []u8, w, h: u32, channels: codec.Channels, alpha: codec.Alpha, pad: int) -> codec.View {
	row := int(w) * 4
	stride := row + pad
	data := make([]u8, stride * int(h) - pad, context.temp_allocator)
	for &b in data {
		b = 0xEE
	}
	for y in 0 ..< int(h) {
		copy(data[y * stride:][:row], rgba[y * row:][:row])
		if channels == .BGRA {
			for x in 0 ..< int(w) {
				at := y * stride + 4 * x
				data[at], data[at + 2] = data[at + 2], data[at]
			}
		}
	}
	return {data, w, h, stride, {channels, alpha}}
}

@(private = "file")
png_options :: proc(max_bytes := 1 << 20) -> codec.Encode_Options {
	return {format = .PNG, max_bytes = max_bytes}
}

@(test)
encode_png :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(13 * 7 * 4)
	pixels[3], pixels[7] = 0, 0 // colour under alpha 0 survives
	for channels in ([?]codec.Channels{.RGBA, .BGRA}) {
		for pad in ([?]int{0, 12}) {
			out, err := codec.encode(padded_view(pixels, 13, 7, channels, .Straight, pad), png_options())
			testing.expect_value(t, err, codec.Error.None)
			got, w, h := reference_png(t, out)
			testing.expect_value(t, [2]int{w, h}, [2]int{13, 7})
			testing.expectf(t, string(got) == string(pixels), "%v pad %d: straight round trip differs", channels, pad)
		}
	}
	// An opaque view ignores the alpha byte.
	out, err := codec.encode(padded_view(pixels, 13, 7, .RGBA, .Opaque, 4), png_options())
	testing.expect_value(t, err, codec.Error.None)
	image, derr := codec.decode(out)
	testing.expect_value(t, derr, codec.Error.None)
	if image.data != nil {
		bad := 0
		for i := 0; i < len(pixels); i += 4 {
			if ([4]u8{image.data[i], image.data[i + 1], image.data[i + 2], image.data[i + 3]}) != ([4]u8{pixels[i], pixels[i + 1], pixels[i + 2], 255}) {
				bad += 1
			}
		}
		testing.expect_value(t, bad, 0)
	}
	expect_no_live(t)
}

@(test)
encode_premultiplied :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(17 * 9 * 4)
	for i := 0; i < len(pixels); i += 4 {
		for c in 0 ..< 3 {
			pixels[i + c] = premultiply(pixels[i + c], pixels[i + 3])
		}
	}
	for channels in ([?]codec.Channels{.RGBA, .BGRA}) {
		view := padded_view(pixels, 17, 9, channels, .Premultiplied, 8)
		out, err := codec.encode(view, png_options())
		testing.expect_value(t, err, codec.Error.None)
		image, derr := codec.decode(out, {layout = {channels = channels}})
		testing.expect_value(t, derr, codec.Error.None)
		if image.data == nil {
			return
		}
		row := 4 * 17
		bad := 0
		for y in 0 ..< 9 {
			if string(image.data[y * row:][:row]) != string(view.data[y * view.stride:][:row]) {
				bad += 1
			}
		}
		testing.expectf(t, bad == 0, "%v: %d premultiplied rows differ", channels, bad)
	}
	expect_no_live(t)
}

@(test)
encode_jpeg :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := make([]u8, 16 * 16 * 4)
	for i := 0; i < len(pixels); i += 4 {
		pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] = 200, 100, 50, 0
	}
	for channels in ([?]codec.Channels{.RGBA, .BGRA}) {
		view := padded_view(pixels, 16, 16, channels, .Opaque, 4)
		out, err := codec.encode(view, {format = .JPEG, quality = 0.9, max_bytes = 1 << 20})
		testing.expect_value(t, err, codec.Error.None)
		img, jerr := jpeg.load_from_bytes(out, {}, context.temp_allocator)
		if !testing.expectf(t, jerr == nil && img != nil, "core:image/jpeg: %v", jerr) {
			return
		}
		got := img.pixels[:]
		testing.expect_value(t, [3]int{img.width, img.height, img.channels}, [3]int{16, 16, 3})
		worst := 0
		for i := 0; i + 3 <= len(got); i += 3 {
			for c in 0 ..< 3 {
				worst = max(worst, abs(int(got[i + c]) - int(pixels[c])))
			}
		}
		testing.expectf(t, worst <= 3, "%v: JPEG differs by %d, first %v", channels, worst, got[:3])
	}
	view := padded_view(pixels, 16, 16, .RGBA, .Opaque, 0)
	for quality in ([?]f32{0, 1.1, -1, math.nan_f32()}) {
		_, err := codec.encode(view, {format = .JPEG, quality = quality, max_bytes = 1 << 20})
		testing.expect_value(t, err, codec.Error.Invalid_Argument)
	}
	for alpha in ([?]codec.Alpha{.Straight, .Premultiplied}) {
		wrong := view
		wrong.layout.alpha = alpha
		_, err := codec.encode(wrong, {format = .JPEG, quality = 1, max_bytes = 1 << 20})
		testing.expect_value(t, err, codec.Error.Invalid_Argument)
	}
	expect_no_live(t)
}

@(test)
encode_arguments :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(4 * 4 * 4)
	view := codec.View{pixels, 4, 4, 16, {alpha = .Straight}}
	dst := make([]u8, 4096)
	expect :: proc(t: ^testing.T, dst: []u8, view: codec.View, options: codec.Encode_Options, want: codec.Error, loc := #caller_location) {
		n, err := codec.encode_into(dst, view, options)
		testing.expectf(t, err == want && n == 0, "got %v %d want %v", err, n, want, loc = loc)
	}
	for format in ([?]codec.Format{.Unknown, .GIF, .TIFF, .WebP}) {
		expect(t, dst, view, {format = format, max_bytes = 4096}, .Invalid_Argument)
	}
	expect(t, dst, view, png_options(0), .Invalid_Argument)
	expect(t, dst, view, png_options(codec.MAX_ENCODED + 1), .Invalid_Argument)
	bad := view
	bad.width = 0
	expect(t, dst, bad, png_options(), .Invalid_Argument)
	bad = view
	bad.stride = 15
	expect(t, dst, bad, png_options(), .Invalid_Argument)
	bad = view
	bad.stride = max(int)
	expect(t, dst, bad, png_options(), .Invalid_Argument)
	bad = view
	bad.data = pixels[:len(pixels) - 1]
	expect(t, dst, bad, png_options(), .Invalid_Argument)
	bad = view
	bad.width = codec.MAX_AXIS + 1
	expect(t, dst, bad, png_options(), .Too_Large)
	expect(t, nil, view, png_options(), .Too_Large)
	testing.expect_value(t, codec.hooks_state().live, 0)
}

@(test)
encode_limit :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(32 * 32 * 4)
	view := codec.View{pixels, 32, 32, 128, {alpha = .Straight}}
	out, err := codec.encode(view, png_options())
	testing.expect_value(t, err, codec.Error.None)
	exact := len(out)
	again, err2 := codec.encode(view, png_options(exact))
	testing.expect_value(t, err2, codec.Error.None)
	testing.expect(t, string(again) == string(out))
	_, err3 := codec.encode(view, png_options(exact - 1))
	testing.expect_value(t, err3, codec.Error.Too_Large)

	dst := make([]u8, exact + 64)
	for limit in ([?]int{exact - 1, exact / 2, 1}) {
		for &b in dst {
			b = 0x5A
		}
		n, e := codec.encode_into(dst, view, png_options(limit))
		testing.expect_value(t, e, codec.Error.Too_Large)
		testing.expect_value(t, n, 0)
		for b in dst[limit:] {
			if b != 0x5A {
				testing.expectf(t, false, "wrote past the limit %d", limit)
				break
			}
		}
		// A short destination limits it too.
		n, e = codec.encode_into(dst[:limit], view, png_options())
		testing.expect_value(t, e, codec.Error.Too_Large)
		testing.expect_value(t, n, 0)
	}
	n, e := codec.encode_into(dst[:exact], view, png_options())
	testing.expect_value(t, e, codec.Error.None)
	testing.expect_value(t, n, exact)
	expect_no_live(t)
}
