#+build darwin
#+test
package image_codec_tests


import "core:image/png"
import "core:testing"
import codec "../../image_codec"

// Every test starts and ends with no live native object on its thread.
begin :: proc() {
	codec.hooks_reset()
}

expect_no_live :: proc(t: ^testing.T, loc := #caller_location) {
	live := codec.hooks_state().live
	testing.expectf(t, live == 0, "live objects: %d", live, loc = loc)
}

pixel :: proc(image: codec.Image, x, y: int) -> [4]u8 {
	at := y * image.stride + 4 * x
	return {image.data[at], image.data[at + 1], image.data[at + 2], image.data[at + 3]}
}

// The independent expectation of premultiplication.
premultiply :: proc(c, a: u8) -> u8 {
	return u8((u32(c) * u32(a) + 127) / 255)
}

straighten :: proc(p, a: u8) -> u8 {
	if a == 0 {
		return 0
	}
	return u8(min(255, (255 * u32(p) + u32(a) / 2) / u32(a)))
}

// Pixels as Odin's own PNG reader sees them, in RGBA order.
reference_png :: proc(t: ^testing.T, data: []u8, loc := #caller_location) -> (pixels: []u8, w, h: int) {
	img, err := png.load_from_bytes(data, {}, context.temp_allocator)
	if !testing.expectf(t, err == nil && img != nil, "core:image/png: %v", err, loc = loc) {
		return
	}
	testing.expect_value(t, img.depth, 8, loc = loc)
	testing.expect_value(t, img.channels, 4, loc = loc)
	return img.pixels[:], img.width, img.height
}
