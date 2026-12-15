#+test
#+build darwin
package gekko_images

// Same-package tests for private decisions: upload arithmetic, opaque identity guards,
// native dimension extremes, planner precedence, allocation freedom and per-call failure
// injection. GPU readback lives in images/consumer.

import "core:math"
import "core:mem"
import "core:testing"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
test_upload_layout_table :: proc(t: ^testing.T) {
	Case :: struct {
		w, h, stride, length: int,
		bytes:                bool,
		want:                 Error,
		required:             int,
	}
	big := max(int)
	cases := [?]Case {
		// Exact last row, no trailing padding: 3x1 with a 64 byte pitch and 12 bytes.
		{3, 1, 64, 12, true, .None, 12},
		{3, 2, 16, 28, true, .None, 28},
		{3, 2, 16, 27, true, .Bad_Input, 0},
		{3, 2, 16, 100, true, .None, 28},
		{3, 2, 12, 24, true, .None, 24},
		{3, 2, 8, 24, true, .Bad_Input, 0}, // stride below one row
		{3, 2, 14, 100, true, .Bad_Input, 0}, // misaligned pitch
		{3, 2, 16, 11, true, .Bad_Input, 0}, // shorter than one row
		{3, 2, 16, 100, false, .Bad_Input, 0}, // nil bytes
		{0, 2, 16, 100, true, .Bad_Input, 0},
		{3, 0, 16, 100, true, .Bad_Input, 0},
		{-3, 2, 16, 100, true, .Bad_Input, 0},
		{3, 2, 16, -1, true, .Bad_Input, 0},
		{16384, 1, 65536, 65536, true, .None, 65536},
		{16384, 16384, 65536, 1 << 30, true, .None, 1 << 30},
		{16384, 16384, 65536, (1 << 30) - 1, true, .Bad_Input, 0},
		{16385, 1, 65540, 1 << 20, true, .Unsupported, 0},
		{1, 16385, 4, 1 << 20, true, .Unsupported, 0},
		{3, 2, 65540, 1 << 20, true, .Unsupported, 0}, // pitch above the single call limit
		{-1, 16385, 3, -1, true, .Bad_Input, 0}, // earlier class wins over the cap
		{16385, 2, 3, 1 << 20, true, .Unsupported, 0}, // cap beats a bad stride
		{3, 2, 16, big, true, .None, 28}, // synthetic near-int-max length, no overflow
		{16384, 16384, 65536, big, true, .None, 1 << 30},
	}
	for c, i in cases {
		required, e := upload_layout(c.w, c.h, c.stride, c.length, c.bytes)
		testing.expectf(t, e == c.want, "case %d: error %v want %v", i, e, c.want)
		testing.expectf(t, required == c.required, "case %d: required %d want %d", i, required, c.required)
	}
}

@(test)
test_identity_and_device_guards :: proc(t: ^testing.T) {
	a := rawptr(uintptr(0x10))
	b := rawptr(uintptr(0x20))
	d1 := rawptr(uintptr(0x30))
	d2 := rawptr(uintptr(0x40))
	testing.expect_value(t, identity_guard(nil, b, d1, d1), Error.Not_Ready)
	testing.expect_value(t, identity_guard(a, nil, d1, d1), Error.Not_Ready)
	testing.expect_value(t, identity_guard(a, a, d1, d1), Error.Not_Ready)
	testing.expect_value(t, identity_guard(a, b, nil, d1), Error.Not_Ready)
	testing.expect_value(t, identity_guard(a, b, d1, nil), Error.Not_Ready)
	testing.expect_value(t, identity_guard(a, b, d1, d2), Error.Device_Mismatch)
	testing.expect_value(t, identity_guard(a, b, d1, d1), Error.None)

	// Emission checks the encoder, validation does not.
	testing.expect_value(t, device_guard(true, nil, a, d1, d1, d1), Error.Bad_Input)
	testing.expect_value(t, device_guard(false, nil, a, d1, nil, d1), Error.None)
	testing.expect_value(t, device_guard(true, a, nil, d1, d1, nil), Error.Bad_Input)
	testing.expect_value(t, device_guard(true, a, b, d1, d2, d2), Error.Device_Mismatch)
	testing.expect_value(t, device_guard(true, a, b, d1, nil, d1), Error.Device_Mismatch)
	testing.expect_value(t, device_guard(true, a, b, d1, d1, d2), Error.Device_Mismatch)
	testing.expect_value(t, device_guard(true, a, b, d1, d1, d1), Error.None)
}

@(test)
test_native_dimension_extremes :: proc(t: ^testing.T) {
	big := max(NS.UInteger)
	testing.expect(t, !dims_ok(0, 1), "zero width")
	testing.expect(t, !dims_ok(1, 0), "zero height")
	testing.expect(t, dims_ok(1, 1), "1x1")
	testing.expect(t, dims_ok(MAX_DIM, MAX_DIM), "cap inclusive")
	testing.expect(t, !dims_ok(MAX_DIM + 1, 1), "cap plus one width")
	testing.expect(t, !dims_ok(1, MAX_DIM + 1), "cap plus one height")
	testing.expect(t, !dims_ok(big, 1), "max width")
	testing.expect(t, !dims_ok(1, big), "max height")
	testing.expect(t, !dims_ok(NS.UInteger(1) << 32, 1), "2^32 width must not wrap to a valid int")
}

@(private = "file")
valid_draw :: proc() -> Draw {
	return Draw{bounds = {10, 20, 100, 50}, clip = {0, 0, 1000, 1000}}
}

@(test)
test_plan_samples_unclipped_box :: proc(t: ^testing.T) {
	logical := [2]f64{200, 100}
	pixels := [2]int{400, 300}
	scale := [2]f64{2, 3}
	d := valid_draw()
	full, e1 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e1, Error.None)
	testing.expect(t, full.hit, "visible")
	testing.expect_value(t, full.sample, [4]f32{20, 60, 200, 150})
	testing.expect_value(t, full.box, metal.Pixel_Box{20, 60, 220, 210})

	// A narrower clip changes coverage but never the sampling box.
	d.clip = {30, 40, 20, 10}
	clipped, e2 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, clipped.hit, "still visible")
	testing.expect_value(t, clipped.sample, full.sample)
	testing.expect_value(t, clipped.box, metal.Pixel_Box{60, 120, 100, 150})
}

@(test)
test_plan_clip_decisions :: proc(t: ^testing.T) {
	logical := [2]f64{100, 100}
	pixels := [2]int{100, 100}
	scale := [2]f64{1, 1}
	nan := math.nan_f64()

	d := valid_draw()
	d.clip = {0, 0, -1, 10}
	_, e := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e, Error.Bad_Input)

	d.clip = {0, 0, 0, 10}
	zero, e0 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e0, Error.None)
	testing.expect(t, !zero.hit, "zero width clip is an invisible miss")
	testing.expect(t, zero.sample[2] > 0, "sampling box is still computed for a miss")

	d.clip = {0, 0, 10, 0}
	zero_h, e1 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e1, Error.None)
	testing.expect(t, !zero_h.hit, "zero height clip is an invisible miss")

	// Invalid metadata or an unrepresentable sampling box is not hidden by a zero clip.
	d.clip = {0, 0, 0, 10}
	d.bounds.x = nan
	_, e2 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e2, Error.Bad_Input)
	d = valid_draw()
	d.clip = {0, 0, 0, 10}
	d.bounds.width = 1e300
	_, e3 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e3, Error.Bad_Input)
	d.bounds.width = 1e-300
	_, e4 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e4, Error.Bad_Input)
	d = valid_draw()
	d.clip = {nan, 0, 0, 10}
	_, e5 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e5, Error.Bad_Input)
	d = valid_draw()
	d.alpha = transmute(Alpha)u8(2)
	d.clip = {0, 0, 0, 10}
	_, e6 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e6, Error.Bad_Input)

	// Bounds must have a positive extent; a clip need not.
	d = valid_draw()
	d.bounds.height = 0
	_, e7 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e7, Error.Bad_Input)

	// A valid disjoint clip is a successful miss.
	d = valid_draw()
	d.clip = {500, 500, 10, 10}
	disjoint, e8 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e8, Error.None)
	testing.expect(t, !disjoint.hit, "disjoint clip")
}

@(test)
test_plan_tie_and_adjacent_values :: proc(t: ^testing.T) {
	// 8 logical points over 8 pixels (all ratios exact): the edge 2.5 is a tie of pixel 2's
	// center (2.5).
	logical := [2]f64{8, 8}
	pixels := [2]int{8, 8}
	scale := [2]f64{1, 1}
	d := Draw {
		bounds = {2.5, 2.5, 3, 3},
		clip   = {0, 0, 8, 8},
	}
	on_tie, e := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e, Error.None)
	// The center 2.5 is not left of the edge, so pixel 2 is covered; far edge 5.5 excludes 5.
	testing.expect_value(t, on_tie.box, metal.Pixel_Box{2, 2, 5, 5})

	below := math.nextafter(f64(2.5), f64(0))
	d.bounds = {below, below, 3, 3}
	lower, e1 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e1, Error.None)
	testing.expect_value(t, lower.box.left, 2)

	above := math.nextafter(f64(2.5), f64(3))
	d.bounds = {above, above, 3, 3}
	upper, e2 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, upper.box.left, 3)

	// Nonbinary ratios away from any threshold.
	logical = {7, 3}
	pixels = {13, 5}
	scale = {13.0 / 7.0, 5.0 / 3.0}
	d = Draw {
		bounds = {1.1, 0.3, 4.9, 2.1},
		clip   = {0, 0, 7, 3},
	}
	third, e3 := plan_draw(&d, logical, scale, pixels)
	testing.expect_value(t, e3, Error.None)
	testing.expect(t, third.hit && third.box.right > third.box.left, "nonbinary draw is visible")
}

@(test)
test_plan_allocation_free :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	context.temp_allocator = mem.tracking_allocator(&track)

	logical := [2]f64{200, 100}
	pixels := [2]int{400, 300}
	scale := [2]f64{2, 3}
	d := valid_draw()
	for i in 0 ..< 10000 {
		d.clip.x = f64(i % 50)
		_, _ = plan_draw(&d, logical, scale, pixels)
		_, _ = upload_layout(16, 16, 128, 4096, true)
		_ = identity_guard(nil, nil, nil, nil)
	}
	testing.expect(t, track.total_allocation_count == 0, "no allocations in planning or guards")
	testing.expect(t, track.total_free_count == 0, "no frees in planning or guards")
}

@(test)
test_painter_creation_failure_injection :: proc(t: ^testing.T) {
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil, "no Metal device (the suite never skips)") {
		return
	}
	defer device->release()

	// Fail each of the seven acquisitions in turn, then retry.
	for step in 1 ..= 7 {
		hook := Hook {
			fail_step = step,
		}
		p, e := painter_create_impl(device, &hook)
		testing.expectf(t, e == .Metal, "step %d: error %v", step, e)
		testing.expectf(t, p.straight == nil && p.premultiplied == nil, "step %d: nonzero painter", step)
		testing.expectf(t, hook.acquired == hook.released, "step %d: acquired %d released %d", step, hook.acquired, hook.released)
		testing.expectf(t, hook.step == step, "step %d: stopped at attempt %d", step, hook.step)

		retry_hook: Hook
		good, retry_err := painter_create_impl(device, &retry_hook)
		testing.expectf(t, retry_err == .None, "step %d: retry failed %v", step, retry_err)
		// Seven +1 acquisitions, five temporaries released, two pipelines transferred.
		testing.expectf(t, retry_hook.acquired == 7 && retry_hook.released == 5, "retry counts %d %d", retry_hook.acquired, retry_hook.released)
		painter_destroy(&good)
		testing.expect(t, good.straight == nil && good.premultiplied == nil, "destroy clears the owner")
	}
	// Nil device is rejected before any acquisition.
	_, nil_err := painter_create(nil)
	testing.expect_value(t, nil_err, Error.Bad_Input)
}

@(test)
test_upload_failure_injection :: proc(t: ^testing.T) {
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil, "no Metal device (the suite never skips)") {
		return
	}
	defer device->release()

	pixels: [4 * 3 * 2]u8
	for i in 0 ..< len(pixels) {
		pixels[i] = u8(i)
	}
	for step in 1 ..= 2 {
		hook := Hook {
			fail_step = step,
		}
		tex, e := upload_impl(device, 3, 2, 12, len(pixels), raw_data(pixels[:]), &hook)
		testing.expectf(t, e == .Metal && tex == nil, "step %d: %v", step, e)
		testing.expectf(t, hook.acquired == hook.released, "step %d: unbalanced %d %d", step, hook.acquired, hook.released)
	}
	hook: Hook
	tex, e := upload_impl(device, 3, 2, 12, len(pixels), raw_data(pixels[:]), &hook)
	testing.expect_value(t, e, Error.None)
	if testing.expect(t, tex != nil, "texture") {
		testing.expect_value(t, hook.acquired, 1)
		testing.expect_value(t, hook.released, 0)
		testing.expect_value(t, tex->width(), NS.UInteger(3))
		testing.expect_value(t, tex->height(), NS.UInteger(2))
		testing.expect(t, tex->pixelFormat() == .RGBA8Unorm, "format")
		tex->release()
	}
	// Public errors return nothing.
	none_tex, none_err := upload_rgba8(device, 3, 2, 12, pixels[:23])
	testing.expect(t, none_tex == nil, "short upload returns no texture")
	testing.expect_value(t, none_err, Error.Bad_Input)
	nil_tex, nil_err := upload_rgba8(nil, 3, 2, 12, pixels[:])
	testing.expect(t, nil_tex == nil, "nil device returns no texture")
	testing.expect_value(t, nil_err, Error.Bad_Input)
}
