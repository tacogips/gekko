#+build darwin
#+test
package region_blur_tests

// Readback tests. Every comparison goes through the independent oracle or a
// value computed by hand here.

import "core:log"
import "core:math"
import "core:testing"
import rb "../../region_blur"

@(test)
radius_zero_exact :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{48, 36}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)

	region := rb.Region{bounds = {5, 4, 31, 22}, clip = {0, 0, 48, 36}, opacity = 1}
	got := render(t, &rig, dst, {region})
	defer delete(got)
	if len(got) == 0 {return}
	bad := 0
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			inside := x >= 5 && x < 36 && y >= 4 && y < 26
			want := pixel_at(src if inside else dst, size, x, y)
			if pixel_at(got, size, x, y) != want {bad += 1}
		}
	}
	testing.expectf(t, bad == 0, "radius zero changed %d pixels from the exact bytes", bad)
	testing.expect_value(t, rig.blur.capacity, [2]int{}) // no scratch for radius 0
}

// 96 x 72 points, rendered at the given scale through rb.scaled.
oracle_scene :: proc(t: ^testing.T, scale: int) {
	rig: Rig
	size := [2]int{96 * scale, 72 * scale}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	for points in ([?]f64{0.5, 3, 6, 12, 40}) {
		region := rb.scaled(
			rb.Region {
				bounds = {10, 8, 70, 54},
				clip = {0, 0, 96, 72},
				corner_radius = 9,
				radius = points,
				tint = {0.9, 0.85, 0.8, 0.25},
				opacity = 0.9,
			},
			f64(scale),
		)
		got := render(t, &rig, dst, {region})
		worst := expect_oracle(t, "scene", src, dst, got, size, {region}, tolerances(region.radius))
		log.infof("scale %d radius %v px: worst %v", scale, region.radius, worst)
		delete(got)
	}
}

@(test)
oracle_1x :: proc(t: ^testing.T) {
	oracle_scene(t, 1)
}

@(test)
oracle_2x :: proc(t: ^testing.T) {
	oracle_scene(t, 2)
}

@(test)
oracle_factor_edges :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{96, 72}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	for radius in ([?]f64{8, 8.01, 16.1, 32.1, 64.1, 128.1, 256}) {
		region := whole(size, radius)
		got := render(t, &rig, dst, {region})
		worst := expect_oracle(t, "factor edge", src, dst, got, size, {region}, tolerances(radius))
		log.infof("radius %v: worst %v", radius, worst)
		delete(got)
	}
}

@(test)
edge_clamp :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{96, 48}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, half_pixel)
	dst := image(size, clear_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	region := rb.Region{bounds = {0, 0, 32, 48}, clip = {0, 0, 96, 48}, radius = 12, opacity = 1}
	got := render(t, &rig, dst, {region})
	defer delete(got)
	expect_oracle(t, "edge clamp", src, dst, got, size, {region}, tolerances(12))
	if len(got) > 0 {
		testing.expectf(t, pixel_at(got, size, 0, 24).x < 8, "left edge is bright: %v", pixel_at(got, size, 0, 24))
	}
}

@(test)
premultiplied_edges :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{64, 48}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, clear_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	for radius in ([?]f64{0, 4, 20}) {
		region := rb.Region {
			bounds = {6, 5, 50, 37},
			clip = {0, 0, 64, 48},
			corner_radius = 14,
			radius = radius,
			tint = {0.2, 0.6, 0.9, 0.5},
			opacity = 0.5,
		}
		got := render(t, &rig, dst, {region})
		defer delete(got)
		bad := 0
		for i := 0; i + 3 < len(got); i += 4 {
			a := int(got[i + 3])
			if int(got[i]) > a + 1 || int(got[i + 1]) > a + 1 || int(got[i + 2]) > a + 1 {bad += 1}
		}
		testing.expectf(t, bad == 0, "%d pixels have color above alpha at radius %v", bad, radius)
		expect_oracle(t, "premultiplied", src, dst, got, size, {region}, tolerances(radius))
	}
}

// Uniform source, so the blur is the identity. By hand, in BGRA levels:
//   tint RGBA (0.8, 0.4, 0.2, 0.5) premultiplied is B 25.5, G 51, R 102, A 127.5
//   C = tint + 0.5 * (20, 40, 60, 80) = (35.5, 71, 132, 167.5)
//   opacity 0.5 over D (200, 100, 50, 240) = (117.75, 85.5, 91, 203.75)
@(test)
tint_opacity :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{32, 24}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, uniform_pixel)
	dst := image(size, uniform_backdrop)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	for radius in ([?]f64{0, 5, 30}) {
		region := whole(size, radius)
		region.tint = {0.8, 0.4, 0.2, 0.5}
		region.opacity = 0.5
		got := render(t, &rig, dst, {region})
		defer delete(got)
		if len(got) == 0 {continue}
		want := [4]f64{117.75, 85.5, 91, 203.75}
		p := pixel_at(got, size, 16, 12)
		for c in 0 ..< 4 {
			testing.expectf(
				t,
				math.abs(f64(p[c]) - want[c]) <= 1,
				"tint radius %v channel %d: got %v want %v",
				radius,
				c,
				p,
				want,
			)
		}
	}
}
