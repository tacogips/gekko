package main

// Additional external-consumer cases written during independent verification. They reuse
// the harness, the independent CPU oracle and the public images API of main.odin and add:
//   pixel_center_ties    exact pixel-center membership on both edges, with explicit counts
//   transparent_edges    zero-alpha border texels, clamp-to-edge, both alpha modes, exact
//                        destination preservation where the sampled alpha is exactly zero
//   order_alpha_overlap  straight then premultiplied overlap is order dependent, and a slice
//                        boundary between two draws never changes the result
//   random_draws         seeded random draw scripts compared with the oracle (seed from
//                        --seed). Geometry is dyadic (multiples of 1/4 point over an exact
//                        2x scale) so every pixel-center decision is exact.

import "core:fmt"
import "core:math"
import images ".."
import metal "../../metal"

// ---------------------------------------------------------------------------------
// Patterns and helpers
// ---------------------------------------------------------------------------------

pattern_edges :: proc(x, y, w, h: int) -> Rgba {
	if x == 0 || y == 0 || x == w - 1 || y == h - 1 {
		return {255, 0, 255, 0} // colored but fully transparent border
	}
	return {30, 220, 90, 255}
}

pattern_edges_premultiplied :: proc(x, y, w, h: int) -> Rgba {
	c := pattern_edges(x, y, w, h)
	a := int(c[3])
	return {u8((int(c[0]) * a + 127) / 255), u8((int(c[1]) * a + 127) / 255), u8((int(c[2]) * a + 127) / 255), c[3]}
}

pattern_half_premultiplied :: proc(x, y, w, h: int) -> Rgba {
	c := pattern_half(x, y, w, h)
	a := int(c[3])
	return {u8((int(c[0]) * a + 127) / 255), u8((int(c[1]) * a + 127) / 255), u8((int(c[2]) * a + 127) / 255), c[3]}
}

frames_equal :: proc(lhs, rhs: Frame) -> bool {
	if lhs.w != rhs.w || lhs.h != rhs.h || len(lhs.px) != len(rhs.px) {
		return false
	}
	for i in 0 ..< len(lhs.px) {
		if lhs.px[i] != rhs.px[i] {
			return false
		}
	}
	return true
}

// Largest per-channel difference between two frames of equal size.
frames_max_diff :: proc(lhs, rhs: Frame) -> int {
	if len(lhs.px) != len(rhs.px) {
		return 1 << 20
	}
	worst := 0
	for i in 0 ..< len(lhs.px) {
		for c in 0 ..< 4 {
			d := int(lhs.px[i][c]) - int(rhs.px[i][c])
			if d < 0 {d = -d}
			worst = max(worst, d)
		}
	}
	return worst
}

// ---------------------------------------------------------------------------------
// pixel_center_ties
// ---------------------------------------------------------------------------------

case_pixel_center_ties :: proc() {
	img := image_make(4, 4, pattern_gradient)
	defer image_free(&img)
	if !image_upload(&img) {return}
	srcs := [1]^Image{&img}
	logical := [2]f64{8, 8}
	below := math.nextafter(f64(2.5), f64(0))
	above := math.nextafter(f64(2.5), f64(3))

	Tie :: struct {
		name:         string,
		bounds, clip: metal.Rect,
		want:         int, // exact covered pixel count, or -1 when only the oracle decides
	}
	full := metal.Rect{0, 0, 8, 8}
	ties := [?]Tie {
		// Near edge exactly on a center is covered, far edge exactly on a center is not.
		{"bounds_near_tie", {2.5, 1.5, 3, 3}, full, 9},
		{"bounds_far_tie", {0.5, 0.5, 3, 3}, full, 9},
		{"clip_far_tie", full, {1.5, 1.5, 4, 4}, 16},
		{"clip_near_tie", full, {2.5, 2.5, 3, 3}, 9},
		// A sliver around one center, and a span between two centers that misses.
		{"half_pixel_sliver", {2.25, 2.25, 0.5, 0.5}, full, 1},
		{"between_centers_miss", {2.6, 2.6, 0.8, 0.8}, full, 0},
		// One ulp either side of a center: the oracle decides, the GPU must agree.
		{"bounds_below_center", {below, below, 3, 3}, full, -1},
		{"bounds_above_center", {above, above, 3, 3}, full, -1},
		{"clip_below_center", full, {below, below, 3, 3}, -1},
		{"clip_above_center", full, {above, above, 3, 3}, -1},
	}
	for tie in ties {
		draws := [1]images.Draw{draw_of(&img, tie.bounds, tie.clip)}
		ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
		frame, ok := render_check(tie.name, ops[:], 8, 8, logical, SENTINEL)
		if !ok {continue}
		covered := 0
		for px in frame.px {
			if px != SENTINEL {covered += 1}
		}
		if tie.want >= 0 {
			check(covered == tie.want, "%s: %d covered pixels, want exactly %d", tie.name, covered, tie.want)
		}
		frame_destroy(&frame)
	}
}

// ---------------------------------------------------------------------------------
// transparent_edges
// ---------------------------------------------------------------------------------

case_transparent_edges :: proc() {
	straight := image_make(4, 4, pattern_edges)
	premult := image_make(4, 4, pattern_edges_premultiplied)
	defer image_free(&straight)
	defer image_free(&premult)
	if !image_upload(&straight) || !image_upload(&premult) {return}

	destinations := [2]Rgba{{90, 140, 60, 255}, {90, 140, 60, 100}}
	for dst, di in destinations {
		frames: [2]Frame
		for mode in 0 ..< 2 {
			img := &straight if mode == 0 else &premult
			alpha := images.Alpha.Straight if mode == 0 else images.Alpha.Premultiplied
			draws := [1]images.Draw{draw_of(img, {2, 2, 16, 16}, {0, 0, 20, 20}, alpha)}
			srcs := [1]^Image{img}
			ops := [1]Op{{is_images = true, draws = draws[:], srcs = srcs[:]}}
			name := fmt.tprintf("transparent_edges_dst%d_mode%d", di, mode)
			frame, ok := render_check(name, ops[:], 20, 20, {20, 20}, dst)
			if !ok {continue}
			frames[mode] = frame
			// The first covered pixel samples only the clamped transparent corner texel: the
			// destination must survive (one UNorm step of blend rounding allowed) in both
			// modes, and the pixel just outside the bounds must be untouched exactly.
			check(near(frame.px[2 * 20 + 2], dst, 1),"mode %d dst %d: transparent corner changed the destination: %v", mode, di, frame.px[2 * 20 + 2])
			check(frame.px[1 * 20 + 1] == dst, "mode %d dst %d: pixel outside bounds changed: %v", mode, di, frame.px[1 * 20 + 1])
			check(frame.px[0] == dst && frame.px[19 * 20 + 19] == dst, "mode %d dst %d: far corners changed", mode, di)
			if di == 0 {
				// Interior samples only opaque texels: the opaque green replaces the destination.
				interior := frame.px[10 * 20 + 10]
				check(near(interior, Rgba{30, 220, 90, 255}, 2), "mode %d: interior %v want opaque green", mode, interior)
			}
		}
		if di == 0 && len(frames[0].px) != 0 && len(frames[1].px) != 0 {
			// Straight filtering leaks the colored transparent border into the edge band; the
			// premultiplied counterpart does not.
			check(frames_max_diff(frames[0], frames[1]) > 16, "straight and premultiplied edge bands must differ")
		}
		for &f in frames {
			frame_destroy(&f)
		}
	}
}

// ---------------------------------------------------------------------------------
// order_alpha_overlap
// ---------------------------------------------------------------------------------

case_order_alpha :: proc() {
	lower := image_make(2, 2, pattern_half)
	upper := image_make(2, 2, pattern_half_premultiplied)
	defer image_free(&lower)
	defer image_free(&upper)
	if !image_upload(&lower) || !image_upload(&upper) {return}

	d_lower := draw_of(&lower, {2, 2, 8, 8}, {0, 0, 16, 16}, .Straight)
	d_upper := draw_of(&upper, {6, 6, 8, 8}, {0, 0, 16, 16}, .Premultiplied)
	logical := [2]f64{16, 16}

	forward := [2]images.Draw{d_lower, d_upper}
	forward_srcs := [2]^Image{&lower, &upper}
	reverse := [2]images.Draw{d_upper, d_lower}
	reverse_srcs := [2]^Image{&upper, &lower}
	single_lower := [1]images.Draw{d_lower}
	single_upper := [1]images.Draw{d_upper}
	src_lower := [1]^Image{&lower}
	src_upper := [1]^Image{&upper}

	same_slice := [1]Op{{is_images = true, draws = forward[:], srcs = forward_srcs[:]}}
	split_slices := [2]Op {
		{is_images = true, draws = single_lower[:], srcs = src_lower[:]},
		{is_images = true, draws = single_upper[:], srcs = src_upper[:]},
	}
	reversed := [1]Op{{is_images = true, draws = reverse[:], srcs = reverse_srcs[:]}}

	f_same, ok_same := render_check("order_alpha_forward", same_slice[:], 16, 16, logical, SENTINEL)
	f_split, ok_split := render_check("order_alpha_split", split_slices[:], 16, 16, logical, SENTINEL)
	f_rev, ok_rev := render_check("order_alpha_reverse", reversed[:], 16, 16, logical, SENTINEL)
	if ok_same && ok_split {
		check(frames_equal(f_same, f_split), "a slice boundary between two draws changed the result")
	}
	if ok_same && ok_rev {
		// The overlap [6,10) x [6,10) blends two translucent layers: the order is visible.
		check(frames_max_diff(f_same, f_rev) > 8, "forward and reverse order must differ in the overlap (max diff %d)", frames_max_diff(f_same, f_rev))
	}
	if ok_same {frame_destroy(&f_same)}
	if ok_split {frame_destroy(&f_split)}
	if ok_rev {frame_destroy(&f_rev)}
}

// ---------------------------------------------------------------------------------
// random_draws
// ---------------------------------------------------------------------------------

Rng :: struct {
	state: u64,
}

rng_next :: proc(r: ^Rng) -> u64 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return r.state >> 33
}

rng_range :: proc(r: ^Rng, n: int) -> int {
	return int(rng_next(r) % u64(n))
}

case_random_draws :: proc() {
	pool_images := [3]Image {
		image_make(4, 4, pattern_gradient),
		image_make(2, 2, pattern_half),
		image_make(4, 2, pattern_alpha_straight),
	}
	defer {
		for &item in pool_images {
			image_free(&item)
		}
	}
	for &item in pool_images {
		if !image_upload(&item) {return}
	}

	rng := Rng {
		state = suite.seed * 2654435761 + 12345,
	}
	logical := [2]f64{16, 12}
	for iteration in 0 ..< 24 {
		draw_store: [12]images.Draw
		src_store: [12]^Image
		script: [6]Op
		op_count := 0
		store_count := 0
		for _ in 0 ..< (1 + rng_range(&rng, 5)) {
			if rng_range(&rng, 4) == 0 {
				qx := f64(rng_range(&rng, 64) - 8) / 4
				qy := f64(rng_range(&rng, 48) - 8) / 4
				qw := f64(2 + rng_range(&rng, 38)) / 4
				qh := f64(2 + rng_range(&rng, 38)) / 4
				script[op_count] = Op {
					quad = metal.Quad{bounds = {qx, qy, qw, qh}, clip = {0, 0, 16, 12}, rgba = {1, 0.5, 0, 0.5}},
				}
			} else {
				first_draw := store_count
				for _ in 0 ..< (1 + rng_range(&rng, 2)) {
					pick := rng_range(&rng, 3)
					bounds := metal.Rect {
						f64(rng_range(&rng, 64) - 8) / 4,
						f64(rng_range(&rng, 48) - 8) / 4,
						f64(2 + rng_range(&rng, 38)) / 4,
						f64(2 + rng_range(&rng, 38)) / 4,
					}
					clip := metal.Rect {
						f64(rng_range(&rng, 68) - 4) / 4,
						f64(rng_range(&rng, 52) - 4) / 4,
						f64(rng_range(&rng, 41)) / 4,
						f64(rng_range(&rng, 41)) / 4,
					}
					alpha := images.Alpha.Straight if rng_range(&rng, 2) == 0 else images.Alpha.Premultiplied
					draw_store[store_count] = draw_of(&pool_images[pick], bounds, clip, alpha)
					src_store[store_count] = &pool_images[pick]
					store_count += 1
				}
				script[op_count] = Op {
					is_images = true,
					draws     = draw_store[first_draw:store_count],
					srcs      = src_store[first_draw:store_count],
				}
			}
			op_count += 1
		}
		name := fmt.tprintf("random_draws_%d_seed_%d", iteration, suite.seed)
		frame, ok := render_check(name, script[:op_count], 32, 24, logical, SENTINEL, 3)
		if ok {frame_destroy(&frame)}
	}
}
