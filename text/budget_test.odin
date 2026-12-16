#+build darwin
#+test
package gekko_text

import "core:testing"

@(test)
raster_budget_checks_padded_storage_before_allocation :: proc(t: ^testing.T) {
	line: Line
	if line_init(&line, "検索 Ågj", "", 15) != .None { testing.fail_now(t, "shape") }
	defer line_destroy(&line)
	scale := [2]f64{2, 1.5}
	bm: Bitmap
	if rasterize(&bm, &line, {0, 0, 1, 1}, scale) != .None { testing.fail_now(t, "reference") }
	defer bitmap_destroy(&bm)
	n := bm.stride * bm.height
	testing.expect(t, n > 0 && n == len(bm.pixels))
	counter: Et_Alloc
	out: Bitmap
	defer bitmap_destroy(&out)
	testing.expect_value(t, rasterize(&out, &line, {0, 0, 1, 1}, scale, et_allocator(&counter), n-1), Error.Too_Large)
	testing.expect(t, counter.calls == 0 && et_zero(&out))
	testing.expect_value(t, rasterize(&out, &line, {0, 0, 1, 1}, scale, byte_limit = -1), Error.Bad_Input)
	testing.expect_value(t, rasterize(&out, &line, {0, 0, 0, 0}, scale, byte_limit = 0), Error.None)
	bitmap_destroy(&out)
	testing.expect_value(t, rasterize(&out, &line, {0, 0, 1, 1}, scale, byte_limit = n), Error.None)
	testing.expect_value(t, len(out.pixels), n)
}
