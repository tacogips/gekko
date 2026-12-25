#+build darwin
#+test
package image_codec_tests

import "core:math"
import "core:testing"
import codec "../../image_codec"
import fx "fixtures"

@(private = "file")
decode_ok :: proc(t: ^testing.T, data: []u8, options: codec.Options = {}, loc := #caller_location) -> codec.Image {
	image, err := codec.decode(data, options, context.temp_allocator)
	testing.expect_value(t, err, codec.Error.None, loc = loc)
	return image
}

@(private = "file")
expect_error :: proc(t: ^testing.T, data: []u8, options: codec.Options, want: codec.Error, loc := #caller_location) {
	image, err := codec.decode(data, options, context.temp_allocator)
	testing.expectf(t, err == want, "got %v want %v", err, want, loc = loc)
	testing.expect(t, image.data == nil && image.width == 0, "a failed decode returned a result", loc = loc)
	codec.destroy(&image)
}

@(test)
truncated_is_not_success :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	data := fx.rgba_png(32, 24, fx.noise(32 * 24 * 4))
	for n in ([?]int{len(data) / 4, len(data) / 2, len(data) * 3 / 4, len(data) * 9 / 10, len(data) - 1}) {
		image, err := codec.decode(data[:n], {}, context.temp_allocator)
		testing.expectf(t, err == .Truncated && image.data == nil, "truncated png at %d of %d: %v", n, len(data), err)
		info, probe_err := codec.probe(data[:n])
		testing.expectf(t, probe_err == .Truncated && info == {}, "truncated png probe at %d: %v", n, probe_err)
	}
	testing.expectf(t, codec.hooks_state().acquired == 0, "truncated png reached ImageIO")
	image := decode_ok(t, data)
	testing.expect_value(t, image.width, 32)
	expect_no_live(t)
}

@(test)
limits_before_native :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	huge := fx.png_raw(100000, 100000, fx.noise(16), {ctype = 6})
	expect_error(t, huge, {}, .Too_Large)
	_, probe_err := codec.probe(huge)
	testing.expect_value(t, probe_err, codec.Error.Too_Large)
	// Within the axis ceiling but over the pixel ceiling.
	wide := fx.png_raw(16384, 8192, fx.noise(16), {ctype = 6})
	expect_error(t, wide, {}, .Too_Large)
	testing.expectf(t, codec.hooks_state().acquired == 0, "native before limit: %d objects", codec.hooks_state().acquired)

	data := fx.rgba_png(20, 10, fx.noise(20 * 10 * 4))
	exact := codec.Limits{encoded = len(data), axis = 20, pixels = 200, output = 800}
	decode_ok(t, data, {limits = exact})
	before := codec.hooks_state().acquired
	for bad in ([?]codec.Limits{{encoded = len(data) - 1}, {axis = 19}, {pixels = 199}}) {
		expect_error(t, data, {limits = bad}, .Too_Large)
	}
	testing.expectf(t, codec.hooks_state().acquired == before, "native before limit: input limits")
	expect_error(t, data, {limits = {output = 799}}, .Too_Large)
	expect_error(t, data, {limits = {encoded = -1}}, .Invalid_Argument)
	expect_error(t, data, {limits = {axis = codec.MAX_AXIS + 1}}, .Invalid_Argument)
	expect_no_live(t)
}

@(test)
invalid_options :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	data := fx.rgba_png(2, 2, fx.noise(16))
	for bad in ([?]codec.Options {
		{size = codec.Fit{0, 4}},
		{size = codec.Exact{4, 0}},
		{layout = {alpha = .Opaque}},
		{layout = {channels = codec.Channels(2)}},
		{animation = auto_cast u8(2)},
	}) {
		expect_error(t, data, bad, .Invalid_Argument)
	}
	// Probe ignores size and layout.
	_, err := codec.probe(data, {size = codec.Fit{0, 0}, layout = {alpha = .Opaque}})
	testing.expect_value(t, err, codec.Error.None)
	// Output axes are checked against the axis limit.
	expect_error(t, data, {size = codec.Exact{40000, 1}}, .Too_Large)
	expect_error(t, data, {size = codec.Exact{5, 1}, limits = {axis = 4}}, .Too_Large)
	expect_no_live(t)
}

@(test)
output_limit_before_decode :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	data := fx.rgba_png(20, 10, fx.noise(20 * 10 * 4))
	counting := Refusing{parent = context.temp_allocator}
	image, err := codec.decode(data, {limits = {output = 799}}, refusing_allocator(&counting))
	testing.expect_value(t, err, codec.Error.Too_Large)
	testing.expect(t, image.data == nil)
	testing.expect_value(t, counting.calls, 0)
	testing.expect_value(t, codec.hooks_state().reached[.Frame], 0)
	expect_no_live(t)
}

@(test)
pixels_match_reference :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	for size in ([?][2]int{{32, 24}, {37, 23}}) {
		data := fx.rgba_png(u32(size.x), u32(size.y), fx.noise(size.x * size.y * 4))
		want, w, h := reference_png(t, data)
		if len(want) == 0 {
			return
		}
		testing.expect_value(t, [2]int{w, h}, size)
		for channels in ([?]codec.Channels{.RGBA, .BGRA}) {
			image := decode_ok(t, data, {layout = {channels = channels}})
			testing.expect_value(t, image.stride, 4 * size.x)
			testing.expect_value(t, len(image.data), 4 * size.x * size.y)
			testing.expect_value(t, image.layout.channels, channels)
			bad := 0
			for i := 0; i < len(want) && len(image.data) == len(want); i += 4 {
				a := want[i + 3]
				e := [4]u8{premultiply(want[i], a), premultiply(want[i + 1], a), premultiply(want[i + 2], a), a}
				if channels == .BGRA {
					e[0], e[2] = e[2], e[0]
				}
				if ([4]u8{image.data[i], image.data[i + 1], image.data[i + 2], image.data[i + 3]}) != e {
					bad += 1
				}
			}
			testing.expectf(t, bad == 0, "%v %v: %d pixels differ", size, channels, bad)
		}
	}
	expect_no_live(t)
}

@(test)
straight_all_alpha :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := make([]u8, 256 * 256 * 4)
	for a in 0 ..< 256 {
		for v in 0 ..< 256 {
			i := (a * 256 + v) * 4
			pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] = u8(v), u8(v), u8(v), u8(a)
		}
	}
	data := fx.rgba_png(256, 256, pixels)
	for alpha in ([?]codec.Alpha{.Premultiplied, .Straight}) {
		image := decode_ok(t, data, {layout = {alpha = alpha}})
		if len(image.data) != len(pixels) {
			return
		}
		bad := 0
		for a in 0 ..< 256 {
			for v in 0 ..< 256 {
				p := premultiply(u8(v), u8(a))
				c := alpha == .Straight ? straighten(p, u8(a)) : p
				if pixel(image, v, a) != ([4]u8{c, c, c, u8(a)}) {
					bad += 1
				}
			}
		}
		testing.expectf(t, bad == 0, "%v: %d pixels differ", alpha, bad)
	}
	expect_no_live(t)
}

@(test)
colour_conversion :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	rgb := [?]u8{128, 64, 200, 10, 20, 30}
	// gAMA 1.0: linear samples, converted by the sRGB transfer function.
	linear := decode_ok(t, fx.png(2, 1, rgb[:], {ctype = 2, gamma = 100000}))
	same := decode_ok(t, fx.png(2, 1, rgb[:], {ctype = 2, srgb = true}))
	if linear.data == nil || same.data == nil {
		return
	}
	want := [2][4]u8{{188, 137, 229, 255}, {56, 79, 96, 255}}
	for x in 0 ..< 2 {
		testing.expectf(t, pixel(linear, x, 0) == want[x], "colour: linear pixel %d is %v want %v", x, pixel(linear, x, 0), want[x])
		e := [4]u8{rgb[3 * x], rgb[3 * x + 1], rgb[3 * x + 2], 255}
		testing.expectf(t, pixel(same, x, 0) == e, "colour: sRGB pixel %d is %v want %v", x, pixel(same, x, 0), e)
	}
	expect_no_live(t)
}

@(test)
gray_and_16_bit :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	gray := [?]u8{0, 64, 128, 255}
	image := decode_ok(t, fx.png(4, 1, gray[:], {ctype = 0}))
	for v, x in gray {
		testing.expect_value(t, pixel(image, x, 0), [4]u8{v, v, v, 255})
	}
	wide := [?]u8{0xFF, 0xFF, 0x80, 0x00, 0x00, 0x00, 0x80, 0x00}
	deep := decode_ok(t, fx.png(1, 1, wide[:], {ctype = 6, depth = 16}))
	testing.expect_value(t, pixel(deep, 0, 0), [4]u8{128, 64, 0, 128})
	expect_no_live(t)
}

// ABC over DEF, one distinct red value per letter.
@(private = "file")
LETTERS := "ABCDEF"

@(private = "file")
letters_tiff :: proc(orientation: u32) -> []u8 {
	rgb: [18]u8
	for i in 0 ..< 6 {
		rgb[3 * i] = u8(40 * i + 20)
	}
	return fx.tiff(3, 2, rgb[:], orientation)
}

@(private = "file")
letters_of :: proc(image: codec.Image) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	for y in 0 ..< int(image.height) {
		if y > 0 {
			append(&out, '/')
		}
		for x in 0 ..< int(image.width) {
			i := (int(pixel(image, x, y)[0]) - 20) / 40
			append(&out, i >= 0 && i < 6 ? LETTERS[i] : '?')
		}
	}
	return string(out[:])
}

@(test)
orientation_table :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	want := [8]string{"ABC/DEF", "CBA/FED", "FED/CBA", "DEF/ABC", "AD/BE/CF", "DA/EB/FC", "FC/EB/DA", "CF/BE/AD"}
	for expected, i in want {
		o := i + 1
		data := letters_tiff(u32(o))
		image := decode_ok(t, data)
		got := letters_of(image)
		testing.expectf(t, got == expected, "orientation %d: got %s want %s", o, got, expected)
		testing.expect_value(t, image.info.orientation, u8(o))
		testing.expect_value(t, image.info.displayed, [2]u32{image.width, image.height})
		testing.expect_value(t, [2]u32{image.info.width, image.info.height}, [2]u32{3, 2})

		raw := decode_ok(t, data, {orientation = .Ignore})
		testing.expectf(t, letters_of(raw) == "ABC/DEF", "orientation %d ignored: %s", o, letters_of(raw))
		testing.expect_value(t, raw.info.displayed, [2]u32{3, 2})
		info, err := codec.probe(data)
		testing.expect_value(t, err, codec.Error.None)
		testing.expect_value(t, info, image.info)
	}
	// Absent means 1.
	image := decode_ok(t, letters_tiff(0))
	testing.expect_value(t, image.info.orientation, 1)
	testing.expect_value(t, letters_of(image), "ABC/DEF")
	expect_no_live(t)
}

@(test)
orientation_given :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	want := [8]string{"ABC/DEF", "CBA/FED", "FED/CBA", "DEF/ABC", "AD/BE/CF", "DA/EB/FC", "FC/EB/DA", "CF/BE/AD"}
	for tag in ([2]u32{0, 6}) {
		data := letters_tiff(tag)
		for expected, i in want {
			options := codec.Options{orientation = .Given, given_orientation = u8(i + 1)}
			image := decode_ok(t, data, options)
			got := letters_of(image)
			testing.expectf(t, got == expected, "tag %d given %d: got %s want %s", tag, i + 1, got, expected)
			testing.expect_value(t, image.info.orientation, u8(tag == 0 ? 1 : 6))
			testing.expect_value(t, image.info.orientation_present, tag != 0)
			testing.expect_value(t, image.info.displayed, [2]u32{image.width, image.height})
			info, err := codec.probe(data, options)
			testing.expect_value(t, err, codec.Error.None)
			testing.expect_value(t, info, image.info)
		}
	}
	expect_no_live(t)
}

@(test)
orientation_given_refused :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	data := letters_tiff(6)
	for bad in ([?]codec.Options {
		{orientation = .Given},
		{orientation = .Given, given_orientation = 9},
		{given_orientation = 3},
		{orientation = .Ignore, given_orientation = 3},
	}) {
		expect_error(t, data, bad, .Invalid_Argument)
		info, err := codec.probe(data, bad)
		testing.expect(t, err == .Invalid_Argument && info == {})
	}
	testing.expectf(t, codec.hooks_state().acquired == 0, "native before the options check: %d objects", codec.hooks_state().acquired)
	expect_no_live(t)
}

@(test)
orientation_jpeg :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	image := decode_ok(t, fx.oriented_jpeg(fx.two_jpg[:], 6))
	if !testing.expect_value(t, [2]u32{image.width, image.height}, [2]u32{8, 16}) {
		return
	}
	near :: proc(got: [4]u8, want: [3]int) -> bool {
		for c in 0 ..< 3 {
			if abs(int(got[c]) - want[c]) > 3 {
				return false
			}
		}
		return got[3] == 255
	}
	bad := 0
	for y in 0 ..< 16 {
		for x in 0 ..< 8 {
			want := y < 8 ? [3]int{200, 100, 50} : [3]int{20, 41, 220}
			if !near(pixel(image, x, y), want) {
				bad += 1
			}
		}
	}
	testing.expectf(t, bad == 0, "%d pixels differ, top %v bottom %v", bad, pixel(image, 0, 0), pixel(image, 0, 15))
	expect_no_live(t)
}

@(private = "file")
RAMP_W :: 640
@(private = "file")
RAMP_H :: 480

@(private = "file")
ramp_value :: proc(x, y, c: int) -> f64 {
	switch c {
	case 0:
		return f64(x * 255 / 639)
	case 1:
		return f64(y * 255 / 479)
	}
	return f64((x + y) * 255 / 1118)
}

// Exact area mean of the stored ramp over target pixel (x, y) of a tw x th grid.
@(private = "file")
area_mean :: proc(x, y, tw, th, c: int) -> f64 {
	x0, x1 := f64(x) * RAMP_W / f64(tw), f64(x + 1) * RAMP_W / f64(tw)
	y0, y1 := f64(y) * RAMP_H / f64(th), f64(y + 1) * RAMP_H / f64(th)
	sum: f64
	for py in int(y0) ..< RAMP_H {
		hy := min(y1, f64(py + 1)) - max(y0, f64(py))
		if hy <= 0 {
			break
		}
		for px in int(x0) ..< RAMP_W {
			hx := min(x1, f64(px + 1)) - max(x0, f64(px))
			if hx <= 0 {
				break
			}
			sum += hx * hy * ramp_value(px, py, c)
		}
	}
	return sum / ((x1 - x0) * (y1 - y0))
}

// Where stored target pixel (x, y) of a w x h grid is displayed.
@(private = "file")
displayed_at :: proc(o, x, y, w, h: int) -> (int, int) {
	switch o {
	case 2:
		return w - 1 - x, y
	case 3:
		return w - 1 - x, h - 1 - y
	case 4:
		return x, h - 1 - y
	case 5:
		return y, x
	case 6:
		return h - 1 - y, x
	case 7:
		return h - 1 - y, w - 1 - x
	case 8:
		return y, w - 1 - x
	}
	return x, y
}

@(test)
reduced_decode :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	rgb := make([]u8, RAMP_W * RAMP_H * 3)
	for y in 0 ..< RAMP_H {
		for x in 0 ..< RAMP_W {
			for c in 0 ..< 3 {
				rgb[(y * RAMP_W + x) * 3 + c] = u8(ramp_value(x, y, c))
			}
		}
	}
	for exact in ([?]codec.Exact{{100, 75}, {75, 100}}) {
		for o in 1 ..= 8 {
			tw, th := int(exact.width), int(exact.height)
			if o >= 5 {
				tw, th = th, tw
			}
			image := decode_ok(t, fx.tiff(RAMP_W, RAMP_H, rgb, u32(o)), {size = exact})
			if !testing.expect_value(t, [2]u32{image.width, image.height}, [2]u32{exact.width, exact.height}) {
				return
			}
			// The table in the design: a 100x75 stored target needs edge 100, a 75x100 one 134.
			edge: u32 = tw == 100 ? 100 : 134
			frame: [2]u32 = tw == 100 ? {100, 75} : {134, 100}
			state := codec.hooks_state()
			testing.expectf(t, state.last_edge == edge, "exact %v o %d: edge %d want %d", exact, o, state.last_edge, edge)
			testing.expectf(t, state.last_frame == frame, "exact %v o %d: frame %v want %v", exact, o, state.last_frame, frame)
			worst: f64
			for y in 0 ..< th {
				for x in 0 ..< tw {
					dx, dy := displayed_at(o, x, y, tw, th)
					got := pixel(image, dx, dy)
					for c in 0 ..< 3 {
						worst = max(worst, math.abs(area_mean(x, y, tw, th, c) - f64(got[c])))
					}
				}
			}
			testing.expectf(t, worst <= 3, "exact %v orientation %d: %.2f from the area mean", exact, o, worst)
		}
	}
	expect_no_live(t)
}

@(test)
edge_requests :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	Case :: struct {
		w, h: u32,
		size: codec.Exact,
		edge: u32,
		full: bool,
	}
	for c in ([?]Case{{4000, 3000, {32, 24}, 32, false}, {400, 100, {100, 100}, 400, true}, {12, 16, {120, 160}, 16, true}}) {
		data := fx.tiff(c.w, c.h, make([]u8, int(c.w) * int(c.h) * 3), 0)
		image := decode_ok(t, data, {size = c.size})
		state := codec.hooks_state()
		testing.expect_value(t, [2]u32{image.width, image.height}, [2]u32{c.size.width, c.size.height})
		testing.expect_value(t, state.last_edge, c.edge)
		if c.full {
			testing.expect_value(t, state.last_frame, [2]u32{c.w, c.h})
		} else {
			testing.expect_value(t, state.last_frame, [2]u32{c.size.width, c.size.height})
		}
	}
	testing.expect_value(t, codec.hooks_state().reached[.Edge_Number], 1)
	expect_no_live(t)
}

@(test)
fit_sizes :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	Case :: struct {
		w, h: u32,
		box:  codec.Fit,
		want: [2]u32,
	}
	for c in ([?]Case{{4000, 3000, {1120, 1120}, {1120, 840}}, {3, 7, {2, 2}, {1, 2}}, {5, 3, {1120, 1120}, {5, 3}}}) {
		data := fx.tiff(c.w, c.h, make([]u8, int(c.w) * int(c.h) * 3), 0)
		image := decode_ok(t, data, {size = c.box})
		testing.expect_value(t, [2]u32{image.width, image.height}, c.want)
	}
	expect_no_live(t)
}

@(private = "file")
still_pixel :: proc(x, y: int) -> [4]u8 {
	return {u8(50 * x + 5), u8(90 * y + 7), u8(20 * x * y + 9), 255}
}

@(test)
first_frame :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	gif := decode_ok(t, fx.two_frame_gif[:])
	testing.expect_value(t, gif.info.frames, 2)
	testing.expect_value(t, pixel(gif, 0, 0), [4]u8{255, 255, 255, 255})
	for data, i in ([?][]u8{fx.still_webp[:], fx.anim_webp[:]}) {
		image := decode_ok(t, data)
		testing.expect_value(t, image.info.format, codec.Format.WebP)
		testing.expect_value(t, image.info.frames, i + 1)
		if !testing.expect_value(t, [2]u32{image.width, image.height}, [2]u32{5, 3}) {
			return
		}
		for y in 0 ..< 3 {
			for x in 0 ..< 5 {
				testing.expectf(t, pixel(image, x, y) == still_pixel(x, y), "webp %d at %d,%d: %v", i, x, y, pixel(image, x, y))
			}
		}
	}
	for data in ([?][]u8{fx.two_frame_gif[:], fx.anim_webp[:]}) {
		expect_error(t, data, {animation = .Reject}, .Unsupported)
		_, err := codec.probe(data, {animation = .Reject})
		testing.expect_value(t, err, codec.Error.Unsupported)
	}
	decode_ok(t, fx.still_webp[:], {animation = .Reject})
	expect_no_live(t)
}

@(test)
trailing_bytes :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	for f in fx.all_files() {
		if f.name == "tiff" {
			continue // TIFF has no end marker
		}
		padded := make([]u8, len(f.data) + 64)
		copy(padded, f.data)
		copy(padded[len(f.data):], fx.noise(64))
		plain := decode_ok(t, f.data)
		extra := decode_ok(t, padded)
		testing.expectf(t, string(plain.data) == string(extra.data) && len(plain.data) > 0, "%s: trailing bytes changed pixels", f.name)
		expect_error(t, padded, {trailing = .Reject}, .Malformed)
		decode_ok(t, f.data, {trailing = .Reject})
	}
	expect_no_live(t)
}

@(test)
stream_check :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(32 * 24 * 4)
	short := fx.png_raw(32, 24, fx.scanlines(pixels, 128, 1), {ctype = 6})
	decode_ok(t, short)
	expect_error(t, short, {verify = .Stream}, .Malformed)

	split := fx.png(32, 24, pixels, {ctype = 6, split = true})
	whole := decode_ok(t, fx.rgba_png(32, 24, pixels))
	got := decode_ok(t, split, {verify = .Stream})
	testing.expect(t, string(got.data) == string(whole.data))

	// Adam7 of 8x8 RGBA: seven passes of 1x1, 1x1, 2x1, 2x2, 4x2, 4x4, 8x4.
	passes := [7][2]int{{1, 1}, {1, 1}, {2, 1}, {2, 2}, {4, 2}, {4, 4}, {8, 4}}
	raw := make([dynamic]u8)
	for p in passes {
		for _ in 0 ..< p.y {
			append(&raw, 0)
			for _ in 0 ..< p.x {
				append(&raw, 10, 20, 30, 255)
			}
		}
	}
	adam := decode_ok(t, fx.png_raw(8, 8, raw[:], {ctype = 6, interlace = 1}), {verify = .Stream})
	testing.expect_value(t, pixel(adam, 7, 7), [4]u8{10, 20, 30, 255})
	expect_no_live(t)
}

@(test)
format_filter :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	seen: codec.Formats
	for f in fx.all_files() {
		info, err := codec.probe(f.data)
		testing.expect_value(t, err, codec.Error.None)
		seen += {info.format}
		others := codec.Formats{.PNG, .JPEG, .WebP, .GIF, .TIFF} - {info.format}
		before := codec.hooks_state().acquired
		expect_error(t, f.data, {formats = others}, .Unsupported)
		testing.expect_value(t, codec.hooks_state().acquired, before)
		decode_ok(t, f.data, {formats = {info.format}})
	}
	testing.expect_value(t, seen, codec.Formats{.PNG, .JPEG, .WebP, .GIF, .TIFF})
	expect_no_live(t)
}

@(test)
copy_blend :: proc(t: ^testing.T) {
	begin()
	context.allocator = context.temp_allocator
	pixels := fx.noise(16 * 8 * 4)
	for i := 3; i < len(pixels); i += 4 {
		pixels[i] = 128
	}
	data := fx.rgba_png(16, 8, pixels)
	codec.hooks_prefill(0xAA)
	image := decode_ok(t, data)
	codec.hooks_prefill(0)
	if image.data == nil {
		return
	}
	bad := 0
	for i := 0; i < len(pixels); i += 4 {
		e := [4]u8{premultiply(pixels[i], 128), premultiply(pixels[i + 1], 128), premultiply(pixels[i + 2], 128), 128}
		if ([4]u8{image.data[i], image.data[i + 1], image.data[i + 2], image.data[i + 3]}) != e {
			bad += 1
		}
	}
	testing.expectf(t, bad == 0, "copy blend: %d pixels mixed with the old contents", bad)
	expect_no_live(t)
}

@(test)
destroy_is_harmless :: proc(t: ^testing.T) {
	begin()
	codec.destroy(nil)
	image: codec.Image
	codec.destroy(&image)
	data := fx.rgba_png(1, 1, []u8{1, 2, 3, 4}, context.temp_allocator)
	decoded, err := codec.decode(data)
	testing.expect_value(t, err, codec.Error.None)
	codec.destroy(&decoded)
	codec.destroy(&decoded)
	testing.expect(t, decoded.data == nil)
	expect_no_live(t)
}
