#+test
package gekko_metal

// Focused CPU tests for the bounded packing kernel `pack_visible_prefix`:
// boundaries (empty/full dst, exact fill), skipping invisible/invalid sources,
// invalid-target and zero-capacity rules, untouched unused slots, resuming from
// `consumed`, and record bits versus the scalar oracle (`quad_pixel_box` +
// `ndc_x`/`ndc_y`) under whichever GEKKO_QUAD_PACK variant is compiled in.

import "core:math"
import "core:testing"

@(private = "file")
pv_sentinel_at :: proc(i: int) -> Quad_Constants {
	base := f32(1000 + i)
	return Quad_Constants{rect = {base, base + 0.5, -base, 12345}, color = {base + 1, base + 2, base + 3, base + 4}}
}

@(private = "file")
pv_bits :: proc(c: Quad_Constants) -> [8]u32 {
	return transmute([8]u32)c
}

@(private = "file")
pv_same :: proc(a, b: Quad_Constants) -> bool {
	return pv_bits(a) == pv_bits(b)
}

@(private = "file")
pv_fill_sentinel :: proc(dst: []Quad_Constants) {
	for i in 0 ..< len(dst) {
		dst[i] = pv_sentinel_at(i)
	}
}

@(private = "file")
pv_expect_untouched :: proc(t: ^testing.T, dst: []Quad_Constants, from: int) {
	for i in from ..< len(dst) {
		testing.expectf(t, pv_same(dst[i], pv_sentinel_at(i)), "dst[%d] must be untouched, got bits %v", i, pv_bits(dst[i]))
	}
}

// Scalar oracle, kept unoptimized so the reference conversions cannot be
// SLP-vectorized differently from the scalar definitions.
@(private = "file", optimization_mode = "none")
pv_reference :: #force_no_inline proc(q: Quad, lw, lh: f64, w, h: int) -> (rec: Quad_Constants, ok: bool) {
	box, visible := quad_pixel_box(q, lw, lh, w, h)
	if !visible {return {}, false}
	rec = Quad_Constants {
		rect  = {ndc_x(box.left, w), ndc_y(box.top, h), ndc_x(box.right, w), ndc_y(box.bottom, h)},
		color = q.rgba,
	}
	return rec, true
}

@(private = "file")
pv_expect_records :: proc(t: ^testing.T, dst: []Quad_Constants, written: int, expected: []Quad, lw, lh: f64, w, h: int) {
	testing.expectf(t, written == len(expected), "written=%d, want %d visible records", written, len(expected))
	n := min(written, len(expected))
	for i in 0 ..< n {
		want, ok := pv_reference(expected[i], lw, lh, w, h)
		testing.expectf(t, ok, "expected[%d] must be visible for the oracle", i)
		testing.expectf(t, pv_same(dst[i], want), "record %d bits differ: got %v want %v", i, pv_bits(dst[i]), pv_bits(want))
	}
}

@(private = "file")
pv_visible :: proc(x, y, w, h: f64, rgba: [4]f32) -> Quad {
	return Quad{bounds = {x, y, w, h}, clip = {0, 0, 40, 20}, rgba = rgba}
}

@(test)
pack_visible_prefix_boundaries :: proc(t: ^testing.T) {
	target := pack_target(40, 20, 40, 20)
	invalid := pack_target(0, 20, 40, 20)
	va := pv_visible(0, 0, 4, 4, {1, 0, 0, 1})
	vb := pv_visible(5, 0, 4, 4, {0, 1, 0, 1})
	vc := pv_visible(10, 0, 4, 4, {0, 0, 1, 1})
	vd := pv_visible(15, 0, 4, 4, {1, 1, 0, 1})
	miss := pv_visible(0, 0, 4, 4, {1, 1, 1, 0}) // alpha 0

	// Empty source: nothing consumed or written, dst untouched.
	{
		dst: [3]Quad_Constants
		pv_fill_sentinel(dst[:])
		consumed, written := pack_visible_prefix(nil, &target, dst[:])
		testing.expectf(t, consumed == 0 && written == 0, "empty source: got (%d,%d)", consumed, written)
		pv_expect_untouched(t, dst[:], 0)
	}

	// Zero capacity consumes nothing, with a valid or an invalid target.
	{
		dst: [3]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{va, vb}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:0])
		testing.expectf(t, consumed == 0 && written == 0, "zero capacity: got (%d,%d)", consumed, written)
		consumed, written = pack_visible_prefix(quads[:], &invalid, dst[:0])
		testing.expectf(t, consumed == 0 && written == 0, "zero capacity, invalid target: got (%d,%d)", consumed, written)
		pv_expect_untouched(t, dst[:], 0)
	}

	// Exact fill at the last source quad.
	{
		dst: [3]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{va, vb, vc}
		expected := [?]Quad{va, vb, vc}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 3 && written == 3, "exact fill: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
	}

	// Stops immediately when full: the miss and visible quad after the fill
	// are not consumed.
	{
		dst: [2]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{va, vb, miss, vc, vd}
		expected := [?]Quad{va, vb}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 2 && written == 2, "stop at full: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
	}

	// Skips before the filling quad count as consumed; fill lands on the last quad.
	{
		dst: [2]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{miss, va, miss, vb}
		expected := [?]Quad{va, vb}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 4 && written == 2, "fill after skips: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
	}

	// Source exhausted before dst fills: trailing slots untouched.
	{
		dst: [5]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{va, miss, vb}
		expected := [?]Quad{va, vb}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 3 && written == 2, "partial fill: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
		pv_expect_untouched(t, dst[:], written)
	}

	// Single slot, single visible quad.
	{
		dst: [1]Quad_Constants
		pv_fill_sentinel(dst[:])
		quads := [?]Quad{va}
		expected := [?]Quad{va}
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 1 && written == 1, "single slot: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
	}
}

@(test)
pack_visible_prefix_skips_invisible_and_invalid :: proc(t: ^testing.T) {
	target := pack_target(40, 20, 40, 20)
	va := pv_visible(0, 0, 4, 4, {1, 0, 0, 1})
	vb := pv_visible(20, 10, 4, 4, {0, 0, 1, 0.5})
	white := [4]f32{1, 1, 1, 1}
	all := Rect{0, 0, 40, 20}

	quads := [?]Quad {
		Quad{bounds = {0, 0, 4, 4}, clip = all, rgba = {1, 1, 1, 0}}, // transparent
		Quad{bounds = {math.nan_f64(), 0, 4, 4}, clip = all, rgba = white}, // NaN bounds
		va,
		Quad{bounds = {30, 15, 5, 5}, clip = {0, 0, 10, 10}, rgba = white}, // fully clipped out
		Quad{bounds = {5, 5, 4, 4}, clip = all, rgba = {2, 0, 0, 1}}, // color out of range
		Quad{bounds = {5, 5, -1, 4}, clip = all, rgba = white}, // non-positive extent
		Quad{bounds = {5, 5, 4, 4}, clip = all, rgba = {1, 1, 1, math.nan_f32()}}, // NaN alpha
		vb,
		Quad{bounds = {39.9, 19.9, 0.2, 0.2}, clip = all, rgba = white}, // covers no pixel center
	}
	expected := [?]Quad{va, vb}

	dst: [4]Quad_Constants
	pv_fill_sentinel(dst[:])
	consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
	testing.expectf(t, consumed == len(quads) && written == 2, "mixed skips: got (%d,%d)", consumed, written)
	pv_expect_records(t, dst[:], written, expected[:], 40, 20, 40, 20)
	pv_expect_untouched(t, dst[:], written)

	// All sources miss: all consumed, nothing written or touched.
	dst2: [3]Quad_Constants
	pv_fill_sentinel(dst2[:])
	misses := [?]Quad{quads[0], quads[1], quads[3], quads[8]}
	consumed, written = pack_visible_prefix(misses[:], &target, dst2[:])
	testing.expectf(t, consumed == len(misses) && written == 0, "all miss: got (%d,%d)", consumed, written)
	pv_expect_untouched(t, dst2[:], 0)
}

@(test)
pack_visible_prefix_invalid_target :: proc(t: ^testing.T) {
	va := pv_visible(0, 0, 4, 4, {1, 0, 0, 1})
	miss := pv_visible(0, 0, 4, 4, {1, 1, 1, 0})
	quads := [?]Quad{va, miss, va}

	invalids := [?]Pack_Target {
		pack_target(0, 20, 40, 20),
		pack_target(40, -1, 40, 20),
		pack_target(math.nan_f64(), 20, 40, 20),
		pack_target(40, math.inf_f64(1), 40, 20),
		pack_target(40, 20, 0, 20),
		pack_target(40, 20, 40, 0),
		pack_target(40, 20, -3, 20),
		{},
	}
	for ti in 0 ..< len(invalids) {
		target := invalids[ti]
		dst: [3]Quad_Constants
		pv_fill_sentinel(dst[:])
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(
			t,
			consumed == len(quads) && written == 0,
			"invalid target %d: got (%d,%d), want (%d,0)",
			ti,
			consumed,
			written,
			len(quads),
		)
		pv_expect_untouched(t, dst[:], 0)

		// Zero capacity still consumes nothing under an invalid target.
		consumed, written = pack_visible_prefix(quads[:], &target, dst[:0])
		testing.expectf(t, consumed == 0 && written == 0, "invalid target %d, zero capacity: got (%d,%d)", ti, consumed, written)
	}

	// Empty source with an invalid target and nonempty dst is (0,0).
	{
		target := pack_target(0, 0, 0, 0)
		dst: [2]Quad_Constants
		pv_fill_sentinel(dst[:])
		consumed, written := pack_visible_prefix(nil, &target, dst[:])
		testing.expectf(t, consumed == 0 && written == 0, "invalid target, empty source: got (%d,%d)", consumed, written)
		pv_expect_untouched(t, dst[:], 0)
	}
}

@(test)
pack_visible_prefix_resume :: proc(t: ^testing.T) {
	target := pack_target(40, 20, 40, 20)
	va := pv_visible(0, 0, 4, 4, {1, 0, 0, 1})
	vb := pv_visible(5, 0, 4, 4, {0, 1, 0, 1})
	vc := pv_visible(10, 0, 4, 4, {0, 0, 1, 1})

	// Resume exactly where the first call stopped; the tail slot stays untouched.
	{
		quads := [?]Quad{va, vb, vc}
		expected := [?]Quad{vc}
		dst: [2]Quad_Constants
		pv_fill_sentinel(dst[:])
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(t, consumed == 2 && written == 2, "first chunk: got (%d,%d)", consumed, written)

		dst2: [2]Quad_Constants
		pv_fill_sentinel(dst2[:])
		consumed, written = pack_visible_prefix(quads[consumed:], &target, dst2[:])
		testing.expectf(t, consumed == 1 && written == 1, "resumed chunk: got (%d,%d)", consumed, written)
		pv_expect_records(t, dst2[:], written, expected[:], 40, 20, 40, 20)
		pv_expect_untouched(t, dst2[:], written)
	}

	// Zero capacity never advances the source, however often it is retried.
	{
		quads := [?]Quad{va, vb}
		dst: [1]Quad_Constants
		pv_fill_sentinel(dst[:])
		for _ in 0 ..< 3 {
			consumed, written := pack_visible_prefix(quads[:], &target, dst[:0])
			testing.expectf(t, consumed == 0 && written == 0, "zero-capacity retry: got (%d,%d)", consumed, written)
		}
		pv_expect_untouched(t, dst[:], 0)
	}
}

@(private = "file")
pv_check_resumed :: proc(t: ^testing.T, quads, expected: []Quad, chunk_cap, want_steps: int, lw, lh: f64, w, h: int) {
	target := pack_target(lw, lh, w, h)
	chunk_buf: [8]Quad_Constants
	buf := chunk_buf[:chunk_cap]
	src := quads
	out := 0
	steps := 0
	for steps < 64 {
		if len(src) == 0 {break}
		pv_fill_sentinel(buf)
		consumed, written := pack_visible_prefix(src, &target, buf)
		testing.expectf(t, consumed > 0, "chunk %d (cap %d) made no progress", steps, chunk_cap)
		if consumed <= 0 {break}
		if out + written <= len(expected) {
			pv_expect_records(t, buf, written, expected[out:out + written], lw, lh, w, h)
		} else {
			testing.expectf(t, false, "chunk %d wrote past the expected %d records", steps, len(expected))
		}
		pv_expect_untouched(t, buf, written)
		out += written
		src = src[consumed:]
		steps += 1
	}
	testing.expectf(t, len(src) == 0, "cap %d: %d source quads left unconsumed", chunk_cap, len(src))
	testing.expectf(t, out == len(expected), "cap %d: wrote %d records, want %d", chunk_cap, out, len(expected))
	testing.expectf(t, steps == want_steps, "cap %d: took %d chunks, want %d", chunk_cap, steps, want_steps)
}

@(test)
pack_visible_prefix_resume_chunks :: proc(t: ^testing.T) {
	miss := pv_visible(0, 0, 4, 4, {1, 1, 1, 0})
	v0 := pv_visible(0, 0, 4, 4, {1, 0, 0, 1})
	v1 := pv_visible(5, 0, 4, 4, {0, 1, 0, 1})
	v2 := pv_visible(10, 0, 4, 4, {0, 0, 1, 1})
	v3 := pv_visible(15, 0, 4, 4, {1, 1, 0, 1})
	v4 := pv_visible(20, 0, 4, 4, {1, 0, 1, 1})
	v5 := pv_visible(25, 0, 4, 4, {0, 1, 1, 1})

	// Trailing miss: the final chunk may consume source while writing nothing.
	quads := [?]Quad{miss, v0, v1, miss, v2, v3, v4, miss, v5, miss}
	expected := [?]Quad{v0, v1, v2, v3, v4, v5}

	// (chunk capacity, chunk count). Cap 2 stops after v5, leaving the trailing
	// miss for a last zero-write chunk; cap 1 stops at every visible quad.
	cases := [?]struct {
		cap, steps: int,
	}{{2, 4}, {1, 7}, {3, 3}, {8, 1}}
	for c in cases {
		pv_check_resumed(t, quads[:], expected[:], c.cap, c.steps, 40, 20, 40, 20)
	}
}

@(test)
pack_visible_prefix_exact_bits :: proc(t: ^testing.T) {
	neg_zero_f32 := transmute(f32)u32(0x8000_0000)
	q0 := pv_visible(0.25, 0.5, 1.5, 1, {neg_zero_f32, 0.25, 0.5, 1})
	q1 := pv_visible(2, 1, 0.75, 1, {0.1, 0.2, 0.3, 0.001})
	q2 := Quad{bounds = {0, 0, 7.5, 3.25}, clip = {0, 0, 40, 20}, rgba = {1, 0.5, 0.25, 0.75}}
	quads := [?]Quad{q0, q1, q2}
	expected := [?]Quad{q0, q1, q2}

	targets := [?]struct {
		lw, lh: f64,
		w, h:   int,
	}{{40, 20, 40, 20}, {40, 20, 80, 40}, {40, 20, 60, 30}, {7.5, 3.25, 15, 13}}
	for tc in targets {
		target := pack_target(tc.lw, tc.lh, tc.w, tc.h)
		dst: [4]Quad_Constants
		pv_fill_sentinel(dst[:])
		consumed, written := pack_visible_prefix(quads[:], &target, dst[:])
		testing.expectf(
			t,
			consumed == len(quads) && written == len(expected),
			"target %vx%v at %dx%d: got (%d,%d)",
			tc.lw,
			tc.lh,
			tc.w,
			tc.h,
			consumed,
			written,
		)
		pv_expect_records(t, dst[:], written, expected[:], tc.lw, tc.lh, tc.w, tc.h)
		pv_expect_untouched(t, dst[:], written)
		testing.expectf(t, transmute(u32)dst[0].color[0] == 0x8000_0000, "negative zero color bit not preserved")
	}
}
