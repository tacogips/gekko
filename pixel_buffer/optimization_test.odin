#+test
#+build darwin
package gekko_pixel_buffer

// In-package native hardware tests for the bounded linear staging optimization in import_copy.
// Exercises private fault seams, exact-span linear copies, tiled fallback, multi-in-flight
// reverse retirement, LRU/MRU eviction, idle byte cap, oversize immediate release, cold/warm
// rollback, target aliasing on staging_buf, zero transient Odin allocations, and Direct isolation.

import "core:mem"
import "core:testing"
import MTL "vendor:darwin/Metal"
import "../gpu"
import gt "../gputest"
import dec "decisions"

@(private = "file")
opt_pixel :: proc(x, y, seed: int) -> [4]u8 {
	return {
		u8((x * 29 + y * 13 + seed * 7 + 5) & 0xFF),
		u8((x * 17 + y * 41 + seed * 19 + 11) & 0xFF),
		u8((x * 61 + y * 23 + seed * 31 + 17) & 0xFF),
		255,
	}
}

@(private = "file")
make_exact_span_buffer :: proc(backing: ^Bytes_Backing, w, h, pitch, seed: int) -> rawptr {
	row := w * 4
	span := (h - 1) * pitch + row
	backing.data = make([]u8, span)
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := opt_pixel(x, y, seed)
			copy(backing.data[y * pitch + x * 4:][:4], px[:])
		}
		if y + 1 < h {
			for i in row ..< pitch {
				backing.data[y * pitch + i] = 0xAA
			}
		}
	}
	buf: rawptr
	rc := CVPixelBufferCreateWithBytes(
		nil,
		uint(w),
		uint(h),
		FOURCC_BGRA,
		raw_data(backing.data),
		uint(pitch),
		rawptr(release_backing),
		backing,
		nil,
		&buf,
	)
	if rc != 0 {return nil}
	return buf
}

@(private = "file")
make_poisoned_full_buffer :: proc(backing: ^Bytes_Backing, w, h, pitch, seed: int) -> rawptr {
	row := w * 4
	backing.data = make([]u8, pitch * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := opt_pixel(x, y, seed)
			copy(backing.data[y * pitch + x * 4:][:4], px[:])
		}
		for i in row ..< pitch {
			backing.data[y * pitch + i] = 0xAA
		}
	}
	buf: rawptr
	rc := CVPixelBufferCreateWithBytes(
		nil,
		uint(w),
		uint(h),
		FOURCC_BGRA,
		raw_data(backing.data),
		uint(pitch),
		rawptr(release_backing),
		backing,
		nil,
		&buf,
	)
	if rc != 0 {return nil}
	return buf
}

@(private = "file")
check_exact_pixels :: proc(t: ^testing.T, label: string, got: []u8, w, h, seed: int) {
	if !testing.expectf(t, len(got) == w * h * 4, "%s: readback len %d != %d", label, len(got), w * h * 4) {return}
	for y in 0 ..< h {
		for x in 0 ..< w {
			want := opt_pixel(x, y, seed)
			px := got[(y * w + x) * 4:][:4]
			if px[0] != want[0] || px[1] != want[1] || px[2] != want[2] || px[3] != want[3] {
				testing.expectf(t, false, "%s: mismatch at (%d,%d) got=%v want=%v", label, x, y, px, want)
				return
			}
		}
	}
}

@(private = "file")
draw_and_readback :: proc(t: ^testing.T, f: ^gt.Fixture, pool: ^Pool, tk: Ticket, size: [2]int) -> ([]u8, bool) {
	c: gt.Color
	k: gt.Command
	if !testing.expect_value(t, gt.make_color(f, &c, size, .Shared), gt.Status.Ok) {return nil, false}
	defer gt.release_color(&c)
	if !testing.expect_value(t, gt.begin(f, &k, &c, size), gt.Status.Ok) {return nil, false}
	if _, ost := gt.open(&k, .Clear, gpu.Clear_Color{0, 0, 0, 1}); !testing.expect_value(t, ost, gt.Status.Ok) {
		gt.discard(&k)
		return nil, false
	}
	gt.end(&k)
	r := gt.renderer(f)
	if !testing.expect_value(t, draw(pool, tk, r, gt.handle(&k), gt.target(&c), .Straight), Status.Ok) {
		gt.discard(&k)
		return nil, false
	}
	if !testing.expect_value(t, gt.stage_bgra(&k, size), gt.Status.Ok) {
		gt.discard(&k)
		return nil, false
	}
	if !testing.expect_value(t, gt.commit(&k), gt.Status.Ok) {return nil, false}
	if !testing.expect_value(t, gt.wait(&k), gt.Status.Ok) {return nil, false}
	bytes, tst := gt.take_bgra(&k)
	gt.close(&k)
	if !testing.expect_value(t, tst, gt.Status.Ok) {return nil, false}
	if !testing.expect_value(t, poll(pool, tk), Status.Ok) {
		delete(bytes)
		return nil, false
	}
	return bytes, true
}

@(private = "file")
staging_balanced :: proc(t: ^testing.T, c: Counters) {
	testing.expect_value(t, c.input_retained, c.input_released)
	testing.expect_value(t, c.wrapper_made, c.wrapper_released)
	testing.expect_value(t, c.upload_made, c.upload_released)
	testing.expect_value(t, c.command_retained, c.command_released)
	testing.expect_value(t, c.cache_made, c.cache_released)
	testing.expect_value(t, c.device_retained, c.device_released)
	testing.expect_value(t, c.pipelines_made, c.pipelines_released)
	testing.expect_value(t, c.state_made, c.state_released)
	testing.expect_value(t, c.locks, c.unlocks)
	testing.expect_value(t, c.encoder_begins, c.encoder_ends)
	testing.expect_value(t, c.staging_alloc, c.staging_release)
	testing.expect_value(t, c.staging_bytes_allocated, c.staging_bytes_released)
}

@(test)
test_opt_changed_pixels_on_reuse :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}

	b1, b2: Bytes_Backing
	s1 := make_exact_span_buffer(&b1, 32, 24, 32 * 4, 1)
	s2 := make_exact_span_buffer(&b2, 32, 24, 32 * 4, 2)
	defer {
		delete(b1.data)
		delete(b2.data)
	}
	if !testing.expect(t, s1 != nil && s2 != nil) {return}

	img1, st1 := acquire(&pool, Buffer(s1), .Allow_Copy)
	CFRelease(s1)
	testing.expect_value(t, st1, Status.Ok)
	testing.expect_value(t, img1.path, Path.Copy)
	out1, ok1 := draw_and_readback(t, &f, &pool, img1.ticket, {32, 24})
	defer delete(out1)
	if ok1 {check_exact_pixels(t, "reuse_frame1", out1, 32, 24, 1)}

	img2, st2 := acquire(&pool, Buffer(s2), .Allow_Copy)
	CFRelease(s2)
	testing.expect_value(t, st2, Status.Ok)
	testing.expect_value(t, img2.path, Path.Copy)
	out2, ok2 := draw_and_readback(t, &f, &pool, img2.ticket, {32, 24})
	defer delete(out2)
	if ok2 {check_exact_pixels(t, "reuse_frame2", out2, 32, 24, 2)}

	c := counters()
	testing.expect_value(t, c.staging_alloc, u64(1))
	testing.expect_value(t, c.staging_reuse, u64(1))
	testing.expect_value(t, c.staging_linear_uploads, u64(2))
	testing.expect_value(t, c.staging_tiled_uploads, u64(0))
	testing.expect_value(t, c.upload_made, u64(2))
	testing.expect_value(t, c.upload_released, u64(2))

	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}

@(test)
test_opt_multi_inflight_reverse_retirement :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 3), Status.Ok) {return}
	size := [2]int{48, 32}

	backings: [4]Bytes_Backing
	defer for b in backings {delete(b.data)}

	// Acquire A, B, C (same size, distinct patterns) and draw onto 3 separate targets/commands.
	colors: [4]gt.Color
	cmds: [4]gt.Command
	imgs: [3]Image
	for i in 0 ..< 3 {
		src := make_exact_span_buffer(&backings[i], size.x, size.y, size.x * 4, 10 + i)
		if !testing.expect(t, src != nil) {return}
		img, st := acquire(&pool, Buffer(src), .Allow_Copy)
		CFRelease(src)
		testing.expect_value(t, st, Status.Ok)
		imgs[i] = img
		testing.expect_value(t, gt.make_color(&f, &colors[i], size, .Shared), gt.Status.Ok)
		testing.expect_value(t, gt.begin(&f, &cmds[i], &colors[i], size), gt.Status.Ok)
		_, ost := gt.open(&cmds[i], .Clear, gpu.Clear_Color{0, 0, 0, 1})
		testing.expect_value(t, ost, gt.Status.Ok)
		gt.end(&cmds[i])
		testing.expect_value(t, draw(&pool, img.ticket, r, gt.handle(&cmds[i]), gt.target(&colors[i]), .Straight), Status.Ok)
		testing.expect_value(t, gt.stage_bgra(&cmds[i], size), gt.Status.Ok)
	}
	defer for i in 0 ..< 4 {gt.release_color(&colors[i])}
	testing.expect_value(t, counters().staging_alloc, u64(3))

	// Submit, wait, readback, and poll B (index 1) first while A and C remain unsubmitted/live.
	testing.expect_value(t, gt.commit(&cmds[1]), gt.Status.Ok)
	testing.expect_value(t, gt.wait(&cmds[1]), gt.Status.Ok)
	out_b, stb := gt.take_bgra(&cmds[1])
	gt.close(&cmds[1])
	defer delete(out_b)
	testing.expect_value(t, stb, gt.Status.Ok)
	check_exact_pixels(t, "inflight_B", out_b, size.x, size.y, 11)
	testing.expect_value(t, poll(&pool, imgs[1].ticket), Status.Ok)

	// Acquire D (pattern 13): must reuse B's retired staging entry without touching A or C.
	src_d := make_exact_span_buffer(&backings[3], size.x, size.y, size.x * 4, 13)
	if !testing.expect(t, src_d != nil) {return}
	img_d, std := acquire(&pool, Buffer(src_d), .Allow_Copy)
	CFRelease(src_d)
	testing.expect_value(t, std, Status.Ok)
	testing.expect_value(t, counters().staging_reuse, u64(1))
	testing.expect_value(t, counters().staging_alloc, u64(3))

	testing.expect_value(t, gt.make_color(&f, &colors[3], size, .Shared), gt.Status.Ok)
	testing.expect_value(t, gt.begin(&f, &cmds[3], &colors[3], size), gt.Status.Ok)
	_, ostd := gt.open(&cmds[3], .Clear, gpu.Clear_Color{0, 0, 0, 1})
	testing.expect_value(t, ostd, gt.Status.Ok)
	gt.end(&cmds[3])
	testing.expect_value(t, draw(&pool, img_d.ticket, r, gt.handle(&cmds[3]), gt.target(&colors[3]), .Straight), Status.Ok)
	testing.expect_value(t, gt.stage_bgra(&cmds[3], size), gt.Status.Ok)

	// Now submit and verify C, A, D (reverse order). None of A or C may show D's bytes.
	order := [3]int{2, 0, 3}
	seeds := [4]int{10, 11, 12, 13}
	tickets := [4]Ticket{imgs[0].ticket, imgs[1].ticket, imgs[2].ticket, img_d.ticket}
	for idx in order {
		testing.expect_value(t, gt.commit(&cmds[idx]), gt.Status.Ok)
		testing.expect_value(t, gt.wait(&cmds[idx]), gt.Status.Ok)
		out, st := gt.take_bgra(&cmds[idx])
		gt.close(&cmds[idx])
		testing.expect_value(t, st, gt.Status.Ok)
		check_exact_pixels(t, "inflight_ACD", out, size.x, size.y, seeds[idx])
		delete(out)
		testing.expect_value(t, poll(&pool, tickets[idx]), Status.Ok)
	}

	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}

@(test)
test_opt_alternating_sizes_and_lru_eviction :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	reset_counters()

	// Capacity 2: cycle 2 sizes (0 evictions), then 3 sizes (evictions, high water == 2).
	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	sizes2 := [2][2]int{{32, 16}, {64, 24}}
	for rep in 0 ..< 4 {
		sz := sizes2[rep % 2]
		b: Bytes_Backing
		src := make_exact_span_buffer(&b, sz.x, sz.y, sz.x * 4, 20 + rep)
		img, st := acquire(&pool, Buffer(src), .Allow_Copy)
		CFRelease(src)
		testing.expect_value(t, st, Status.Ok)
		out, ok := draw_and_readback(t, &f, &pool, img.ticket, sz)
		if ok {check_exact_pixels(t, "alt2", out, sz.x, sz.y, 20 + rep)}
		delete(out)
		delete(b.data)
	}
	c2 := counters()
	testing.expect_value(t, c2.staging_alloc, u64(2))
	testing.expect_value(t, c2.staging_reuse, u64(2))
	testing.expect_value(t, c2.staging_evict, u64(0))
	testing.expect_value(t, c2.staging_high_water_entries, u64(2))

	// Introduce a 3rd size -> must trigger miss eviction while keeping high_water_entries == 2.
	b3: Bytes_Backing
	s3 := make_exact_span_buffer(&b3, 40, 20, 40 * 4, 99)
	img3, st3 := acquire(&pool, Buffer(s3), .Allow_Copy)
	CFRelease(s3)
	testing.expect_value(t, st3, Status.Ok)
	out3, ok3 := draw_and_readback(t, &f, &pool, img3.ticket, {40, 20})
	if ok3 {check_exact_pixels(t, "alt3", out3, 40, 20, 99)}
	delete(out3)
	delete(b3.data)

	c3 := counters()
	testing.expect(t, c3.staging_evict >= 1)
	testing.expect_value(t, c3.staging_high_water_entries, u64(2))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())

	// Capacity 1: alternate 1920x1080 and 1280x720.
	reset_counters()
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	hd_sizes := [2][2]int{{1920, 1080}, {1280, 720}}
	for rep in 0 ..< 3 {
		sz := hd_sizes[rep % 2]
		b: Bytes_Backing
		src := make_exact_span_buffer(&b, sz.x, sz.y, sz.x * 4, 30 + rep)
		img, st := acquire(&pool, Buffer(src), .Allow_Copy)
		CFRelease(src)
		testing.expect_value(t, st, Status.Ok)
		out, ok := draw_and_readback(t, &f, &pool, img.ticket, sz)
		if ok {check_exact_pixels(t, "cap1_alt", out, sz.x, sz.y, 30 + rep)}
		delete(out)
		delete(b.data)
	}
	c1 := counters()
	testing.expect_value(t, c1.staging_high_water_entries, u64(1))
	testing.expect_value(t, c1.staging_evict, u64(2))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}

@(test)
test_opt_padded_rows_exact_span_linear_and_tiled :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	defer faults = {}

	// Linear path with exact-span allocations (zero trailing bytes after final row) and 0xAA poison.
	reset_counters()
	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}

	Case :: struct {
		w, h, pitch: int,
	}
	cases := [?]Case{
		{1, 1, 4},
		{3, 2, 12},        // src_pitch (12) < dst_pitch (16)
		{5, 3, 32},        // src_pitch (32) == dst_pitch (32) > row (20)
		{7, 5, 32},        // src_pitch == dst_pitch (32) > row (28)
		{7, 5, 44},        // src_pitch (44) > dst_pitch (32)
		{13, 11, 68},      // padded odd dimensions
		{1920, 1080, 7744}, // 1080p padded src_pitch > dst_pitch (7680)
	}
	for tc, idx in cases {
		b: Bytes_Backing
		src := make_exact_span_buffer(&b, tc.w, tc.h, tc.pitch, 40 + idx)
		if !testing.expect(t, src != nil) {
			delete(b.data)
			return
		}
		img, st := acquire(&pool, Buffer(src), .Allow_Copy)
		CFRelease(src)
		testing.expect_value(t, st, Status.Ok)
		out, ok := draw_and_readback(t, &f, &pool, img.ticket, {tc.w, tc.h})
		if ok {check_exact_pixels(t, "linear_padded", out, tc.w, tc.h, 40 + idx)}
		delete(out)
		delete(b.data)
	}

	// Verify all 8 draw_region orientations on a padded exact-span Linear buffer (7x5, pitch=44).
	{
		b: Bytes_Backing
		src := make_exact_span_buffer(&b, 7, 5, 44, 77)
		defer delete(b.data)
		for orient in Orientation {
			img, st := acquire(&pool, Buffer(src), .Allow_Copy)
			testing.expect_value(t, st, Status.Ok)
			c: gt.Color
			k: gt.Command
			dst_sz := [2]int{5, 7} if (u8(orient) % 2 == 1) else [2]int{7, 5}
			testing.expect_value(t, gt.make_color(&f, &c, dst_sz, .Shared), gt.Status.Ok)
			testing.expect_value(t, gt.begin(&f, &k, &c, dst_sz), gt.Status.Ok)
			_, ost := gt.open(&k, .Clear, gpu.Clear_Color{0, 0, 0, 1})
			testing.expect_value(t, ost, gt.Status.Ok)
			gt.end(&k)
			rect := Pixel_Rect{0, 0, i64(dst_sz.x), i64(dst_sz.y)}
			dst_st, encoded := draw_region(&pool, img.ticket, r, gt.handle(&k), gt.target(&c), .Straight, {rect, rect, orient})
			testing.expect_value(t, dst_st, Status.Ok)
			testing.expect_value(t, encoded, true)
			testing.expect_value(t, gt.stage_bgra(&k, dst_sz), gt.Status.Ok)
			testing.expect_value(t, gt.commit(&k), gt.Status.Ok)
			testing.expect_value(t, gt.wait(&k), gt.Status.Ok)
			bytes, tst := gt.take_bgra(&k)
			gt.close(&k)
			gt.release_color(&c)
			testing.expect_value(t, tst, gt.Status.Ok)
			testing.expect_value(t, poll(&pool, img.ticket), Status.Ok)
			// Verify no 0xAA poison leaked into any pixel (alpha is 255 on all valid pixels).
			for i := 3; i < len(bytes); i += 4 {
				if bytes[i] != 255 {
					testing.expectf(t, false, "orient %v pixel alpha=%d", orient, bytes[i])
					break
				}
			}
			delete(bytes)
		}
		CFRelease(src)
	}
	testing.expect(t, counters().staging_linear_uploads > 0)
	testing.expect_value(t, counters().staging_tiled_uploads, u64(0))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())

	// Tiled fallback (force_tiled = true): standard pitch*h backing with 0xAA poison, verifying reuse.
	reset_counters()
	faults.force_tiled = true
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	for rep in 0 ..< 2 {
		b: Bytes_Backing
		src := make_poisoned_full_buffer(&b, 7, 5, 44, 90 + rep)
		img, st := acquire(&pool, Buffer(src), .Allow_Copy)
		CFRelease(src)
		testing.expect_value(t, st, Status.Ok)
		out, ok := draw_and_readback(t, &f, &pool, img.ticket, {7, 5})
		if ok {check_exact_pixels(t, "tiled_padded", out, 7, 5, 90 + rep)}
		delete(out)
		delete(b.data)
	}
	ct := counters()
	testing.expect_value(t, ct.staging_tiled_uploads, u64(2))
	testing.expect_value(t, ct.staging_linear_uploads, u64(0))
	testing.expect_value(t, ct.staging_alloc, u64(1))
	testing.expect_value(t, ct.staging_reuse, u64(1))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	faults = {}
	staging_balanced(t, counters())
}

@(test)
test_opt_oversize_and_idle_byte_cap :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 3), Status.Ok) {return}
	n := native_of(&pool)

	// Park two 3840x2160 frames (~31.64 MiB each -> 63.28 MiB <= 64 MiB).
	b4k_a, b4k_b: Bytes_Backing
	s4k_a := make_exact_span_buffer(&b4k_a, 3840, 2160, 3840 * 4, 1)
	s4k_b := make_exact_span_buffer(&b4k_b, 3840, 2160, 3840 * 4, 2)
	defer {
		delete(b4k_a.data)
		delete(b4k_b.data)
	}
	img_a, sta := acquire(&pool, Buffer(s4k_a), .Allow_Copy)
	img_b, stb := acquire(&pool, Buffer(s4k_b), .Allow_Copy)
	CFRelease(s4k_a)
	CFRelease(s4k_b)
	testing.expect_value(t, sta, Status.Ok)
	testing.expect_value(t, stb, Status.Ok)
	testing.expect_value(t, cancel(&pool, img_a.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, img_b.ticket), Status.Ok)
	testing.expect_value(t, n.staging.idle_count, u64(2))
	testing.expect(t, n.staging.idle_bytes <= dec.COPY_IDLE_MAX_BYTES)

	// Acquire & retire 4096x4096 (exact 64 MiB): must evict BOTH 4K idle entries.
	b64: Bytes_Backing
	s64 := make_exact_span_buffer(&b64, 4096, 4096, 4096 * 4, 3)
	defer delete(b64.data)
	img_64, st64 := acquire(&pool, Buffer(s64), .Allow_Copy)
	CFRelease(s64)
	testing.expect_value(t, st64, Status.Ok)
	testing.expect_value(t, cancel(&pool, img_64.ticket), Status.Ok)
	testing.expect_value(t, n.staging.idle_count, u64(1))
	testing.expect_value(t, n.staging.idle_bytes, dec.COPY_IDLE_MAX_BYTES)
	testing.expect_value(t, counters().staging_evict, u64(2))

	// Acquire & draw/retire oversize 5120x4096 (80 MiB > 64 MiB): immediate release on retire.
	b80: Bytes_Backing
	s80 := make_exact_span_buffer(&b80, 5120, 4096, 5120 * 4, 4)
	defer delete(b80.data)
	img_80, st80 := acquire(&pool, Buffer(s80), .Allow_Copy)
	CFRelease(s80)
	testing.expect_value(t, st80, Status.Ok)
	out80, ok80 := draw_and_readback(t, &f, &pool, img_80.ticket, {5120, 4096})
	if ok80 {
		// Spot check corners and center for speed.
		for pt in ([?][2]int{{0, 0}, {5119, 0}, {0, 4095}, {2560, 2048}, {5119, 4095}}) {
			want := opt_pixel(pt.x, pt.y, 4)
			got := out80[(pt.y * 5120 + pt.x) * 4:][:4]
			testing.expectf(t, got[0] == want[0] && got[1] == want[1] && got[2] == want[2] && got[3] == want[3],
				"oversize mismatch at %v got=%v want=%v", pt, got, want)
		}
	}
	delete(out80)
	// Oversize entry was released immediately, while the 64 MiB entry remains Idle.
	testing.expect_value(t, n.staging.idle_count, u64(1))
	testing.expect_value(t, n.staging.idle_bytes, dec.COPY_IDLE_MAX_BYTES)

	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}

@(test)
test_opt_faults_cold_post_evict_and_warm :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	defer faults = {}
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	n := native_of(&pool)

	ba, bb: Bytes_Backing
	sa := make_exact_span_buffer(&ba, 16, 16, 64, 1)
	sb := make_exact_span_buffer(&bb, 32, 16, 128, 2)
	defer {
		CFRelease(sa)
		CFRelease(sb)
		delete(ba.data)
		delete(bb.data)
	}

	// Cold miss faults: texture, staging_view, tex_device, lock, base, unlock.
	cold_cases := [?]struct {
		plan:   Fault_Plan,
		status: Status,
	}{
		{{texture = 1}, .Allocation},
		{{staging_view = 1}, .Allocation},
		{{tex_device = 1}, .Device},
		{{lock = 1}, .Access},
		{{base = 1}, .Access},
		{{unlock = 1}, .Access},
	}
	for cc in cold_cases {
		faults = cc.plan
		_, st := acquire(&pool, Buffer(sa), .Allow_Copy)
		faults = {}
		testing.expect_value(t, st, cc.status)
		testing.expect_value(t, n.staging.in_use_count, u64(0))
		testing.expect_value(t, n.staging.idle_count, u64(0))
		testing.expect_value(t, n.staging.live_bytes, u64(0))
		c := counters()
		testing.expect_value(t, c.staging_alloc, c.staging_release)
		testing.expect_value(t, c.staging_bytes_allocated, c.staging_bytes_released)
		testing.expect_value(t, c.upload_made, c.upload_released)
	}

	// Generation unconsumed after all cold failures.
	img, st := acquire(&pool, Buffer(sa), .Allow_Copy)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, img.ticket.generation, u64(1))
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, n.staging.idle_count, u64(1))

	// Warm hit access faults preserve the Idle entry for subsequent reuse.
	for fp in ([?]Fault_Plan{{lock = 1}, {base = 1}, {unlock = 1}}) {
		faults = fp
		_, fst := acquire(&pool, Buffer(sa), .Allow_Copy)
		faults = {}
		testing.expect_value(t, fst, Status.Access)
		testing.expect_value(t, n.staging.idle_count, u64(1))
		testing.expect_value(t, counters().upload_made, counters().upload_released)
	}
	// Verify preserved entry is reused.
	reuse_before := counters().staging_reuse
	img2, st2 := acquire(&pool, Buffer(sa), .Allow_Copy)
	testing.expect_value(t, st2, Status.Ok)
	testing.expect_value(t, counters().staging_reuse, reuse_before + 1)
	testing.expect_value(t, cancel(&pool, img2.ticket), Status.Ok)

	// Warm hit tex_device fault discards untrusted cached entry; next acquire reallocates cleanly.
	rel_before := counters().staging_release
	faults.tex_device = 1
	_, dev_st := acquire(&pool, Buffer(sa), .Allow_Copy)
	faults = {}
	testing.expect_value(t, dev_st, Status.Device)
	testing.expect_value(t, counters().staging_release, rel_before + 1)
	testing.expect_value(t, n.staging.idle_count, u64(0))
	testing.expect_value(t, n.staging.live_bytes, u64(0))

	// Post-evict rollback: park sa, then attempt sb with fault -> victim evicted, I6 balanced.
	for fp in ([?]Fault_Plan{{texture = 1}, {staging_view = 1}, {tex_device = 1}, {lock = 1}}) {
		img_p, st_p := acquire(&pool, Buffer(sa), .Allow_Copy)
		testing.expect_value(t, st_p, Status.Ok)
		testing.expect_value(t, cancel(&pool, img_p.ticket), Status.Ok)
		ev_before := counters().staging_evict
		faults = fp
		_, st_fail := acquire(&pool, Buffer(sb), .Allow_Copy)
		faults = {}
		testing.expect(t, st_fail != .Ok)
		testing.expect_value(t, counters().staging_evict, ev_before + 1)
		testing.expect_value(t, n.staging.idle_count, u64(0))
		testing.expect_value(t, n.staging.live_bytes, u64(0))
		c := counters()
		testing.expect_value(t, c.staging_alloc, c.staging_release)
		testing.expect_value(t, c.staging_bytes_allocated, c.staging_bytes_released)
	}

	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}

@(test)
test_opt_lifecycle_direct_aliasing_and_zero_alloc :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer gt.destroy(&f)
	r := gt.renderer(&f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	n := native_of(&pool)

	// Direct isolation: IOSurface Direct touches zero staging counters; non-IOSurface Direct_Only rejects cleanly.
	surf := make_surface_buffer(16, 16)
	b_copy: Bytes_Backing
	copy_src := make_exact_span_buffer(&b_copy, 16, 16, 64, 5)
	defer {
		CFRelease(surf)
		CFRelease(copy_src)
		delete(b_copy.data)
	}

	_, nsh := acquire(&pool, Buffer(copy_src), .Direct_Only)
	testing.expect_value(t, nsh, Status.Not_Shareable)
	img_d, std := acquire(&pool, Buffer(surf), .Direct_Only)
	testing.expect_value(t, std, Status.Ok)
	testing.expect_value(t, img_d.path, Path.Direct)
	testing.expect_value(t, n.leases[img_d.ticket.slot].staging_entry_plus1, u32(0))
	testing.expect(t, n.leases[img_d.ticket.slot].staging_buf == nil)
	testing.expect_value(t, cancel(&pool, img_d.ticket), Status.Ok)
	cd := counters()
	testing.expect_value(t, cd.locks, u64(0))
	testing.expect_value(t, cd.upload_calls, u64(0))
	testing.expect_value(t, cd.staging_alloc, u64(0))
	testing.expect_value(t, cd.staging_reuse, u64(0))
	testing.expect_value(t, cd.staging_evict, u64(0))

	// Acquire Copy, verify Full rejection and Busy destroy leave staging untouched, plus target aliasing on staging_buf.
	img_c, stc := acquire(&pool, Buffer(copy_src), .Allow_Copy)
	testing.expect_value(t, stc, Status.Ok)
	_, st_full := acquire(&pool, Buffer(copy_src), .Allow_Copy)
	testing.expect_value(t, st_full, Status.Full)
	testing.expect_value(t, destroy(&pool), Status.Busy)

	// Create a renderable texture view on the same staging_buf (if Linear) and verify observe_draw rejects .Target.
	lease := &n.leases[img_c.ticket.slot]
	if lease.staging_buf != nil {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 16, 16, false)
		td->setUsage({.RenderTarget, .ShaderRead})
		td->setStorageMode(.Shared)
		td->setCpuCacheMode(.WriteCombined)
		alias_tex := lease.staging_buf->newTextureWithDescriptor(td, 0, 64)
		if testing.expect(t, alias_tex != nil) {
			c_tmp: gt.Color
			k_tmp: gt.Command
			testing.expect_value(t, gt.make_color(&f, &c_tmp, {16, 16}, .Shared), gt.Status.Ok)
			testing.expect_value(t, gt.begin(&f, &k_tmp, &c_tmp, {16, 16}), gt.Status.Ok)
			testing.expect_value(t, draw_preflight(n, lease, r, gt.handle(&k_tmp), (^gpu.Target)(alias_tex), .Straight), dec.Draw_Fail.Target)
			gt.discard(&k_tmp)
			gt.release_color(&c_tmp)
			alias_tex->release()
		}
	}

	// Bound NotEnqueued discard+cancel parks entry Idle for reuse.
	c_bound: gt.Color
	k_bound: gt.Command
	testing.expect_value(t, gt.make_color(&f, &c_bound, {16, 16}, .Shared), gt.Status.Ok)
	testing.expect_value(t, gt.begin(&f, &k_bound, &c_bound, {16, 16}), gt.Status.Ok)
	_, ost_b := gt.open(&k_bound, .Clear, gpu.Clear_Color{0, 0, 0, 1})
	testing.expect_value(t, ost_b, gt.Status.Ok)
	gt.end(&k_bound)
	testing.expect_value(t, draw(&pool, img_c.ticket, r, gt.handle(&k_bound), gt.target(&c_bound), .Straight), Status.Ok)
	testing.expect_value(t, gt.discard(&k_bound), gt.Status.Ok)
	gt.release_color(&c_bound)
	testing.expect_value(t, cancel(&pool, img_c.ticket), Status.Ok)
	testing.expect_value(t, n.staging.idle_count, u64(1))

	// Mutate caller backing bytes in-place at the SAME CVPixelBuffer address -> must upload fresh pixels (no pointer cache).
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			px := opt_pixel(x, y, 88)
			copy(b_copy.data[y * 64 + x * 4:][:4], px[:])
		}
	}
	img_fresh, stf := acquire(&pool, Buffer(copy_src), .Allow_Copy)
	testing.expect_value(t, stf, Status.Ok)
	out_fresh, okf := draw_and_readback(t, &f, &pool, img_fresh.ticket, {16, 16})
	if okf {check_exact_pixels(t, "same_ptr_mutated", out_fresh, 16, 16, 88)}
	delete(out_fresh)

	// Steady-state zero Odin heap allocation check during Copy acquire/draw/poll.
	c_steady: gt.Color
	k_steady: gt.Command
	testing.expect_value(t, gt.make_color(&f, &c_steady, {16, 16}, .Shared), gt.Status.Ok)
	defer gt.release_color(&c_steady)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	saved := context.allocator
	for _ in 0 ..< 4 {
		context.allocator = mem.tracking_allocator(&track)
		im, st_s := acquire(&pool, Buffer(copy_src), .Allow_Copy)
		context.allocator = saved
		testing.expect_value(t, st_s, Status.Ok)
		testing.expect_value(t, gt.begin(&f, &k_steady, &c_steady, {16, 16}), gt.Status.Ok)
		_, _ = gt.open(&k_steady, .Clear, gpu.Clear_Color{0, 0, 0, 1})
		gt.end(&k_steady)
		context.allocator = mem.tracking_allocator(&track)
		st_d := draw(&pool, im.ticket, r, gt.handle(&k_steady), gt.target(&c_steady), .Straight)
		context.allocator = saved
		testing.expect_value(t, st_d, Status.Ok)
		testing.expect_value(t, gt.commit(&k_steady), gt.Status.Ok)
		testing.expect_value(t, gt.wait(&k_steady), gt.Status.Ok)
		gt.close(&k_steady)
		context.allocator = mem.tracking_allocator(&track)
		st_p := poll(&pool, im.ticket)
		context.allocator = saved
		testing.expect_value(t, st_p, Status.Ok)
	}
	testing.expect_value(t, track.total_allocation_count, 0)

	// Destroy releases all Idle entries; same-address reinit gets fresh epoch & 0 staging entries.
	old_ticket := img_fresh.ticket
	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())

	testing.expect_value(t, init(&pool, r, 1), Status.Ok)
	testing.expect_value(t, cancel(&pool, old_ticket), Status.Owner)
	testing.expect_value(t, native_of(&pool).staging.idle_count, u64(0))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	staging_balanced(t, counters())
}
