#+test
package gekko_metal

// Ordered instanced batching: exact encoded counters plus device readback compared against
// the unbatched CPU reference (quad_pixel_box + source-over, tolerance 2/255 per channel).
// Fillers sit on distinct 1-point cells so a dropped, reordered or stale-replayed record
// changes at least one pixel. See batching.md "Counters and acceptance cases".

import "core:math"
import "core:testing"
import MTL "vendor:darwin/Metal"

@(private = "file")
GRID_W :: 40
@(private = "file")
GRID_H :: 20
@(private = "file")
MISS_CELL :: GRID_W * GRID_H - 1 // never used by a visible filler (cells 0..400 only)

// Cells 0 and 1 are reserved for translucent overlap pairs that straddle batch boundaries:
// zero-based visible indices (126,127) share cell 0 and (253,254) share cell 1.
@(private = "file")
cell_quad :: proc(cell: int, rgba: [4]f32) -> Quad {
	x := f64(cell % GRID_W)
	y := f64(cell / GRID_W)
	return Quad{bounds = {x, y, 1, 1}, clip = {0, 0, GRID_W, GRID_H}, rgba = rgba}
}

@(private = "file")
visible_quad :: proc(k: int) -> Quad {
	switch k {
	case 126:
		return cell_quad(0, {1, 0, 0, 0.5})
	case 127:
		return cell_quad(0, {0, 0, 1, 0.5})
	case 253:
		return cell_quad(1, {0, 1, 0, 0.5})
	case 254:
		return cell_quad(1, {0, 0, 1, 0.5})
	}
	return cell_quad(
		k + 2,
		{f32(k % 7 + 1) / 8, f32(k % 11 + 1) / 12, f32(k % 13 + 1) / 14, 1},
	)
}

// Quads that quad_pixel_box rejects, all aimed at MISS_CELL so a wrongly drawn one is visible.
@(private = "file")
miss_quad :: proc(kind: int) -> Quad {
	white := [4]f32{1, 1, 1, 1}
	b := Rect{GRID_W - 1, GRID_H - 1, 1, 1}
	all := Rect{0, 0, GRID_W, GRID_H}
	switch kind % 4 {
	case 0:
		return Quad{bounds = {math.nan_f64(), b.y, 1, 1}, clip = all, rgba = white}
	case 1:
		return Quad{bounds = b, clip = all, rgba = {1, 1, 1, 0}}
	case 2:
		return Quad{bounds = b, clip = {0, 0, 10, 10}, rgba = white}
	}
	// Covers no pixel center at 1x or 1.5x.
	return Quad{bounds = {GRID_W - 0.9, GRID_H - 0.9, 0.2, 0.2}, clip = all, rgba = white}
}

// `n` visible quads in paint order. With `misses`, rejected quads are inserted before and
// after the visible quads at batch positions 0, 125 and 126 of every batch, plus both ends.
@(private = "file")
build_scene :: proc(n: int, misses: bool) -> [dynamic]Quad {
	out := make([dynamic]Quad, 0, n + n / 40 * 6 + 8)
	kind := 0
	add_miss :: proc(dst: ^[dynamic]Quad, counter: ^int) {
		append(dst, miss_quad(counter^))
		counter^ += 1
	}
	if misses {add_miss(&out, &kind)}
	for k in 0 ..< n {
		edge := misses && (k % 127 == 0 || k % 127 == 125 || k % 127 == 126)
		if edge {add_miss(&out, &kind)}
		append(&out, visible_quad(k))
		if edge {add_miss(&out, &kind)}
	}
	if misses {add_miss(&out, &kind)}
	return out
}

// Mismatching pixels between readback and the unbatched CPU loop. Reports the first few.
@(private = "file")
compare_cpu :: proc(t: ^testing.T, rb: Readback, quads: []Quad, what: string) -> int {
	w, h := rb.w, rb.h
	cpu := make([][4]f32, w * h) // zero = transparent black = the clear color
	defer delete(cpu)
	for q in quads {
		box, visible := quad_pixel_box(q, GRID_W, GRID_H, w, h)
		if !visible {
			continue
		}
		a := q.rgba[3]
		for y in box.top ..< box.bottom {
			for x in box.left ..< box.right {
				p := &cpu[y * w + x]
				for i in 0 ..< 3 {
					p[i] = q.rgba[i] * a + p[i] * (1 - a)
				}
				p[3] = a + p[3] * (1 - a)
			}
		}
	}
	bad := 0
	for y in 0 ..< h {
		for x in 0 ..< w {
			p := cpu[y * w + x]
			want := [4]int{int(p[0] * 255 + 0.5), int(p[1] * 255 + 0.5), int(p[2] * 255 + 0.5), int(p[3] * 255 + 0.5)}
			got := pixel(rb, x, y)
			for i in 0 ..< 4 {
				d := got[i] - want[i]
				if d < 0 {d = -d}
				if d > 2 {
					if bad < 4 {
						testing.expectf(t, false, "%s %dx%d pixel (%d,%d): got %v want %v", what, w, h, x, y, got, want)
					}
					bad += 1
					break
				}
			}
		}
	}
	return bad
}

@(private = "file")
rows_equal :: proc(a, b: Readback) -> bool {
	if a.w != b.w || a.h != b.h {return false}
	for y in 0 ..< a.h {
		for x in 0 ..< a.w {
			if pixel(a, x, y) != pixel(b, x, y) {return false}
		}
	}
	return true
}

@(private = "file")
run_batch_case :: proc(t: ^testing.T, r: ^Renderer, n, w, h: int) {
	clean := build_scene(n, false)
	defer delete(clean)
	missy := build_scene(n, true)
	defer delete(missy)

	want := Encode_Stats {
		draws   = u64((n + QUAD_BATCH_CAPACITY - 1) / QUAD_BATCH_CAPACITY),
		visible = u64(n),
		bytes   = u64(n * size_of(Quad_Constants)),
	}
	clear := MTL.ClearColor{0, 0, 0, 0}

	s_clean, s_missy: Encode_Stats
	rb1, ok1 := render_offscreen(t, r, GRID_W, GRID_H, w, h, clean[:], clear, &s_clean)
	if !ok1 {return}
	defer rb1.buffer->release()
	rb2, ok2 := render_offscreen(t, r, GRID_W, GRID_H, w, h, missy[:], clear, &s_missy)
	if !ok2 {return}
	defer rb2.buffer->release()

	testing.expectf(t, s_clean == want, "n=%d %dx%d clean stats %v want %v", n, w, h, s_clean, want)
	testing.expectf(t, s_missy == want, "n=%d %dx%d with misses stats %v want %v", n, w, h, s_missy, want)
	testing.expectf(t, compare_cpu(t, rb1, clean[:], "clean") == 0, "n=%d %dx%d clean differs from CPU model", n, w, h)
	testing.expectf(t, compare_cpu(t, rb2, missy[:], "misses") == 0, "n=%d %dx%d misses differ from CPU model", n, w, h)
	testing.expectf(t, rows_equal(rb1, rb2), "n=%d %dx%d misses changed pixels", n, w, h)

	// Explicit overlap values at 1x and 1.5x (pixel (0,0) is cell 0, (1,0) is cell 1).
	if n >= 128 {
		near(t, pixel(rb2, 0, 0), {64, 0, 128, 191}, "half red then half blue across batch 1/2")
	}
	if n >= 255 {
		near(t, pixel(rb2, 1, 0), {0, 64, 128, 191}, "half green then half blue across batch 2/3")
	}
	if n == 127 {
		// Fill 127 (the last of a full batch) is the first of the pair: half red only.
		near(t, pixel(rb2, 0, 0), {128, 0, 0, 128}, "half red alone before fill 128")
	}
}

@(test)
batch_counts_and_pixels :: proc(t: ^testing.T) {
	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	// 0, 1, capacity-1, capacity, capacity+1, 2 full, 2 full + 1, 3 full, 3 full + 17.
	counts := [?]int{0, 1, 2, 126, 127, 128, 253, 254, 255, 381, 382, 398}
	for n in counts {
		run_batch_case(t, &r, n, GRID_W, GRID_H) // 1x
	}
	// Fractional scale, short final batch, odd sizes.
	for n in ([?]int{128, 255, 398}) {
		run_batch_case(t, &r, n, GRID_W * 3 / 2, GRID_H * 3 / 2)
		run_batch_case(t, &r, n, 53, 27)
	}
}

@(test)
batch_stats_contract :: proc(t: ^testing.T) {
	// Zeroed before validation: failure leaves all-zero counters, and nil is accepted.
	stale := Encode_Stats{draws = 9, visible = 9, bytes = 9}
	ok, msg := encode_quads_stats(nil, nil, nil, 1, 1, nil, &stale)
	testing.expect(t, !ok && msg == "renderer not ready", "nil renderer rejected")
	testing.expect_value(t, stale, Encode_Stats{})

	r: Renderer
	err := renderer_init(&r)
	if !testing.expectf(t, err == "", "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer renderer_destroy(&r)

	// Existing entry point still works and ignores counters.
	quads := [?]Quad{visible_quad(5)}
	rb, rok := render_offscreen(t, &r, GRID_W, GRID_H, GRID_W, GRID_H, quads[:], {0, 0, 0, 0})
	if rok {
		defer rb.buffer->release()
		testing.expect(t, compare_cpu(t, rb, quads[:], "nil stats") == 0, "nil stats pass matches CPU model")
	}

	// Empty and fully skipped inputs encode no draw but still clear and store.
	all_skipped := [?]Quad{miss_quad(0), miss_quad(1), miss_quad(2), miss_quad(3)}
	for input in ([?][]Quad{nil, all_skipped[:]}) {
		st: Encode_Stats
		rb2, ok2 := render_offscreen(t, &r, GRID_W, GRID_H, GRID_W, GRID_H, input, {0, 0, 1, 1}, &st)
		if ok2 {
			defer rb2.buffer->release()
			testing.expect_value(t, st, Encode_Stats{})
			near(t, pixel(rb2, 3, 3), {0, 0, 255, 255}, "clear color stored with no draws")
		}
	}
}
