#+test
#+build darwin
package gekko_projected

// Independent tests (test step). Oracles here are re-derived from
// design.md, proofs/Projected.lean (bytes/axis/scissor/write_bounds/
// split_ranges) and lifetime.qnt (result/advance/applyEvent/safe), not
// from the production code under test. Device evidence (pixels, ITF
// replay, controls) remains with consumer/replay/controls.py under the
// verify gate; see tests.md.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import "core:thread"
import gpu "../gpu"
import lt "lifetime"
import m "../metal"
import NS "core:sys/darwin/Foundation"

// ---- independent oracles -------------------------------------------------

ind_bytes :: proc(p, c, cap: i64) -> i64 {
	if p < 0 || c < 0 || cap <= 0 || cap > 65536 {
		return 0
	}
	if p > cap || c > cap {
		return 0
	}
	total := p + c // <= 131072 here, cannot overflow
	if total <= 0 || total > cap {
		return 0
	}
	return 128 * total
}

ind_rand :: proc(s: ^u64) -> u64 {
	s^ = s^ * 6364136223846793005 + 1442695040888963407
	return s^ >> 11
}

f32_bits :: proc(b: u32) -> f32 {
	return transmute(f32)b
}

f64_abs :: proc(v: f64) -> f64 {
	return v if v >= 0 else -v
}

// Quint `result`, transcribed from lifetime.qnt (domain op 0..6).
ind_result :: proc(s: lt.Slot, live: bool, idle: bool, ev: lt.Event, ceiling: u64) -> int {
	if !live {
		return 7
	}
	if ev.op == 6 {
		return 0 if idle else 1
	}
	if ev.op == 0 {
		if s.ph != 0 {
			return 1
		}
		if s.gen == ceiling {
			return 6
		}
		return 3 if ev.obs == 0 else 0
	}
	if s.gen != ev.token || ev.token == 0 {
		return 2
	}
	if ev.op == 1 || ev.op == 5 {
		if s.ph != 1 {
			return 1
		}
		return 4 if ev.op == 5 else 0
	}
	if ev.op == 2 {
		if s.ph == 0 || s.ph == 3 {
			return 1
		}
		return 3 if ev.obs == 0 else 0
	}
	if ev.op == 3 {
		if s.ph != 2 {
			return 1
		}
		return 3 if ev.obs == 0 else 0
	}
	if ev.op == 4 {
		if s.ph != 3 {
			return 1
		}
		if ev.obs == 0 {
			return 3
		}
		return 5 if ev.obs == 2 else 0
	}
	return 1
}

// Quint `advance`.
ind_advance :: proc(s: lt.Slot, ev: lt.Event, code: int) -> lt.Slot {
	if code == 4 {
		return lt.Slot{ph = 4, gen = s.gen, extent = s.extent}
	}
	if code == 5 {
		return lt.Slot{ph = 0, gen = s.gen, extent = s.extent}
	}
	if code != 0 {
		return s
	}
	if ev.op == 0 {
		return lt.Slot{ph = 1, gen = s.gen + 1, extent = ev.size}
	}
	if ev.op == 1 {
		return lt.Slot{ph = 2, gen = s.gen, extent = s.extent}
	}
	if ev.op == 3 {
		return lt.Slot{ph = 3, gen = s.gen, extent = s.extent}
	}
	return lt.Slot{ph = 0, gen = s.gen, extent = s.extent}
}

Ind_State :: struct {
	live:     bool,
	slots:    [2]lt.Slot,
	pins:     [2]lt.Pin,
	status:   int,
	legal:    bool,
	ceiling:  u64,
}

// Quint `applyEvent` (ghost ledger + legal predicate).
ind_apply :: proc(st: ^Ind_State, ev: lt.Event) -> int {
	s := st.slots[ev.i]
	p := st.pins[ev.i]
	idle := st.slots[0].ph == 0 && st.slots[1].ph == 0
	code := ind_result(s, st.live, idle, ev, st.ceiling)
	closing := code == 0 && ev.op == 6
	n := ind_advance(s, ev, code)
	release_pin := ev.op == 4 && p.gen > 0 && ev.token == p.gen && ev.obs != 0
	hold := ev.op == 3 && code == 0
	ledger := p
	if hold {
		ledger = lt.Pin{gen = s.gen, extent = s.extent}
	} else if release_pin {
		ledger = lt.NONE_HELD
	}
	legal := true
	if hold && p.gen != 0 {
		legal = false
	}
	if !(p.gen == 0 || release_pin || (s == n && !closing)) {
		legal = false
	}
	if !(s.ph == 0 || (s.extent == n.extent && s.gen == n.gen)) {
		legal = false
	}
	if !(code == 0 || code == 4 || code == 5 || s == n) {
		legal = false
	}
	if closing && !idle {
		legal = false
	}
	st.live = st.live && !closing
	if closing {
		st.slots = {lt.EMPTY_SLOT, lt.EMPTY_SLOT}
	} else {
		st.slots[ev.i] = n
	}
	st.pins[ev.i] = ledger
	st.status = code
	st.legal = legal
	return code
}

ind_fresh :: proc(ceiling: u64) -> Ind_State {
	return Ind_State{live = true, slots = {lt.EMPTY_SLOT, lt.EMPTY_SLOT}, pins = {lt.NONE_HELD, lt.NONE_HELD}, status = 0, legal = true, ceiling = ceiling}
}

// ---- numerical: checked_bytes grid vs oracle + Lean bounds ----------------

@(test)
test_ind_checked_bytes_grid :: proc(t: ^testing.T) {
	ps := [?]i64{-2, -1, 0, 1, 2, 3, 127, 128, 255, 4096, 65534, 65535, 65536, 65537, max(i64)}
	cs := [?]i64{-1, 0, 1, 2, 3, 128, 65535, 65536, 65537, max(i64)}
	caps := [?]i64{-1, 0, 1, 2, 3, 4, 65535, 65536, 65537, max(i64)}
	for p in ps {
		for c in cs {
			for cap in caps {
				got := checked_bytes(p, c, cap)
				want := ind_bytes(p, c, cap)
				testing.expectf(t, got == want, "bytes p=%d c=%d cap=%d got %d want %d", p, c, cap, got, want)
				if got != 0 {
					sum := p + c // bounded by oracle acceptance
					testing.expect(t, got % 128 == 0 && got == 128 * sum && got <= 8388608 && sum <= cap)
					// Lean split_ranges: connector j starts at 128*p, ends inside.
					for jj in 0 ..< int(c) {
						j := i64(jj)
						testing.expect(t, 128 * p <= 128 * (p + j) && 128 * (p + j) + 127 < got)
					}
				}
			}
		}
	}
	// Deterministic pseudo-random sweep over the interesting band.
	seed := u64(0x9e3779b97f4a7c15)
	for _ in 0 ..< 3000 {
		p := i64(ind_rand(&seed) % 70005) - 5
		c := i64(ind_rand(&seed) % 70005) - 5
		cap := i64(ind_rand(&seed) % 70005) - 5
		got := checked_bytes(p, c, cap)
		testing.expectf(t, got == ind_bytes(p, c, cap), "rand bytes p=%d c=%d cap=%d got %d", p, c, cap, got)
	}
	// Saturation edge of the Lean universe bound, exact.
	testing.expect_value(t, checked_bytes(65536, 0, 65536), i64(8388608))
	testing.expect_value(t, checked_bytes(0, 65536, 65536), i64(8388608))
	testing.expect_value(t, checked_bytes(65536, 0, 65535), i64(0))
}

// ---- numerical: axis/clamp by brute-force membership (Lean `scissor`) ----

@(test)
test_ind_axis_clamp_membership :: proc(t: ^testing.T) {
	sizes := [?]i64{0, 1, 5, 10}
	for ai in -3 ..= 12 {
		a := i64(ai)
		for bi in -3 ..= 12 {
			b := i64(bi)
			for size in sizes {
				// Brute oracle: count x with a<=x<b and 0<=x<size.
				want_len := i64(0)
				want_lo := i64(0)
				for xi in -5 ..< 16 {
					x := i64(xi)
					if a <= x && x < b && 0 <= x && x < size {
						if want_len == 0 {
							want_lo = x
						}
						want_len += 1
					}
				}
				testing.expectf(t, checked_axis(a, b, size) == want_len, "axis a=%d b=%d size=%d", a, b, size)
				box, ok := clamp_box(gpu.Pixel_Box{int(a), 0, int(b), 5}, {int(size), 5})
				testing.expect(t, ok == (want_len > 0))
				if ok {
					testing.expect(t, i64(box.left) == want_lo && i64(box.right - box.left) == want_len)
					for xi in -5 ..< 16 {
						x := i64(xi)
						inside := i64(box.left) <= x && x < i64(box.right)
						member := a <= x && x < b && 0 <= x && x < size
						testing.expectf(t, inside == member, "clamp x a=%d b=%d size=%d x=%d", a, b, size, x)
					}
				}
				// Y axis symmetric spot values.
				ybox, yok := clamp_box(gpu.Pixel_Box{0, int(a), 5, int(b)}, {5, int(size)})
				testing.expect(t, yok == ok)
				if yok {
					testing.expect(t, i64(ybox.top) == want_lo && i64(ybox.bottom - ybox.top) == want_len)
				}
			}
		}
	}
	// Extremes inside the contracted domain: clip edges are i32-range
	// values (clip_ok rejects wider edges before clamp_box in preflight)
	// and sizes are reserved extents, so the i64 subtraction cannot wrap.
	// A reversed full-domain box is empty; a full-domain box fills size.
	testing.expect_value(t, checked_axis(i64(max(i32)), i64(min(i32)), 8192), i64(0))
	testing.expect_value(t, checked_axis(i64(min(i32)), i64(max(i32)), 8192), i64(8192))
	testing.expect_value(t, checked_axis(min(i64), max(i64), 8192), i64(8192))
	full, full_ok := clamp_box(gpu.Pixel_Box{int(min(i32)), int(min(i32)), int(max(i32)), int(max(i32))}, {8192, 8192})
	testing.expect(t, full_ok && full == gpu.Pixel_Box{0, 0, 8192, 8192})
	testing.expect_value(t, checked_axis(5, 3, 8192), i64(0)) // reversed
	testing.expect_value(t, checked_axis(8192, 8192, 8192), i64(0)) // edge-touching
}

// ---- numerical: float bit classes and range boundaries --------------------

@(test)
test_ind_float_bit_classes :: proc(t: ^testing.T) {
	// Sweep every exponent class against mantissa/sign classes. Oracle is
	// the IEEE-754 classification itself: normal iff exp not in {0,255},
	// plus signed zero (exp 0, mantissa 0) accepted by design.
	exps := [?]u32{0, 1, 2, 126, 127, 128, 253, 254, 255}
	mants := [?]u32{0, 1, 2, 0x400000, 0x555555, 0x7fffff}
	for sign_i in 0 ..= 1 {
		sign := u32(sign_i)
		for e in exps {
			for mn in mants {
				bits := (sign << 31) | (e << 23) | mn
				want := e != 255 && !(e == 0 && mn != 0)
				testing.expectf(t, float_ok(f32_bits(bits)) == want, "bits=%x", bits)
			}
		}
	}
	// Homogeneous range boundaries, one ulp on each side.
	// w = 2^-8 is bits 0x3b800000; |x| = 65536 is bits 0x47800000; w = 256 is 0x43800000.
	testing.expect(t, corner_ok({0, 0, 0, f32_bits(0x3b800000)})) // w min
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0x3b7fffff)})) // w one ulp below
	testing.expect(t, corner_ok({0, 0, 0, f32_bits(0x43800000)})) // w max
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0x43800001)}))
	testing.expect(t, corner_ok({65536, -65536, 65536, 1}))
	testing.expect(t, !corner_ok({f32_bits(0x47800001), 0, 0, 1}))
	testing.expect(t, !corner_ok({f32_bits(0xc7800001), 0, 0, 1})) // just past -65536
	testing.expect(t, !corner_ok({0, 0, 0, -1})) // negative w
	testing.expect(t, !corner_ok({f32_bits(1), 0, 0, 1})) // subnormal x
	testing.expect(t, corner_ok({f32_bits(0x80000000), 0, 0, 1})) // signed zero x
	// Clip domain: i32 edges accepted, first int beyond i32 rejected (int is 64-bit here).
	testing.expect(t, clip_ok(gpu.Pixel_Box{int(min(i32)), int(min(i32)), int(max(i32)), int(max(i32))}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, 0, int(i64(max(i32)) + 1), 1}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{int(i64(min(i32)) - 1), 0, 0, 1}))
	testing.expect(t, clip_ok(gpu.Pixel_Box{3, 4, 3, 4})) // degenerate point is domain-valid
}

// ---- numerical: premultiplied segment counterexamples ---------------------

@(test)
test_ind_plane_segment_rules :: proc(t: ^testing.T) {
	seg_ok_rgba := proc(rgba: [4]f32) -> bool {
		return segment_ok(Segment{endpoints = {{0, 0, 0, 1}, {1, 0, 0, 1}}, rgba = rgba, clip = {0, 0, 8, 8}})
	}
	testing.expect(t, seg_ok_rgba({0, 0, 0, 0})) // transparent black
	testing.expect(t, seg_ok_rgba({0.5, 0.25, 0.125, 0.5})) // rgb == a boundary
	testing.expect(t, seg_ok_rgba({1, 1, 1, 1}))
	testing.expect(t, !seg_ok_rgba({0.75, 0, 0, 0.5})) // counterexample: r > a, all in [0,1]
	testing.expect(t, !seg_ok_rgba({0, 0.5, 0, 0.25})) // g > a
	testing.expect(t, !seg_ok_rgba({0.25, 0, 0, 0.125})) // r > a small
	testing.expect(t, seg_ok_rgba({0, 0, 0, 0.5})) // zero rgb < a is fine
	testing.expect(t, !seg_ok_rgba({-0.25, 0, 0, 1})) // negative channel
	testing.expect(t, !seg_ok_rgba({0, 0, 0, 1.5})) // alpha > 1
	testing.expect(t, !seg_ok_rgba({0, 0, 0, f32_bits(0x7fc00000)})) // NaN alpha
	testing.expect(t, !seg_ok_rgba({f32_bits(1), 0, 0, 1})) // subnormal r
	testing.expect(t, seg_ok_rgba({f32_bits(0x80000000), 0, 0, 0})) // signed zero r

	good := Plane {
		corners = {{-1, 1, 0.5, 1}, {1, 1, 0.5, 1}, {1, -1, 0.5, 1}, {-1, -1, 0.5, 1}},
		uv = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		opacity = 1,
		clip = {0, 0, 8, 8},
	}
	testing.expect(t, plane_ok(good))
	bad := good
	bad.uv[2][1] = f32_bits(0x3f800001) // one ulp above 1
	testing.expect(t, !plane_ok(bad))
	bad = good
	bad.uv[0][0] = f32_bits(0x80000000) // signed zero uv accepted
	testing.expect(t, plane_ok(bad))
	bad = good
	bad.opacity = f32_bits(0x80000000) // signed zero opacity accepted
	testing.expect(t, plane_ok(bad))
	bad = good
	bad.opacity = f32_bits(1) // subnormal opacity rejected
	testing.expect(t, !plane_ok(bad))
	bad = good
	bad.clip = {4, 4, 4, 4} // degenerate clip domain-valid (Empty decided later)
	testing.expect(t, plane_ok(bad))
	bad = good
	bad.clip = {4, 4, 3, 4}
	testing.expect(t, !plane_ok(bad))
}

// ---- numerical: error-code mapping, saturating counters, ABI --------------

@(test)
test_ind_map_code_saturation_abi :: proc(t: ^testing.T) {
	// design.md code mapping, every code x relevant op class.
	want_op0 := [8]Error{.None, .Busy, .Stale, .Allocation, .Discard_Required, .GPU_Error, .Exhausted, .Closed}
	for code in 0 ..< 8 {
		testing.expect_value(t, map_code(code, 0), want_op0[code])
		testing.expect_value(t, map_code(code, 3), want_op0[code] if code != 3 else Error.Pending)
		testing.expect_value(t, map_code(code, 4), want_op0[code] if code != 3 else Error.Pending)
	}
	testing.expect_value(t, map_code(8, 0), Error.Busy) // unknown codes fall through
	testing.expect_value(t, map_code(-1, 0), Error.Busy)

	st: State
	counter := u64(max(u64) - 5)
	sat_add(&st, &counter, 3)
	testing.expect(t, counter == max(u64) - 2 && !st.overflow)
	sat_add(&st, &counter, 10)
	testing.expect(t, counter == max(u64) && st.overflow)
	sat_add(&st, &counter, 0)
	testing.expect(t, counter == max(u64) && st.overflow) // sticky
	st2: State
	c0 := u64(0)
	sat_add(&st2, &c0, max(u64))
	testing.expect(t, c0 == max(u64) && !st2.overflow) // exact fill is not overflow
	sat_add(&st2, &c0, 1)
	testing.expect(t, c0 == max(u64) && st2.overflow)

	testing.expect_value(t, extent_code({1, 2}), 16386)
	testing.expect_value(t, extent_code({8192, 8192}), 8192 * 16384 + 8192)
	testing.expect_value(t, extent_code({0, 0}), 0)

	// Instance ABI: 8 float4 lanes, 128 bytes, lane stride 16 (design.md).
	testing.expect_value(t, size_of(Instance), 128)
	testing.expect_value(t, align_of(Instance), 16)
	testing.expect_value(t, size_of([4]f32), 16)
	inst: Instance
	base := uintptr(rawptr(&inst))
	testing.expect_value(t, uintptr(rawptr(&inst.lanes[0])) - base, uintptr(0))
	testing.expect_value(t, uintptr(rawptr(&inst.lanes[1])) - base, uintptr(16))
	testing.expect_value(t, uintptr(rawptr(&inst.lanes[7])) - base, uintptr(112))
}

// ---- numerical: perspective and premultiplied-blend oracles ----------------
// These derive, in f64, the constants the Metal consumer asserts, so the
// pixel expectations trace to arithmetic written here rather than to the
// implementation. Device sampling itself is checked by the consumer gate.

@(test)
test_ind_perspective_blend_oracles :: proc(t: ^testing.T) {
	// Top edge TL(w=1,uv=0) -> TR(w=2,uv=1): perspective uv at screen
	// fraction s is (s/2)/((1-s)+s/2); affine would give s.
	persp := proc(s: f64) -> f64 {
		return (s / 2) / ((1 - s) + s / 2)
	}
	testing.expect(t, f64_abs(persp(0.5) - 1.0 / 3.0) < 1e-12)
	testing.expect(t, f64_abs(persp(0.75) - 0.6) < 1e-12)
	testing.expect(t, f64_abs(persp(0.25) - 1.0 / 7.0) < 1e-12)
	testing.expect(t, persp(0.75) < 0.75 - 0.1) // well left of affine: checker seam side
	testing.expect(t, persp(0.25) < 0.25 - 0.1)
	testing.expect(t, f64_abs(persp(0) - 0) < 1e-12 && f64_abs(persp(1) - 1) < 1e-12)

	// Premultiplied source-over in 0..255 space: out = src + dst*(1-src_a/255).
	// consumer semi case: src premult (25,50,100,128) over dst BGRA (10,20,30,255)
	// (RGB 30,20,10). Expected BGRA (105,60,40,255) within one step.
	semi_b := 100 + 10 * (1 - 128.0 / 255.0)
	semi_g := 50 + 20 * (1 - 128.0 / 255.0)
	semi_r := 25 + 30 * (1 - 128.0 / 255.0)
	testing.expect(t, f64_abs(semi_b - 105) < 0.5 && f64_abs(semi_g - 60) < 0.5 && f64_abs(semi_r - 40) < 0.5)
	// consumer opacity-half case: red texture (200,30,30,255)*0.5 over (30,20,10,255).
	half_r := 100 + 30 * 0.5
	half_g := 15 + 20 * 0.5
	half_b := 15 + 10 * 0.5
	testing.expect(t, half_r == 115 && half_g == 25 && half_b == 20)
	// math.round is what the consumer's byte conversion uses; pin its mode here.
	testing.expect(t, int(math.round(39.94)) == 40 && int(math.round(59.96)) == 60 && int(math.round(104.98)) == 105)
}

// ---- lifetime: exhaustive transition table vs Quint oracle -----------------

@(test)
test_ind_reducer_exhaustive_table :: proc(t: ^testing.T) {
	tokens := [?]u64{0, 1, 2, 3}
	for ph in 0 ..= 4 {
		for ob in 0 ..= 1 {
			other_busy := ob == 1
			for op in 0 ..= 6 {
				for tok in tokens {
					for obs in 0 ..= 2 {
						slot := lt.Slot{ph = ph, gen = 2, extent = 1}
						other := lt.EMPTY_SLOT
						if other_busy {
							other = lt.Slot{ph = 1, gen = 1, extent = 2}
						}
						pin := lt.NONE_HELD
						if ph == 3 {
							pin = lt.Pin{gen = 2, extent = 1}
						}
						ev := lt.Event{op = op, i = 0, token = tok, size = 2, obs = obs}
						prod := lt.fresh(4)
						prod.slots = {slot, other}
						prod.pins = {pin, lt.NONE_HELD}
						ind := ind_fresh(4)
						ind.slots = {slot, other}
						ind.pins = {pin, lt.NONE_HELD}
						got := lt.apply(&prod, ev)
						want := ind_apply(&ind, ev)
						ok := got == want && prod.slots == ind.slots && prod.pins == ind.pins &&
							prod.live == ind.live && prod.status == ind.status && prod.legal == ind.legal
						testing.expectf(t, ok, "table ph=%d busy=%v op=%d tok=%d obs=%d got=%d want=%d prod=%v ind=%v", ph, other_busy, op, tok, obs, got, want, prod, ind)
					}
				}
			}
		}
	}
}

// ---- lifetime: named safety counterexamples --------------------------------

@(test)
test_ind_reducer_counterexamples :: proc(t: ^testing.T) {
	// Stale or pending polls never release a submitted pin (Lean `pinned`).
	{
		st := lt.fresh(4)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 1, obs = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 0, obs = 1}), 2)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 9, obs = 1}), 2)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 9, obs = 2}), 2)
		testing.expect(t, st.slots[0].ph == 3 && st.pins[0] == lt.Pin{gen = 1, extent = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 0}), 3)
		testing.expect(t, st.slots[0].ph == 3 && st.pins[0].gen == 1)
		// Terminal error retires only via the matching token, gen preserved.
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 2}), 5)
		testing.expect(t, st.slots[0] == lt.Slot{ph = 0, gen = 1, extent = 1} && st.pins[0] == lt.NONE_HELD)
		// Duplicate poll after retirement is Busy, never a second GPU_Error.
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 2}), 1)
	}
	// Cancel with obs 0 preserves phase/gen in Reserved, Encoded and Discard;
	// Submitted rejects cancel outright. Double submit cannot re-pin.
	{
		st := lt.fresh(4)
		lt.apply(&st, lt.Event{op = 0, i = 1, size = 2, obs = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 1, token = 1, obs = 0}), 3)
		testing.expect(t, st.slots[1] == lt.Slot{ph = 1, gen = 1, extent = 2})
		lt.apply(&st, lt.Event{op = 1, i = 1, token = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 1, token = 1, obs = 0}), 3)
		testing.expect(t, st.slots[1].ph == 2)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 1, token = 1, obs = 0}), 3)
		testing.expect(t, st.pins[1] == lt.NONE_HELD) // refused submit pins nothing
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 1, token = 1, obs = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 1, token = 1, obs = 1}), 1)
		testing.expect(t, st.pins[1] == lt.Pin{gen = 1, extent = 2})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 2, i = 1, token = 1, obs = 1}), 1)
		testing.expect(t, st.slots[1].ph == 3 && st.pins[1].gen == 1)
		// Slot 0 untouched throughout.
		testing.expect(t, st.slots[0] == lt.EMPTY_SLOT && st.pins[0] == lt.NONE_HELD)
	}
	// Discard is reached only from Reserved via op 5, and only obs-1 cancel exits it.
	{
		st := lt.fresh(4)
		lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1})
		lt.apply(&st, lt.Event{op = 1, i = 0, token = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 5, i = 0, token = 1}), 1) // Encoded, not Reserved
		testing.expect(t, st.slots[0].ph == 2)
		lt.apply(&st, lt.Event{op = 2, i = 0, token = 1, obs = 1})
		lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 5, i = 0, token = 2}), 4)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 5, i = 0, token = 2}), 1) // already Discard
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 2}), 1)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 2, obs = 1}), 1)
		testing.expect(t, st.slots[0] == lt.Slot{ph = 4, gen = 2, extent = 1})
	}
	// Allocation-failure precedence in the reducer: Busy > Exhausted > obs.
	{
		st := lt.fresh(4)
		st.slots[0] = lt.Slot{ph = 0, gen = 4, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 2, obs = 0}), 6)
		st.slots[0] = lt.Slot{ph = 1, gen = 4, extent = 1}
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 2, obs = 0}), 1)
		st.slots[0] = lt.Slot{ph = 0, gen = 3, extent = 1}
		before := st
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 2, obs = 0}), 3)
		testing.expect(t, st.slots == before.slots && st.pins == before.pins && st.live == before.live)
	}
	// Destroy: busy in either slot only; closed afterwards rejects everything.
	{
		st := lt.fresh(4)
		lt.apply(&st, lt.Event{op = 0, i = 1, size = 1, obs = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 6, i = 0}), 1)
		testing.expect(t, st.live && st.slots[1].ph == 1)
		lt.apply(&st, lt.Event{op = 2, i = 1, token = 1, obs = 1})
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 6, i = 1}), 0)
		testing.expect(t, !st.live && st.slots[0] == lt.EMPTY_SLOT && st.slots[1] == lt.EMPTY_SLOT)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 7)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 1}), 7)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 6, i = 0}), 7)
	}
	// Out-of-range slot index and unknown ops: no state change beyond status.
	{
		st := lt.fresh(4)
		lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1})
		lt.apply(&st, lt.Event{op = 1, i = 0, token = 1})
		before := st
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = -1, token = 1, obs = 1}), 2)
		testing.expect(t, st == before)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 2, token = 1, obs = 1}), 2)
		testing.expect(t, st == before)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 7, i = 0, token = 1, obs = 1}), 1)
		testing.expect(t, st.slots == before.slots && st.pins == before.pins && st.live == before.live)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = -2, i = 0, token = 1, obs = 1}), 1)
		testing.expect(t, st.slots == before.slots)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 7, i = 0, token = 9, obs = 1}), 2)
	}
}

// ---- lifetime: directed Quint traces replayed in-package -------------------
// Event/code sequences transcribed from the `run` blocks in lifetime.qnt;
// Quint itself executes the same traces in the verify gate.

ind_run_trace :: proc(t: ^testing.T, evs: []lt.Event, codes: []int) -> lt.State {
	st := lt.fresh(4)
	testing.expect(t, len(evs) == len(codes))
	for ev, i in evs {
		got := lt.apply(&st, ev)
		testing.expectf(t, got == codes[i], "trace step %d ev=%v got=%d want=%d", i, ev, got, codes[i])
		testing.expectf(t, st.legal, "trace step %d illegal: %v", i, st)
	}
	return st
}

@(test)
test_ind_directed_qnt_traces :: proc(t: ^testing.T) {
	// reverseTest: out-of-order terminal polls, stale token, destroy.
	rev: []lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1}, {op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1}, {op = 0, i = 1, size = 2, obs = 1},
		{op = 1, i = 1, token = 1, size = 2, obs = 1}, {op = 3, i = 1, token = 1, size = 2, obs = 1},
		{op = 0, i = 0, size = 2, obs = 1}, {op = 4, i = 0, token = 1, size = 1, obs = 0},
		{op = 4, i = 1, token = 1, size = 2, obs = 2}, {op = 4, i = 1, token = 1, size = 2, obs = 1},
		{op = 0, i = 1, size = 1, obs = 1}, {op = 1, i = 1, token = 2, size = 1, obs = 1},
		{op = 3, i = 1, token = 2, size = 1, obs = 1}, {op = 4, i = 1, token = 1, size = 1, obs = 1},
		{op = 6, i = 0, size = 1, obs = 1}, {op = 4, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 1, token = 2, size = 1, obs = 1}, {op = 6, i = 0, size = 1, obs = 1},
	}
	rev_codes := [18]int{0, 0, 0, 0, 0, 0, 1, 3, 5, 1, 0, 0, 0, 2, 1, 0, 0, 0}
	st := ind_run_trace(t, rev, rev_codes[:])
	testing.expect(t, !st.live && st.slots[0] == lt.EMPTY_SLOT && st.slots[1] == lt.EMPTY_SLOT)

	// cancelPendingTest: racing commit precludes abandonment.
	cp: []lt.Event = {
		{op = 0, i = 0, size = 2, obs = 1}, {op = 1, i = 0, token = 1, size = 2, obs = 1},
		{op = 2, i = 0, token = 1, size = 2, obs = 0}, {op = 0, i = 0, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 2, obs = 1}, {op = 2, i = 0, token = 1, size = 2, obs = 1},
		{op = 4, i = 0, token = 1, size = 2, obs = 1},
	}
	ind_run_trace(t, cp, []int{0, 0, 3, 1, 0, 1, 0})

	// discardTest.
	dt: []lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1}, {op = 5, i = 0, token = 1, size = 1, obs = 1},
		{op = 2, i = 0, token = 1, size = 1, obs = 0}, {op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 2, i = 0, token = 1, size = 1, obs = 1}, {op = 0, i = 0, size = 2, obs = 0},
		{op = 0, i = 0, size = 2, obs = 1}, {op = 2, i = 0, token = 2, size = 2, obs = 1},
	}
	dts := ind_run_trace(t, dt, []int{0, 4, 3, 1, 0, 3, 0, 0})
	testing.expect(t, dts.slots[0] == lt.Slot{ph = 0, gen = 2, extent = 2})

	// exhaustionTest: ceiling 4, fifth acquire is Exhausted, gen stays 4.
	et: []lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1}, {op = 2, i = 0, token = 1, size = 1, obs = 1},
		{op = 0, i = 0, size = 1, obs = 1}, {op = 2, i = 0, token = 2, size = 1, obs = 1},
		{op = 0, i = 0, size = 1, obs = 1}, {op = 2, i = 0, token = 3, size = 1, obs = 1},
		{op = 0, i = 0, size = 1, obs = 1}, {op = 2, i = 0, token = 4, size = 1, obs = 1},
		{op = 0, i = 0, size = 2, obs = 1},
	}
	ets := ind_run_trace(t, et, []int{0, 0, 0, 0, 0, 0, 0, 0, 6})
	testing.expect(t, ets.slots[0].gen == 4 && ets.slots[0].ph == 0)
}

// ---- lifetime: randomized invariant fuzz vs oracle -------------------------

ind_fuzz :: proc(t: ^testing.T, seed: u64, steps: int, ceiling: u64) {
	prod := lt.fresh(ceiling)
	ind := ind_fresh(ceiling)
	s := seed
	prev_gen := [2]u64{0, 0}
	for step in 0 ..< steps {
		i := int(ind_rand(&s) % 2)
		op := int(ind_rand(&s) % 7)
		g := prod.slots[i].gen
		tok := u64(0)
		switch ind_rand(&s) % 5 {
		case 0:
			tok = 0
		case 1:
			tok = g
		case 2:
			tok = g - 1 if g > 0 else 0
		case 3:
			tok = g + 1
		case:
			tok = 99
		}
		obs := int(ind_rand(&s) % 2)
		if op == 4 && ind_rand(&s) % 3 == 0 {
			obs = 2
		}
		ev := lt.Event{op = op, i = i, token = tok, size = 1 + int(ind_rand(&s) % 2), obs = obs}
		before := prod.slots[i]
		got := lt.apply(&prod, ev)
		want := ind_apply(&ind, ev)
		ok := got == want && prod.slots == ind.slots && prod.pins == ind.pins &&
			prod.live == ind.live && prod.status == ind.status && prod.legal == ind.legal && prod.legal
		testing.expectf(t, ok, "fuzz step=%d ev=%v got=%d want=%d prod=%v ind=%v", step, ev, got, want, prod, ind)
		// Quint `safe` invariant after every event.
		for k in 0 ..< 2 {
			sl := prod.slots[k]
			pn := prod.pins[k]
			safe := sl.gen <= ceiling && sl.ph >= 0 && sl.ph <= 4 &&
				(sl.ph == 0 || (sl.extent > 0 && sl.gen > 0)) &&
				((sl.ph == 3 && pn.gen == sl.gen && pn.extent == sl.extent) || (sl.ph != 3 && pn == lt.NONE_HELD)) &&
				(prod.live || sl == lt.EMPTY_SLOT)
			testing.expectf(t, safe, "safe violated step=%d slot=%d state=%v", step, k, prod)
			if prod.live {
				testing.expectf(t, sl.gen >= prev_gen[k], "gen regressed step=%d slot=%d", step, k)
				prev_gen[k] = sl.gen
			} else {
				prev_gen[k] = 0
			}
			// Generation/extent change only on a successful acquire, by one.
			if k == i && prod.live && (sl.gen != before.gen || sl.extent != before.extent) {
				changed := prod.live && k == i && got == 0 && op == 0 && sl.gen == before.gen + 1 && sl.extent == ev.size && sl.ph == 1
				testing.expectf(t, changed, "gen/extent jump step=%d slot=%d ev=%v before=%v after=%v code=%d", step, k, ev, before, sl, got)
			}
		}
	}
}

@(test)
test_ind_reducer_fuzz_invariants :: proc(t: ^testing.T) {
	ind_fuzz(t, 0x12345, 6000, 4)
	ind_fuzz(t, 0xdeadbeef, 800, max(u64))
}

// ---- ownership: handle/token dispatch precedence on a fake state -----------
// A hand-built State exercises check_handle/check_token ordering without a
// device: Owner before Stale before Busy, slot range before generation,
// phase before any frame inspection.

@(test)
test_ind_dispatch_precedence :: proc(t: ^testing.T) {
	st: State
	st.capacity = 4
	st.pass_id = 41
	st.life = lt.fresh(max(u64))
	st.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1}
	st.life.slots[1] = lt.Slot{ph = 0, gen = 3, extent = 1}

	p: Pass
	p.self = rawptr(&p)
	p.thread = thread_id()
	p.state = rawptr(&st)

	snap, serr := stats(&p)
	testing.expect(t, serr == .None && snap.capacity == 4 && snap.resident_bytes == 1024)

	// Nil and copied handles are Owner, with zero stats.
	ns, nerr := stats(nil)
	testing.expect(t, nerr == .Owner && ns == Stats{})
	cp := p
	cs, cerr := stats(&cp)
	testing.expect(t, cerr == .Owner && cs == Stats{})
	testing.expect_value(t, cancel(&cp, Token{owner = rawptr(&p), pass_id = 41, slot = 0, gen = 7}), Error.Owner)

	// Corrupted thread is Owner; nil state (self/thread intact) is Closed.
	saved_thread := p.thread
	p.thread = saved_thread + 1
	_, terr := stats(&p)
	testing.expect_value(t, terr, Error.Owner)
	p.thread = saved_thread
	saved_state := p.state
	p.state = nil
	_, serr2 := stats(&p)
	testing.expect_value(t, serr2, Error.Closed)
	p.state = saved_state

	// Init on a live handle is Busy before renderer/allocator validation.
	testing.expect_value(t, init(&p, nil, 4, context.allocator), Error.Busy)

	good := Token{owner = rawptr(&p), pass_id = 41, slot = 0, gen = 7}
	bad := good
	bad.owner = nil
	bad.pass_id = 999
	testing.expect_value(t, cancel(&p, bad), Error.Owner) // owner beats stale fields
	bad = good
	bad.owner = rawptr(&st)
	testing.expect_value(t, cancel(&p, bad), Error.Owner)
	bad = good
	bad.pass_id = 0
	testing.expect_value(t, cancel(&p, bad), Error.Stale)
	bad = good
	bad.pass_id = 42
	testing.expect_value(t, cancel(&p, bad), Error.Stale)
	for slot in ([?]int{-100, -1, 2, 3, 999}) {
		bad = good
		bad.slot = slot
		testing.expect_value(t, cancel(&p, bad), Error.Stale) // range checked before indexing
		testing.expect_value(t, encode(&p, bad, Frame{}, nil, nil), Error.Stale)
	}
	bad = good
	bad.gen = 0
	testing.expect_value(t, cancel(&p, bad), Error.Stale)
	bad = good
	bad.gen = 6
	testing.expect_value(t, submitted(&p, bad), Error.Stale)
	bad = good
	bad.gen = 8
	testing.expect_value(t, complete(&p, bad), Error.Stale)

	// Correct token, wrong phase: Busy, and encode never reaches frame checks
	// (a nil frame would be Bad_Input from preflight).
	testing.expect_value(t, submitted(&p, good), Error.Busy) // Reserved, not Encoded
	testing.expect_value(t, complete(&p, good), Error.Busy) // Reserved, not Submitted
	testing.expect_value(t, encode(&p, Token{owner = rawptr(&p), pass_id = 41, slot = 1, gen = 3}, Frame{}, nil, nil), Error.Busy) // Idle slot

	// The one correct cancel succeeds exactly once; then the phase rejects.
	testing.expect_value(t, cancel(&p, good), Error.None)
	testing.expect_value(t, cancel(&p, good), Error.Busy)
	testing.expect_value(t, submitted(&p, good), Error.Busy)
	testing.expect(t, st.life.slots[0] == lt.Slot{ph = 0, gen = 7, extent = 1})
	testing.expect(t, st.life.slots[1] == lt.Slot{ph = 0, gen = 3, extent = 1})
}

// ---- allocation failure: init rollback at every allocation index ----------

Ind_Alloc_Ctx :: struct {
	backing:   mem.Allocator,
	fail_on:   int, // Alloc-call index to refuse; -1 never fails
	calls:     int,
	allocs_ok: int,
	frees:     int,
}

ind_factx_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Ind_Alloc_Ctx)(data)
	switch mode {
	case .Alloc:
		idx := c.calls
		c.calls += 1
		if idx == c.fail_on {
			return nil, .Out_Of_Memory
		}
		out, err := c.backing.procedure(c.backing.data, mode, size, alignment, old_ptr, old_size, loc)
		if err == nil {
			c.allocs_ok += 1
		}
		return out, err
	case .Free:
		c.frees += 1
		return c.backing.procedure(c.backing.data, mode, size, alignment, old_ptr, old_size, loc)
	case:
		return c.backing.procedure(c.backing.data, mode, size, alignment, old_ptr, old_size, loc)
	}
}

@(test)
test_ind_allocation_failure_rollback :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	// Refuse the State allocation, then each reference array in turn. Every
	// refusal must unwind to a zero, retryable handle with balanced memory.
	for fail_on in 0 ..< 3 {
		ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = fail_on}
		a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
		p: Pass
		testing.expect_value(t, init(&p, &r, 4, a), Error.Allocation)
		testing.expect(t, p == Pass{})
		testing.expectf(t, ctx.allocs_ok == ctx.frees, "fail_on=%d allocs=%d frees=%d", fail_on, ctx.allocs_ok, ctx.frees)
		_, serr := stats(&p)
		testing.expect_value(t, serr, Error.Closed)
		// Retry with a healthy allocator succeeds on the same handle.
		testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
		testing.expect_value(t, destroy(&p), Error.None)
	}
	// Positive control: refusing a fourth allocation never triggers, so init
	// performs exactly three caller-allocator allocations (state + 2 arrays).
	{
		ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = 3}
		a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
		p: Pass
		testing.expect_value(t, init(&p, &r, 4, a), Error.None)
		testing.expect_value(t, ctx.calls, 3)
		testing.expect_value(t, destroy(&p), Error.None)
		testing.expect(t, ctx.allocs_ok == 3 && ctx.frees == 3)
	}
	// Validation precedes allocation: bad capacity / nil inputs allocate zero.
	{
		ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = -1}
		a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
		p: Pass
		testing.expect_value(t, init(&p, &r, 0, a), Error.Capacity)
		testing.expect_value(t, init(&p, &r, -3, a), Error.Capacity)
		testing.expect_value(t, init(&p, &r, 65537, a), Error.Capacity)
		testing.expect_value(t, init(&p, nil, 4, a), Error.Bad_Input)
		testing.expect_value(t, ctx.calls, 0)
		testing.expect(t, p == Pass{})
		no_proc := mem.Allocator{}
		testing.expect_value(t, init(&p, &r, 4, no_proc), Error.Bad_Input)
	}
}

// ---- ownership: Metal lifecycle, stale reacquire, exact counters ----------

@(test)
test_ind_metal_ownership_counters :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, src != nil && dst != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	s0, _ := stats(&p)
	testing.expect(t, s0.capacity == 4 && s0.resident_bytes == 1024 && s0.depth_allocations == 0 && s0.submitted_peak == 0)

	pl := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}

	// Busy destroy leaves the Reserved token fully usable.
	tok_a, _ := acquire(&p, 0, {8, 8})
	testing.expect_value(t, tok_a.gen, u64(1))
	testing.expect_value(t, destroy(&p), Error.Busy)
	testing.expect_value(t, cancel(&p, tok_a), Error.None)

	// Reacquire at the same extent reuses depth; the old token is Stale everywhere.
	tok_b, _ := acquire(&p, 0, {8, 8})
	testing.expect_value(t, tok_b.gen, u64(2))
	testing.expect_value(t, cancel(&p, tok_a), Error.Stale)
	testing.expect_value(t, submitted(&p, tok_a), Error.Stale)
	testing.expect_value(t, complete(&p, tok_a), Error.Stale)
	testing.expect_value(t, encode(&p, tok_a, Frame{}, nil, nil), Error.Stale)
	s1, _ := stats(&p)
	testing.expect(t, s1.depth_allocations == 1 && s1.depth_reuses == 1)

	// Admission failures change no counters and keep the reservation:
	// sum-over-capacity (3 planes + 2 links at capacity 4) and nil frame.
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		testing.expect_value(t, encode(&p, tok_b, frame, []Plane{pl, pl, pl}, []Segment{seg, seg}), Error.Capacity)
		testing.expect_value(t, encode(&p, tok_b, frame, []Plane{pl, pl, pl, pl, pl}, nil), Error.Capacity)
		testing.expect_value(t, encode(&p, tok_b, Frame{}, nil, nil), Error.Bad_Input)
		sx, _ := stats(&p)
		testing.expect(t, sx.uploaded_bytes == 0 && sx.plane_draws == 0 && sx.link_draws == 0 && sx.buffer_reuses == 0)
		_, busy_err := acquire(&p, 0, {8, 8})
		testing.expect_value(t, busy_err, Error.Busy)
	}
	testing.expect_value(t, cancel(&p, tok_b), Error.None)

	// A new extent allocates a replacement depth; returning allocates again.
	tok_c, _ := acquire(&p, 0, {16, 16})
	testing.expect_value(t, cancel(&p, tok_c), Error.None)
	tok_d, _ := acquire(&p, 0, {8, 8})
	testing.expect_value(t, cancel(&p, tok_d), Error.None)
	s2, _ := stats(&p)
	testing.expect(t, s2.depth_allocations == 3 && s2.depth_reuses == 1)

	// Pending submission pins nothing and counts nothing; cancel before
	// commit releases; the token is then phase-rejected, gauge untouched.
	tok_e, _ := acquire(&p, 0, {8, 8})
	testing.expect_value(t, submitted(&p, tok_e), Error.Busy) // Reserved
	testing.expect_value(t, complete(&p, tok_e), Error.Busy) // Reserved
	cmd_e := r.queue->commandBuffer()
	frame_e := Frame{renderer = &r, command = cmd_e, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok_e, frame_e, []Plane{pl}, nil), Error.None)
	testing.expect_value(t, complete(&p, tok_e), Error.Busy) // Encoded, not Submitted
	testing.expect_value(t, submitted(&p, tok_e), Error.Pending) // not yet committed
	se, _ := stats(&p)
	testing.expect(t, se.submitted == 0 && se.submitted_current == 0 && se.uploaded_bytes == 128 && se.plane_draws == 1 && se.buffer_reuses == 0)
	testing.expect_value(t, cancel(&p, tok_e), Error.None)
	testing.expect_value(t, submitted(&p, tok_e), Error.Busy)
	testing.expect_value(t, complete(&p, tok_e), Error.Busy)

	// Second mapped batch on this slot is the first buffer reuse. After
	// commit the gauge moves exactly once; duplicate submit is Busy.
	tok_f, _ := acquire(&p, 0, {8, 8})
	cmd_f := r.queue->commandBuffer()
	frame_f := Frame{renderer = &r, command = cmd_f, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok_f, frame_f, []Plane{pl}, []Segment{seg}), Error.None)
	sf, _ := stats(&p)
	testing.expect(t, sf.uploaded_bytes == 384 && sf.plane_draws == 2 && sf.link_draws == 1 && sf.buffer_reuses == 1)
	cmd_f->commit()
	testing.expect_value(t, submitted(&p, tok_f), Error.None)
	testing.expect_value(t, submitted(&p, tok_f), Error.Busy)
	testing.expect_value(t, cancel(&p, tok_f), Error.Busy) // Submitted pins held
	sf2, _ := stats(&p)
	testing.expect(t, sf2.submitted == 1 && sf2.submitted_current == 1 && sf2.submitted_peak == 1)
	cmd_f->waitUntilCompleted()
	testing.expect_value(t, complete(&p, tok_f), Error.None)
	testing.expect_value(t, complete(&p, tok_f), Error.Busy) // duplicate poll
	sf3, _ := stats(&p)
	testing.expect(t, sf3.submitted_current == 0 && sf3.submitted_peak == 1 && sf3.terminal_failures == 0 && sf3.unsafe_reuse == 0 && !sf3.overflow)

	// Slot independence at production level.
	tok_g, _ := acquire(&p, 0, {8, 8})
	tok_h, _ := acquire(&p, 1, {8, 8})
	testing.expect_value(t, cancel(&p, tok_g), Error.None)
	testing.expect_value(t, cancel(&p, tok_g), Error.Busy)
	tok_g2, _ := acquire(&p, 0, {8, 8})
	testing.expect(t, tok_g2.gen == tok_g.gen + 1 && tok_g2.pass_id == tok_g.pass_id)
	testing.expect_value(t, cancel(&p, tok_h), Error.None) // slot 1 unaffected by slot 0 churn
	testing.expect_value(t, cancel(&p, tok_g2), Error.None)

	// Destroy, reinit at same address: fresh identity and zeroed counters;
	// the previous incarnation's token is Stale, the new one works.
	testing.expect_value(t, destroy(&p), Error.None)
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	sr, _ := stats(&p)
	testing.expect(t, sr.uploaded_bytes == 0 && sr.submitted_peak == 0 && sr.depth_allocations == 0 && sr.plane_draws == 0)
	testing.expect_value(t, cancel(&p, tok_g2), Error.Stale)
	tok_z, _ := acquire(&p, 0, {8, 8})
	testing.expect(t, tok_z.pass_id != tok_g2.pass_id && tok_z.gen == 1)
	testing.expect_value(t, cancel(&p, tok_z), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
}

// ---- slice shape regression: nil-data / negative-length slices ------------
// Design stage 1 rejects negative lengths and nonempty nil-data slices as
// Bad_Input before indexing either slice. Slice headers are forged with
// runtime.Raw_Slice, the idiom atlas/review_test.odin uses for the same
// malformed-shape cases in its own preflight.

@(test)
test_ind_slice_shape_regression :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, src != nil && dst != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})

	pl := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}
	pl_backing := []Plane{pl}
	seg_backing := []Segment{seg}
	nil_planes := transmute([]Plane)runtime.Raw_Slice{data = nil, len = 1}
	neg_planes := transmute([]Plane)runtime.Raw_Slice{data = raw_data(pl_backing), len = -1}
	nil_segs := transmute([]Segment)runtime.Raw_Slice{data = nil, len = 1}
	neg_segs := transmute([]Segment)runtime.Raw_Slice{data = raw_data(seg_backing), len = -1}

	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)
	testing.expect_value(t, encode(&p, tok, frame, nil_planes, nil), Error.Bad_Input)
	testing.expect_value(t, encode(&p, tok, frame, neg_planes, nil), Error.Bad_Input)
	testing.expect_value(t, encode(&p, tok, frame, nil, nil_segs), Error.Bad_Input)
	testing.expect_value(t, encode(&p, tok, frame, nil, neg_segs), Error.Bad_Input)
	testing.expect_value(t, encode(&p, tok, frame, pl_backing, neg_segs), Error.Bad_Input)
	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws)
	_, busy_err := acquire(&p, 0, {8, 8})
	testing.expect_value(t, busy_err, Error.Busy) // reservation intact

	// The same reservation still encodes and cancels cleanly afterwards.
	testing.expect_value(t, encode(&p, tok, frame, pl_backing, nil), Error.None)
	testing.expect_value(t, cancel(&p, tok), Error.None)
}

// ---- alias precedence and repeated sources --------------------------------
// Stage order pins: the alias scan (stage 4) runs before source class
// checks (stage 6), geometry validation (stage 7) and the Empty decision,
// even for a plane whose scissor is empty. Repeated references to one
// source are legal and pin/release in balance.

@(test)
test_ind_alias_precedence_repeated_source :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	// RenderTarget-only usage: as a source this fails stage 6 (no
	// ShaderRead), so Alias here can only come from stage 4 winning.
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, src != nil && dst != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	good := test_plane(src)

	alias_pl := good
	alias_pl.texture = dst
	bad_op_alias := alias_pl
	bad_op_alias.opacity = 2 // stage 7 would be Bad_Input; Alias must win
	clipped_alias := alias_pl
	clipped_alias.clip = {20, 20, 30, 30} // empty scissor: Alias, not Empty

	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{alias_pl}, nil), Error.Alias)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{bad_op_alias}, nil), Error.Alias)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{clipped_alias}, nil), Error.Alias)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good, alias_pl}, nil), Error.Alias)
	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws)

	// The same source twice is legal: two draws, one batch of 256 bytes,
	// and cancel balances both pins (destroy below then succeeds).
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good, good}, nil), Error.None)
	sx, _ := stats(&p)
	testing.expect(t, sx.plane_draws == before.plane_draws + 2 && sx.uploaded_bytes == before.uploaded_bytes + 256)
	testing.expect_value(t, cancel(&p, tok), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
	p = {}
}

// ---- submission racing completion -----------------------------------------
// submitted() accepts Completed evidence when registration happens after
// the command already finished (design retirement table); the gauge moves
// exactly once and a duplicate registration is Busy.

@(test)
test_ind_submit_after_completion :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	if !testing.expect(t, src != nil && dst != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&dst)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{test_plane(src)}, nil), Error.None)
	cmd->commit()
	cmd->waitUntilCompleted() // completion races ahead of registration
	testing.expect_value(t, submitted(&p, tok), Error.None)
	testing.expect_value(t, submitted(&p, tok), Error.Busy)
	s0, _ := stats(&p)
	testing.expect(t, s0.submitted == 1 && s0.submitted_current == 1 && s0.submitted_peak == 1)
	testing.expect_value(t, complete(&p, tok), Error.None)
	s1, _ := stats(&p)
	testing.expect(t, s1.submitted_current == 0 && s1.terminal_failures == 0)
}

// ---- wrong-thread ownership on a real thread ------------------------------
// Regression for the first verify failure: the consumer's wrong-thread
// probe matches the current core:thread signature proc(rawptr). A stats
// call from a spawned thread on a live handle is Owner, and the owning
// thread keeps working afterwards.

Ind_Thread_Arg :: struct {
	pass: ^Pass,
	err:  Error,
}

ind_thread_stats :: proc(data: rawptr) {
	arg := (^Ind_Thread_Arg)(data)
	_, arg.err = stats(arg.pass)
}

@(test)
test_ind_wrong_thread_handle :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	arg := Ind_Thread_Arg{pass = &p, err = .None}
	th := thread.create_and_start_with_data(&arg, ind_thread_stats)
	testing.expect(t, th != nil)
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, arg.err, Error.Owner)
	_, serr := stats(&p)
	testing.expect_value(t, serr, Error.None) // owning thread unaffected
}

// ---- acquire precedence on a fake state (no device) -----------------------
// Bounds (Bad_Input) precede Busy; a generation at the u64 ceiling is
// Exhausted with a zero token and no state change. Production acquire
// checks bounds, then phase, then generation, then device readiness, so
// both results are reachable without a renderer.

@(test)
test_ind_acquire_precedence :: proc(t: ^testing.T) {
	st: State
	st.capacity = 4
	st.pass_id = 41
	st.life = lt.fresh(max(u64))
	st.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1} // Reserved
	st.life.slots[1] = lt.Slot{ph = 0, gen = max(u64), extent = 1} // ceiling

	p: Pass
	p.self = rawptr(&p)
	p.thread = thread_id()
	p.state = rawptr(&st)

	// Bad extent on a busy slot is Bad_Input, not Busy.
	btok, berr := acquire(&p, 0, {0, 8})
	testing.expect_value(t, berr, Error.Bad_Input)
	testing.expect(t, btok == Token{})
	_, xerr := acquire(&p, 0, {8193, 8})
	testing.expect_value(t, xerr, Error.Bad_Input)
	_, serr := acquire(&p, -1, {8, 8})
	testing.expect_value(t, serr, Error.Bad_Input)
	// Ceiling generation: Exhausted, zero token, generation never wraps.
	etok, eerr := acquire(&p, 1, {8, 8})
	testing.expect_value(t, eerr, Error.Exhausted)
	testing.expect(t, etok == Token{})
	testing.expect(t, st.life.slots[1] == lt.Slot{ph = 0, gen = max(u64), extent = 1})
}

// ---- reducer: generation ceiling never wraps -------------------------------

@(test)
test_ind_reducer_ceiling_wrap :: proc(t: ^testing.T) {
	// Production ceiling u64 max: acquire at the ceiling is Exhausted and
	// the generation stays at max instead of wrapping to zero.
	st := lt.fresh(max(u64))
	st.slots[0] = lt.Slot{ph = 0, gen = max(u64), extent = 1}
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 2, obs = 1}), 6)
	testing.expect(t, st.slots[0].gen == max(u64) && st.slots[0].ph == 0)
	// The other slot is independent and still acquires at generation 1.
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 1, size = 1, obs = 1}), 0)
	testing.expect(t, st.slots[1] == lt.Slot{ph = 1, gen = 1, extent = 1})
	// Replay ceiling 4: exhaustion on slot 0 does not block slot 1.
	st4 := lt.fresh(4)
	st4.slots[0] = lt.Slot{ph = 0, gen = 4, extent = 2}
	testing.expect_value(t, lt.apply(&st4, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 6)
	testing.expect_value(t, lt.apply(&st4, lt.Event{op = 0, i = 1, size = 2, obs = 1}), 0)
	testing.expect(t, st4.slots[1].gen == 1 && st4.slots[0].gen == 4)
}
