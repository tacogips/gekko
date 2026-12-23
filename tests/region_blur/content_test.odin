#+build darwin
#+test
package region_blur_tests

// Fixture content. It has at most two step edges per axis plus a 1 px
// checkerboard, the class for which the tolerance table holds.

// Premultiplied BGRA: a translucent left field, a 1 px checkerboard, an opaque
// right field, and a second translucent band below.
scene_pixel :: proc(x, y: int, size: [2]int) -> [4]u8 {
	if y >= size.y * 5 / 9 {
		return {30, 120, 60, 160}
	}
	if x < size.x / 3 {
		return {90, 20, 10, 110}
	}
	if x < size.x * 2 / 3 {
		return {200, 200, 200, 220} if (x + y) % 2 == 0 else {0, 0, 40, 40}
	}
	return {20, 60, 240, 255}
}

// A destination different from every source color.
backdrop_pixel :: proc(x, y: int, size: [2]int) -> [4]u8 {
	if (x / 8 + y / 8) % 2 == 0 {
		return {10, 180, 90, 200}
	}
	return {100, 30, 130, 180}
}

clear_pixel :: proc(x, y: int, size: [2]int) -> [4]u8 {
	return {}
}

half_pixel :: proc(x, y: int, size: [2]int) -> [4]u8 {
	return {0, 0, 0, 255} if x < size.x / 2 else {255, 255, 255, 255}
}

uniform_pixel :: proc(x, y: int, size: [2]int) -> [4]u8 {
	return {20, 40, 60, 80}
}

uniform_backdrop :: proc(x, y: int, size: [2]int) -> [4]u8 {
	return {200, 100, 50, 240}
}

pixel_at :: proc(bytes: []u8, size: [2]int, x, y: int) -> [4]u8 {
	i := (y * size.x + x) * 4
	return {bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]}
}
