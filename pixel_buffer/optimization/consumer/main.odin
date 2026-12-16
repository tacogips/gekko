#+build darwin
package main

// External public-API Metal acceptance consumer for the bounded linear Copy staging optimization.
// Uses only gekko:pixel_buffer public API, gpu, and gputest (no Metal or CoreVideo imports here).

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "../../../gpu"
import gt "../../../gputest"
import pb "../../"

TOLERANCE :: 2
BLACK :: gpu.Clear_Color{0, 0, 0, 1}

passed, failed: int
validation_printed: bool

report :: proc(name: string, ok: bool, format: string = "", args: ..any) {
	detail := fmt.tprintf(format, ..args)
	if ok {
		passed += 1
		fmt.printfln("CASE %s PASS %s", name, detail)
	} else {
		failed += 1
		fmt.printfln("CASE %s FAIL %s", name, detail)
	}
}

Env :: struct {
	f:    gt.Fixture,
	r:    ^gpu.Renderer,
	pool: pb.Pool,
}

Frame :: struct {
	c:    gt.Color,
	k:    gt.Command,
	size: [2]int,
	live: bool,
	made: bool,
}

env_start :: proc(e: ^Env, capacity: int) -> bool {
	if gt.init(&e.f) != .Ok {return false}
	e.r = gt.renderer(&e.f)
	return pb.init(&e.pool, e.r, capacity) == .Ok
}

env_stop :: proc(e: ^Env, stage: string) -> pb.Status {
	st := pb.destroy(&e.pool)
	m := gt.memory(&e.f)
	fmt.printfln("MEM stage=%s device_allocated=%d valid=%v", stage, m.device_allocated, m.device_valid)
	gt.destroy(&e.f)
	return st
}

print_validation :: proc(e: ^Env, fr: ^Frame) {
	if validation_printed {return}
	validation_printed = true
	fmt.printfln(
		"VALIDATION device_class=%s command_class=%s",
		class_name(rawptr(gpu.borrow_device(e.r))),
		class_name(rawptr(gt.handle(&fr.k))),
	)
}

frame_begin :: proc(e: ^Env, fr: ^Frame, size: [2]int, clear: gpu.Clear_Color) -> bool {
	fr.size = size
	if gt.make_color(&e.f, &fr.c, size, .Shared) != .Ok {return false}
	fr.made = true
	if gt.begin(&e.f, &fr.k, &fr.c, size) != .Ok {return false}
	fr.live = true
	print_validation(e, fr)
	if _, st := gt.open(&fr.k, .Clear, clear); st != .Ok {return false}
	return gt.end(&fr.k) == .Ok
}

frame_draw :: proc(e: ^Env, fr: ^Frame, t: pb.Ticket, alpha: pb.Alpha) -> pb.Status {
	return pb.draw(&e.pool, t, e.r, gt.handle(&fr.k), gt.target(&fr.c), alpha)
}

frame_draw_region :: proc(e: ^Env, fr: ^Frame, t: pb.Ticket, alpha: pb.Alpha, reg: pb.Region) -> (pb.Status, bool) {
	return pb.draw_region(&e.pool, t, e.r, gt.handle(&fr.k), gt.target(&fr.c), alpha, reg)
}

frame_submit :: proc(fr: ^Frame) -> bool {
	if gt.stage_bgra(&fr.k, fr.size) != .Ok {return false}
	return gt.commit(&fr.k) == .Ok
}

frame_finish :: proc(fr: ^Frame) -> []u8 {
	bytes: []u8
	if gt.wait(&fr.k) == .Ok {
		b, st := gt.take_bgra(&fr.k)
		if st == .Ok {bytes = b}
	}
	gt.close(&fr.k)
	fr.live = false
	gt.release_color(&fr.c)
	fr.made = false
	return bytes
}

frame_abort :: proc(fr: ^Frame) {
	if fr.live {gt.discard(&fr.k)}
	fr.live = false
	if fr.made {gt.release_color(&fr.c)}
	fr.made = false
}

check_exact :: proc(case_name: string, got: []u8, w, h, seed: int) -> (bad: int) {
	if len(got) != w * h * 4 {
		fmt.printfln("MISMATCH case=%s length got=%d want=%d", case_name, len(got), w * h * 4)
		return -1
	}
	reported := false
	for y in 0 ..< h {
		for x in 0 ..< w {
			want := pattern(x, y, seed, 255)
			px := got[(y * w + x) * 4:][:4]
			if px[0] != want[0] || px[1] != want[1] || px[2] != want[2] || px[3] != want[3] {
				bad += 1
				if !reported {
					reported = true
					fmt.printfln(
						"MISMATCH case=%s (%d,%d) got=[%d,%d,%d,%d] want=[%d,%d,%d,%d]",
						case_name, x, y, px[0], px[1], px[2], px[3], want[0], want[1], want[2], want[3],
					)
				}
			}
		}
	}
	return
}

// Bilinear oracle for scaled sampling over opaque source.
check_scaled :: proc(case_name: string, got: []u8, sw, sh, tw, th, seed: int) -> (bad: int) {
	if len(got) != tw * th * 4 {return -1}
	reported := false
	for y in 0 ..< th {
		v := (f64(y) + 0.5) / f64(th) * f64(sh) - 0.5
		y0 := int(math.floor(v))
		fy := v - f64(y0)
		for x in 0 ..< tw {
			u := (f64(x) + 0.5) / f64(tw) * f64(sw) - 0.5
			x0 := int(math.floor(u))
			fx := u - f64(x0)
			want: [4]f64
			for j in 0 ..< 2 {
				for i in 0 ..< 2 {
					ix := clamp(x0 + i, 0, sw - 1)
					iy := clamp(y0 + j, 0, sh - 1)
					wt := (1 - fx if i == 0 else fx) * (1 - fy if j == 0 else fy)
					p := pattern(ix, iy, seed, 255)
					for c in 0 ..< 4 {want[c] += wt * f64(p[c])}
				}
			}
			px := got[(y * tw + x) * 4:][:4]
			diff := false
			for c in 0 ..< 4 {
				if math.abs(f64(px[c]) - clamp(want[c], 0, 255)) > TOLERANCE {diff = true}
			}
			if diff {
				bad += 1
				if !reported {
					reported = true
					fmt.printfln("MISMATCH case=%s (%d,%d) got=[%d,%d,%d,%d]", case_name, x, y, px[0], px[1], px[2], px[3])
				}
			}
		}
	}
	return
}

// Orientation oracle for draw_region over opaque source (exact 1:1 when destination matches oriented dims).
check_oriented :: proc(case_name: string, got: []u8, sw, sh, tw, th, seed: int, orient: pb.Orientation) -> (bad: int) {
	if len(got) != tw * th * 4 {return -1}
	reported := false
	for y in 0 ..< th {
		for x in 0 ..< tw {
			u := (f64(x) + 0.5) / f64(tw)
			v := (f64(y) + 0.5) / f64(th)
			for _ in 0 ..< int(orient) % 4 {u, v = v, 1 - u}
			if int(orient) >= 4 {u = 1 - u}
			sx := clamp(int(math.floor(u * f64(sw))), 0, sw - 1)
			sy := clamp(int(math.floor(v * f64(sh))), 0, sh - 1)
			want := pattern(sx, sy, seed, 255)
			px := got[(y * tw + x) * 4:][:4]
			if px[0] != want[0] || px[1] != want[1] || px[2] != want[2] || px[3] != want[3] {
				bad += 1
				if !reported {
					reported = true
					fmt.printfln("MISMATCH case=%s orient=%v (%d,%d) got=[%d,%d,%d,%d] want=[%d,%d,%d,%d]",
						case_name, orient, x, y, px[0], px[1], px[2], px[3], want[0], want[1], want[2], want[3])
				}
			}
		}
	}
	return
}

run_copy_frame :: proc(e: ^Env, w, h, pitch, seed: int) -> (bytes: []u8, path: pb.Path, ok: bool) {
	b: Backing
	src := make_bytes_exact(&b, w, h, pitch, seed, 255)
	defer delete(b.data)
	if src == nil {return nil, .None, false}
	img, st := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
	release_cv(src)
	if st != .Ok || img.path != .Copy || img.size != {w, h} {return nil, img.path, false}
	if b.released != 0 {return nil, img.path, false}
	fr: Frame
	if !frame_begin(e, &fr, {w, h}, BLACK) {
		frame_abort(&fr)
		_ = pb.cancel(&e.pool, img.ticket)
		return nil, img.path, false
	}
	if frame_draw(e, &fr, img.ticket, .Straight) != .Ok {
		frame_abort(&fr)
		_ = pb.cancel(&e.pool, img.ticket)
		return nil, img.path, false
	}
	if !frame_submit(&fr) {
		frame_abort(&fr)
		_ = pb.cancel(&e.pool, img.ticket)
		return nil, img.path, false
	}
	bytes = frame_finish(&fr)
	if pb.poll(&e.pool, img.ticket) != .Ok {
		delete(bytes)
		return nil, img.path, false
	}
	if b.released != 1 {
		delete(bytes)
		return nil, img.path, false
	}
	return bytes, img.path, true
}

// 1. Reused entry with completely changed pixels (Mutation 4 target).
case_reused_changed_pixels :: proc() {
	pb.reset_counters()
	e: Env
	if !env_start(&e, 2) {
		report("reused_changed_pixels", false, "init failed")
		return
	}
	defer _ = env_stop(&e, "after_reused_changed_pixels")

	c0 := pb.counters()
	b1, _, ok1 := run_copy_frame(&e, 128, 96, 128 * 4, 1)
	defer delete(b1)
	bad1 := check_exact("reused_changed_pixels_f1", b1, 128, 96, 1) if ok1 else -1

	b2, _, ok2 := run_copy_frame(&e, 128, 96, 128 * 4, 2)
	defer delete(b2)
	bad2 := check_exact("reused_changed_pixels", b2, 128, 96, 2) if ok2 else -1
	c1 := pb.counters()

	cnt_ok := true
	when pb.COUNTERS {
		cnt_ok = (c1.staging_alloc - c0.staging_alloc == 1) &&
			(c1.staging_reuse - c0.staging_reuse == 1) &&
			(c1.upload_made - c0.upload_made == 2) &&
			(c1.upload_released - c0.upload_released == 2)
		if gpu.unified_memory(e.r) {
			cnt_ok &&= (c1.staging_linear_uploads - c0.staging_linear_uploads == 2)
		}
	} else {
		_ = c0
		_ = c1
	}
	report("reused_changed_pixels", ok1 && ok2 && bad1 == 0 && bad2 == 0 && cnt_ok,
		"bad1=%d bad2=%d alloc=%d reuse=%d", bad1, bad2, c1.staging_alloc - c0.staging_alloc, c1.staging_reuse - c0.staging_reuse)
}

// 2. Multiple in-flight tickets with reverse retirement and immediate reuse of retired slot.
case_multi_inflight_reverse_retire :: proc() {
	pb.reset_counters()
	e: Env
	if !env_start(&e, 3) {
		report("multi_inflight_reverse_retire", false, "init failed")
		return
	}
	defer _ = env_stop(&e, "after_multi_inflight")

	w, h :: 96, 64
	pitch :: w * 4
	backings: [4]Backing
	defer for &b in backings {delete(b.data)}

	seeds := [4]int{10, 20, 30, 40}
	imgs: [4]pb.Image
	frs: [4]Frame

	ok := true
	// Acquire and draw A, B, C onto 3 distinct targets/commands.
	for i in 0 ..< 3 {
		src := make_bytes_exact(&backings[i], w, h, pitch, seeds[i], 255)
		if src == nil {ok = false; break}
		st: pb.Status
		imgs[i], st = pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		release_cv(src)
		ok &&= st == .Ok && imgs[i].path == .Copy
		ok &&= frame_begin(&e, &frs[i], {w, h}, BLACK)
		ok &&= frame_draw(&e, &frs[i], imgs[i].ticket, .Straight) == .Ok
	}

	// Submit/wait/readback/poll B (index 1) first while A and C remain bound.
	ok &&= frame_submit(&frs[1])
	bytes_b := frame_finish(&frs[1])
	defer delete(bytes_b)
	ok &&= pb.poll(&e.pool, imgs[1].ticket) == .Ok
	bad_b := check_exact("multi_inflight_B", bytes_b, w, h, seeds[1])

	// Acquire D (index 3): must reuse B's retired entry without touching A or C.
	c_before_d := pb.counters()
	src_d := make_bytes_exact(&backings[3], w, h, pitch, seeds[3], 255)
	st_d: pb.Status
	imgs[3], st_d = pb.acquire(&e.pool, pb.Buffer(src_d), .Allow_Copy)
	release_cv(src_d)
	ok &&= st_d == .Ok && imgs[3].path == .Copy
	c_after_d := pb.counters()
	reuse_ok := true
	when pb.COUNTERS {
		reuse_ok = (c_after_d.staging_reuse - c_before_d.staging_reuse == 1) &&
			(c_after_d.staging_alloc - c_before_d.staging_alloc == 0)
	} else {
		_ = c_before_d
		_ = c_after_d
	}
	ok &&= frame_begin(&e, &frs[3], {w, h}, BLACK)
	ok &&= frame_draw(&e, &frs[3], imgs[3].ticket, .Straight) == .Ok

	// Submit/wait/readback/poll D, C, A (reverse order); A and C must still match original patterns.
	order := [3]int{3, 2, 0}
	bads: [4]int
	bads[1] = bad_b
	for idx in order {
		ok &&= frame_submit(&frs[idx])
		bytes := frame_finish(&frs[idx])
		bads[idx] = check_exact("multi_inflight_rev", bytes, w, h, seeds[idx])
		delete(bytes)
		ok &&= pb.poll(&e.pool, imgs[idx].ticket) == .Ok
	}
	report("multi_inflight_reverse_retire", ok && reuse_ok && bads[0] == 0 && bads[1] == 0 && bads[2] == 0 && bads[3] == 0,
		"badA=%d badB=%d badC=%d badD=%d reuse_ok=%v", bads[0], bads[1], bads[2], bads[3], reuse_ok)
}

// 3. Alternating sizes and LRU eviction at capacity 2 and capacity 1.
case_alternating_sizes_lru :: proc() {
	// Capacity 2: 2 sizes -> 0 evictions, steady hits; 3rd size -> evict LRU.
	pb.reset_counters()
	e2: Env
	if !env_start(&e2, 2) {
		report("alternating_sizes_cap2", false, "init failed")
		return
	}
	c0 := pb.counters()
	b0, _, ok0 := run_copy_frame(&e2, 64, 48, 64 * 4, 1)
	b1, _, ok1 := run_copy_frame(&e2, 80, 60, 80 * 4, 2)
	b2, _, ok2 := run_copy_frame(&e2, 64, 48, 64 * 4, 3)
	b3, _, ok3 := run_copy_frame(&e2, 80, 60, 80 * 4, 4)
	c_mid := pb.counters()
	b4, _, ok4 := run_copy_frame(&e2, 96, 48, 96 * 4, 5)
	c1 := pb.counters()
	st2 := env_stop(&e2, "after_alt_cap2")
	bad := check_exact("alt2_0", b0, 64, 48, 1) + check_exact("alt2_1", b1, 80, 60, 2) +
		check_exact("alt2_2", b2, 64, 48, 3) + check_exact("alt2_3", b3, 80, 60, 4) +
		check_exact("alt2_4", b4, 96, 48, 5)
	delete(b0); delete(b1); delete(b2); delete(b3); delete(b4)
	cnt_ok := true
	when pb.COUNTERS {
		cnt_ok = (c_mid.staging_evict - c0.staging_evict == 0) &&
			(c_mid.staging_reuse - c0.staging_reuse == 2) &&
			(c1.staging_evict - c_mid.staging_evict == 1) &&
			(c1.staging_high_water_entries == 2)
	} else {
		_ = c0; _ = c_mid; _ = c1
	}
	report("alternating_sizes_cap2", ok0 && ok1 && ok2 && ok3 && ok4 && st2 == .Ok && bad == 0 && cnt_ok,
		"bad=%d evict=%d hw=%d", bad, c1.staging_evict, c1.staging_high_water_entries)

	// Capacity 1: alternate 1920x1080 and 1280x720.
	pb.reset_counters()
	e1: Env
	if !env_start(&e1, 1) {
		report("alternating_sizes_cap1", false, "init failed")
		return
	}
	f0, _, aok0 := run_copy_frame(&e1, 1920, 1080, 1920 * 4, 11)
	f1, _, aok1 := run_copy_frame(&e1, 1280, 720, 1280 * 4, 12)
	f2, _, aok2 := run_copy_frame(&e1, 1920, 1080, 1920 * 4, 13)
	cc := pb.counters()
	st1 := env_stop(&e1, "after_alt_cap1")
	abad := check_exact("alt1_0", f0, 1920, 1080, 11) + check_exact("alt1_1", f1, 1280, 720, 12) +
		check_exact("alt1_2", f2, 1920, 1080, 13)
	delete(f0); delete(f1); delete(f2)
	acnt := true
	when pb.COUNTERS {
		acnt = (cc.staging_high_water_entries == 1) && (cc.staging_evict == 2)
	} else {
		_ = cc
	}
	report("alternating_sizes_cap1", aok0 && aok1 && aok2 && st1 == .Ok && abad == 0 && acnt,
		"bad=%d evict=%d hw=%d", abad, cc.staging_evict, cc.staging_high_water_entries)
}

// 4. Padded rows & exact-span linear copy, scaling, and all 8 draw_region orientations (Mutation 5 target).
case_padded_exact_span :: proc() {
	pb.reset_counters()
	e: Env
	if !env_start(&e, 2) {
		report("padded_exact_span", false, "init failed")
		return
	}
	defer _ = env_stop(&e, "after_padded_exact_span")

	Case_Spec :: struct {
		name:  string,
		w, h:  int,
		pitch: int,
		seed:  int,
	}
	specs := [?]Case_Spec{
		{"padded_exact_span_1x1", 1, 1, 4, 1},
		{"padded_exact_span_3x2", 3, 2, 12, 2},        // src_pitch 12 < dst_pitch 16
		{"padded_exact_span_5x3", 5, 3, 32, 3},        // src_pitch 32 == dst_pitch 32 > row 20
		{"padded_exact_span_7x5", 7, 5, 32, 4},        // Mutation 5 anchor: dst_pitch 32, row 28
		{"padded_exact_span_7x5_tight", 7, 5, 28, 5},  // src_pitch 28 < dst_pitch 32
		{"padded_exact_span_13x11", 13, 11, 68, 6},    // src_pitch 68 > dst_pitch 64
		{"padded_exact_span_1080p", 1920, 1080, 7744, 7}, // src_pitch 7744 > dst_pitch 7680
	}
	for s in specs {
		bytes, _, ok := run_copy_frame(&e, s.w, s.h, s.pitch, s.seed)
		bad := check_exact(s.name, bytes, s.w, s.h, s.seed) if ok else -1
		delete(bytes)
		report(s.name, ok && bad == 0, "size=%dx%d pitch=%d bad=%d", s.w, s.h, s.pitch, bad)
	}

	// Scaled bilinear readback on padded exact-span 7x5 -> 21x15.
	{
		b: Backing
		src := make_bytes_exact(&b, 7, 5, 32, 8, 255)
		defer delete(b.data)
		img, st := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		release_cv(src)
		fr: Frame
		ok := st == .Ok && img.path == .Copy && frame_begin(&e, &fr, {21, 15}, BLACK) &&
			frame_draw(&e, &fr, img.ticket, .Straight) == .Ok && frame_submit(&fr)
		bytes := frame_finish(&fr)
		ok &&= pb.poll(&e.pool, img.ticket) == .Ok
		bad := check_scaled("padded_scaled_7x5", bytes, 7, 5, 21, 15, 8) if ok else -1
		delete(bytes)
		report("padded_scaled_7x5", ok && bad == 0, "bad=%d", bad)
	}

	// All 8 draw_region orientations on exact-span padded 7x5 (pitch 32).
	{
		all_ok := true
		total_bad := 0
		for oi in 0 ..< 8 {
			orient := pb.Orientation(oi)
			rot := (oi % 4) == 1 || (oi % 4) == 3
			tw := 5 if rot else 7
			th := 7 if rot else 5
			b: Backing
			src := make_bytes_exact(&b, 7, 5, 32, 30 + oi, 255)
			img, st := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
			release_cv(src)
			fr: Frame
			reg := pb.Region {
				destination = {0, 0, i64(tw), i64(th)},
				clip        = {0, 0, i64(tw), i64(th)},
				orientation = orient,
			}
			ok := st == .Ok && img.path == .Copy && frame_begin(&e, &fr, {tw, th}, BLACK)
			if ok {
				dst, enc := frame_draw_region(&e, &fr, img.ticket, .Straight, reg)
				ok = dst == .Ok && enc && frame_submit(&fr)
			}
			bytes := frame_finish(&fr)
			ok &&= pb.poll(&e.pool, img.ticket) == .Ok
			if ok {
				total_bad += check_oriented("padded_orient_7x5", bytes, 7, 5, tw, th, 30 + oi, orient)
			} else {
				all_ok = false
			}
			delete(bytes)
			delete(b.data)
		}
		report("padded_region_8_orientations", all_ok && total_bad == 0, "bad=%d", total_bad)
	}
}

// 5. Idle 64 MiB cap (multi-victim LRU eviction) and oversize (>64 MiB) immediate release.
case_oversize_and_idle_cap :: proc() {
	pb.reset_counters()
	e: Env
	if !env_start(&e, 3) {
		report("oversize_and_idle_cap", false, "init failed")
		return
	}
	defer _ = env_stop(&e, "after_oversize_and_idle_cap")

	// Two 3840x2160 frames (2 * 33,177,600 = 66,355,200 <= 64 MiB) both park idle.
	// Use two simultaneous in-flight 4K frames so two distinct staging entries are created and parked.
	b0, b1: Backing
	defer delete(b0.data)
	defer delete(b1.data)
	s0 := make_bytes_exact(&b0, 3840, 2160, 3840 * 4, 1, 255)
	s1 := make_bytes_exact(&b1, 3840, 2160, 3840 * 4, 2, 255)
	img0, st0 := pb.acquire(&e.pool, pb.Buffer(s0), .Allow_Copy)
	img1, st1 := pb.acquire(&e.pool, pb.Buffer(s1), .Allow_Copy)
	release_cv(s0); release_cv(s1)
	ok := st0 == .Ok && st1 == .Ok
	ok &&= pb.cancel(&e.pool, img0.ticket) == .Ok
	ok &&= pb.cancel(&e.pool, img1.ticket) == .Ok
	c_two4k := pb.counters()

	// Now acquire + draw + retire 4096x4096 (exact 64 MiB): retiring must evict BOTH idle 4K entries.
	bytes_64m, _, ok_64m := run_copy_frame(&e, 4096, 4096, 4096 * 4, 3)
	bad_64m := check_exact("cap_4096x4096", bytes_64m, 4096, 4096, 3) if ok_64m else -1
	delete(bytes_64m)
	c_64m := pb.counters()

	// Now acquire + draw + retire 5120x4096 (80 MiB > 64 MiB): must release immediately on retirement.
	bytes_80m, _, ok_80m := run_copy_frame(&e, 5120, 4096, 5120 * 4, 4)
	bad_80m := check_exact("oversize_5120x4096", bytes_80m, 5120, 4096, 4) if ok_80m else -1
	delete(bytes_80m)
	c_80m := pb.counters()

	m_hw := gt.memory(&e.f)
	fmt.printfln("MEM stage=high_water device_allocated=%d valid=%v", m_hw.device_allocated, m_hw.device_valid)

	cnt_ok := true
	when pb.COUNTERS {
		cnt_ok = (c_two4k.staging_alloc == 2) &&
			(c_two4k.staging_evict == 0) &&
			(c_64m.staging_evict == 2) &&
			(c_64m.staging_release == 2) &&
			(c_80m.staging_release == c_64m.staging_release + 1) &&
			(c_80m.staging_evict == c_64m.staging_evict)
	} else {
		_ = c_two4k; _ = c_64m; _ = c_80m
	}
	report("oversize_and_idle_cap", ok && ok_64m && ok_80m && bad_64m == 0 && bad_80m == 0 && cnt_ok,
		"bad64=%d bad80=%d evict=%d rel=%d", bad_64m, bad_80m, c_80m.staging_evict, c_80m.staging_release)
}

// 6. Non-caching by raw pointer, discard/cancel reuse, Direct preservation, Full/Busy, reinit, teardown balance (Mutation 6 target).
case_lifecycle_direct_and_teardown :: proc() {
	pb.reset_counters()
	e: Env
	if !env_start(&e, 2) {
		report("lifecycle_and_teardown", false, "init failed")
		return
	}

	m0 := gt.memory(&e.f)
	fmt.printfln("MEM stage=before device_allocated=%d valid=%v", m0.device_allocated, m0.device_valid)

	// Non-caching by raw pointer: same CVPixelBuffer address mutated after retirement.
	{
		b: Backing
		src := make_bytes_exact(&b, 64, 48, 64 * 4, 100, 255)
		defer delete(b.data)
		defer release_cv(src)
		img1, st1 := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		fr1: Frame
		ok1 := st1 == .Ok && frame_begin(&e, &fr1, {64, 48}, BLACK) &&
			frame_draw(&e, &fr1, img1.ticket, .Straight) == .Ok && frame_submit(&fr1)
		out1 := frame_finish(&fr1)
		ok1 &&= pb.poll(&e.pool, img1.ticket) == .Ok
		bad1 := check_exact("non_ptr_f1", out1, 64, 48, 100) if ok1 else -1
		delete(out1)

		// Mutate backing in place and re-acquire the exact same CVPixelBuffer pointer.
		refill_bytes_exact(&b, 64, 48, 64 * 4, 200, 255)
		img2, st2 := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		fr2: Frame
		ok2 := st2 == .Ok && frame_begin(&e, &fr2, {64, 48}, BLACK) &&
			frame_draw(&e, &fr2, img2.ticket, .Straight) == .Ok && frame_submit(&fr2)
		out2 := frame_finish(&fr2)
		ok2 &&= pb.poll(&e.pool, img2.ticket) == .Ok
		bad2 := check_exact("non_ptr_f2", out2, 64, 48, 200) if ok2 else -1
		delete(out2)
		report("non_pointer_caching", ok1 && ok2 && bad1 == 0 && bad2 == 0, "bad1=%d bad2=%d", bad1, bad2)
	}

	// Ready cancel & Bound discard+cancel park entry for reuse.
	{
		c0 := pb.counters()
		b: Backing
		src := make_bytes_exact(&b, 64, 48, 64 * 4, 300, 255)
		defer delete(b.data)
		defer release_cv(src)
		i1, s1 := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		ok := s1 == .Ok && pb.cancel(&e.pool, i1.ticket) == .Ok
		i2, s2 := pb.acquire(&e.pool, pb.Buffer(src), .Allow_Copy)
		fr: Frame
		ok &&= s2 == .Ok && frame_begin(&e, &fr, {64, 48}, BLACK) &&
			frame_draw(&e, &fr, i2.ticket, .Straight) == .Ok
		frame_abort(&fr)
		ok &&= pb.cancel(&e.pool, i2.ticket) == .Ok
		c1 := pb.counters()
		cnt_ok := true
		when pb.COUNTERS {
			cnt_ok = (c1.staging_reuse - c0.staging_reuse == 2) && (c1.staging_alloc - c0.staging_alloc == 0)
		} else {
			_ = c0; _ = c1
		}
		report("discard_and_cancel_reuse", ok && cnt_ok, "reuse+%d alloc+%d", c1.staging_reuse - c0.staging_reuse, c1.staging_alloc - c0.staging_alloc)
	}

	// Direct preservation & non-IOSurface Direct_Only rejection & Full/Busy.
	{
		c0 := pb.counters()
		surf := make_surface(64, 48, 77, 255)
		img, st := pb.acquire(&e.pool, pb.Buffer(surf), .Direct_Only)
		release_cv(surf)
		fr: Frame
		ok := st == .Ok && img.path == .Direct && frame_begin(&e, &fr, {64, 48}, BLACK) &&
			frame_draw(&e, &fr, img.ticket, .Straight) == .Ok && frame_submit(&fr)
		bytes := frame_finish(&fr)
		ok &&= pb.poll(&e.pool, img.ticket) == .Ok
		bad := check_exact("direct_preserved", bytes, 64, 48, 77) if ok else -1
		delete(bytes)
		c1 := pb.counters()

		b: Backing
		ns := make_bytes_exact(&b, 32, 32, 32 * 4, 88, 255)
		_, ns_st := pb.acquire(&e.pool, pb.Buffer(ns), .Direct_Only)
		c2 := pb.counters()

		// Fill pool to capacity (2) -> 3rd acquire is Full, destroy is Busy.
		t1, a1 := pb.acquire(&e.pool, pb.Buffer(ns), .Allow_Copy)
		t2, a2 := pb.acquire(&e.pool, pb.Buffer(ns), .Allow_Copy)
		_, a3 := pb.acquire(&e.pool, pb.Buffer(ns), .Allow_Copy)
		busy_st := pb.destroy(&e.pool)
		ok_rel := pb.cancel(&e.pool, t1.ticket) == .Ok && pb.cancel(&e.pool, t2.ticket) == .Ok
		old_tk := t1.ticket
		release_cv(ns)
		delete(b.data)

		dir_ok := true
		when pb.COUNTERS {
			dir_ok = (c1.locks - c0.locks == 0) && (c1.upload_calls - c0.upload_calls == 0) &&
				(c1.staging_alloc - c0.staging_alloc == 0) && (c1.staging_reuse - c0.staging_reuse == 0) &&
				(c2.staging_alloc == c1.staging_alloc)
		} else {
			_ = c0; _ = c1; _ = c2
		}
		report("direct_preservation_and_rejections",
			ok && bad == 0 && dir_ok && ns_st == .Not_Shareable && a1 == .Ok && a2 == .Ok && a3 == .Full && busy_st == .Busy && ok_rel,
			"bad=%d ns=%v full=%v busy=%v", bad, ns_st, a3, busy_st)

		// Destroy -> verify teardown accounting (Mutation 6 target).
		td_st := pb.destroy(&e.pool)
		m_td := gt.memory(&e.f)
		fmt.printfln("MEM stage=after_destroy device_allocated=%d valid=%v", m_td.device_allocated, m_td.device_valid)
		c_td := pb.counters()
		bal := true
		when pb.COUNTERS {
			bal = (c_td.staging_alloc > 0) &&
				(c_td.staging_alloc == c_td.staging_release) &&
				(c_td.staging_bytes_allocated == c_td.staging_bytes_released) &&
				(c_td.upload_made == c_td.upload_released) &&
				(c_td.input_retained == c_td.input_released) &&
				(c_td.command_retained == c_td.command_released)
		} else {
			_ = c_td
		}
		report("teardown_accounting", td_st == .Ok && bal,
			"destroy=%v staging_alloc=%d staging_release=%d staging_bytes=%d/%d upload=%d/%d input=%d/%d cmd=%d/%d",
			td_st, c_td.staging_alloc, c_td.staging_release,
			c_td.staging_bytes_allocated, c_td.staging_bytes_released,
			c_td.upload_made, c_td.upload_released,
			c_td.input_retained, c_td.input_released,
			c_td.command_retained, c_td.command_released)

		// Same-address reinit: old ticket rejected as Owner, new Copy frame works cleanly.
		reinit_ok := pb.init(&e.pool, e.r, 2) == .Ok
		old_st := pb.poll(&e.pool, old_tk)
		rb, _, rok := run_copy_frame(&e, 32, 32, 32 * 4, 99)
		rbad := check_exact("reinit_frame", rb, 32, 32, 99) if rok else -1
		delete(rb)
		td2_st := pb.destroy(&e.pool)
		c_re := pb.counters()
		re_bal := true
		when pb.COUNTERS {
			re_bal = (c_re.staging_alloc == c_re.staging_release) &&
				(c_re.staging_bytes_allocated == c_re.staging_bytes_released)
		} else {
			_ = c_re
		}
		report("reinit_same_address", reinit_ok && old_st == .Owner && rok && rbad == 0 && td2_st == .Ok && re_bal,
			"old=%v bad=%d td2=%v", old_st, rbad, td2_st)
	}
	gt.destroy(&e.f)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	case_reused_changed_pixels()
	case_multi_inflight_reverse_retire()
	case_alternating_sizes_lru()
	case_padded_exact_span()
	case_oversize_and_idle_cap()
	case_lifecycle_direct_and_teardown()

	free_all(context.temp_allocator)
	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	report("odin_allocator_clean", leaks == 0 && bad_frees == 0, "leaks=%d bad_frees=%d", leaks, bad_frees)
	fmt.printfln("CONSUMER cases=%d passed=%d failed=%d leaks=%d bad_frees=%d", passed + failed, passed, failed, leaks, bad_frees)
	if failed > 0 {os.exit(1)}
}
