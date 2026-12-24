#+test
#+build darwin
package gputest

import "core:math"
import "core:testing"
import "../gpu"

@(private = "file")
left_half :: proc(t: Render_Target, user: rawptr) -> bool {
	q := [1]gpu.Quad{{bounds = {0, 0, 8, 16}, clip = {0, 0, 16, 16}, rgba = {1, 0, 0, 1}}}
	enc := gpu.begin_overlay(t.command, t.pass)
	if enc == nil {return false}
	defer gpu.end_overlay(enc)
	gpu.emit_quads(t.renderer, enc, {16, 16}, t.size, q[:], nil)
	return true
}

@(private = "file")
refused :: proc(t: Render_Target, user: rawptr) -> bool {return false}

@(private = "file")
balanced :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) {
	n := native_counts(f)
	testing.expect_value(t, n.textures_released, n.textures_made, loc = loc)
	testing.expect_value(t, n.commands_released, n.commands_made, loc = loc)
	testing.expect_value(t, n.buffers_released, n.buffers_made, loc = loc)
	testing.expect_value(t, n.descriptors_freed, n.descriptors_made, loc = loc)
	testing.expect_value(t, n.encoders_ended, n.encoders_opened, loc = loc)
}

// A red left half on blue at 2x. The expected colors are the quad and clear inputs.
@(test)
image_round_trip :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect_value(t, init(&f), Status.Ok)
	defer destroy(&f)
	a, drawn, st := render_image(&f, {32, 32}, {0, 0, 1, 1}, left_half, nil)
	defer image_destroy(&a)
	testing.expect(t, drawn)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, a.size, [2]int{32, 32})
	testing.expect_value(t, len(a.bytes), 4 * 32 * 32)
	testing.expect_value(t, sample(a, 7.5, 3, 2), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, sample(a, 8, 3, 2), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, pixel(a, -1, 0), [4]u8{})
	testing.expect_value(t, pixel(a, 32, 0), [4]u8{})
	testing.expect_value(t, sample(a, math.nan_f64(), 0, 2), [4]u8{})
	testing.expect_value(t, sample(a, 0, 0, math.inf_f64(1)), [4]u8{})
	testing.expect_value(t, count_near(a, {-5, -5, 40, 40}, {255, 0, 0, 255}, 0), 16 * 32)
	testing.expect_value(t, count_near(a, {0, 0, 32, 1}, {0, 0, 255, 255}, 0), 16)

	b, _, _ := render_image(&f, {32, 32}, {0, 0, 1, 1}, left_half, nil)
	defer image_destroy(&b)
	if len(b.bytes) != 4 * 32 * 32 {
		testing.fail(t)
		return
	}
	buf: [256]u8
	same := compare(a, b, 0)
	testing.expect(t, same.matched && same.worst == 0 && same.count == 0)
	b.bytes[4 * (5 * 32 + 3)] -= 9
	d := compare(a, b, 8)
	testing.expect_value(t, describe(d, buf[:]), "1 pixels differ inside [3, 5, 4, 6]; worst 9 at [3, 5]: got [255, 0, 0, 255], want [246, 0, 0, 255]")
	at_nine := compare(a, b, 9)
	testing.expect(t, at_nine.matched && at_nine.worst == 9)
	testing.expect_value(t, describe(at_nine, buf[:]), "images match, worst channel difference 9")
	balanced(t, &f)
}

@(test)
image_failures :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect_value(t, init(&f), Status.Ok)
	defer destroy(&f)

	// Every bad input of compare.
	px := [8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	two := Image{{2, 1}, px[:]}
	tall := Image{{1, 2}, px[:]}
	short := Image{{2, 1}, px[:4]}
	empty := Image{{0, 0}, nil}
	buf: [256]u8
	testing.expect(t, compare(two, two, 0).matched)
	testing.expect(t, !compare(two, tall, 255).matched)
	testing.expect_value(t, describe(compare(two, tall, 255), buf[:]), "size [2, 1], want [1, 2]")
	testing.expect(t, !compare(two, short, 255).matched)
	testing.expect(t, !compare(short, short, 255).matched)
	testing.expect(t, !compare(empty, empty, 255).matched)
	testing.expect(t, !compare(two, two, -1).matched)
	testing.expect_value(t, describe(compare(two, two, -1), buf[:]), "images are empty or malformed, or the tolerance is negative")
	testing.expect_value(t, pixel(short, 1, 0), [4]u8{})

	no_image :: proc(t: ^testing.T, img: Image, loc := #caller_location) {
		testing.expect(t, img.bytes == nil && img.size == {}, loc = loc)
	}
	none, drawn, st := render_image(&f, {8, 8}, {}, refused, nil)
	testing.expect(t, !drawn && st == .Ok)
	no_image(t, none)
	balanced(t, &f)

	plans := [4]Fault_Plan{{texture = 1}, {command = 1}, {output = 1}, {wait_error = true}}
	wants := [4]Status{.Unavailable, .Unavailable, .Allocation, .GPU_Error}
	for plan, i in plans {
		inject(&f, plan)
		img, _, got := render_image(&f, {8, 8}, {0, 1, 0, 1}, nil, nil)
		testing.expectf(t, got == wants[i], "fault %d: %v", i, got)
		no_image(t, img)
		image_destroy(&img)
		balanced(t, &f)
	}

	// A pending result is waited again, and the owners are reusable afterwards.
	inject(&f, {wait_pending = true})
	img, ok, got := render_image(&f, {8, 8}, {0, 1, 0, 1}, nil, nil)
	defer image_destroy(&img)
	testing.expect(t, ok && got == .Ok)
	testing.expect_value(t, pixel(img, 7, 7), [4]u8{0, 255, 0, 255})
	balanced(t, &f)

	_, st = finish_image(nil, {8, 8})
	testing.expect_value(t, st, Status.Owner)
}
