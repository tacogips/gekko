#+build darwin
#+test
package region_blur_tests

// Draw order, region shapes and validation.

import "core:math"
import "core:testing"
import gpu "../../gpu"
import "../../gputest"
import rb "../../region_blur"
import NS "core:sys/darwin/Foundation"

@(test)
draw_order :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{64, 48}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)

	region := rb.Region{bounds = {8, 8, 40, 30}, clip = {0, 0, 64, 48}, radius = 3, opacity = 1}
	blurred := render(t, &rig, dst, {region})
	defer delete(blurred)

	// Base, blur, then later content on the same command.
	NS.scoped_autoreleasepool()
	f: Frame
	if !frame_begin(t, &rig, &f, size, dst) {return}
	cmd := gputest.handle(&f.cmd)
	pass := frame_pass(t, &f)
	load, store := pass->colorAttachments()->object(0)->loadAction(), pass->colorAttachments()->object(0)->storeAction()
	ticket, err := rb.draw(&rig.blur, rig.source, cmd, pass, size, {region})
	testing.expect_value(t, err, rb.Error.None)
	testing.expect_value(t, pass->colorAttachments()->object(0)->loadAction(), load)
	testing.expect_value(t, pass->colorAttachments()->object(0)->storeAction(), store)
	enc := gpu.begin_preserving(cmd, pass, gpu.color_target(pass))
	if testing.expect(t, enc != nil) {
		quad := [1]gpu.Quad{{bounds = {20, 16, 12, 10}, clip = {0, 0, 64, 48}, rgba = {0, 1, 0, 1}}}
		gpu.emit_quads(gputest.renderer(&rig.fixture), enc, {64, 48}, size, quad[:], nil)
		gpu.end_overlay(enc)
	}
	got := frame_finish(t, &f)
	defer delete(got)
	testing.expect_value(t, rb.retire(&rig.blur, ticket), rb.Error.None)
	if len(got) == 0 || len(blurred) == 0 {return}
	bad := 0
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			inside := x >= 20 && x < 32 && y >= 16 && y < 26
			want := [4]u8{0, 255, 0, 255} if inside else pixel_at(blurred, size, x, y)
			if pixel_at(got, size, x, y) != want {bad += 1}
		}
	}
	testing.expectf(t, bad == 0, "later content: %d pixels differ", bad)

	// Overlapping regions follow slice order.
	red := rb.Region{bounds = {4, 4, 30, 30}, clip = {0, 0, 64, 48}, tint = {1, 0, 0, 1}, opacity = 1}
	blue := rb.Region{bounds = {20, 4, 30, 30}, clip = {0, 0, 64, 48}, tint = {0, 0, 1, 1}, opacity = 1}
	first := render(t, &rig, dst, {red, blue})
	second := render(t, &rig, dst, {blue, red})
	defer delete(first)
	defer delete(second)
	if len(first) == 0 || len(second) == 0 {return}
	testing.expect_value(t, pixel_at(first, size, 26, 16), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, pixel_at(second, size, 26, 16), [4]u8{0, 0, 255, 255})
}

@(test)
region_shapes :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{48, 40}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	full := gpu.Rect{0, 0, 48, 40}

	invisible := [?]gpu.Rect {
		{10, 10, 0, 0},
		{-20, 5, 20, 10},
		{48, 5, 20, 10},
		{5, -20, 10, 20},
		{5, 40, 10, 20},
	}
	for bounds in invisible {
		NS.scoped_autoreleasepool()
		f: Frame
		if !frame_begin(t, &rig, &f, size, dst) {return}
		ticket, err := rb.draw(
			&rig.blur,
			rig.source,
			gputest.handle(&f.cmd),
			frame_pass(t, &f),
			size,
			{{bounds = bounds, clip = full, radius = 4, opacity = 1}},
		)
		testing.expect_value(t, err, rb.Error.None)
		testing.expect_value(t, ticket, rb.Ticket{})
		got := frame_finish(t, &f)
		for b, i in got {
			if b != dst[i] {
				testing.expectf(t, false, "invisible %v changed byte %d", bounds, i)
				break
			}
		}
		delete(got)
	}

	// Sizes near zero (edges on 1/16 pixel so the sampled oracle is exact),
	// straddling each side, a huge extent, a small clip and an oversized corner.
	visible := [?]rb.Region {
		{bounds = {10.25, 10.25, 0.375, 0.4375}, clip = full},
		{bounds = {10, 10, 1, 1}, clip = full},
		{bounds = {-8, 12, 20, 14}, clip = full},
		{bounds = {40, 12, 20, 14}, clip = full},
		{bounds = {12, -8, 20, 20}, clip = full},
		{bounds = {12, 30, 20, 20}, clip = full},
		{bounds = {-1e30, -1e30, 2e30, 2e30}, clip = full},
		{bounds = {0, 0, 1e30, 1e30}, clip = {3, 3, 20, 20}},
		{bounds = {6, 6, 36, 28}, clip = {14.5, 10, 17.25, 15}},
		{bounds = {8, 8, 28, 20}, clip = full, corner_radius = 500},
	}
	for shape in visible {
		for radius in ([?]f64{4, 20}) {
			region := shape
			region.radius = radius
			region.opacity = 1
			got := render(t, &rig, dst, {region})
			// The oracle samples a finite stand-in for huge bounds.
			finite := region
			if finite.bounds.width > 1e6 {
				finite.bounds = {max(finite.bounds.x, -1000), max(finite.bounds.y, -1000), 3000, 3000}
			}
			expect_oracle(t, "shape", src, dst, got, size, {finite}, tolerances(radius))
			delete(got)
		}
	}
}

@(test)
rejects_bad_input :: proc(t: ^testing.T) {
	rig: Rig
	size := [2]int{32, 24}
	if !rig_init(t, &rig, size) {return}
	defer rig_destroy(t, &rig)
	src := image(size, scene_pixel)
	dst := image(size, backdrop_pixel)
	defer delete(src)
	defer delete(dst)
	rig_fill_source(t, &rig, src)
	when rb.REGION_BLUR_TEST_HOOKS {
		rb.hooks_reset()
	}
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	good := rb.Region{bounds = {2, 2, 20, 16}, clip = {0, 0, 32, 24}, radius = 4, opacity = 1}
	bad := make([dynamic]rb.Region)
	defer delete(bad)
	mutate :: proc(list: ^[dynamic]rb.Region, base: rb.Region, field: proc(r: ^rb.Region, v: f64), values: ..f64) {
		for v in values {
			r := base
			field(&r, v)
			append(list, r)
		}
	}
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.bounds.x = v}, nan, inf, -inf)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.bounds.y = v}, nan, inf)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.bounds.width = v}, nan, inf, -1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.bounds.height = v}, nan, -1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.clip.x = v}, nan, inf)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.clip.width = v}, nan, -1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.clip.height = v}, nan, -1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.corner_radius = v}, nan, inf, -1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.radius = v}, nan, inf, -0.5, 256.5)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.opacity = f32(v)}, nan, -0.1, 1.1)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.tint.r = f32(v)}, nan, 2)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.tint.a = f32(v)}, nan, -1)
	// Invalid even when the region would draw nothing.
	mutate(&bad, {bounds = {100, 100, 0, 0}, opacity = 0}, proc(r: ^rb.Region, v: f64) {r.radius = v}, nan)
	// A finite far edge is required, and the limited corner has a ceiling.
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {r.bounds = {v, 0, v, 1}}, 1.5e308)
	mutate(&bad, good, proc(r: ^rb.Region, v: f64) {
			r.bounds = {0, 0, v, v}
			r.corner_radius = v
		}, 1e6)

	NS.scoped_autoreleasepool()
	f: Frame
	if !frame_begin(t, &rig, &f, size, dst) {return}
	cmd := gputest.handle(&f.cmd)
	pass := frame_pass(t, &f)
	for region, i in bad {
		ticket, err := rb.draw(&rig.blur, rig.source, cmd, pass, size, {good, region})
		testing.expectf(t, err == .Invalid_Argument && ticket == {}, "bad region %d gave %v", i, err)
	}
	many: [rb.MAX_REGIONS + 1]rb.Region
	for &r in many {r = good}
	_, err := rb.draw(&rig.blur, rig.source, cmd, pass, size, many[:])
	testing.expect_value(t, err, rb.Error.Invalid_Argument)
	_, err = rb.draw(nil, rig.source, cmd, pass, size, {good})
	testing.expect_value(t, err, rb.Error.Invalid_Argument)
	_, err = rb.draw(&rig.blur, rig.source, nil, pass, size, {good})
	testing.expect_value(t, err, rb.Error.Invalid_Argument)
	_, err = rb.draw(&rig.blur, rig.source, cmd, nil, size, {good})
	testing.expect_value(t, err, rb.Error.Invalid_Argument)
	_, err = rb.draw(&rig.blur, {}, cmd, pass, size, {good})
	testing.expect_value(t, err, rb.Error.Invalid_Argument)
	_, err = rb.draw(&rig.blur, rig.source, cmd, pass, {31, 24}, {good})
	testing.expect_value(t, err, rb.Error.Incompatible)
	empty: rb.Blurrer
	_, err = rb.draw(&empty, rig.source, cmd, pass, size, {good})
	testing.expect_value(t, err, rb.Error.Invalid_Use)
	testing.expect_value(t, rb.destroy(&empty), rb.Error.None)
	testing.expect_value(t, rb.destroy(nil), rb.Error.None)
	testing.expect_value(t, rb.trim(&empty), rb.Error.Invalid_Use)
	testing.expect_value(t, rb.init(nil, nil), rb.Error.Invalid_Argument)
	testing.expect_value(t, rb.init(&rig.blur, gputest.renderer(&rig.fixture)), rb.Error.Invalid_Use)
	testing.expect_value(t, rb.outstanding(&rig.blur), 0)
	testing.expect_value(t, rig.blur.capacity, [2]int{})
	when rb.REGION_BLUR_TEST_HOOKS {
		testing.expect_value(t, rb.hooks_counts()[.Encoder_Begin], 0)
	}
	got := frame_finish(t, &f)
	defer delete(got)
	for b, i in got {
		if b != dst[i] {
			testing.expectf(t, false, "a rejected call changed byte %d", i)
			break
		}
	}
}
