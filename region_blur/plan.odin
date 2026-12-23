package gekko_region_blur

// Pure integer planning and Gaussian weights. region_blur/Plan.lean proves the
// integer decisions and plan_test.odin compares these exact procedures with the
// Lean rows. Production calls these same procedures. No platform import.

import "core:math"

@(private)
MAX_EXTENT :: 16384
@(private)
MAX_FACTOR :: 32
@(private)
MAX_HALF :: 24
@(private)
CAPACITY_STEP :: 64
@(private)
WEIGHT_GROUPS :: 7

// Floor division for a positive divisor.
@(private)
floor_div :: proc(a, b: int) -> int {
	q := a / b
	if a % b != 0 && a < 0 {
		q -= 1
	}
	return q
}

// Smallest of 1, 2, 4, 8, 16, 32 with radius / f <= 8. radius is in 0 ..= 256.
@(private)
factor_for :: proc(radius: f64) -> int {
	f := 1
	for f < MAX_FACTOR && radius / f64(f) > 8 {
		f *= 2
	}
	return f
}

// Kernel half width in cells: ceil(3 * radius / f), in 1 ..= 24 for radius > 0.
@(private)
half_taps :: proc(radius: f64, f: int) -> int {
	h := int(math.ceil(3 * (radius / f64(f))))
	return clamp(h, 1, MAX_HALF)
}

// Cells of one axis: need is what the resolve pass reads, run adds the apron.
@(private)
Axis :: struct {
	need_lo, need_n: int,
	run_lo, run_n:   int,
}

// Requires 0 <= x0 < x1 <= extent.
@(private)
axis_plan :: proc(x0, x1, extent, f, h: int) -> Axis {
	need_lo, need_hi, run_lo, run_hi: int
	if f == 1 {
		need_lo, need_hi = x0, x1
		run_lo, run_hi = max(0, x0 - h), min(extent, x1 + h)
	} else {
		need_lo = floor_div(2 * x0 + 1 - f, 2 * f)
		need_hi = floor_div(2 * (x1 - 1) + 1 - f, 2 * f) + 2
		run_lo, run_hi = need_lo - h, need_hi + h
	}
	return Axis{need_lo, need_hi - need_lo, run_lo, run_hi - run_lo}
}

// Normalized weights over -h ..= h, indexed [k / 4][k % 4] for k in 0 ..= 24.
@(private)
weights :: proc(radius: f64, f, h: int) -> (out: [WEIGHT_GROUPS][4]f32) {
	s := radius / f64(f)
	w: [MAX_HALF + 1]f64
	sum := f64(0)
	for k in 0 ..= h {
		// Divide before squaring: a tiny sigma gives inf, never 0 / 0.
		ratio := f64(k) / s
		w[k] = k == 0 ? 1 : math.exp(-0.5 * ratio * ratio)
		sum += k == 0 ? w[k] : 2 * w[k]
	}
	for k in 0 ..= h {
		out[k / 4][k % 4] = f32(w[k] / sum)
	}
	return
}

// Scratch capacity: at least need on each axis, in steps of 64, never shrinking,
// capped at the Metal extent limit. Requires need <= 16384.
@(private)
capacity_for :: proc(current, need: [2]int) -> (out: [2]int) {
	for i in 0 ..< 2 {
		rounded := (need[i] + CAPACITY_STEP - 1) / CAPACITY_STEP * CAPACITY_STEP
		out[i] = max(current[i], min(rounded, MAX_EXTENT))
	}
	return
}
