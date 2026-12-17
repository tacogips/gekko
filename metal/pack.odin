package gekko_metal

// CPU packing of one Quad into one Quad_Constants slot for `emit_quads`.
// Three interchangeable variants share one contract (see packing-design.md):
//   0  reference: `quad_pixel_box` + `ndc_x`/`ndc_y`, exactly the instanced baseline.
//   1  scalar candidate: target predicate hoisted once per borrow, early rejects, each far
//      edge formed once, pixel dimensions converted once.
//   2  as 1, with the independent f64 edge maps and f32 NDC maps run in SIMD lanes.
// Every lane performs the same IEEE-754 operations in the same order as the scalar
// reference: no reciprocal, no reassociation, no fast math. The public scalar helpers in
// geometry.odin stay untouched and act as the oracle in pack_test.odin.
//
// Variant 2 (SIMD) is selected as the default after paired M4 benchmarks showed
// reproducible 51.0%–68.3% CPU median savings on large visible workloads (`solid 1024–16384`)
// and 16.9%–67.5% savings on clipped/culled controls with identical BGRA readback and GPU
// medians (see `metal/packing-tests.md`). Override with `-define:GEKKO_QUAD_PACK=0`
// (reference) or `=1` (scalar).

import "core:math"
import "core:simd"

@(private)
QUAD_PACK_VARIANT :: #config(GEKKO_QUAD_PACK, 2)
#assert(QUAD_PACK_VARIANT >= 0 && QUAD_PACK_VARIANT <= 2)

// Call-local view of the pass target. Pixel dimensions are converted once and each
// conversion is made from the integer, never from another float (no double rounding).
@(private)
Pack_Target :: struct {
	lw, lh:    f64, // logical extent in points
	fw, fh:    f64, // f64(w), f64(h)
	sw, sh:    f32, // f32(w), f32(h)
	w, h:      int,
	ok:        bool, // false: every quad misses (same predicate as the head of quad_pixel_box)
	exact_f64: bool, // true when w, h <= 2^53 so int -> f64 -> f32 cannot double-round
}

@(private)
pack_target :: proc(lw, lh: f64, w, h: int) -> Pack_Target {
	MAX_EXACT_F64_INT :: 1 << 53
	return Pack_Target {
		lw = lw,
		lh = lh,
		fw = f64(w),
		fh = f64(h),
		sw = f32(w),
		sh = f32(h),
		w = w,
		h = h,
		ok = finite(lw) && finite(lh) && lw > 0 && lh > 0 && w > 0 && h > 0,
		exact_f64 = w <= MAX_EXACT_F64_INT && h <= MAX_EXACT_F64_INT,
	}
}

// Same truth value as `finite`; NaN fails the ordered comparison and infinities exceed it.
@(private = "file")
fin :: #force_inline proc(v: f64) -> bool {
	return abs(v) <= math.F64_MAX
}

// Rounded edge to pixel with the clamp guards of `edge_to_pixel`; `v` is the already
// ceil'ed scaled value, `fn` is f64(n).
@(private = "file")
clamp_edge :: #force_inline proc(v, fn: f64, n: int) -> int {
	if !(v > 0) {return 0} // also catches NaN
	if v > fn {return n}
	return int(v)
}

// Variant 1/2 front half. Every early exit implies `quad_pixel_box` rejects; the checks
// that remain are the full set the reference applies, so a survivor is accepted exactly
// when the reference accepts it. On success returns the logical intersection edges,
// computed with the reference operand order from far edges that are formed once.
@(private = "file")
pack_prepare :: #force_inline proc(q: ^Quad, t: ^Pack_Target) -> (left, top, right, bottom: f64, ok: bool) {
	b := &q.bounds
	c := &q.clip
	// Early rejects (ordered comparisons: NaN fails each of them).
	if !(q.rgba[3] > 0) || !(b.width > 0) || !(b.height > 0) || !(c.width > 0) || !(c.height > 0) {
		return
	}
	if !(q.rgba[0] >= 0 && q.rgba[0] <= 1 && q.rgba[1] >= 0 && q.rgba[1] <= 1 &&
		   q.rgba[2] >= 0 && q.rgba[2] <= 1 && q.rgba[3] <= 1) {
		return
	}
	if !(fin(b.x) && fin(b.y) && fin(b.width) && fin(b.height) &&
		   fin(c.x) && fin(c.y) && fin(c.width) && fin(c.height)) {
		return
	}
	// Far edges, once. A sum that overflows rejects the quad even if a clip would hide it.
	bx1 := b.x + b.width
	by1 := b.y + b.height
	cx1 := c.x + c.width
	cy1 := c.y + c.height
	if !(fin(bx1) && fin(by1) && fin(cx1) && fin(cy1)) {
		return
	}
	left = max(b.x, c.x, 0)
	top = max(b.y, c.y, 0)
	right = min(bx1, cx1, t.lw)
	bottom = min(by1, cy1, t.lh)
	if left >= right || top >= bottom {
		return
	}
	ok = true
	return
}

// Variant 0: unchanged reference.
@(private)
pack_box_reference :: proc(q: ^Quad, t: ^Pack_Target) -> (box: Pixel_Box, ok: bool) {
	return quad_pixel_box(q^, t.lw, t.lh, t.w, t.h)
}

// Variant 1 pixel box.
@(private)
pack_box_scalar :: proc(q: ^Quad, t: ^Pack_Target) -> (box: Pixel_Box, ok: bool) {
	if !t.ok {return}
	left, top, right, bottom, pass := pack_prepare(q, t)
	if !pass {return}
	box = Pixel_Box {
		left   = clamp_edge(math.ceil((left / t.lw) * t.fw - 0.5), t.fw, t.w),
		top    = clamp_edge(math.ceil((top / t.lh) * t.fh - 0.5), t.fh, t.h),
		right  = clamp_edge(math.ceil((right / t.lw) * t.fw - 0.5), t.fw, t.w),
		bottom = clamp_edge(math.ceil((bottom / t.lh) * t.fh - 0.5), t.fh, t.h),
	}
	if box.left >= box.right || box.top >= box.bottom {
		return {}, false
	}
	return box, true
}

// Variant 2 pixel box: lane 0 is the x axis and lane 1 the y axis, so each lane runs the
// scalar sequence divide, multiply, subtract, ceil on its own operands.
@(private)
pack_box_simd :: proc(q: ^Quad, t: ^Pack_Target) -> (box: Pixel_Box, ok: bool) {
	if !t.ok {return}
	left, top, right, bottom, pass := pack_prepare(q, t)
	if !pass {return}
	len2 := #simd[2]f64{t.lw, t.lh}
	n2 := #simd[2]f64{t.fw, t.fh}
	half := #simd[2]f64{0.5, 0.5}
	lo := simd.ceil((#simd[2]f64{left, top} / len2) * n2 - half)
	hi := simd.ceil((#simd[2]f64{right, bottom} / len2) * n2 - half)
	box = Pixel_Box {
		left   = clamp_edge(simd.extract(lo, 0), t.fw, t.w),
		top    = clamp_edge(simd.extract(lo, 1), t.fh, t.h),
		right  = clamp_edge(simd.extract(hi, 0), t.fw, t.w),
		bottom = clamp_edge(simd.extract(hi, 1), t.fh, t.h),
	}
	if box.left >= box.right || box.top >= box.bottom {
		return {}, false
	}
	return box, true
}

// NDC rect, scalar. Same expressions as `ndc_x` / `ndc_y` with cached f32 dimensions.
// Falls back to `pack_record_wide` above 2^53 so LLVM cannot double-round int64->f64->f32.
@(private)
pack_record_scalar :: #force_inline proc(dst: ^Quad_Constants, box: Pixel_Box, q: ^Quad, t: ^Pack_Target) {
	if !t.exact_f64 {
		pack_record_wide(dst, box, q.rgba, t.w, t.h)
		return
	}
	dst.rect = {
		2 * f32(box.left) / t.sw - 1,
		1 - 2 * f32(box.top) / t.sh,
		2 * f32(box.right) / t.sw - 1,
		1 - 2 * f32(box.bottom) / t.sh,
	}
	dst.color = q.rgba // bit for bit, including negative zero
}

// Cold fallback for targets above 2^53 pixels. Kept out of line with optimization disabled
// so LLVM cannot inline or SLP-vectorize the int64->f32 conversions via scvtf.2d + fcvtn
// (which double-rounds integers above 2^53).
@(private = "file", cold, optimization_mode = "none")
pack_record_wide :: #force_no_inline proc(dst: ^Quad_Constants, box: Pixel_Box, rgba: [4]f32, w, h: int) {
	dst.rect = {ndc_x(box.left, w), ndc_y(box.top, h), ndc_x(box.right, w), ndc_y(box.bottom, h)}
	dst.color = rgba
}

// NDC rect, four lanes [left, right, top, bottom]. Each lane does 2*p, / size, then either
// `- 1` (x lanes) or `1 -` (y lanes), the direction fixed per lane as in the scalar code.
// On arm64 `-o:speed`, LLVM lowers vectorized int64->f32 through scvtf.2d + fcvtn; that is
// exact for all integers <= 2^53 (every real GPU texture), and falls back to scalar
// `ndc_x`/`ndc_y` above 2^53 to prevent double rounding on synthetic CPU targets.
@(private)
pack_record_simd :: #force_inline proc(dst: ^Quad_Constants, box: Pixel_Box, q: ^Quad, t: ^Pack_Target) {
	if !t.exact_f64 {
		pack_record_wide(dst, box, q.rgba, t.w, t.h)
		return
	}
	p := #simd[4]f32{f32(box.left), f32(box.right), f32(box.top), f32(box.bottom)}
	d := #simd[4]f32{t.sw, t.sw, t.sh, t.sh}
	one := #simd[4]f32{1, 1, 1, 1}
	two := #simd[4]f32{2, 2, 2, 2}
	v := (two * p) / d
	vx := v - one
	vy := one - v
	dst.rect = {simd.extract(vx, 0), simd.extract(vy, 2), simd.extract(vx, 1), simd.extract(vy, 3)}
	dst.color = q.rgba
}

// Writes `dst` and returns true only when the quad is visible; a miss leaves `dst` alone.
@(private)
pack_quad :: #force_inline proc(q: ^Quad, t: ^Pack_Target, dst: ^Quad_Constants) -> bool {
	when QUAD_PACK_VARIANT == 0 {
		box, ok := pack_box_reference(q, t)
		if !ok {return false}
		if !t.exact_f64 {
			pack_record_wide(dst, box, q.rgba, t.w, t.h)
			return true
		}
		dst^ = Quad_Constants {
			rect  = {ndc_x(box.left, t.w), ndc_y(box.top, t.h), ndc_x(box.right, t.w), ndc_y(box.bottom, t.h)},
			color = q.rgba,
		}
		return true
	} else when QUAD_PACK_VARIANT == 1 {
		box, ok := pack_box_scalar(q, t)
		if !ok {return false}
		pack_record_scalar(dst, box, q, t)
		return true
	} else {
		box, ok := pack_box_simd(q, t)
		if !ok {return false}
		pack_record_simd(dst, box, q, t)
		return true
	}
}

// Bounded packing kernel: consumes `quads` in order, writing each visible quad with
// `pack_quad` into successive `dst` slots, and returns how many source quads were
// consumed and how many slots were written. Stops the moment `dst` is full (so a
// zero-capacity `dst` consumes nothing, even for an invalid target), skipping
// invisible/invalid sources without writing them. An invalid target consumes every
// source quad without writing when `dst` is nonempty. Slots at or past `written`
// are left untouched. Preconditions: `quads` and `dst` do not alias; the caller
// supplies a valid target pointer. No allocation.
@(private)
pack_visible_prefix :: proc(quads: []Quad, target: ^Pack_Target, dst: []Quad_Constants) -> (consumed, written: int) {
	if len(dst) == 0 {return 0, 0}
	if target == nil || !target.ok {return len(quads), 0}
	for i in 0 ..< len(quads) {
		if pack_quad(&quads[i], target, &dst[written]) {
			written += 1
			if written == len(dst) {return i + 1, written}
		}
	}
	return len(quads), written
}
