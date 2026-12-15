#+test
package gekko_metal

// Differential tests for the CPU packing variants in pack.odin.
//
// CPU part: every variant is compared with the unchanged scalar oracle (`quad_pixel_box`,
// `ndc_x`, `ndc_y`, original color) on visibility, integer pixel edges (before f32
// narrowing) and every byte of the produced record. Fixed seeds, random bit patterns,
// special values and constructed pixel-center ties.
// GPU part: the real `emit_quads` and a frozen copy of the instanced baseline loop render
// the same scenes on the same device; every BGRA byte and the counters must be identical.
// The arithmetic models in Batch.lean/Geometry.lean do not cover IEEE-754 behavior; these
// tests do.

import "core:math"
import "core:testing"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

@(private = "file")
Rng :: struct {
	s: u64,
}

@(private = "file")
next :: proc(r: ^Rng) -> u64 {
	r.s ~= r.s << 13
	r.s ~= r.s >> 7
	r.s ~= r.s << 17
	return r.s
}

@(private = "file")
unit :: proc(r: ^Rng) -> f64 {
	return f64(next(r) >> 11) / f64(u64(1) << 53)
}

@(private = "file")
neg_zero :: proc() -> f64 {
	return transmute(f64)(u64(1) << 63)
}

@(private = "file")
ulp_up :: proc(x: f64) -> f64 {
	return transmute(f64)(transmute(u64)x + 1)
}

@(private = "file")
ulp_down :: proc(x: f64) -> f64 {
	return transmute(f64)(transmute(u64)x - 1)
}

@(private = "file")
special_f64 :: proc(r: ^Rng) -> f64 {
	pool := [?]f64 {
		0,
		neg_zero(),
		1,
		-1,
		0.5,
		math.nan_f64(),
		math.inf_f64(1),
		math.inf_f64(-1),
		transmute(f64)u64(1), // smallest subnormal
		math.F64_MAX,
		-math.F64_MAX,
		math.F64_MAX / 2,
		1e-300,
		40,
		20,
		1 << 53,
		-(1 << 53),
	}
	return pool[next(r) % len(pool)]
}

// A field value: special, small random, random bit pattern, or a half pixel center.
@(private = "file")
field_f64 :: proc(r: ^Rng, scale: f64) -> f64 {
	switch next(r) % 10 {
	case 0, 1, 2:
		return special_f64(r)
	case 3:
		return transmute(f64)next(r)
	case 4:
		return (f64(next(r) % 129) + 0.5) / 2 * scale / 64
	case 5:
		return f64(next(r) % 97) * 0.25
	}
	return unit(r) * (scale * 1.5) - scale * 0.25
}

@(private = "file")
special_f32 :: proc(r: ^Rng) -> f32 {
	pool := [?]f32 {
		0,
		transmute(f32)u32(0x8000_0000), // -0
		1,
		0.5,
		math.nan_f32(),
		math.inf_f32(1),
		math.inf_f32(-1),
		transmute(f32)u32(1),
		transmute(f32)(u32(0x3F80_0000) + 1), // just above 1
		transmute(f32)(u32(0x3F80_0000) - 1), // just below 1
		transmute(f32)(u32(0x8000_0001)), // tiny negative
		transmute(f32)u32(0x0000_0001),
	}
	return pool[next(r) % len(pool)]
}

@(private = "file")
field_f32 :: proc(r: ^Rng) -> f32 {
	switch next(r) % 6 {
	case 0, 1:
		return special_f32(r)
	case 2:
		return transmute(f32)u32(next(r))
	}
	return f32(unit(r))
}

@(private = "file")
random_quad :: proc(r: ^Rng, scale: f64) -> Quad {
	q: Quad
	// Mostly sane geometry, with each field independently corrupted from time to time.
	q.bounds = {unit(r) * scale, unit(r) * scale, unit(r) * scale * 0.5, unit(r) * scale * 0.5}
	q.clip = {unit(r) * scale * 0.25, unit(r) * scale * 0.25, scale * 0.5 + unit(r) * scale, scale * 0.5 + unit(r) * scale}
	q.rgba = {f32(unit(r)), f32(unit(r)), f32(unit(r)), f32(unit(r)) + 0.001}
	if q.rgba[3] > 1 {q.rgba[3] = 1}
	for _ in 0 ..< 1 + int(next(r) % 3) {
		if next(r) % 3 == 0 {continue}
		which := next(r) % 12
		switch which {
		case 0: q.bounds.x = field_f64(r, scale)
		case 1: q.bounds.y = field_f64(r, scale)
		case 2: q.bounds.width = field_f64(r, scale)
		case 3: q.bounds.height = field_f64(r, scale)
		case 4: q.clip.x = field_f64(r, scale)
		case 5: q.clip.y = field_f64(r, scale)
		case 6: q.clip.width = field_f64(r, scale)
		case 7: q.clip.height = field_f64(r, scale)
		case: q.rgba[which - 8] = field_f32(r)
		}
	}
	return q
}

@(private = "file")
Target_Case :: struct {
	lw, lh: f64,
	w, h:   int,
}

@(private = "file")
TARGETS := [?]Target_Case {
	{40, 20, 40, 20},
	{40, 20, 60, 30},
	{40, 20, 53, 27},
	{1, 1, 1, 1},
	{7.5, 3.25, 15, 13},
	{1600, 1200, 3200, 2400},
	{100, 100, 33_554_433, 17}, // CPU-only: pixel counts above f32 integer precision
	{0.000_1, 3, 9, 4},
	// invalid: every quad misses
	{0, 20, 40, 20},
	{40, -1, 40, 20},
	{math.nan_f64(), 20, 40, 20},
	{math.inf_f64(1), 20, 40, 20},
	{40, math.inf_f64(1), 40, 20},
	{40, 20, 0, 20},
	{40, 20, 40, 0},
	{40, 20, -3, 20},
}

@(private = "file")
bits_of :: proc(c: Quad_Constants) -> [8]u32 {
	return transmute([8]u32)c
}

// Matches emit_quads's pack_target + pack_quad inlining shape without needing an encoder
// and without allowing constant folding of test inputs.
@(private = "file")
pack_loop_like_emit :: #force_no_inline proc(
	lw, lh: f64,
	w, h: int,
	quads: []Quad,
	out: ^[QUAD_BATCH_CAPACITY]Quad_Constants,
) -> int {
	target := pack_target(lw, lh, w, h)
	if !target.ok {return 0}
	count := 0
	for i in 0 ..< len(quads) {
		if !pack_quad(&quads[i], &target, &out[count]) {continue}
		count += 1
	}
	return count
}

// Unoptimized scalar oracle so LLVM `-o:speed` cannot SLP-vectorize the oracle's own
// int64->f32 conversions into scvtf.2d+fcvtn double rounding above 2^53.
@(private = "file", optimization_mode = "none")
reference_record :: #force_no_inline proc(q: Quad, tg: Target_Case) -> (rec: Quad_Constants, box: Pixel_Box, ok: bool) {
	box, ok = quad_pixel_box(q, tg.lw, tg.lh, tg.w, tg.h)
	if !ok {return}
	rec = Quad_Constants {
		rect  = {ndc_x(box.left, tg.w), ndc_y(box.top, tg.h), ndc_x(box.right, tg.w), ndc_y(box.bottom, tg.h)},
		color = q.rgba,
	}
	return
}

// Compares every variant on one input. `fails` limits the reports.
@(private = "file")
check_quad :: proc(t: ^testing.T, q_in: Quad, tg: Target_Case, seed: u64, index: int, fails: ^int) {
	q := q_in
	target := pack_target(tg.lw, tg.lh, tg.w, tg.h)
	want_rec, want_box, want_ok := reference_record(q, tg)

	report :: proc(t: ^testing.T, fails: ^int, what: string, variant: int, lane: int, seed: u64, index: int, q: Quad, tg: Target_Case) {
		fails^ += 1
		if fails^ <= 8 {
			testing.expectf(
				t,
				false,
				"%s (variant=%d lane=%d): seed=%#x index=%d target=%v bounds bits=%#x clip bits=%#x rgba bits=%#x",
				what, variant, lane, seed, index, tg, transmute([4]u64)q.bounds, transmute([4]u64)q.clip, transmute([4]u32)q.rgba,
			)
		}
	}

	first_diff_lane :: proc(a, b: [8]u32) -> int {
		for k in 0 ..< 8 {
			if a[k] != b[k] {return k}
		}
		return -1
	}

	for variant in 1 ..= 2 {
		box: Pixel_Box
		ok: bool
		if variant == 1 {
			box, ok = pack_box_scalar(&q, &target)
		} else {
			box, ok = pack_box_simd(&q, &target)
		}
		if ok != want_ok {
			report(t, fails, "visibility differs", variant, -1, seed, index, q, tg)
			continue
		}
		if !ok {continue}
		if box != want_box {
			lane := 0
			if box.left != want_box.left {lane = 0} else if box.top != want_box.top {lane = 1} else if box.right != want_box.right {lane = 2} else {lane = 3}
			report(t, fails, "pixel edges differ", variant, lane, seed, index, q, tg)
			continue
		}
		pattern := [8]u32{0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5}
		rec := transmute(Quad_Constants)pattern
		if variant == 1 {
			pack_record_scalar(&rec, box, &q, &target)
		} else {
			pack_record_simd(&rec, box, &q, &target)
		}
		if bits_of(rec) != bits_of(want_rec) {
			report(t, fails, "record bytes differ", variant, first_diff_lane(bits_of(rec), bits_of(want_rec)), seed, index, q, tg)
		}
	}

	// The production dispatcher: a miss leaves the slot untouched, a hit fills all bytes.
	sentinel := [8]u32{0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5, 0xA5A5_A5A5}
	dst := transmute(Quad_Constants)sentinel
	got := pack_quad(&q, &target, &dst)
	if got != want_ok {
		report(t, fails, "pack_quad visibility differs", QUAD_PACK_VARIANT, -1, seed, index, q, tg)
	} else if !got && bits_of(dst) != sentinel {
		report(t, fails, "pack_quad wrote on a miss", QUAD_PACK_VARIANT, first_diff_lane(bits_of(dst), sentinel), seed, index, q, tg)
	} else if got && bits_of(dst) != bits_of(want_rec) {
		report(t, fails, "pack_quad record differs", QUAD_PACK_VARIANT, first_diff_lane(bits_of(dst), bits_of(want_rec)), seed, index, q, tg)
	}
	if transmute([10]u64)q != transmute([10]u64)q_in { // bitwise: NaN != NaN would misfire
		report(t, fails, "input modified", QUAD_PACK_VARIANT, -1, seed, index, q, tg)
	}
}

@(test)
pack_cpu_fuzz_matches_oracle :: proc(t: ^testing.T) {
	fails := 0
	for seed in ([?]u64{1, 0x9E37_79B9_7F4A_7C15, 0xDEAD_BEEF, 0x1234_5678_9ABC_DEF1}) {
		rng := Rng{seed}
		for i in 0 ..< 6000 {
			tg := TARGETS[i % len(TARGETS)]
			scale := tg.lw if tg.lw > 0 && tg.lw < 1e6 else 40
			q := random_quad(&rng, scale)
			check_quad(t, q, tg, seed, i, &fails)
		}
	}
	testing.expectf(t, fails == 0, "%d differences from the scalar oracle", fails)
}

// Raw random bit patterns in every field.
@(test)
pack_cpu_random_bits_match_oracle :: proc(t: ^testing.T) {
	fails := 0
	rng := Rng{0xB17_5EED}
	for i in 0 ..< 30000 {
		q: Quad
		fields := cast(^[8]u64)&q.bounds
		for k in 0 ..< 8 {
			// keep roughly half of the patterns in a plausible exponent range
			v := next(&rng)
			if v & 1 == 0 {
				v = transmute(u64)(unit(&rng) * 60 - 5)
			}
			fields[k] = v
		}
		q.rgba = {f32(unit(&rng)), f32(unit(&rng)), f32(unit(&rng)), f32(unit(&rng))}
		if next(&rng) % 4 == 0 {q.rgba[next(&rng) % 4] = transmute(f32)u32(next(&rng))}
		check_quad(t, q, TARGETS[i % len(TARGETS)], 0xB17_5EED, i, &fails)
	}
	testing.expectf(t, fails == 0, "%d differences from the scalar oracle", fails)
}

// Field-by-field special values on a visible base quad.
@(test)
pack_cpu_special_fields :: proc(t: ^testing.T) {
	fails := 0
	rng := Rng{77}
	base := Quad{bounds = {5, 4, 10, 8}, clip = {2, 1, 30, 15}, rgba = {0.25, 0.5, 0.75, 0.5}}
	for tg, ti in TARGETS {
		for field in 0 ..< 12 {
			for _ in 0 ..< 40 {
				q := base
				switch field {
				case 0: q.bounds.x = special_f64(&rng)
				case 1: q.bounds.y = special_f64(&rng)
				case 2: q.bounds.width = special_f64(&rng)
				case 3: q.bounds.height = special_f64(&rng)
				case 4: q.clip.x = special_f64(&rng)
				case 5: q.clip.y = special_f64(&rng)
				case 6: q.clip.width = special_f64(&rng)
				case 7: q.clip.height = special_f64(&rng)
				case: q.rgba[field - 8] = special_f32(&rng)
				}
				check_quad(t, q, tg, 77, ti * 1000 + field, &fails)
			}
		}
	}
	// Sum overflow hidden by a small clip on every far edge (bounds.x+w, bounds.y+h,
	// clip.x+w, clip.y+h), cancellation, positive width lost to rounding, -0 colors,
	// -0 alpha, exact midpoint NDC (+0.0 sign), and CPU-only f32 precision boundary.
	negz_f32 := transmute(f32)u32(0x8000_0000)
	constructed := [?]Quad {
		{bounds = {math.F64_MAX, 0, math.F64_MAX, 5}, clip = {0, 0, 10, 10}, rgba = {1, 1, 1, 1}},
		{bounds = {0, math.F64_MAX, 5, math.F64_MAX}, clip = {0, 0, 10, 10}, rgba = {1, 1, 1, 1}},
		{bounds = {0, 0, 10, 10}, clip = {math.F64_MAX * 0.75, 0, math.F64_MAX * 0.75, 10}, rgba = {1, 1, 1, 1}},
		{bounds = {0, 0, 10, 10}, clip = {0, math.F64_MAX * 0.75, 10, math.F64_MAX * 0.75}, rgba = {1, 1, 1, 1}},
		{bounds = {-1e308, 0, 1e308 + 1e292, 5}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, 1}},
		{bounds = {1e20, 0, 1.0, 5}, clip = {0, 0, 1e21, 20}, rgba = {1, 1, 1, 1}}, // positive width lost to rounding
		{bounds = {1, 1, 5, 5}, clip = {0, 0, 40, 20}, rgba = {negz_f32, negz_f32, negz_f32, 1}},
		{bounds = {1, 1, 5, 5}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, negz_f32}}, // -0 alpha rejects
		{bounds = {1, 1, 5, 5}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, transmute(f32)u32(1)}}, // smallest positive subnormal alpha
		{bounds = {20, 10, 10, 5}, clip = {0, 0, 40, 20}, rgba = {0.5, 0.5, 0.5, 1}}, // exact midpoint NDC (2*p/w == 1 -> +0.0)
		{bounds = {10, 5, 10, 5}, clip = {0, 0, 40, 20}, rgba = {0.5, 0.5, 0.5, 1}}, // far edges at exact midpoint NDC
		{bounds = {0.49, 0.49, 0.02, 0.02}, clip = {0, 0, 40, 20}, rgba = {1, 0, 0, 1}}, // one-center sliver at (0,0)
		{bounds = {0.51, 0.51, 0.48, 0.48}, clip = {0, 0, 40, 20}, rgba = {1, 0, 0, 1}}, // zero-center sliver
		{bounds = {-5, -3, 12, 8}, clip = {-2, -1, 10, 7}, rgba = {0.2, 0.4, 0.6, 0.8}}, // negative origins
	}
	for q, qi in constructed {
		check_quad(t, q, TARGETS[0], 0, qi + 1, &fails)
		check_quad(t, q, TARGETS[3], 0, qi + 100, &fails) // 1x1 target
	}
	// Adjacent integer pixel edges near 2^24 where f32 narrowing loses low bits:
	// pre-narrowing Pixel_Box comparison must still detect a 1-pixel difference.
	wide_tg := Target_Case{100, 100, 16_777_217, 17}
	for k in ([?]int{0, 16_777_214, 16_777_215, 16_777_216}) {
		x0 := (f64(k) + 0.25) * wide_tg.lw / f64(wide_tg.w)
		q := Quad{bounds = {x0, 1, 2 * wide_tg.lw / f64(wide_tg.w), 5}, clip = {0, 0, wide_tg.lw, wide_tg.lh}, rgba = {1, 1, 1, 1}}
		check_quad(t, q, wide_tg, 0, 500 + k, &fails)
	}
	// Synthetic CPU-only pixel dimensions above 2^53 where int64 -> f64 -> f32 would
	// double-round differently from direct int64 -> f32; test both single call and loop
	// (matching emit_quads SLP vectorization under -o:speed).
	huge_n := (1 << 53) + (1 << 29) + 1
	huge_targets := [?]Target_Case{{100, 100, huge_n, 20}, {100, 100, 20, huge_n}}
	huge_qs := [?]Quad {
		{bounds = {0, 0, 100, 100}, clip = {0, 0, 100, 100}, rgba = {1, 1, 1, 1}},
		{bounds = {10, 10, 90, 90}, clip = {0, 0, 100, 100}, rgba = {0.5, 0.5, 0.5, 1}},
	}
	for tg, ti in huge_targets {
		pt := pack_target(tg.lw, tg.lh, tg.w, tg.h)
		for qi in 0 ..< len(huge_qs) {
			q := huge_qs[qi]
			check_quad(t, q, tg, 0, 900 + ti * 10 + qi, &fails)
			// Loop form directly exercising pack_quad with shared Pack_Target.
			want_rec, _, want_ok := reference_record(q, tg)
			dst: Quad_Constants
			got_ok := pack_quad(&q, &pt, &dst)
			testing.expectf(t, got_ok == want_ok, "huge target loop vis mismatch tg=%v", tg)
			if got_ok && want_ok {
				testing.expectf(t, bits_of(dst) == bits_of(want_rec), "huge target loop double-rounding mismatch tg=%v got=%#x want=%#x", tg, bits_of(dst), bits_of(want_rec))
			}
		}
	}
	// emit_quads-shaped loop via #force_no_inline wrapper so inputs cannot be constant-folded
	// and pack_target + pack_quad inline together exactly as in emit_quads under -o:speed.
	for tg in huge_targets {
		batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---
		count := pack_loop_like_emit(tg.lw, tg.lh, tg.w, tg.h, huge_qs[:], &batch)
		testing.expectf(t, count == len(huge_qs), "emit-shaped loop count=%d want %d tg=%v", count, len(huge_qs), tg)
		for qi in 0 ..< min(count, len(huge_qs)) {
			want_rec, _, want_ok := reference_record(huge_qs[qi], tg)
			testing.expectf(t, want_ok, "emit-shaped loop accepted quad the oracle rejects tg=%v", tg)
			testing.expectf(t, bits_of(batch[qi]) == bits_of(want_rec), "emit-shaped loop >2^53 mismatch tg=%v qi=%d got=%#x want=%#x", tg, qi, bits_of(batch[qi]), bits_of(want_rec))
		}
	}
	// The exact reproducer from review H1: pixels {(1<<53)+(1<<29)+1, 20}, bounds {10,10,90,90},
	// verified through the non-inlined emit_quads-shaped loop (must give 0xbf4ccccd, not 0xbf4ccccc).
	{
		tg := Target_Case{100, 100, huge_n, 20}
		qs := [?]Quad{{bounds = {10, 10, 90, 90}, clip = {0, 0, 100, 100}, rgba = {0.5, 0.5, 0.5, 1}}}
		batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---
		count := pack_loop_like_emit(tg.lw, tg.lh, tg.w, tg.h, qs[:], &batch)
		testing.expect_value(t, count, 1)
		if count == 1 {
			testing.expectf(t, transmute(u32)batch[0].rect[0] == 0xbf4ccccd, "rect[0]=%#x want 0xbf4ccccd", transmute(u32)batch[0].rect[0])
		}
		// Symmetric Y-axis case: pixels {20, (1<<53)+(1<<29)+1}, bounds {10,10,90,90} -> rect[1] == 0x3f4ccccd (+0.80000001).
		tgy := Target_Case{100, 100, 20, huge_n}
		county := pack_loop_like_emit(tgy.lw, tgy.lh, tgy.w, tgy.h, qs[:], &batch)
		testing.expect_value(t, county, 1)
		if county == 1 {
			testing.expectf(t, transmute(u32)batch[0].rect[1] == 0x3f4ccccd, "rect[1]=%#x want 0x3f4ccccd", transmute(u32)batch[0].rect[1])
		}
	}
	testing.expectf(t, fails == 0, "%d differences from the scalar oracle", fails)

	// The hoisted target predicate must agree with the reference on a quad that is visible
	// on a valid target.
	for tg in TARGETS {
		target := pack_target(tg.lw, tg.lh, tg.w, tg.h)
		_, visible := quad_pixel_box(base, tg.lw, tg.lh, tg.w, tg.h)
		if !target.ok {
			testing.expectf(t, !visible, "target %v rejected by pack_target but the oracle draws", tg)
		}
	}
}

// Quads whose edges sit exactly on, and one ulp around, scaled pixel centers on both ends
// of both axes, plus shared edges and slivers.
@(test)
pack_cpu_center_ties :: proc(t: ^testing.T) {
	fails := 0
	for tg, ti in TARGETS[:8] {
		nx := min(tg.w, 70)
		ny := min(tg.h, 70)
		for kx in 0 ..< nx {
			for ky in ([?]int{0, ny / 2, ny - 1}) {
				cx := (f64(kx) + 0.5) * tg.lw / f64(tg.w)
				cy := (f64(ky) + 0.5) * tg.lh / f64(tg.h)
				xs := [?]f64{cx, ulp_up(cx), ulp_down(cx)}
				ys := [?]f64{cy, ulp_up(cy), ulp_down(cy)}
				for x0 in xs {
					for y0 in ys {
						// near edge at the tie, far edge at the next tie or a sliver
						for span in ([?]f64{tg.lw / f64(tg.w), 2 * tg.lw / f64(tg.w), 1e-9}) {
							x1 := x0 + span
							y1 := y0 + span * tg.lh / tg.lw
							q := Quad{bounds = {x0, y0, x1 - x0, y1 - y0}, clip = {0, 0, tg.lw, tg.lh}, rgba = {1, 0, 0, 1}}
							check_quad(t, q, tg, 0, ti * 100000 + kx * 100 + ky, &fails)
							// far edge exactly at a tie, supplied through the clip
							q2 := Quad{bounds = {-1, -1, 4 * tg.lw, 4 * tg.lh}, clip = {0, 0, x1, y1}, rgba = {0, 1, 0, 0.5}}
							q2.clip.width = x1 // clip far edge is x1 + origin 0
							q2.clip.height = y1
							check_quad(t, q2, tg, 1, ti * 100000 + kx * 100 + ky, &fails)
						}
					}
				}
			}
		}
	}
	testing.expectf(t, fails == 0, "%d differences from the scalar oracle", fails)
}

// ---------------------------------------------------------------------------------------
// GPU differential: real emit_quads against a frozen copy of the instanced baseline loop.

// Verbatim baseline loop (commit ca6d94b) kept here as a test-only reference.
@(private = "file")
emit_quads_frozen :: proc(
	r: ^Renderer,
	enc: ^MTL.RenderCommandEncoder,
	logical_size: [2]f64,
	pixels: [2]int,
	quads: []Quad,
	stats: ^Encode_Stats,
) {
	if len(quads) == 0 || r == nil || enc == nil || r.pipeline == nil {return}
	lw, lh := logical_size.x, logical_size.y
	w, h := pixels.x, pixels.y
	enc->setRenderPipelineState(r.pipeline)
	batch: [QUAD_BATCH_CAPACITY]Quad_Constants = ---
	count := 0
	for q in quads {
		box, visible := quad_pixel_box(q, lw, lh, w, h)
		if !visible {
			continue
		}
		batch[count] = Quad_Constants {
			rect  = {ndc_x(box.left, w), ndc_y(box.top, h), ndc_x(box.right, w), ndc_y(box.bottom, h)},
			color = q.rgba,
		}
		count += 1
		if count == QUAD_BATCH_CAPACITY {
			flush_quad_batch(enc, &batch, count, stats)
			count = 0
		}
	}
	if count > 0 {
		flush_quad_batch(enc, &batch, count, stats)
	}
}

@(private = "file")
Render_Opts :: struct {
	frozen:  bool,
	scissor: bool,
	split:   int, // > 0: emit the first `split` quads and the rest in two borrows
}

@(private = "file")
render_case :: proc(
	t: ^testing.T,
	r: ^Renderer,
	lw, lh: f64,
	w, h: int,
	quads: []Quad,
	clear: MTL.ClearColor,
	opts: Render_Opts,
	stats: ^Encode_Stats,
) -> (
	rb: Readback,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := r.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "texture allocation") {return}
	defer tex->release()

	stride := align_up(4 * w, 256)
	buffer := r.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {return}

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := rpd->colorAttachments()->object(0)
	att->setTexture(tex)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(clear)

	cmd := r.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		buffer->release()
		return
	}
	enc := cmd->renderCommandEncoderWithDescriptor(rpd)
	if !testing.expect(t, enc != nil, "render encoder") {
		buffer->release()
		return
	}
	enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
	if opts.scissor {
		enc->setScissorRect(MTL.ScissorRect{2, 1, NS.UInteger(w - 5), NS.UInteger(h - 3)})
	}
	first, second := quads, quads[len(quads):]
	if opts.split > 0 && opts.split < len(quads) {
		first, second = quads[:opts.split], quads[opts.split:]
	}
	if opts.frozen {
		emit_quads_frozen(r, enc, {lw, lh}, {w, h}, first, stats)
		emit_quads_frozen(r, enc, {lw, lh}, {w, h}, second, stats)
	} else {
		emit_quads(r, enc, {lw, lh}, {w, h}, first, stats)
		emit_quads(r, enc, {lw, lh}, {w, h}, second, stats)
	}
	enc->endEncoding()

	blit := cmd->blitCommandEncoder()
	blit->copyFromTexture(
		tex, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(w), NS.UInteger(h), 1},
		buffer, 0, NS.UInteger(stride), NS.UInteger(stride * h),
	)
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	if !testing.expectf(t, cmd->status() == .Completed, "command status %v", cmd->status()) {
		buffer->release()
		return
	}
	rb = Readback {
		bytes  = ([^]byte)(buffer->contents())[:stride * h],
		stride = stride,
		w      = w,
		h      = h,
		buffer = buffer,
	}
	return rb, true
}

// Mixed scene: fractional geometry, translucent overlaps, clips, and misses of every kind.
@(private = "file")
mixed_scene :: proc(seed: u64, n: int) -> [dynamic]Quad {
	rng := Rng{seed}
	out := make([dynamic]Quad, 0, n)
	for _ in 0 ..< n {
		q := Quad {
			bounds = {unit(&rng) * 44 - 2, unit(&rng) * 24 - 2, unit(&rng) * 14 + 0.1, unit(&rng) * 9 + 0.1},
			clip   = {0, 0, 40, 20},
			rgba   = {f32(next(&rng) % 256) / 255, f32(next(&rng) % 256) / 255, f32(next(&rng) % 256) / 255, f32(next(&rng) % 255 + 1) / 255},
		}
		switch next(&rng) % 12 {
		case 0: q.bounds.x = math.nan_f64()
		case 1: q.rgba[3] = 0
		case 2: q.clip.width = 0
		case 3: q.clip = {5.5, 3.25, 12, 9}
		case 4: q.bounds = {-1e308, 0, math.F64_MAX, 5} // overflowing far edge
		case 5: q.rgba[0] = 1.0000001
		}
		append(&out, q)
	}
	return out
}

@(private = "file")
diff_readbacks :: proc(a, b: Readback) -> (first_x, first_y, count: int) {
	first_x, first_y = -1, -1
	for y in 0 ..< a.h {
		for x in 0 ..< 4 * a.w {
			if a.bytes[y * a.stride + x] != b.bytes[y * b.stride + x] {
				if count == 0 {first_x, first_y = x, y}
				count += 1
			}
		}
	}
	return
}

@(test)
pack_gpu_matches_frozen_reference :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	sizes := [?][2]int{{40, 20}, {60, 30}, {53, 27}}
	counts := [?]int{0, 1, 2, 126, 127, 128, 253, 254, 255, 381, 382, 398, 1000}
	clears := [?]MTL.ClearColor{{0, 0, 0, 0}, {0.1, 0.2, 0.3, 1}}
	for n, ci in counts {
		scene := mixed_scene(u64(n) * 7919 + 3, n)
		defer delete(scene)
		for size, si in sizes {
			clear := clears[(ci + si) % 2]
			opts := Render_Opts {
				scissor = (ci + si) % 3 == 0,
				split   = n / 3 if (ci + si) % 2 == 1 else 0,
			}
			// Seeded additive counters: both paths start from the same nonzero values.
			sa := Encode_Stats{3, 5, 7}
			sb := sa
			ref, ok1 := render_case(t, &r, 40, 20, size.x, size.y, scene[:], clear, {frozen = true, scissor = opts.scissor, split = opts.split}, &sa)
			if !ok1 {return}
			defer ref.buffer->release()
			got, ok2 := render_case(t, &r, 40, 20, size.x, size.y, scene[:], clear, opts, &sb)
			if !ok2 {return}
			defer got.buffer->release()

			fx, fy, bad := diff_readbacks(ref, got)
			testing.expectf(t, bad == 0, "n=%d %v: %d differing bytes, first at byte column %d row %d", n, size, bad, fx, fy)
			testing.expectf(t, sa == sb, "n=%d %v: stats frozen %v candidate %v", n, size, sa, sb)

			// Nil stats take the same path.
			got2, ok3 := render_case(t, &r, 40, 20, size.x, size.y, scene[:], clear, opts, nil)
			if !ok3 {return}
			defer got2.buffer->release()
			_, _, bad2 := diff_readbacks(ref, got2)
			testing.expectf(t, bad2 == 0, "n=%d %v: nil-stats render differs (%d bytes)", n, size, bad2)
		}
	}
}

// Invalid logical extents or pixel sizes: both loops encode nothing.
@(test)
pack_gpu_invalid_extent_draws_nothing :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	scene := mixed_scene(99, 200)
	defer delete(scene)
	for extent in ([?][2]f64{{0, 20}, {40, -1}, {math.nan_f64(), 20}, {40, math.inf_f64(1)}}) {
		sa := Encode_Stats{11, 22, 33}
		sb := sa
		ref, ok1 := render_case(t, &r, extent.x, extent.y, 40, 20, scene[:], {0, 0, 0, 1}, {frozen = true}, &sa)
		if !ok1 {return}
		defer ref.buffer->release()
		got, ok2 := render_case(t, &r, extent.x, extent.y, 40, 20, scene[:], {0, 0, 0, 1}, {}, &sb)
		if !ok2 {return}
		defer got.buffer->release()
		_, _, bad := diff_readbacks(ref, got)
		testing.expectf(t, bad == 0, "extent %v: %d differing bytes", extent, bad)
		testing.expect_value(t, sb, Encode_Stats{11, 22, 33})
		testing.expect_value(t, sa, Encode_Stats{11, 22, 33})
	}
}

// Exact visible batch boundaries (0, 1, 126..128, 253..255, 381..382, 398) with misses
// injected around every flush boundary and overlapping translucent duplicates across
// boundaries, tested through emit_quads and both standalone wrappers.
@(test)
pack_gpu_exact_batch_boundaries :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	negz_f32 := transmute(f32)u32(0x8000_0000)
	misses := [?]Quad {
		{bounds = {math.nan_f64(), 0, 4, 4}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, 1}},
		{bounds = {0, 0, 4, 4}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, 0}},
		{bounds = {0, 0, 4, 4}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, negz_f32}},
		{bounds = {math.F64_MAX, 0, math.F64_MAX, 4}, clip = {0, 0, 10, 10}, rgba = {1, 1, 1, 1}},
		{bounds = {2, 2, 4, 4}, clip = {2, 2, 0, 4}, rgba = {1, 1, 1, 1}},
		{bounds = {0.51, 0.51, 0.2, 0.2}, clip = {0, 0, 40, 20}, rgba = {1, 1, 1, 1}}, // no pixel center
	}

	vis_counts := [?]int{0, 1, 126, 127, 128, 253, 254, 255, 381, 382, 398}
	for v in vis_counts {
		scene := make([dynamic]Quad, 0, v + 40)
		defer delete(scene)
		if v == 0 {
			// All-rejected nonempty scene must clear/store and issue zero draws.
			for m in misses {append(&scene, m)}
		}
		for k in 0 ..< v {
			// Inject misses around every flush boundary (0, 126, 127, 253, 254, 380, 381).
			if k == 0 || k == 126 || k == 127 || k == 253 || k == 254 || k == 380 || k == 381 {
				append(&scene, misses[k % len(misses)])
				append(&scene, misses[(k + 1) % len(misses)])
			}
			// Straddle each 127-instance flush boundary with overlapping translucent fills
			// at a dedicated shared patch so order/stale-tail bugs show immediately.
			q: Quad
			if k == 126 || k == 253 || k == 380 {
				px := f64(2 + (k / 127) * 8)
				q = Quad{bounds = {px, 2, 6, 6}, clip = {0, 0, 40, 20}, rgba = {1, 0, 0, 0.5}}
			} else if k == 127 || k == 254 || k == 381 {
				px := f64(2 + ((k - 1) / 127) * 8)
				q = Quad{bounds = {px, 2, 6, 6}, clip = {0, 0, 40, 20}, rgba = {0, 0, 1, 0.5}}
			} else {
				// Distinct locations in lower band y in [10, 20)
				cx := f64(k % 38) + 0.25
				cy := f64(10 + (k / 38) % 9) + 0.25
				q = Quad{bounds = {cx, cy, 1.5, 1.0}, clip = {0, 0, 40, 20}, rgba = {0.2, 0.7, 0.3, 0.5}}
			}
			append(&scene, q)
		}

		want_stats := Encode_Stats {
			draws   = u64((v + QUAD_BATCH_CAPACITY - 1) / QUAD_BATCH_CAPACITY),
			visible = u64(v),
			bytes   = u64(v * size_of(Quad_Constants)),
		}
		sa, sb: Encode_Stats
		ref, ok1 := render_case(t, &r, 40, 20, 40, 20, scene[:], {0, 0, 0, 0}, {frozen = true}, &sa)
		if !ok1 {return}
		defer ref.buffer->release()
		got, ok2 := render_case(t, &r, 40, 20, 40, 20, scene[:], {0, 0, 0, 0}, {}, &sb)
		if !ok2 {return}
		defer got.buffer->release()
		fx, fy, bad := diff_readbacks(ref, got)
		testing.expectf(t, bad == 0, "V=%d: %d differing bytes, first (%d,%d)", v, bad, fx, fy)
		testing.expect_value(t, sb, want_stats)
		testing.expect_value(t, sa, want_stats)

		// Also verify standalone encode_quads and encode_quads_stats wrappers produce exact
		// identical pixels and stats (including V=0 all-rejected clear/store).
		sw := Encode_Stats{99, 99, 99} // must be zeroed by encode_quads_stats
		got_ws, ok3 := render_offscreen(t, &r, 40, 20, 40, 20, scene[:], {0, 0, 0, 0}, &sw)
		if !ok3 {return}
		defer got_ws.buffer->release()
		_, _, bad_ws := diff_readbacks(ref, got_ws)
		testing.expectf(t, bad_ws == 0, "V=%d encode_quads_stats differs (%d bytes)", v, bad_ws)
		testing.expect_value(t, sw, want_stats)

		got_w, ok4 := render_offscreen(t, &r, 40, 20, 40, 20, scene[:], {0, 0, 0, 0}, nil)
		if !ok4 {return}
		defer got_w.buffer->release()
		_, _, bad_w := diff_readbacks(ref, got_w)
		testing.expectf(t, bad_w == 0, "V=%d encode_quads differs (%d bytes)", v, bad_w)
	}
}

// Standalone wrapper failure resets stats and preserves error precedence; emit_quads
// rejects invalid pixel extents cleanly without modifying stats or drawing.
@(test)
pack_gpu_invalid_pixels_and_wrappers :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	// Standalone encode_quads_stats must zero stats even when validation fails immediately.
	{
		st := Encode_Stats{7, 8, 9}
		ok, msg := encode_quads_stats(nil, nil, nil, 40, 20, nil, &st)
		testing.expect(t, !ok && msg == "renderer not ready")
		testing.expect_value(t, st, Encode_Stats{})

		empty_r: Renderer
		st = Encode_Stats{7, 8, 9}
		ok, msg = encode_quads_stats(&empty_r, nil, nil, 40, 20, nil, &st)
		testing.expect(t, !ok && msg == "renderer not ready")
		testing.expect_value(t, st, Encode_Stats{})

		st = Encode_Stats{7, 8, 9}
		ok, msg = encode_quads_stats(&r, nil, nil, 40, 20, nil, &st)
		testing.expect(t, !ok && msg == "nil command buffer or pass descriptor")
		testing.expect_value(t, st, Encode_Stats{})
	}

	// Invalid logical extents on standalone encode_quads_stats with a real texture target.
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, 16, 16, false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex := r.device->newTextureWithDescriptor(td)
		if !testing.expect(t, tex != nil) {return}
		defer tex->release()
		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		rpd->colorAttachments()->object(0)->setTexture(tex)
		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		for extent in ([?][2]f64{{0, 16}, {16, -1}, {math.nan_f64(), 16}, {16, math.inf_f64(1)}}) {
			st := Encode_Stats{4, 5, 6}
			ok, msg := encode_quads_stats(&r, cmd, rpd, extent.x, extent.y, nil, &st)
			testing.expectf(t, !ok && msg == "logical extent must be finite and positive", "extent %v: ok=%v msg=%q", extent, ok, msg)
			testing.expect_value(t, st, Encode_Stats{})
		}
	}

	// Invalid pixel extents passed to borrowed emit_quads on a valid 40x20 texture.
	scene := mixed_scene(1234, 64)
	defer delete(scene)
	for bad_px in ([?][2]int{{0, 20}, {40, 0}, {-3, 20}, {40, -1}}) {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, 40, 20, false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex := r.device->newTextureWithDescriptor(td)
		if !testing.expect(t, tex != nil) {return}
		defer tex->release()

		stride := align_up(4 * 40, 256)
		buf := r.device->newBufferWithLength(NS.UInteger(stride * 20), MTL.ResourceOptions{})
		if !testing.expect(t, buf != nil) {return}
		defer buf->release()

		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor({0.2, 0.4, 0.6, 1})

		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		if !testing.expect(t, enc != nil) {return}
		enc->setViewport(MTL.Viewport{0, 0, 40, 20, 0, 1})
		st := Encode_Stats{13, 17, 19}
		emit_quads(&r, enc, {40, 20}, bad_px, scene[:], &st)
		enc->endEncoding()

		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(tex, 0, 0, {0, 0, 0}, {40, 20, 1}, buf, 0, NS.UInteger(stride), NS.UInteger(stride * 20))
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		testing.expect(t, cmd->status() == .Completed)
		testing.expect_value(t, st, Encode_Stats{13, 17, 19})
		rb := Readback{bytes = ([^]byte)(buf->contents())[:stride * 20], stride = stride, w = 40, h = 20, buffer = buf}
		near(t, pixel(rb, 10, 10), {51, 102, 153, 255}, "invalid pixels kept clear color")
	}
}

// Test-only shader with the same buffer(0) QuadConstants signature as shaders.metal,
// but painting constant magenta (1, 0, 1, 1) so a follow-up draw distinguishes whether
// the prior pipeline remained bound or `r.pipeline` replaced it.
@(private = "file")
PRIOR_PIPELINE_MSL :: `
#include <metal_stdlib>
using namespace metal;
struct QuadConstants { float4 rect; float4 color; };
struct VertexOut { float4 position [[position]]; };
vertex VertexOut prior_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                              constant QuadConstants *records [[buffer(0)]]) {
    constant QuadConstants &q = records[iid];
    float2 corners[4] = {
        float2(q.rect.x, q.rect.y), float2(q.rect.z, q.rect.y),
        float2(q.rect.x, q.rect.w), float2(q.rect.z, q.rect.w),
    };
    VertexOut out;
    out.position = float4(corners[vid], 0.0, 1.0);
    return out;
}
fragment float4 prior_fragment(VertexOut in [[stage_in]]) {
    return float4(1.0, 0.0, 1.0, 1.0);
}
`

@(private = "file")
make_prior_pipeline :: proc(t: ^testing.T, device: ^MTL.Device) -> ^MTL.RenderPipelineState {
	NS.scoped_autoreleasepool()
	src := NS.String.alloc()->initWithOdinString(PRIOR_PIPELINE_MSL)
	if !testing.expect(t, src != nil, "prior shader string") {return nil}
	lib, lib_err := device->newLibraryWithSource(src, nil)
	src->release()
	if !testing.expectf(t, lib != nil, "prior shader library: %s", ns_error_text(lib_err)) {return nil}
	vfn := lib->newFunctionWithName(NS.AT("prior_vertex"))
	ffn := lib->newFunctionWithName(NS.AT("prior_fragment"))
	lib->release()
	if !testing.expect(t, vfn != nil && ffn != nil, "prior shader functions") {
		if vfn != nil {vfn->release()}
		if ffn != nil {ffn->release()}
		return nil
	}
	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	if !testing.expect(t, desc != nil, "prior pipeline descriptor") {
		vfn->release()
		ffn->release()
		return nil
	}
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(PIXEL_FORMAT)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceRGBBlendFactor(.SourceAlpha)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	pipe_err: ^NS.Error
	pipe := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	desc->release()
	vfn->release()
	ffn->release()
	testing.expectf(t, pipe != nil, "prior pipeline: %s", ns_error_text(pipe_err))
	return pipe
}

// Verifies pipeline bind behavior on all zero-draw paths with a distinguishable prior
// pipeline (review note 2), nil guards, and intervening state changes / subsequent draws.
@(test)
pack_gpu_pipeline_bind_and_interleave :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	prior := make_prior_pipeline(t, r.device)
	if prior == nil {return}
	defer prior->release()

	// Helper: bind `prior`, run `action` on the encoder, then issue one controlled green
	// full-screen draw WITHOUT rebinding any pipeline. Returns pixel (4, 4).
	probe_bind :: proc(
		t: ^testing.T,
		r: ^Renderer,
		prior: ^MTL.RenderPipelineState,
		call_r: ^Renderer,
		pass_nil_enc: bool,
		logical_size: [2]f64,
		pixels: [2]int,
		quads: []Quad,
	) -> (
		px: [4]int,
		st: Encode_Stats,
		ok: bool,
	) {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		w, h := 16, 16
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex := r.device->newTextureWithDescriptor(td)
		if !testing.expect(t, tex != nil) {return}
		defer tex->release()

		stride := align_up(4 * w, 256)
		buf := r.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
		if !testing.expect(t, buf != nil) {return}
		defer buf->release()

		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor({0, 0, 0, 1})

		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {return}
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		if !testing.expect(t, enc != nil) {return}
		enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})
		enc->setRenderPipelineState(prior)

		st = Encode_Stats{3, 5, 7}
		target_enc := nil if pass_nil_enc else enc
		emit_quads(call_r, target_enc, logical_size, pixels, quads, &st)

		// Controlled follow-up draw: green color record, no pipeline rebind.
		// prior -> magenta (255,0,255,255); r.pipeline -> green (0,255,0,255).
		probe_rec := Quad_Constants{rect = {-1, 1, 1, -1}, color = {0, 1, 0, 1}}
		enc->setVertexBytes(([^]byte)(&probe_rec)[:size_of(Quad_Constants)], 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4, 1)
		enc->endEncoding()

		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(tex, 0, 0, {0, 0, 0}, {NS.UInteger(w), NS.UInteger(h), 1}, buf, 0, NS.UInteger(stride), NS.UInteger(stride * h))
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		if !testing.expect(t, cmd->status() == .Completed) {return}
		rb := Readback{bytes = ([^]byte)(buf->contents())[:stride * h], stride = stride, w = w, h = h, buffer = buf}
		return pixel(rb, 4, 4), st, true
	}

	magenta := [4]int{255, 0, 255, 255}
	green := [4]int{0, 255, 0, 255}
	seed_stats := Encode_Stats{3, 5, 7}
	visible_q := [?]Quad{{bounds = {0, 0, 16, 16}, clip = {0, 0, 16, 16}, rgba = {1, 0, 0, 1}}}
	rejected_q := [?]Quad{
		{bounds = {0, 0, 16, 16}, clip = {0, 0, 16, 16}, rgba = {1, 0, 0, 0}},
		{bounds = {math.nan_f64(), 0, 4, 4}, clip = {0, 0, 16, 16}, rgba = {1, 0, 0, 1}},
	}

	// (a) Empty quads: returns before binding -> prior pipeline stays bound (magenta).
	if px, st, ok := probe_bind(t, &r, prior, &r, false, {16, 16}, {16, 16}, nil); ok {
		testing.expect_value(t, px, magenta)
		testing.expect_value(t, st, seed_stats)
	}
	if px, st, ok := probe_bind(t, &r, prior, &r, false, {16, 16}, {16, 16}, visible_q[:0]); ok {
		testing.expect_value(t, px, magenta)
		testing.expect_value(t, st, seed_stats)
	}

	// (b) Nonempty all-rejected quads with valid dimensions -> r.pipeline bound (green).
	if px, st, ok := probe_bind(t, &r, prior, &r, false, {16, 16}, {16, 16}, rejected_q[:]); ok {
		testing.expect_value(t, px, green)
		testing.expect_value(t, st, seed_stats)
	}

	// (c) Nonempty quads with invalid logical_size or pixels -> r.pipeline STILL bound before return (green).
	for bad_l in ([?][2]f64{{0, 16}, {16, -1}, {math.nan_f64(), 16}, {16, math.inf_f64(1)}}) {
		if px, st, ok := probe_bind(t, &r, prior, &r, false, bad_l, {16, 16}, visible_q[:]); ok {
			testing.expectf(t, px == green, "invalid logical_size %v: got %v want green (r.pipeline bound)", bad_l, px)
			testing.expect_value(t, st, seed_stats)
		}
	}
	for bad_p in ([?][2]int{{0, 16}, {16, 0}, {-1, 16}}) {
		if px, st, ok := probe_bind(t, &r, prior, &r, false, {16, 16}, bad_p, visible_q[:]); ok {
			testing.expectf(t, px == green, "invalid pixels %v: got %v want green (r.pipeline bound)", bad_p, px)
			testing.expect_value(t, st, seed_stats)
		}
	}

	// (d) Nil guards (r == nil, r.pipeline == nil, enc == nil) -> prior pipeline stays bound (magenta).
	if px, st, ok := probe_bind(t, &r, prior, nil, false, {16, 16}, {16, 16}, visible_q[:]); ok {
		testing.expect_value(t, px, magenta)
		testing.expect_value(t, st, seed_stats)
	}
	no_pipe := r
	no_pipe.pipeline = nil
	if px, st, ok := probe_bind(t, &r, prior, &no_pipe, false, {16, 16}, {16, 16}, visible_q[:]); ok {
		testing.expect_value(t, px, magenta)
		testing.expect_value(t, st, seed_stats)
	}
	if px, st, ok := probe_bind(t, &r, prior, &r, true, {16, 16}, {16, 16}, visible_q[:]); ok {
		testing.expect_value(t, px, magenta)
		testing.expect_value(t, st, seed_stats)
	}

	// Intervening state changes (other pipeline, narrow scissor, subsequent draws) in one pass:
	// candidate and frozen reference must produce identical BGRA bytes and additive stats.
	scene1 := mixed_scene(701, 140)
	defer delete(scene1)
	scene2 := mixed_scene(702, 140)
	defer delete(scene2)

	run_interleaved :: proc(
		t: ^testing.T,
		r: ^Renderer,
		prior: ^MTL.RenderPipelineState,
		s1, s2: []Quad,
		frozen: bool,
		stats: ^Encode_Stats,
	) -> (
		rb: Readback,
		ok: bool,
	) {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()

		w, h := 40, 20
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
		td->setUsage({.RenderTarget})
		td->setStorageMode(.Private)
		tex := r.device->newTextureWithDescriptor(td)
		if !testing.expect(t, tex != nil) {return}
		defer tex->release()

		stride := align_up(4 * w, 256)
		buf := r.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
		if !testing.expect(t, buf != nil) {return}

		rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
		att := rpd->colorAttachments()->object(0)
		att->setTexture(tex)
		att->setLoadAction(.Clear)
		att->setStoreAction(.Store)
		att->setClearColor({0.05, 0.1, 0.15, 0.5})

		cmd := r.queue->commandBuffer()
		if !testing.expect(t, cmd != nil) {buf->release(); return}
		enc := cmd->renderCommandEncoderWithDescriptor(rpd)
		if !testing.expect(t, enc != nil) {buf->release(); return}
		enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})

		// Borrow 1 with full scissor.
		if frozen {
			emit_quads_frozen(r, enc, {40, 20}, {w, h}, s1, stats)
		} else {
			emit_quads(r, enc, {40, 20}, {w, h}, s1, stats)
		}

		// Intervening foreign pipeline draw under a narrow scissor.
		enc->setScissorRect(MTL.ScissorRect{4, 3, 18, 12})
		enc->setRenderPipelineState(prior)
		mid_rec := Quad_Constants{rect = {-0.5, 0.5, 0.5, -0.5}, color = {0, 1, 0, 1}}
		enc->setVertexBytes(([^]byte)(&mid_rec)[:size_of(Quad_Constants)], 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4, 1)

		// Borrow 2 must rebind r.pipeline and preserve the caller's narrow scissor.
		if frozen {
			emit_quads_frozen(r, enc, {40, 20}, {w, h}, s2, stats)
		} else {
			emit_quads(r, enc, {40, 20}, {w, h}, s2, stats)
		}

		// Subsequent foreign draw after restoring full scissor.
		enc->setScissorRect(MTL.ScissorRect{0, 0, NS.UInteger(w), NS.UInteger(h)})
		enc->setRenderPipelineState(prior)
		tail_rec := Quad_Constants{rect = {0.5, -0.5, 0.9, -0.9}, color = {0, 0, 1, 1}}
		enc->setVertexBytes(([^]byte)(&tail_rec)[:size_of(Quad_Constants)], 0)
		enc->drawPrimitives(.TriangleStrip, 0, 4, 1)

		enc->endEncoding()
		blit := cmd->blitCommandEncoder()
		blit->copyFromTexture(tex, 0, 0, {0, 0, 0}, {NS.UInteger(w), NS.UInteger(h), 1}, buf, 0, NS.UInteger(stride), NS.UInteger(stride * h))
		blit->endEncoding()
		cmd->commit()
		cmd->waitUntilCompleted()
		if !testing.expect(t, cmd->status() == .Completed) {buf->release(); return}
		rb = Readback{bytes = ([^]byte)(buf->contents())[:stride * h], stride = stride, w = w, h = h, buffer = buf}
		return rb, true
	}

	sa := Encode_Stats{10, 20, 30}
	sb := sa
	ref, ok1 := run_interleaved(t, &r, prior, scene1[:], scene2[:], true, &sa)
	if !ok1 {return}
	defer ref.buffer->release()
	got, ok2 := run_interleaved(t, &r, prior, scene1[:], scene2[:], false, &sb)
	if !ok2 {return}
	defer got.buffer->release()
	fx, fy, bad := diff_readbacks(ref, got)
	testing.expectf(t, bad == 0, "interleaved pass: %d differing bytes, first (%d,%d)", bad, fx, fy)
	testing.expect_value(t, sb, sa)
}
