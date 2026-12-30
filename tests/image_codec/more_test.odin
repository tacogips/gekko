#+build darwin
#+test
package image_codec_tests

import "core:testing"
import codec "../../image_codec"
import fx "fixtures"

@(private = "file")
near_pixel :: proc(t: ^testing.T, actual, expected: [4]u8, tolerance: int, loc := #caller_location) {
	for i in 0..<4 {
		testing.expectf(t, abs(int(actual[i])-int(expected[i])) <= tolerance,
			"pixel %v expected %v within %d", actual, expected, tolerance, loc = loc)
	}
}

@(test)
bmp_pixels :: proc(t: ^testing.T) {
	begin()
	defer expect_no_live(t)
	for depth in ([?]u16{1,4,8,16,24,32}) {
		for height in ([?]i32{1,2,-2}) {
			data := fx.bmp(depth, height, allocator = context.temp_allocator)
			if !testing.expect(t, data != nil) {return}
			image, err := codec.decode(data, {formats = {.BMP}})
			defer codec.destroy(&image)
			if !testing.expectf(t, err == .None, "BMP %d-bit height %d: %v", depth, height, err) {continue}
			if !testing.expect_value(t, [2]u32{image.width,image.height}, [2]u32{2,u32(abs(height))}) {continue}
			tolerance := 8 if depth == 16 else 0
			near_pixel(t, pixel(image, 0, 0), {255,0,0,255}, tolerance)
			near_pixel(t, pixel(image, 1, 0), {0,0,255,255}, tolerance)
			if abs(height) == 2 {
				near_pixel(t, pixel(image, 0, 1), {0,0,255,255}, tolerance)
				near_pixel(t, pixel(image, 1, 1), {255,0,0,255}, tolerance)
			}
		}
	}
	alpha := fx.bmp(32, 1, 124, true, context.temp_allocator)
	if !testing.expect(t, alpha != nil) {return}
	image, err := codec.decode(alpha, {formats = {.BMP}})
	defer codec.destroy(&image)
	if testing.expect_value(t, err, codec.Error.None) {
		near_pixel(t, pixel(image, 0, 0), {128,0,0,128}, 1)
	}
}

@(test)
avif_pixels :: proc(t: ^testing.T) {
	begin()
	defer expect_no_live(t)
	files := fx.more_files()
	for file, i in files {
		image, err := codec.decode(file.data, {formats = {.AVIF}})
		defer codec.destroy(&image)
		if !testing.expectf(t, err == .None, "%s decode: %v", file.name, err) {continue}
		a := u8(128 if i == 1 else 255)
		w, h := int(image.width), int(image.height)
		red := pixel(image, w/4, h/4)
		near_pixel(t, red, {a,0,0,a}, 6)
		testing.expect(t, abs(int(red[3])-int(a)) <= 2, "AVIF alpha must agree within two levels")
		for q in ([?][2]int{{3,1},{1,3},{3,3}}) {
			near_pixel(t, pixel(image, q.x*w/4, q.y*h/4), {0,0,a,a}, 6)
		}
	}
	src := files[0].data
	data, alloc_err := make([]u8, len(src), context.temp_allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	copy(data, src)
	irot := fx.field_at(data, "irot")
	if !testing.expect(t, irot >= 0) {return}
	turns := [?]struct{value, orientation: u8, red: [2]int} {
		{1, 8, {1,3}}, {2, 3, {3,3}}, {3, 6, {3,1}},
	}
	for turn in turns {
		data[irot+4] = turn.value
		for size in ([?]codec.Size{nil, codec.Fit{60,30}}) {
			image, err := codec.decode(data, {formats = {.AVIF}, size = size})
			defer codec.destroy(&image)
			if !testing.expectf(t, err == .None, "AVIF angle %d, size %v: %v", turn.value, size, err) {continue}
			testing.expect_value(t, image.info.orientation, turn.orientation)
			w,h := int(image.width), int(image.height)
			for q in ([?][2]int{{1,1},{3,1},{1,3},{3,3}}) {
				want := [4]u8{255,0,0,255} if q == turn.red else [4]u8{0,0,255,255}
				near_pixel(t, pixel(image, (3*q.x-1)*w/10, (3*q.y-1)*h/10), want, 6)
			}
		}
	}
}

@(test)
avif_damage :: proc(t: ^testing.T) {
	begin()
	src := fx.more_files()[0].data
	data, alloc_err := make([]u8, len(src), context.temp_allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	options := codec.Options{formats = {.AVIF}}
	seed := u32(0xb81c07a3)
	for _ in 0..<400 {
		copy(data, src)
		seed = seed * 1664525 + 1013904223
		at := int(seed % u32(len(data)))
		data[at] ~= u8(1) << ((seed >> 17) & 7)
		image, err := codec.decode(data, options)
		if err == .None {
			for k := 0; k < len(image.data); k += 4 {
				if !testing.expect(t, string(image.data[k:k+4]) != "\xff\xff\xff\x00", "AVIF must reject unwritten pixels") {
					break
				}
			}
		} else {
			testing.expect(t, image.data == nil)
		}
		codec.destroy(&image)
		expect_no_live(t)
	}
	copy(data, src)
	mdat, iloc := fx.field_at(data, "mdat"), fx.field_at(data, "iloc")
	if !testing.expect(t, mdat >= 0 && iloc >= 0) {return}
	// Keep the temporal delimiter and sequence header, but cut the frame payload.
	end := mdat+4+20
	fx.put_be(data, mdat-4, u32(end-(mdat-4)), 4)
	fx.put_be(data, iloc+22, u32(end-(mdat+4)), 4)
	image, err := codec.decode(data[:end], options)
	defer codec.destroy(&image)
	testing.expect(t, err == .Malformed && image.data == nil, "AVIF must reject unwritten pixels in a framed payload cut")
	expect_no_live(t)
}

@(test)
formats_opt_in :: proc(t: ^testing.T) {
	begin()
	bmp := fx.bmp(24, 2, allocator = context.temp_allocator)
	if !testing.expect(t, bmp != nil) {return}
	avif := fx.more_files()[0].data
	for data in ([?][]u8{bmp,avif}) {
		image, err := codec.decode(data)
		defer codec.destroy(&image)
		testing.expect_value(t, err, codec.Error.Unsupported)
		image, err = codec.decode(data, {formats = codec.KNOWN_FORMATS, limits = {axis = 1}})
		testing.expect_value(t, err, codec.Error.Too_Large)
	}
	// A tiny clean aperture passes the displayed pixel budget, but the sequence
	// still declares 66 x 34 coded pixels. This must also fail before ImageIO.
	crop, alloc_err := make([]u8, len(avif), context.temp_allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	copy(crop, avif)
	clap := fx.field_at(crop, "clap")
	if !testing.expect(t, clap >= 0) {return}
	fx.put_be(crop, clap+4, 1, 4)
	fx.put_be(crop, clap+12, 1, 4)
	image, err := codec.decode(crop, {formats = {.AVIF}, limits = {pixels = 1}})
	defer codec.destroy(&image)
	testing.expect_value(t, err, codec.Error.Too_Large)
	testing.expect_value(t, codec.hooks_state().acquired, 0)
	expect_no_live(t)
}
