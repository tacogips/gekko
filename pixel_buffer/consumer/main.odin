#+build darwin
package main

// External acceptance consumer for pixel_buffer. It uses only the public API plus gputest
// for offscreen frames and readback: no native Metal or CoreVideo symbol of the importer.
// Pixel expectations come from independent integer and floating point oracles written here,
// never from the importer or the shader. Every case prints "CASE name PASS|FAIL ..." and the
// run ends with "CONSUMER cases=N passed=N leaks=N". Exit 0 only when all cases pass.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import ObjC "core:sys/darwin/ObjectiveC"
import "../../gpu"
import gt "../../gputest"
import pb "../"

TOLERANCE :: 2

passed, failed: int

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

env_stop :: proc(e: ^Env) -> pb.Status {
	st := pb.destroy(&e.pool)
	// Device memory after the pool is gone and before the fixture releases the device.
	m := gt.memory(&e.f)
	fmt.printfln("MEM stage=after_destroy device_allocated=%d valid=%v", m.device_allocated, m.device_valid)
	gt.destroy(&e.f)
	return st
}

// The Objective-C class of a borrowed Metal object. Under MTL_DEBUG_LAYER=1 the device and
// command buffer classes are MTLDebug* wrappers: that is the runtime evidence of validation.
class_name :: proc(obj: rawptr) -> string {
	if obj == nil {return "<nil>"}
	return string(ObjC.class_getName(ObjC.object_getClass(ObjC.id(obj))))
}

validation_printed: bool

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

frame_submit :: proc(fr: ^Frame) -> bool {
	if gt.stage_bgra(&fr.k, fr.size) != .Ok {return false}
	return gt.commit(&fr.k) == .Ok
}

// Wait, read the packed top-down BGRA bytes and release the frame.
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

BLACK :: gpu.Clear_Color{0, 0, 0, 1}
RED :: gpu.Clear_Color{1, 0, 0, 1}

// ---- independent oracles ----------------------------------------------------------------------

near :: proc(a: u8, b: f64) -> bool {
	return math.abs(f64(a) - clamp(b, 0, 255)) <= TOLERANCE
}

// Exact 1:1 opaque comparison against the integer pattern.
exact_opaque :: proc(got: []u8, w, h, seed: int) -> (bad: int) {
	if len(got) != w * h * 4 {return -1}
	for y in 0 ..< h {
		for x in 0 ..< w {
			want := pattern(x, y, seed, 255)
			for c in 0 ..< 4 {
				if got[(y * w + x) * 4 + c] != want[c] {bad += 1}
			}
		}
	}
	return
}

// Source-over of `alpha` pattern over a bg of bytes (B,G,R,A), straight or premultiplied.
blend_oracle :: proc(got: []u8, w, h, seed: int, alpha: u8, bg: [4]u8, premult: bool) -> (bad: int) {
	if len(got) != w * h * 4 {return -1}
	a := f64(alpha) / 255
	for y in 0 ..< h {
		for x in 0 ..< w {
			src := pattern(x, y, seed, alpha)
			for c in 0 ..< 3 {
				s := f64(src[c])
				d := f64(bg[c])
				want := s * a + d * (1 - a) if !premult else s + d * (1 - a)
				if !near(got[(y * w + x) * 4 + c], want) {bad += 1}
			}
			want_a := 255 * (a + (f64(bg[3]) / 255) * (1 - a))
			if !near(got[(y * w + x) * 4 + 3], want_a) {bad += 1}
		}
	}
	return
}

// Bilinear stretch at pixel centres with clamp to edge, row zero at the top.
scale_oracle :: proc(got: []u8, sw, sh, tw, th, seed: int) -> (bad: int) {
	if len(got) != tw * th * 4 {return -1}
	texel :: proc(x, y, sw, sh, seed, c: int) -> f64 {
		xi := clamp(x, 0, sw - 1)
		yi := clamp(y, 0, sh - 1)
		return f64(pattern(xi, yi, seed, 255)[c])
	}
	for ty in 0 ..< th {
		for tx in 0 ..< tw {
			u := (f64(tx) + 0.5) / f64(tw) * f64(sw) - 0.5
			v := (f64(ty) + 0.5) / f64(th) * f64(sh) - 0.5
			x0 := int(math.floor(u))
			y0 := int(math.floor(v))
			fx := u - f64(x0)
			fy := v - f64(y0)
			for c in 0 ..< 4 {
				t00 := texel(x0, y0, sw, sh, seed, c)
				t10 := texel(x0 + 1, y0, sw, sh, seed, c)
				t01 := texel(x0, y0 + 1, sw, sh, seed, c)
				t11 := texel(x0 + 1, y0 + 1, sw, sh, seed, c)
				want := (t00 * (1 - fx) + t10 * fx) * (1 - fy) + (t01 * (1 - fx) + t11 * fx) * fy
				if !near(got[(ty * tw + tx) * 4 + c], want) {bad += 1}
			}
		}
	}
	return
}

// ---- cases ------------------------------------------------------------------------------------

// Draw one source into a target of `size` and return the readback. The producer reference is
// dropped immediately after acquire.
one_shot :: proc(e: ^Env, src: rawptr, policy: pb.Policy, size: [2]int, clear: gpu.Clear_Color, alpha: pb.Alpha) -> (img: pb.Image, st: pb.Status, bytes: []u8) {
	img, st = pb.acquire(&e.pool, pb.Buffer(src), policy)
	CFRelease(src)
	if st != .Ok {return}
	fr: Frame
	defer frame_abort(&fr)
	if !frame_begin(e, &fr, size, clear) {
		st = .Encoding
		return
	}
	if st = frame_draw(e, &fr, img.ticket, alpha); st != .Ok {return}
	if !frame_submit(&fr) {
		st = .Phase
		return
	}
	bytes = frame_finish(&fr)
	st = pb.poll(&e.pool, img.ticket)
	return
}

case_direct_exact :: proc(e: ^Env) {
	before := pb.counters()
	src := make_surface(7, 5, 1, 255)
	pitch := surface_pitch(src)
	is_surface := has_surface(src)
	img, st, bytes := one_shot(e, src, .Direct_Only, {7, 5}, BLACK, .Straight)
	defer delete(bytes)
	after := pb.counters()
	report("direct_path", st == .Ok && img.path == .Direct && is_surface && img.size == {7, 5}, "status=%v path=%v pitch=%d", st, img.path, pitch)
	report("direct_pixels_exact", exact_opaque(bytes, 7, 5, 1) == 0, "bad=%d", exact_opaque(bytes, 7, 5, 1))
	report("direct_padded_source", pitch > 7 * 4, "pitch=%d row=%d", pitch, 7 * 4)
	report(
		"direct_zero_copy_counters",
		after.locks == before.locks && after.base_reads == before.base_reads && after.upload_calls == before.upload_calls &&
		after.upload_bytes == before.upload_bytes && after.mapping_attempts == before.mapping_attempts + 1,
		"locks+%d base_reads+%d uploads+%d bytes+%d mappings+%d", after.locks - before.locks, after.base_reads - before.base_reads,
		after.upload_calls - before.upload_calls, after.upload_bytes - before.upload_bytes, after.mapping_attempts - before.mapping_attempts,
	)
	report("direct_retire_ok", st == .Ok, "poll=%v", st)
}

// One frame from a Direct (IOSurface) or Copy (padded caller bytes, no surface) source.
shot_path :: proc(
	e: ^Env,
	copy_path: bool,
	w, h, seed: int,
	alpha: u8,
	size: [2]int,
	clear: gpu.Clear_Color,
	mode: pb.Alpha,
) -> (
	st: pb.Status,
	path: pb.Path,
	bytes: []u8,
) {
	b: Backing
	src: rawptr
	policy := pb.Policy.Direct_Only
	if copy_path {
		src = make_bytes(&b, w, h, w * 4 + 12, seed, alpha)
		policy = .Allow_Copy
	} else {
		src = make_surface(w, h, seed, alpha)
	}
	img: pb.Image
	img, st, bytes = one_shot(e, src, policy, size, clear, mode)
	path = img.path
	delete(b.data)
	return
}

PATH_NAMES := [2]string{"direct", "copy"}

// Both paths are checked separately: alpha 0/128/255 in both modes, and transparent preservation.
case_alpha :: proc(e: ^Env) {
	for copy_path in ([?]bool{false, true}) {
		name := PATH_NAMES[int(copy_path)]
		want_path := pb.Path.Copy if copy_path else pb.Path.Direct
		for alpha in ([?]u8{0, 128, 255}) {
			for mode in ([?]pb.Alpha{.Straight, .Premultiplied}) {
				st, path, bytes := shot_path(e, copy_path, 6, 4, 2, alpha, {6, 4}, RED, mode)
				bad := blend_oracle(bytes, 6, 4, 2, alpha, {0, 0, 255, 255}, mode == .Premultiplied)
				report(fmt.tprintf("alpha_%s_%d_%v", name, alpha, mode), st == .Ok && path == want_path && bad == 0, "status=%v path=%v bad=%d", st, path, bad)
				delete(bytes)
			}
		}
		// Alpha preservation: a fully transparent straight source leaves the red background alone.
		st, _, bytes := shot_path(e, copy_path, 3, 3, 4, 0, {3, 3}, RED, .Straight)
		same := st == .Ok && len(bytes) == 36
		for i in 0 ..< len(bytes) / 4 {
			if bytes[i * 4] != 0 || bytes[i * 4 + 1] != 0 || bytes[i * 4 + 2] != 255 || bytes[i * 4 + 3] != 255 {same = false}
		}
		report(
			"alpha_zero_straight_preserves_target" if !copy_path else "copy_alpha_zero_straight_preserves_target",
			same,
			"status=%v",
			st,
		)
		delete(bytes)
	}
}

case_scaling :: proc(e: ^Env) {
	for copy_path in ([?]bool{false, true}) {
		st, path, bytes := shot_path(e, copy_path, 4, 3, 3, 255, {9, 5}, BLACK, .Straight)
		bad := scale_oracle(bytes, 4, 3, 9, 5, 3)
		want_path := pb.Path.Copy if copy_path else pb.Path.Direct
		report(
			"nonsquare_scale_bilinear" if !copy_path else "copy_nonsquare_scale_bilinear",
			st == .Ok && path == want_path && bad == 0,
			"status=%v path=%v bad=%d tolerance=%d",
			st,
			path,
			bad,
			TOLERANCE,
		)
		delete(bytes)
	}
}

case_copy :: proc(e: ^Env) {
	before := pb.counters()
	b: Backing
	src := make_bytes(&b, 5, 3, 32, 5, 255)
	has := has_surface(src)
	_, st1 := pb.acquire(&e.pool, pb.Buffer(src), .Direct_Only)
	report("copy_requires_opt_in", !has && st1 == .Not_Shareable, "surface=%v status=%v", has, st1)
	img, st, bytes := one_shot(e, src, .Allow_Copy, {5, 3}, BLACK, .Straight)
	// one_shot released the producer's reference. The pool released its own at poll.
	after := pb.counters()
	report("copy_path_and_pixels", st == .Ok && img.path == .Copy && exact_opaque(bytes, 5, 3, 5) == 0, "status=%v path=%v bad=%d", st, img.path, exact_opaque(bytes, 5, 3, 5))
	report(
		"copy_counters_explicit",
		after.locks == before.locks + 1 && after.unlocks == before.unlocks + 1 && after.upload_calls == before.upload_calls + 1 &&
		after.upload_bytes == before.upload_bytes + 5 * 4 * 3,
		"locks+%d unlocks+%d uploads+%d bytes+%d", after.locks - before.locks, after.unlocks - before.unlocks,
		after.upload_calls - before.upload_calls, after.upload_bytes - before.upload_bytes,
	)
	report("copy_backing_released_once", b.released == 1, "released=%d", b.released)
	delete(bytes)
	delete(b.data)
}

case_lifetime :: proc(e: ^Env) {
	N :: 4
	before := pb.counters()
	imgs: [N]pb.Image
	frames: [N]Frame
	srcs: [N]rawptr
	ok := true
	for i in 0 ..< N {
		srcs[i] = make_surface(8, 6, 10 + i, 255)
		st: pb.Status
		imgs[i], st = pb.acquire(&e.pool, pb.Buffer(srcs[i]))
		CFRelease(srcs[i]) // the producer drops its input immediately
		ok &&= st == .Ok
	}
	extra := make_surface(8, 6, 99, 255)
	_, st_full := pb.acquire(&e.pool, pb.Buffer(extra))
	CFRelease(extra)
	report("lifetime_pool_full", st_full == .Full, "status=%v", st_full)
	mid := pb.counters()
	report("lifetime_live_before_poll", mid.input_retained - mid.input_released >= u64(N), "live=%d", mid.input_retained - mid.input_released)
	for i in 0 ..< N {
		ok &&= frame_begin(e, &frames[i], {8, 6}, BLACK)
		ok &&= frame_draw(e, &frames[i], imgs[i].ticket, .Straight) == .Ok
		ok &&= frame_submit(&frames[i])
	}
	// Retire in reverse order. Several frames were in flight before any wait.
	bad := 0
	for i := N - 1; i >= 0; i -= 1 {
		bytes := frame_finish(&frames[i])
		bad += exact_opaque(bytes, 8, 6, 10 + i)
		delete(bytes)
		ok &&= pb.poll(&e.pool, imgs[i].ticket) == .Ok
	}
	// Reuse after pressure: every slot returns with a higher generation.
	reuse_src := make_surface(8, 6, 50, 255)
	again, st := pb.acquire(&e.pool, pb.Buffer(reuse_src))
	CFRelease(reuse_src)
	report(
		"lifetime_reuse_generation",
		st == .Ok && again.ticket.generation > imgs[again.ticket.slot].ticket.generation,
		"status=%v gen=%d old=%d",
		st,
		again.ticket.generation,
		imgs[again.ticket.slot].ticket.generation,
	)
	report("lifetime_stale_ticket", pb.cancel(&e.pool, imgs[again.ticket.slot].ticket) == .Stale, "")
	pb.cancel(&e.pool, again.ticket)
	after := pb.counters()
	report("lifetime_reverse_retirement", ok && bad == 0, "ok=%v bad=%d", ok, bad)
	report("lifetime_flush_per_retirement", after.flushes >= before.flushes + N, "flushes+%d", after.flushes - before.flushes)
}

case_unsubmitted :: proc(e: ^Env) {
	src := make_surface(4, 4, 7, 255)
	img, _ := pb.acquire(&e.pool, pb.Buffer(src))
	CFRelease(src)
	fr: Frame
	defer frame_abort(&fr)
	ok := frame_begin(e, &fr, {4, 4}, BLACK)
	ok &&= frame_draw(e, &fr, img.ticket, .Straight) == .Ok
	// The frame was encoded but never committed. Polling alone must never abandon it.
	p1 := pb.poll(&e.pool, img.ticket)
	// Only after the host has irrevocably discarded the frame may the Bound slot be cancelled.
	ok &&= gt.discard(&fr.k) == .Ok
	fr.live = false
	cancelled := pb.cancel(&e.pool, img.ticket)
	report("unsubmitted_frame_cancel", ok && p1 == .Pending && cancelled == .Ok, "poll=%v cancel=%v", p1, cancelled)
	// An undrawn image is released by cancel.
	src2 := make_surface(4, 4, 8, 255)
	img2, _ := pb.acquire(&e.pool, pb.Buffer(src2))
	CFRelease(src2)
	report("undrawn_release", pb.cancel(&e.pool, img2.ticket) == .Ok && pb.cancel(&e.pool, img2.ticket) == .Duplicate, "")
}

case_negative :: proc(e: ^Env) {
	_, st := pb.acquire(&e.pool, nil)
	report("reject_nil_source", st == .Input, "status=%v", st)
	planar := make_planar(16, 16)
	_, st = pb.acquire(&e.pool, pb.Buffer(planar))
	report("reject_planar_420", st == .Format, "status=%v", st)
	CFRelease(planar)
	src := make_surface(4, 4, 1, 255)
	_, st = pb.acquire(&e.pool, pb.Buffer(src), pb.Policy(9))
	report("reject_invalid_policy", st == .Input, "status=%v", st)
	img, _ := pb.acquire(&e.pool, pb.Buffer(src))
	CFRelease(src)
	fr: Frame
	defer frame_abort(&fr)
	frame_begin(e, &fr, {4, 4}, BLACK)
	first := frame_draw(e, &fr, img.ticket, .Straight)
	second := frame_draw(e, &fr, img.ticket, .Straight)
	report("reject_double_draw", first == .Ok && second == .Phase, "first=%v second=%v", first, second)
	report("reject_bad_alpha_on_bound_slot", pb.draw(&e.pool, img.ticket, e.r, gt.handle(&fr.k), gt.target(&fr.c), pb.Alpha(5)) == .Phase, "")
	// An invalid alpha enumerator on a Ready slot is Input and leaves the slot Ready and drawable.
	ready_src := make_surface(4, 4, 2, 255)
	ready, _ := pb.acquire(&e.pool, pb.Buffer(ready_src))
	CFRelease(ready_src)
	bad_alpha := pb.draw(&e.pool, ready.ticket, e.r, gt.handle(&fr.k), gt.target(&fr.c), pb.Alpha(5))
	still_ready := pb.poll(&e.pool, ready.ticket)
	report("reject_bad_alpha", bad_alpha == .Input && still_ready == .Phase, "draw=%v poll=%v", bad_alpha, still_ready)
	pb.cancel(&e.pool, ready.ticket)
	nonplanar_other := make_other_format(4, 4)
	_, st_other := pb.acquire(&e.pool, pb.Buffer(nonplanar_other))
	report("reject_nonplanar_non_bgra", nonplanar_other != nil && st_other == .Format, "created=%v status=%v", nonplanar_other != nil, st_other)
	if nonplanar_other != nil {CFRelease(nonplanar_other)}
	foreign_ticket := img.ticket
	foreign_ticket.owner += 1
	report("reject_wrong_owner_ticket", pb.poll(&e.pool, foreign_ticket) == .Owner, "")
	index_out := img.ticket
	index_out.slot = 77
	report("reject_invalid_index", pb.poll(&e.pool, index_out) == .Stale, "")
	copied := e.pool
	report("reject_copied_pool", pb.destroy(&copied) == .Owner && pb.poll(&copied, img.ticket) == .Owner, "")
	report("destroy_busy_while_live", pb.destroy(&e.pool) == .Busy, "")
	gt.discard(&fr.k)
	fr.live = false
	pb.cancel(&e.pool, img.ticket)
}

// Cycle many distinct 1024x1024 Direct sources while one lease stays mapped.
case_cache_pressure :: proc(e: ^Env) {
	hold_src := make_surface(1024, 1024, 21, 255)
	hold, hst := pb.acquire(&e.pool, pb.Buffer(hold_src))
	CFRelease(hold_src)
	before := pb.counters()
	m0 := gt.memory(&e.f)
	ok := hst == .Ok
	for i in 0 ..< 60 {
		src := make_surface(1024, 1024, 100 + i % 7, 255)
		img, st := pb.acquire(&e.pool, pb.Buffer(src))
		CFRelease(src)
		ok &&= st == .Ok
		fr: Frame
		ok &&= frame_begin(e, &fr, {16, 16}, BLACK)
		ok &&= frame_draw(e, &fr, img.ticket, .Straight) == .Ok
		ok &&= frame_submit(&fr)
		bytes := frame_finish(&fr)
		delete(bytes)
		ok &&= pb.poll(&e.pool, img.ticket) == .Ok
		if i == 30 {
			m1 := gt.memory(&e.f)
			fmt.printfln("MEM stage=during device_allocated=%d valid=%v", m1.device_allocated, m1.device_valid)
		}
	}
	// The held lease must still sample its own original pixels after all the flushes.
	fr: Frame
	frame_begin(e, &fr, {1024, 1024}, BLACK)
	draw_st := frame_draw(e, &fr, hold.ticket, .Straight)
	frame_submit(&fr)
	bytes := frame_finish(&fr)
	bad := exact_opaque(bytes, 1024, 1024, 21)
	delete(bytes)
	pb.poll(&e.pool, hold.ticket)
	after := pb.counters()
	m2 := gt.memory(&e.f)
	fmt.printfln("MEM stage=before device_allocated=%d valid=%v", m0.device_allocated, m0.device_valid)
	fmt.printfln("MEM stage=after_drain device_allocated=%d valid=%v", m2.device_allocated, m2.device_valid)
	report("cache_pressure_60_frames", ok && after.flushes >= before.flushes + 60, "flushes+%d", after.flushes - before.flushes)
	report("cache_pressure_held_lease_pixels", draw_st == .Ok && bad == 0, "draw=%v bad=%d", draw_st, bad)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	{
		e: Env
		pb.reset_counters()
		if !env_start(&e, 4) {
			report("setup", false, "fixture or pool init failed")
		} else {
			fmt.eprintln("TRACE direct_exact") // unbuffered markers locate a crash if stdout is lost
				case_direct_exact(&e)
				fmt.eprintln("TRACE alpha")
			case_alpha(&e)
			fmt.eprintln("TRACE scaling")
				case_scaling(&e)
				fmt.eprintln("TRACE copy")
			case_copy(&e)
			fmt.eprintln("TRACE lifetime")
				case_lifetime(&e)
				fmt.eprintln("TRACE unsubmitted")
			case_unsubmitted(&e)
			fmt.eprintln("TRACE negative")
				case_negative(&e)
				fmt.eprintln("TRACE cache_pressure")
			case_cache_pressure(&e)
			st := env_stop(&e)
			c := pb.counters()
			report("teardown_status", st == .Ok, "destroy=%v", st)
			report(
				"counts_balanced",
				c.input_retained == c.input_released && c.wrapper_made == c.wrapper_released && c.upload_made == c.upload_released &&
				c.command_retained == c.command_released && c.cache_made == c.cache_released && c.device_retained == c.device_released &&
				c.pipelines_made == c.pipelines_released && c.state_made == c.state_released && c.locks == c.unlocks &&
				c.encoder_begins == c.encoder_ends,
				"input=%d/%d wrapper=%d/%d upload=%d/%d command=%d/%d cache=%d/%d device=%d/%d pipelines=%d/%d state=%d/%d locks=%d/%d encoders=%d/%d",
				c.input_retained, c.input_released, c.wrapper_made, c.wrapper_released, c.upload_made, c.upload_released, c.command_retained,
				c.command_released, c.cache_made, c.cache_released, c.device_retained, c.device_released, c.pipelines_made,
				c.pipelines_released, c.state_made, c.state_released, c.locks, c.unlocks, c.encoder_begins, c.encoder_ends,
			)
			fmt.printfln(
				"COUNTERS flushes=%d submits=%d mapping_attempts=%d mapping_rollbacks=%d upload_calls=%d upload_bytes=%d",
				c.flushes, c.submits_observed, c.mapping_attempts, c.mapping_rollbacks, c.upload_calls, c.upload_bytes,
			)
		}
	}
	free_all(context.temp_allocator)
	leaks := len(track.allocation_map) + len(track.bad_free_array)
	report("odin_allocator_clean", leaks == 0, "leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	fmt.printfln("CONSUMER cases=%d passed=%d failed=%d leaks=%d", passed + failed, passed, failed, leaks)
	if failed > 0 {os.exit(1)}
}
