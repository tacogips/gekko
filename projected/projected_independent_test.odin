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
import MTL "vendor:darwin/Metal"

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
	#partial switch mode {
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

// ---- numerical: boundary edges not in the grids above -----------------------

@(test)
test_ind_numerical_boundary_edges :: proc(t: ^testing.T) {
	// A non-positive axis size can never contain a pixel, for any edges.
	for size in ([?]i64{-5, -1, 0}) {
		for a in ([?]i64{-3, 0, 5}) {
			for b in ([?]i64{-1, 0, 7}) {
				testing.expectf(t, checked_axis(a, b, size) == 0, "axis a=%d b=%d size=%d", a, b, size)
			}
		}
	}
	// Zero extent on either axis makes every clip empty.
	_, ok_w := clamp_box(gpu.Pixel_Box{0, 0, 8, 8}, {0, 8})
	_, ok_h := clamp_box(gpu.Pixel_Box{0, 0, 8, 8}, {8, 0})
	testing.expect(t, !ok_w && !ok_h)

	// One-ulp excursions on y, z and w (x is covered in the bit-class test);
	// negative z inside the range is the near-plane crossing input and passes.
	testing.expect(t, !corner_ok({0, f32_bits(0x47800001), 0, 1}))
	testing.expect(t, !corner_ok({0, 0, f32_bits(0xc7800001), 1}))
	testing.expect(t, corner_ok({0, 0, -65536, 1}))
	testing.expect(t, corner_ok({0, 0, -0.5, 1}))
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0x80000000)})) // w = -0

	// Opacity exactly zero is admission-valid (every fragment discards);
	// a blue-channel premultiplied counterexample joins the r/g ones above.
	pl := test_plane(nil)
	pl.opacity = 0
	testing.expect(t, plane_ok(pl))
	seg := Segment{endpoints = {{0, 0, 0, 1}, {1, 0, 0, 1}}, rgba = {0, 0, 0.75, 0.5}, clip = {0, 0, 8, 8}}
	testing.expect(t, !segment_ok(seg))

	// Code 3 is Allocation for acquire (op 0) and Pending for every later op.
	for op in 0 ..= 6 {
		want := Error.Allocation if op == 0 else Error.Pending
		testing.expectf(t, map_code(3, op) == want, "map_code(3,%d)=%v want %v", op, map_code(3, op), want)
	}
	// Extent codes are distinct and ordered inside the acquire domain
	// (each axis in 1..8192, so the x*16384+y packing cannot collide there).
	testing.expect(t, extent_code({2, 1}) > extent_code({1, 8192}))
	testing.expect(t, extent_code({8192, 8192}) > extent_code({8192, 1}))
	testing.expect(t, extent_code({1, 1}) != extent_code({1, 2}))
}

// ---- identity: pass-id issuance is monotonic and never wraps ----------------

@(test)
test_ind_pass_id_monotonic_exhaustion :: proc(t: ^testing.T) {
	// Exhaustion and monotonicity on a test-local counter: the live
	// process-global next_pass_id is never mutated here, so this is safe
	// under the parallel test runner (concurrent init() calls issue ids
	// through the locked global and cannot be spuriously exhausted or
	// rewound).
	local: u64 = 41
	a, ea := issue_pass_id_from(&local)
	b, eb := issue_pass_id_from(&local)
	testing.expect(t, ea == .None && eb == .None)
	testing.expect(t, a == 42 && b == a + 1 && local == 43)
	// At the ceiling the issuer refuses instead of wrapping to a live id.
	local = max(u64)
	zid, zerr := issue_pass_id_from(&local)
	testing.expect(t, zid == 0 && zerr == .Exhausted)
	testing.expect_value(t, local, max(u64))
	// The locked global issuer stays strictly monotonic under concurrency;
	// ids issued by other tests may interleave, so assert order, not gaps.
	ga, gea := issue_pass_id()
	gb, geb := issue_pass_id()
	testing.expect(t, gea == .None && geb == .None)
	testing.expect(t, gb > ga)
}

// ---- replay: recorded events replay deterministically, prefix-exact ---------
// Mimics the ITF replay property in-package: events recorded from one run,
// replayed from a fresh reducer, reproduce the state at every step, and
// the state after k steps equals a from-scratch run truncated at k.

@(test)
test_ind_replay_prefix_determinism :: proc(t: ^testing.T) {
	evs: [192]lt.Event
	prod := lt.fresh(4)
	s := u64(0x5eed1234)
	for step in 0 ..< 192 {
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
		evs[step] = ev
		lt.apply(&prod, ev)
	}
	rep := lt.fresh(4)
	for idx in 0 ..< 192 {
		lt.apply(&rep, evs[idx])
		pre := lt.fresh(4)
		for k in 0 ..= idx {
			lt.apply(&pre, evs[k])
		}
		testing.expectf(t, pre == rep, "replay prefix diverged at step %d: %v vs %v", idx, pre, rep)
	}
	testing.expect(t, rep == prod)
}

// ---- texture helper with caller-chosen storage (test_texture is Shared) -----

@(private)
ind_texture_mode :: proc(r: ^m.Renderer, size: [2]int, usage: MTL.TextureUsage, storage: MTL.StorageMode) -> ^gpu.Texture {
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(size.x), NS.UInteger(size.y), false)
	desc->setUsage(usage)
	desc->setStorageMode(storage)
	return r.device->newTextureWithDescriptor(desc)
}

// ---- preflight stage order: first failure wins, counters never move --------
// Stage 1 (shape/capacity/empty/nil-texture) before stage 2 (device and
// command status), stage 3 (extent) before stage 4 (alias), stage 4 before
// stages 5/6 (classes), stage 6 before stage 7 (geometry), stage 7 before
// the Empty decision. Every rejection leaves the reservation Reserved with
// zero counter movement, proven by the counters snapshot and a clean
// encode+cancel on the same token afterwards.

@(test)
test_ind_preflight_stage_order :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	src := test_texture(&r, {4, 4}, {.ShaderRead, .RenderTarget})
	src_bad := test_texture(&r, {4, 4}, {.RenderTarget}) // no ShaderRead: stage 6
	dst := test_texture(&r, {8, 8}, {.RenderTarget})
	dst16 := test_texture(&r, {16, 16}, {.RenderTarget})
	if !testing.expect(t, src != nil && src_bad != nil && dst != nil && dst16 != nil) {return}
	defer gpu.release_texture(&src)
	defer gpu.release_texture(&src_bad)
	defer gpu.release_texture(&dst)
	defer gpu.release_texture(&dst16)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	good := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)

	// Empty (stage 1) beats Device (stage 2): a foreign renderer pointer is
	// never dereferenced because the empty-batch decision comes first.
	other: m.Renderer
	fr := frame
	fr.renderer = &other
	testing.expect_value(t, encode(&p, tok, fr, nil, nil), Error.Empty)
	// Capacity (stage 1) beats Device (stage 2) and Alias (stage 4).
	testing.expect_value(t, encode(&p, tok, fr, []Plane{good, good, good, good, good}, nil), Error.Capacity)
	alias_pl := good
	alias_pl.texture = dst
	testing.expect_value(t, encode(&p, tok, frame, []Plane{alias_pl, good, good, good, good}, nil), Error.Capacity)
	// Nil texture (stage 1 scan) beats Device (stage 2).
	no_tex := good
	no_tex.texture = nil
	testing.expect_value(t, encode(&p, tok, fr, []Plane{no_tex}, nil), Error.Bad_Input)
	// Reserved-extent mismatch (stage 3) beats Alias (stage 4).
	fm := frame
	fm.pixels = {16, 16}
	testing.expect_value(t, encode(&p, tok, fm, []Plane{alias_pl}, nil), Error.Bad_Input)
	// Raw target extent mismatch (stage 3) is Bad_Input even when the
	// reserved pixels match: the 16x16 target is rejected before narrowing.
	ft := frame
	ft.target = dst16
	testing.expect_value(t, encode(&p, tok, ft, []Plane{good}, nil), Error.Bad_Input)
	// Source class (stage 6: no ShaderRead) beats geometry (stage 7).
	bad_src := good
	bad_src.texture = src_bad
	bad_src.opacity = 2
	testing.expect_value(t, encode(&p, tok, frame, []Plane{bad_src}, nil), Error.Unsupported)
	// Geometry (stage 7) beats Empty: bad opacity wins over an offscreen clip.
	bad_off := good
	bad_off.opacity = 2
	bad_off.clip = {20, 20, 30, 30}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{bad_off}, nil), Error.Bad_Input)
	// All clips empty (planes and links) is Empty, after full validation.
	off_pl := good
	off_pl.clip = {20, 20, 30, 30}
	off_seg := seg
	off_seg.clip = {20, 20, 30, 30}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{off_pl}, []Segment{off_seg}), Error.Empty)
	// A malformed last link (premultiplied counterexample r > a) rejects the
	// whole batch in stage 7, after the good plane and link.
	bad_seg := seg
	bad_seg.rgba = {0.75, 0, 0, 0.5}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, []Segment{seg, bad_seg}), Error.Bad_Input)

	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws && after.submitted == before.submitted)
	_, busy_err := acquire(&p, 0, {8, 8})
	testing.expect_value(t, busy_err, Error.Busy) // reservation intact through every rejection

	// Command evidence (stage 2 Busy) beats Alias (stage 4): encode slot 0
	// for real, commit the shared command, then slot 1 with an aliasing
	// plane on the committed command is Busy, and so is a good plane.
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, nil), Error.None)
	cmd->commit()
	tok1, _ := acquire(&p, 1, {8, 8})
	testing.expect_value(t, encode(&p, tok1, frame, []Plane{alias_pl}, nil), Error.Busy)
	testing.expect_value(t, encode(&p, tok1, frame, []Plane{good}, nil), Error.Busy)
	sx, _ := stats(&p)
	testing.expect(t, sx.plane_draws == before.plane_draws + 1 && sx.uploaded_bytes == before.uploaded_bytes + 128)
	// Retire slot 0 properly, then the still-Reserved slot 1 cancels.
	testing.expect_value(t, submitted(&p, tok), Error.None)
	cmd->waitUntilCompleted()
	testing.expect_value(t, complete(&p, tok), Error.None)
	testing.expect_value(t, cancel(&p, tok1), Error.None)
}

// ---- view / buffer-backing alias forms and storage classification ----------
// Direct aliases() cases both ways, sibling views sharing a root, and an
// unrelated view; encode-level Alias for view-of-target in both directions
// and for a clipped view source; Unsupported for a view source against an
// unrelated target, a buffer-backed source, and Memoryless target/source.
// View and buffer-backed idioms copied from atlas/review_test.odin and
// pixel_buffer/pool_test.odin (newTextureViewWithPixelFormat,
// newTextureWithDescriptor on a buffer).

@(test)
test_ind_view_alias_and_classification :: proc(t: ^testing.T) {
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

	view_dst := dst->newTextureViewWithPixelFormat(.BGRA8Unorm)
	view_dst2 := dst->newTextureViewWithPixelFormat(.BGRA8Unorm)
	view_src := src->newTextureViewWithPixelFormat(.BGRA8Unorm)
	if !testing.expect(t, view_dst != nil && view_dst2 != nil && view_src != nil) {return}
	defer view_dst->release()
	defer view_dst2->release()
	defer view_src->release()

	// Predicate level: parent in both directions, siblings via the shared
	// root, unrelated textures (and an unrelated view) are not aliases.
	testing.expect(t, aliases(view_dst, dst))
	testing.expect(t, aliases(dst, view_dst))
	testing.expect(t, aliases(view_dst, view_dst2))
	testing.expect(t, !aliases(view_src, dst))
	testing.expect(t, !aliases(src, dst))

	// Buffer-backed textures over one buffer alias each other (buffer
	// equality) but not an unrelated target; both fail the class gate.
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 64, 4, false)
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Shared)
	backing := r.device->newBufferWithLength(NS.UInteger(256 * 4), {})
	bt: ^gpu.Texture
	bt2: ^gpu.Texture
	if testing.expect(t, backing != nil) {
		bt = backing->newTextureWithDescriptor(td, 0, 256)
		bt2 = backing->newTextureWithDescriptor(td, 0, 256)
		if testing.expect(t, bt != nil && bt2 != nil) {
			testing.expect(t, aliases(bt, bt2) && !common_class_ok(bt))
			testing.expect(t, !aliases(bt, dst))
		}
	}

	// Memoryless storage classification (atlas/review_test.odin creates
	// one successfully): rejected by storage_ok on either side.
	mem_tgt := ind_texture_mode(&r, {8, 8}, {.RenderTarget}, .Memoryless)
	mem_src := ind_texture_mode(&r, {4, 4}, {.ShaderRead, .RenderTarget}, .Memoryless)
	prv_src := ind_texture_mode(&r, {4, 4}, {.ShaderRead, .RenderTarget}, .Private)
	if !testing.expect(t, mem_tgt != nil && mem_src != nil && prv_src != nil) {return}
	defer gpu.release_texture(&mem_tgt)
	defer gpu.release_texture(&mem_src)
	defer gpu.release_texture(&prv_src)
	testing.expect(t, !storage_ok(mem_tgt) && !storage_ok(mem_src))
	testing.expect(t, storage_ok(prv_src) && storage_ok(src))

	// A source at the exact unsigned stage-6 boundary (16384 wide) passes
	// the dimension gate and encodes on the reservation below.
	big_src := ind_texture_mode(&r, {16384, 1}, {.ShaderRead, .RenderTarget}, .Shared)

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	good := test_plane(src)
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)

	// Source is a view of the target: Alias (stage 4), including clipped.
	vp := good
	vp.texture = view_dst
	testing.expect_value(t, encode(&p, tok, frame, []Plane{vp}, nil), Error.Alias)
	vp_clip := vp
	vp_clip.clip = {20, 20, 30, 30}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{vp_clip}, nil), Error.Alias)
	// Sibling views of one root alias at encode level too.
	fs := frame
	fs.target = view_dst2
	testing.expect_value(t, encode(&p, tok, fs, []Plane{vp}, nil), Error.Alias)
	// Target is a view of the source: source is the base texture, target
	// its view, Alias the other way (t->parentTexture == s).
	dp := good
	dp.texture = dst
	fv := frame
	fv.target = view_dst
	testing.expect_value(t, encode(&p, tok, fv, []Plane{dp}, nil), Error.Alias)
	// An unrelated view as source is not an alias, so the class gate
	// rejects the view itself as Unsupported (stage 6).
	uv := good
	uv.texture = view_src
	testing.expect_value(t, encode(&p, tok, frame, []Plane{uv}, nil), Error.Unsupported)
	// Buffer-backed source against an unrelated target: Unsupported.
	if bt != nil {
		bp := good
		bp.texture = bt
		testing.expect_value(t, encode(&p, tok, frame, []Plane{bp}, nil), Error.Unsupported)
	}
	// Memoryless target (stage 5 storage) and source (stage 6 storage).
	fmem := frame
	fmem.target = mem_tgt
	testing.expect_value(t, encode(&p, tok, fmem, []Plane{good}, nil), Error.Unsupported)
	mp := good
	mp.texture = mem_src
	testing.expect_value(t, encode(&p, tok, frame, []Plane{mp}, nil), Error.Unsupported)

	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws)
	_, busy_err := acquire(&p, 0, {8, 8})
	testing.expect_value(t, busy_err, Error.Busy) // reservation intact

	// Boundary source encodes cleanly on the same reservation.
	if big_src != nil {
		defer gpu.release_texture(&big_src)
		big_pl := good
		big_pl.texture = big_src
		testing.expect_value(t, encode(&p, tok, frame, []Plane{big_pl}, nil), Error.None)
		sbig, _ := stats(&p)
		testing.expect(t, sbig.uploaded_bytes == before.uploaded_bytes + 128 && sbig.plane_draws == before.plane_draws + 1)
	}
	testing.expect_value(t, cancel(&p, tok), Error.None)
	if bt != nil {bt->release()}
	if bt2 != nil {bt2->release()}
	if backing != nil {backing->release()}
}

// ---- fault seams: batch atomicity for multi-item encodes --------------------
// Before opening: Unavailable, zero writes, still Reserved. After opening:
// the full mapped batch (planes + links) is counted, no draw is counted,
// the slot is Discard (encode/submitted/complete Busy, destroy Busy) until
// cancel, and the discarded batch still counts as the slot's first mapped
// batch, so the next successful encode is a buffer reuse.

@(test)
test_ind_fault_batch_atomicity :: proc(t: ^testing.T) {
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
	good := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}

	// Descriptor-stage failure on a 3-record batch: nothing counted.
	tok, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_begin_overlay = true
		testing.expect_value(t, encode(&p, tok, frame, []Plane{good, good}, []Segment{seg}), Error.Unavailable)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws && after.buffer_reuses == before.buffer_reuses)
		_, busy_err := acquire(&p, 0, {8, 8})
		testing.expect_value(t, busy_err, Error.Busy) // still Reserved
	}
	testing.expect_value(t, cancel(&p, tok), Error.None)

	// After-open failure on a 3-record batch: full batch counted, no draws,
	// slot Discard until cancel releases it.
	tok2, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_after_open = true
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{good, good}, []Segment{seg}), Error.Discard_Required)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 384 && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws)
		// Discard rejects every forward transition; destroy stays Busy.
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{good}, nil), Error.Busy)
		testing.expect_value(t, submitted(&p, tok2), Error.Busy)
		testing.expect_value(t, complete(&p, tok2), Error.Busy)
		testing.expect_value(t, destroy(&p), Error.Busy)
	}
	testing.expect_value(t, cancel(&p, tok2), Error.None)

	// The discarded batch was mapped once, so the next success is reuse #1.
	tok3, _ := acquire(&p, 0, {8, 8})
	testing.expect(t, tok3.gen == tok2.gen + 1)
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		testing.expect_value(t, encode(&p, tok3, frame, []Plane{good}, []Segment{seg}), Error.None)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 256 && after.plane_draws == before.plane_draws + 1 && after.link_draws == before.link_draws + 1 && after.buffer_reuses == before.buffer_reuses + 1)
	}
	testing.expect_value(t, cancel(&p, tok3), Error.None)
}

// ---- copied handle after teardown -------------------------------------------
// A copy taken while live is Owner after the original is destroyed (its
// self pointer names the original address, not the copy), for every entry
// including init; the zeroed original is Closed. Design guard-precedence
// case not covered by the live-copy check in test_ind_dispatch_precedence.

@(test)
test_ind_copied_handle_after_teardown :: proc(t: ^testing.T) {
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
	tok, _ := acquire(&p, 0, {8, 8})
	cp := p
	testing.expect_value(t, cancel(&p, tok), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)

	// The stale copy never reaches its (freed) state: Owner everywhere.
	cs, cerr := stats(&cp)
	testing.expect(t, cerr == .Owner && cs == Stats{})
	testing.expect_value(t, cancel(&cp, tok), Error.Owner)
	testing.expect_value(t, encode(&cp, tok, Frame{}, nil, nil), Error.Owner)
	testing.expect_value(t, init(&cp, &r, 4, context.allocator), Error.Owner)
	testing.expect_value(t, destroy(&cp), Error.Owner)
	// The destroyed original is a clean zero handle: Closed, and re-initable.
	_, zerr := stats(&p)
	testing.expect_value(t, zerr, Error.Closed)
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
}

// ---- acquire extent boundaries ----------------------------------------------
// Bad extents on an idle slot are Bad_Input with a zero token and no
// generation advance (the first good acquire is gen 1); the extreme valid
// extents 1x1, 8192x1 and 1x8192 each allocate a fresh depth. The full
// 8192x8192 extent (256 MiB of depth) is deliberately not allocated here.

@(test)
test_ind_acquire_extent_boundaries :: proc(t: ^testing.T) {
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

	for bad_px in ([?][2]int{{0, 8}, {8, 0}, {-1, 8}, {8, -1}, {8193, 8}, {8, 8193}, {8193, 8193}}) {
		btok, berr := acquire(&p, 0, bad_px)
		testing.expectf(t, berr == .Bad_Input && btok == Token{}, "extent %v: err %v tok %v", bad_px, berr, btok)
	}
	tok1, _ := acquire(&p, 0, {1, 1})
	testing.expect_value(t, tok1.gen, u64(1)) // bad attempts advanced nothing
	testing.expect_value(t, cancel(&p, tok1), Error.None)
	tok2, _ := acquire(&p, 0, {8192, 1})
	testing.expect_value(t, tok2.gen, u64(2))
	testing.expect_value(t, cancel(&p, tok2), Error.None)
	tok3, _ := acquire(&p, 0, {1, 8192})
	testing.expect_value(t, tok3.gen, u64(3))
	testing.expect_value(t, cancel(&p, tok3), Error.None)

	s0, _ := stats(&p)
	testing.expect(t, s0.depth_allocations == 3 && s0.depth_reuses == 0)
	// Returning to a previous extent allocates again (cache holds one depth).
	tok4, _ := acquire(&p, 0, {1, 1})
	testing.expect_value(t, cancel(&p, tok4), Error.None)
	s1, _ := stats(&p)
	testing.expect(t, s1.depth_allocations == 4 && s1.depth_reuses == 0)
}

// ---- regression: fault seams are thread-local (last verify failure) --------
// The three verify failures before the production fix were one race: the
// test-only fault bools were process-global, so under the parallel test
// runner one test's armed fault was consumed by another test's encode on a
// different Pass (stolen begin-overlay fault in
// test_ind_submit_after_completion, stolen after-open fault in
// test_ind_alias_precedence_repeated_source, then None for both faults in
// test_ind_fault_batch_atomicity). The seams are now
// @(private, thread_local): a fault is consumed only by an encode on the
// arming thread. This device-free probe pins that declaration directly:
// if the seams revert to globals the child thread sees the parent's armed
// faults before doing anything, and its clearing disarms the parent.

Ind_Fault_Arg :: struct {
	seen_begin: bool,
	seen_after: bool,
	set_seen:   bool,
}

ind_fault_probe :: proc(data: rawptr) {
	arg := (^Ind_Fault_Arg)(data)
	arg.seen_begin = fault_begin_overlay
	arg.seen_after = fault_after_open
	fault_begin_overlay = true
	arg.set_seen = fault_begin_overlay
	fault_begin_overlay = false
	fault_after_open = true
	fault_after_open = false
}

@(test)
test_ind_fault_thread_isolation :: proc(t: ^testing.T) {
	fault_begin_overlay = true
	fault_after_open = true
	arg := Ind_Fault_Arg{}
	th := thread.create_and_start_with_data(&arg, ind_fault_probe)
	testing.expect(t, th != nil)
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect(t, !arg.seen_begin && !arg.seen_after) // child TLS starts clear
	testing.expect(t, arg.set_seen) // child can arm its own seam
	testing.expect(t, fault_begin_overlay && fault_after_open) // parent arm untouched
	fault_begin_overlay = false
	fault_after_open = false
	testing.expect(t, !fault_begin_overlay && !fault_after_open)
}

// ---- ownership: zero handle on every entry, cross-Pass token confusion -----
// A zero handle is Closed from encode/submitted/complete too (check_handle
// precedes any token dereference). A token minted by one live Pass presented
// to a different live Pass (same thread) is Owner by owner field; the same
// owner field with the other Pass's identity in pass_id is Stale even when
// slot and generation match the receiving Pass exactly. The donor Pass and
// the receiver's slot are both unaffected.

@(test)
test_ind_cross_pass_and_zero_handle :: proc(t: ^testing.T) {
	zp: Pass
	testing.expect_value(t, encode(&zp, Token{}, Frame{}, nil, nil), Error.Closed)
	testing.expect_value(t, submitted(&zp, Token{}), Error.Closed)
	testing.expect_value(t, complete(&zp, Token{}), Error.Closed)
	testing.expect_value(t, cancel(&zp, Token{}), Error.Closed)

	st_a: State
	st_a.capacity = 4
	st_a.pass_id = 41
	st_a.life = lt.fresh(max(u64))
	st_a.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1}
	st_b: State
	st_b.capacity = 4
	st_b.pass_id = 99
	st_b.life = lt.fresh(max(u64))
	st_b.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1}

	pa: Pass
	pa.self = rawptr(&pa)
	pa.thread = thread_id()
	pa.state = rawptr(&st_a)
	pb: Pass
	pb.self = rawptr(&pb)
	pb.thread = thread_id()
	pb.state = rawptr(&st_b)

	tok_a := Token{owner = rawptr(&pa), pass_id = 41, slot = 0, gen = 7}
	testing.expect_value(t, cancel(&pb, tok_a), Error.Owner)
	testing.expect_value(t, submitted(&pb, tok_a), Error.Owner)
	tok_x := Token{owner = rawptr(&pb), pass_id = 41, slot = 0, gen = 7}
	testing.expect_value(t, cancel(&pb, tok_x), Error.Stale) // pass_id, not gen/slot
	testing.expect_value(t, submitted(&pb, tok_x), Error.Stale)
	testing.expect_value(t, complete(&pb, tok_x), Error.Stale)
	testing.expect_value(t, encode(&pb, tok_x, Frame{}, nil, nil), Error.Stale)
	testing.expect(t, st_b.life.slots[0] == lt.Slot{ph = 1, gen = 7, extent = 1})

	// Donor Pass unaffected by the foreign presentations: its token still
	// cancels exactly once, and the receiver slot is still Reserved.
	testing.expect_value(t, cancel(&pa, tok_a), Error.None)
	testing.expect_value(t, cancel(&pa, tok_a), Error.Busy)
	testing.expect(t, st_a.life.slots[0] == lt.Slot{ph = 0, gen = 7, extent = 1})
	testing.expect(t, st_b.life.slots[0] == lt.Slot{ph = 1, gen = 7, extent = 1})
	testing.expect_value(t, cancel(&pb, Token{owner = rawptr(&pb), pass_id = 99, slot = 0, gen = 7}), Error.None)
}

// ---- allocation failure: rollback is retryable under the same fault --------
// test_ind_allocation_failure_rollback retries each refused index with a
// healthy allocator. This pins the stronger retry contract: the same
// failing allocator, presented twice in a row on the same handle, leaves
// the handle exactly zero and memory balanced after every attempt, and a
// healthy init on that handle still succeeds afterwards.

@(test)
test_ind_allocation_failure_repeated_retry :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	p: Pass
	for fail_on in 0 ..< 3 {
		for attempt in 0 ..< 2 {
			ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = fail_on}
			a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
			testing.expectf(t, init(&p, &r, 4, a) == .Allocation, "fail_on=%d attempt=%d handle=%v", fail_on, attempt, p)
			testing.expectf(t, p == Pass{}, "fail_on=%d attempt=%d handle=%v", fail_on, attempt, p)
			testing.expectf(t, ctx.allocs_ok == ctx.frees, "fail_on=%d attempt=%d allocs=%d frees=%d", fail_on, attempt, ctx.allocs_ok, ctx.frees)
			_, serr := stats(&p)
			testing.expect_value(t, serr, Error.Closed)
		}
	}
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
}

// ---- numerical: signed-zero alpha and non-finite w counterexamples ---------
// Premultiplied rule with a = -0: a zero rgb channel satisfies rgb <= a
// (0 == -0), any positive rgb violates it. Negative reserved extents make
// every clip empty. Subnormal, infinite and NaN w are rejected through
// corner_ok itself, not only through float_ok in isolation.

@(test)
test_ind_regression_numerical_edges :: proc(t: ^testing.T) {
	_, ok_neg_w := clamp_box(gpu.Pixel_Box{0, 0, 8, 8}, {-8, 8})
	_, ok_neg_h := clamp_box(gpu.Pixel_Box{0, 0, 8, 8}, {8, -8})
	testing.expect(t, !ok_neg_w && !ok_neg_h)

	zero_alpha := Segment {
		endpoints = {{0, 0, 0, 1}, {1, 0, 0, 1}},
		rgba = {0, 0, 0, f32_bits(0x80000000)},
		clip = {0, 0, 8, 8},
	}
	testing.expect(t, segment_ok(zero_alpha)) // 0 <= -0 holds
	pos_over_zero_alpha := zero_alpha
	pos_over_zero_alpha.rgba = {0.5, 0, 0, f32_bits(0x80000000)}
	testing.expect(t, !segment_ok(pos_over_zero_alpha)) // 0.5 <= -0 fails

	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(1)})) // subnormal w
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0x7f800000)})) // +inf w
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0xff800000)})) // -inf w
	testing.expect(t, !corner_ok({0, 0, 0, f32_bits(0x7fc00000)})) // NaN w
	testing.expect(t, corner_ok({0, 0, 0, 1})) // positive control
}

// ---- replay: one-event tampering diverges at exactly that step -------------
// In-package counterpart of the corrupted-ITF control: flip the obs bit of
// the submit event in a recorded 4-event trace. The original replays
// 0,0,0,0 to Idle with no pin held; the corrupted copy diverges first at
// step 2 (submit obs 0 -> Pending 3, no pin), its complete is then Busy,
// and the final state differs. Same stream under the replay ceiling (4)
// vs the production ceiling (u64 max) diverges at the fifth acquire.

@(test)
test_ind_replay_tamper_counterexample :: proc(t: ^testing.T) {
	evs: []lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 0, token = 1, size = 1, obs = 1},
	}
	orig := lt.fresh(4)
	orig_codes: [4]int
	for ev, i in evs {
		orig_codes[i] = lt.apply(&orig, ev)
	}
	testing.expect(t, orig_codes == [4]int{0, 0, 0, 0})
	testing.expect(t, orig.slots[0].ph == 0 && orig.pins[0] == lt.NONE_HELD && orig.live)

	bad_evs: [4]lt.Event
	for ev, i in evs {
		bad_evs[i] = ev
	}
	bad_evs[2].obs = 0 // the single targeted mutation: submit evidence withdrawn
	bad := lt.fresh(4)
	bad_codes: [4]int
	for ev, i in bad_evs {
		bad_codes[i] = lt.apply(&bad, ev)
	}
	testing.expect(t, bad_codes == [4]int{0, 0, 3, 1})
	diverge := -1
	for i in 0 ..< 4 {
		if diverge < 0 && bad_codes[i] != orig_codes[i] {
			diverge = i
		}
	}
	testing.expect_value(t, diverge, 2) // first divergence is the mutated step
	testing.expect(t, bad != orig && bad.slots[0].ph == 2 && bad.pins[0] == lt.NONE_HELD)

	// Ceiling is replay-relevant state: five acquire/cancel cycles exhaust
	// ceiling 4 at the fifth acquire (index 8) but not the production one.
	cyc_evs: [10]lt.Event
	rec := lt.fresh(4)
	for g in 1 ..= 5 {
		acq := lt.Event{op = 0, i = 0, size = 1, obs = 1}
		cyc_evs[2 * (g - 1)] = acq
		lt.apply(&rec, acq)
		can := lt.Event{op = 2, i = 0, token = u64(g), obs = 1}
		cyc_evs[2*(g-1) + 1] = can
		lt.apply(&rec, can)
	}
	at4 := lt.fresh(4)
	codes4: [10]int
	for ev, i in cyc_evs {
		codes4[i] = lt.apply(&at4, ev)
	}
	atmax := lt.fresh(max(u64))
	codesmax: [10]int
	for ev, i in cyc_evs {
		codesmax[i] = lt.apply(&atmax, ev)
	}
	testing.expect_value(t, codes4[8], 6) // fifth acquire: Exhausted at ceiling 4
	testing.expect_value(t, codesmax[8], 0) // same event replays fine unbounded
	prefix_same := true
	for i in 0 ..< 8 {
		if codes4[i] != codesmax[i] {
			prefix_same = false
		}
	}
	testing.expect(t, prefix_same) // identical until the ceiling bites
	testing.expect(t, atmax.slots[0] == lt.Slot{ph = 0, gen = 5, extent = 1} && at4.slots[0].gen == 4)
}

// ---- numerical: unsigned dimension gates vs an independent oracle ----------
// target_dims_ok/source_dims_ok must range-check NS.UInteger edges before
// narrowing. The oracle is stated in u64 only, so a raw edge above max(int)
// can never alias a positive reserved extent through a cast.

@(test)
test_ind_unsigned_dimension_oracles :: proc(t: ^testing.T) {
	raws := [?]u64{0, 1, 2, 8, 8191, 8192, 8193, 16384, 16385, u64(max(int)), u64(max(int)) + 1, max(u64) - 1, max(u64)}
	pxs := [?][2]int{{0, 0}, {1, 1}, {8, 8}, {8192, 8192}, {8193, 8}, {8, 8193}, {-1, 8}, {8, -1}}
	for rw in raws {
		for rh in raws {
			for px in pxs {
				want_t := rw >= 1 && rw <= 8192 && rh >= 1 && rh <= 8192 &&
					px.x >= 0 && px.y >= 0 && u64(px.x) == rw && u64(px.y) == rh
				got_t := target_dims_ok(NS.UInteger(rw), NS.UInteger(rh), px)
				testing.expectf(t, got_t == want_t, "target rw=%d rh=%d px=%v got=%v want=%v", rw, rh, px, got_t, want_t)
			}
			want_s := rw >= 1 && rw <= 16384 && rh >= 1 && rh <= 16384
			got_s := source_dims_ok(NS.UInteger(rw), NS.UInteger(rh))
			testing.expectf(t, got_s == want_s, "source rw=%d rh=%d got=%v want=%v", rw, rh, got_s, want_s)
		}
	}
	// checked_axis: the hi<=lo guard must hold at the i64 extremes too, so
	// the subtraction is only ever taken on an already-nonempty interval.
	testing.expect_value(t, checked_axis(max(i64), min(i64), 8192), i64(0))
	testing.expect_value(t, checked_axis(min(i64), max(i64), 8192), i64(8192))
	testing.expect_value(t, checked_axis(max(i64), max(i64), 8192), i64(0))
	testing.expect_value(t, checked_axis(min(i64), min(i64), 8192), i64(0))
	testing.expect_value(t, checked_axis(5, min(i64), 8192), i64(0))
	testing.expect_value(t, checked_axis(0, max(i64), max(i64)), max(i64))
	testing.expect_value(t, checked_axis(min(i64), max(i64), -1), i64(0))
	testing.expect_value(t, checked_axis(-8192, max(i64), 8192), i64(8192))
}

// ---- regression: the review-round fault seams are thread-local too ---------
// test_ind_fault_thread_isolation pins fault_begin_overlay/fault_after_open.
// fault_overlay_pass, fault_after_draws and fault_complete_error were added
// later with the same @(private, thread_local) declaration; a spawned
// thread must start with all three clear and must not consume the parent's.

Ind_Fault2_Arg :: struct {
	seen_overlay:  bool,
	seen_draws:    int,
	seen_complete: bool,
	set_seen:      bool,
}

ind_fault2_probe :: proc(data: rawptr) {
	arg := (^Ind_Fault2_Arg)(data)
	arg.seen_overlay = fault_overlay_pass
	arg.seen_draws = fault_after_draws
	arg.seen_complete = fault_complete_error
	fault_overlay_pass = true
	fault_after_draws = 7
	fault_complete_error = true
	arg.set_seen = fault_overlay_pass && fault_after_draws == 7 && fault_complete_error
	fault_overlay_pass = false
	fault_after_draws = 0
	fault_complete_error = false
}

@(test)
test_ind_new_fault_seam_thread_isolation :: proc(t: ^testing.T) {
	fault_overlay_pass = true
	fault_after_draws = 3
	fault_complete_error = true
	arg := Ind_Fault2_Arg{}
	th := thread.create_and_start_with_data(&arg, ind_fault2_probe)
	testing.expect(t, th != nil)
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect(t, !arg.seen_overlay && arg.seen_draws == 0 && !arg.seen_complete)
	testing.expect(t, arg.set_seen)
	testing.expect(t, fault_overlay_pass && fault_after_draws == 3 && fault_complete_error)
	fault_overlay_pass = false
	fault_after_draws = 0
	fault_complete_error = false
	testing.expect(t, !fault_overlay_pass && fault_after_draws == 0 && !fault_complete_error)
}

// ---- replay: token and extent tampering diverge where the codes do/don't ---
// Mutating the poll token turns the last code into Stale and keeps the pin;
// mutating the acquire extent leaves every code identical, so only a
// state-comparing replay (the real replay checks state) catches it.

@(test)
test_ind_replay_token_extent_tamper :: proc(t: ^testing.T) {
	evs: [4]lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 0, token = 1, size = 1, obs = 1},
	}
	orig := lt.fresh(4)
	orig_codes: [4]int
	for ev, i in evs {
		orig_codes[i] = lt.apply(&orig, ev)
	}
	testing.expect(t, orig_codes == [4]int{0, 0, 0, 0})
	testing.expect(t, orig.slots[0].ph == 0 && orig.pins[0] == lt.NONE_HELD)

	tok_bad: [4]lt.Event
	for ev, i in evs {
		tok_bad[i] = ev
	}
	tok_bad[3].token = 2 // poll presents a generation that was never issued
	tb := lt.fresh(4)
	tb_codes: [4]int
	for ev, i in tok_bad {
		tb_codes[i] = lt.apply(&tb, ev)
	}
	testing.expect(t, tb_codes == [4]int{0, 0, 0, 2})
	testing.expect(t, tb.slots[0].ph == 3 && tb.pins[0].gen == 1 && tb != orig)

	ext_bad: [4]lt.Event
	for ev, i in evs {
		ext_bad[i] = ev
	}
	ext_bad[0].size = 2 // same codes, different reserved extent
	eb := lt.fresh(4)
	eb_codes: [4]int
	for ev, i in ext_bad {
		eb_codes[i] = lt.apply(&eb, ev)
	}
	testing.expect(t, eb_codes == orig_codes)
	testing.expect(t, eb != orig && eb.slots[0].extent == 2 && orig.slots[0].extent == 1)
	testing.expect(t, eb.slots[0].ph == 0 && eb.pins[0] == lt.NONE_HELD)
}

// ---- fault seam: fault_overlay_pass is consumed only past preflight --------
// Preflight failures (stage 7 here) and wrong-phase Busy polls return before
// the seam is read, so the arm survives them. When both descriptor-stage
// seams are armed, fault_overlay_pass fires first and fault_begin_overlay
// stays armed for the next encode on the same token. The overlay failure
// maps nothing, so the first later success is not a buffer reuse.

@(test)
test_ind_fault_overlay_pass_consumption :: proc(t: ^testing.T) {
	fault_overlay_pass = false
	fault_begin_overlay = false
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
	good := test_plane(src)
	bad := good
	bad.opacity = 2

	tok, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_overlay_pass = true
		testing.expect_value(t, encode(&p, tok, frame, []Plane{bad}, nil), Error.Bad_Input)
		testing.expect(t, fault_overlay_pass) // preflight never reached the seam
		testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, nil), Error.Unavailable)
		testing.expect(t, !fault_overlay_pass) // consumed exactly here
		mid, _ := stats(&p)
		testing.expect(t, mid.uploaded_bytes == before.uploaded_bytes && mid.plane_draws == before.plane_draws && mid.link_draws == before.link_draws && mid.buffer_reuses == before.buffer_reuses)
		_, busy_err := acquire(&p, 0, {8, 8})
		testing.expect_value(t, busy_err, Error.Busy) // still Reserved
	}
	testing.expect_value(t, cancel(&p, tok), Error.None)

	// Both descriptor seams armed: overlay fires first, begin survives.
	tok2, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_overlay_pass = true
		fault_begin_overlay = true
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{good}, nil), Error.Unavailable)
		testing.expect(t, !fault_overlay_pass && fault_begin_overlay)
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{good}, nil), Error.Unavailable)
		testing.expect(t, !fault_begin_overlay)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws)
	}
	testing.expect_value(t, cancel(&p, tok2), Error.None)

	// Nothing was ever mapped on this slot, so the first success below is
	// not a buffer reuse; a Busy encode (cancelled token) does not consume
	// a freshly armed seam either.
	tok3, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		testing.expect_value(t, encode(&p, tok3, frame, []Plane{good}, nil), Error.None)
		s3, _ := stats(&p)
		testing.expect(t, s3.uploaded_bytes == 128 && s3.plane_draws == 1 && s3.buffer_reuses == 0)
	}
	testing.expect_value(t, cancel(&p, tok3), Error.None)
	fault_overlay_pass = true
	testing.expect_value(t, encode(&p, tok3, Frame{}, []Plane{good}, nil), Error.Busy)
	testing.expect(t, fault_overlay_pass)
	fault_overlay_pass = false
}

// ---- fault seam: fault_after_draws counts visible draws across the seam ---
// The counter spans planes then links, counts only draws actually issued
// (clipped items are skipped without counting), and fires only on equality:
// an arm above the visible total, or a non-positive arm, never fires and
// stays armed, so each such case resets it explicitly before moving on.

@(test)
test_ind_fault_after_draws_boundaries :: proc(t: ^testing.T) {
	fault_after_draws = 0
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
	good := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}

	// Fault on the link draw (visible count 2 = 1 plane + 1 link): both
	// draws counted, full 256-byte batch mapped, slot Discard, pins held.
	tok, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_after_draws = 2
		testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, []Segment{seg}), Error.Discard_Required)
		testing.expect_value(t, fault_after_draws, 0) // consumed on firing
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 256 && after.plane_draws == before.plane_draws + 1 && after.link_draws == before.link_draws + 1)
		testing.expect_value(t, destroy(&p), Error.Busy) // pins retained
	}
	testing.expect_value(t, cancel(&p, tok), Error.None) // unsubmitted Discard releases

	// A clipped-off first plane is written but issues no draw, so fault=1
	// fires after the second (first visible) plane, not after the first.
	off := good
	off.clip = {20, 0, 28, 8}
	tok2, _ := acquire(&p, 0, {8, 8})
	{
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_after_draws = 1
		testing.expect_value(t, encode(&p, tok2, frame, []Plane{off, good}, []Segment{seg}), Error.Discard_Required)
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 384 && after.plane_draws == before.plane_draws + 1 && after.link_draws == before.link_draws)
	}
	testing.expect_value(t, cancel(&p, tok2), Error.None)

	// Arms that can never equal the issued count encode successfully and
	// remain armed (fault > visible total, negative arm, zero arm).
	for arm in ([?]int{99, -1, 0}) {
		tokn, _ := acquire(&p, 0, {8, 8})
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
		before, _ := stats(&p)
		fault_after_draws = arm
		testing.expectf(t, encode(&p, tokn, frame, []Plane{good}, []Segment{seg}) == .None, "arm=%d", arm)
		testing.expectf(t, fault_after_draws == arm, "arm=%d still armed=%d", arm, fault_after_draws)
		fault_after_draws = 0 // explicit reset: a live arm would hit the next encode
		after, _ := stats(&p)
		testing.expect(t, after.uploaded_bytes == before.uploaded_bytes + 256 && after.plane_draws == before.plane_draws + 1 && after.link_draws == before.link_draws + 1)
		testing.expect_value(t, cancel(&p, tokn), Error.None)
	}
}

// ---- fault seam: fault_complete_error fires only on an eligible poll -------
// Stale (token) and Busy (wrong phase) polls return before the seam is read
// and leave it armed. The first eligible complete() observes Error exactly
// once: GPU_Error, terminal_failures +1, submitted_current -1, that slot
// reusable, the other slot untouched. Re-arming fires again on a later life.

@(test)
test_ind_complete_error_seam_consumption :: proc(t: ^testing.T) {
	fault_complete_error = false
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
	good := test_plane(src)

	tok0, _ := acquire(&p, 0, {8, 8})
	tok1, _ := acquire(&p, 1, {8, 8})
	cmd0 := r.queue->commandBuffer()
	frame0 := Frame{renderer = &r, command = cmd0, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok0, frame0, []Plane{good}, nil), Error.None)
	cmd1 := r.queue->commandBuffer()
	frame1 := Frame{renderer = &r, command = cmd1, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok1, frame1, []Plane{good}, nil), Error.None)
	cmd0->commit()
	testing.expect_value(t, submitted(&p, tok0), Error.None) // only slot 0 Submitted

	fault_complete_error = true
	stale0 := tok0
	stale0.gen += 1
	testing.expect_value(t, complete(&p, stale0), Error.Stale)
	testing.expect(t, fault_complete_error) // token dispatch precedes the seam
	testing.expect_value(t, complete(&p, tok1), Error.Busy) // Encoded, not Submitted
	testing.expect(t, fault_complete_error) // phase gate precedes the seam

	testing.expect_value(t, complete(&p, tok0), Error.GPU_Error)
	testing.expect(t, !fault_complete_error)
	after, _ := stats(&p)
	testing.expect(t, after.terminal_failures == 1 && after.submitted_current == 0 && after.submitted == 1)
	testing.expect_value(t, complete(&p, tok0), Error.Busy) // duplicate poll, seam spent

	// Slot 1 was never polled by the fault: it submits and completes for real.
	cmd1->commit()
	testing.expect_value(t, submitted(&p, tok1), Error.None)
	cmd1->waitUntilCompleted()
	testing.expect_value(t, complete(&p, tok1), Error.None)
	mid, _ := stats(&p)
	testing.expect(t, mid.terminal_failures == 1 && mid.submitted_current == 0 && mid.submitted == 2)

	// Re-arming fires again on slot 0's next life, counted exactly once more.
	tok0b, _ := acquire(&p, 0, {8, 8})
	testing.expect(t, tok0b.gen == tok0.gen + 1)
	cmd2 := r.queue->commandBuffer()
	frame2 := Frame{renderer = &r, command = cmd2, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok0b, frame2, []Plane{good}, nil), Error.None)
	cmd2->commit()
	testing.expect_value(t, submitted(&p, tok0b), Error.None)
	fault_complete_error = true
	testing.expect_value(t, complete(&p, tok0b), Error.GPU_Error)
	final, _ := stats(&p)
	testing.expect(t, final.terminal_failures == 2 && final.submitted_current == 0 && final.submitted == 3 && final.unsafe_reuse == 0)
	cmd0->waitUntilCompleted()
	cmd2->waitUntilCompleted()
}

// ---- ownership: shareable sources lose at stage 6, before geometry/Empty ---
// The shareable texture below has no IOSurface, so only the isShareable arm
// can reject it. Stage 6 precedes geometry (bad opacity) and the Empty
// decision (offscreen clip), and a shareable plane anywhere in the batch
// rejects the whole batch with zero counter movement.

@(test)
test_ind_shareable_precedence :: proc(t: ^testing.T) {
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

	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 4, 4, false)
	desc->setUsage({.ShaderRead, .RenderTarget})
	// Shared textures reject .Shared storage under Metal validation
	// ("Requested storage mode is not allowed for Shared Textures");
	// their backing is GPU-private.
	desc->setStorageMode(.Private)
	shared := r.device->newSharedTextureWithDescriptor(desc)
	if !testing.expect(t, shared != nil) {return}
	defer shared->release()
	testing.expect(t, bool(shared->isShareable()))
	testing.expect(t, rawptr(shared->iosurface()) == nil) // deciding arm is shareable, not IOSurface

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	good := test_plane(src)
	bad_geo := test_plane(shared)
	bad_geo.opacity = 2
	offscreen := test_plane(shared)
	offscreen.clip = {20, 20, 30, 30}
	second := good
	second.texture = shared

	tok, _ := acquire(&p, 0, {8, 8})
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{test_plane(shared)}, nil), Error.Unsupported)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{bad_geo}, nil), Error.Unsupported)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{offscreen}, nil), Error.Unsupported)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good, second}, nil), Error.Unsupported)
	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws)
	_, busy_err := acquire(&p, 0, {8, 8})
	testing.expect_value(t, busy_err, Error.Busy) // reservation intact through every rejection
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, nil), Error.None)
	testing.expect_value(t, cancel(&p, tok), Error.None)
}

// ---- allocation/init precedence: Owner > Bad_Input > Device > Capacity ----
// On a zero handle, a nil renderer or nil-procedure allocator is Bad_Input
// even with a bad capacity; a never-initialised renderer is Device even with
// a bad capacity. None of these allocate. Capacity 1 is the smallest working
// pass: one record fits, two records are Capacity at encode stage 1.

@(test)
test_ind_init_precedence_and_capacity_one :: proc(t: ^testing.T) {
	testing.expect_value(t, init(nil, nil, 4, context.allocator), Error.Owner)
	{
		ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = -1}
		a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
		p: Pass
		testing.expect_value(t, init(&p, nil, 0, a), Error.Bad_Input)
		zero_r: m.Renderer
		testing.expect_value(t, init(&p, &zero_r, 0, a), Error.Device)
		testing.expect_value(t, init(&p, &zero_r, 4, a), Error.Device)
		testing.expect_value(t, ctx.calls, 0)
		testing.expect(t, p == Pass{})
	}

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

	ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = -1}
	a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
	p: Pass
	testing.expect_value(t, init(&p, &r, 1, a), Error.None)
	testing.expect_value(t, ctx.calls, 3)
	stats1, serr := stats(&p)
	testing.expect(t, serr == .None && stats1.capacity == 1 && stats1.resident_bytes == 256)
	good := test_plane(src)
	seg := Segment{endpoints = {{-1, 0, 0.5, 1}, {1, 0, 0.5, 1}}, rgba = {1, 1, 1, 1}, clip = {0, 0, 8, 8}}
	tok, _ := acquire(&p, 0, {8, 8})
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good, good}, nil), Error.Capacity)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, []Segment{seg}), Error.Capacity)
	s1, _ := stats(&p)
	testing.expect(t, s1.uploaded_bytes == 0 && s1.plane_draws == 0 && s1.link_draws == 0)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{good}, nil), Error.None)
	s2, _ := stats(&p)
	testing.expect(t, s2.uploaded_bytes == 128 && s2.plane_draws == 1)
	testing.expect_value(t, cancel(&p, tok), Error.None)
	testing.expect_value(t, destroy(&p), Error.None)
	testing.expect(t, ctx.allocs_ok == 3 && ctx.frees == 3)
	testing.expect(t, p == Pass{})
}

// ---- numerical: per-index geometry counterexamples -------------------------
// plane_ok/segment_ok loop over every corner, UV component and endpoint,
// so a violation at any single index must reject the whole item, and the
// exact domain boundaries at that index must still accept. Clip edges are
// checked one edge at a time past the i32 domain, plus reversed-x and
// reversed-y boxes through plane_ok/segment_ok themselves.

@(test)
test_ind_geometry_per_index_counterexamples :: proc(t: ^testing.T) {
	good := test_plane(nil)
	testing.expect(t, plane_ok(good))
	bad_corners := [8][4]f32{
		{f32_bits(0x7fc00000), 0, 0, 1}, // NaN x
		{0, f32_bits(1), 0, 1}, // subnormal y
		{f32_bits(0x47800001), 0, 0, 1}, // |x| one ulp over 65536
		{0, 0, f32_bits(0xc7800001), 1}, // |z| one ulp over -65536
		{f32_bits(0x7f800000), 0, 0, 1}, // infinite x
		{0, 0, 0, 0}, // w = 0
		{0, 0, 0, f32_bits(0x3b7fffff)}, // w one ulp below 1/256
		{0, 0, 0, f32_bits(0x43800001)}, // w one ulp above 256
	}
	good_corners := [4][4]f32{
		{65536, -65536, 65536, 1},
		{0, 0, -65536, f32_bits(0x3b800000)}, // w exactly 1/256
		{0, 0, 0, f32_bits(0x43800000)}, // w exactly 256
		{f32_bits(0x80000000), -0.5, -0.5, 1}, // signed-zero x, negative z
	}
	for ci in 0 ..< 4 {
		for bc in bad_corners {
			pl := good
			pl.corners[ci] = bc
			testing.expectf(t, !plane_ok(pl), "corner %d bad %v", ci, bc)
		}
		for gc in good_corners {
			pl := good
			pl.corners[ci] = gc
			testing.expectf(t, plane_ok(pl), "corner %d boundary %v", ci, gc)
		}
	}
	// Every UV component: one ulp over 1, subnormal and NaN reject;
	// signed zero and exactly 1 accept.
	for ci in 0 ..< 4 {
		for comp in 0 ..< 2 {
			pl := good
			pl.uv[ci][comp] = f32_bits(0x3f800001)
			testing.expectf(t, !plane_ok(pl), "uv %d comp %d one ulp over 1", ci, comp)
			pl = good
			pl.uv[ci][comp] = f32_bits(1)
			testing.expectf(t, !plane_ok(pl), "uv %d comp %d subnormal", ci, comp)
			pl = good
			pl.uv[ci][comp] = f32_bits(0x7fc00000)
			testing.expectf(t, !plane_ok(pl), "uv %d comp %d NaN", ci, comp)
			pl = good
			pl.uv[ci][comp] = f32_bits(0x80000000)
			testing.expectf(t, plane_ok(pl), "uv %d comp %d signed zero", ci, comp)
			pl = good
			pl.uv[ci][comp] = 1
			testing.expectf(t, plane_ok(pl), "uv %d comp %d exactly 1", ci, comp)
		}
	}
	// Every segment endpoint: perfect color/clip cannot rescue a bad
	// endpoint, and boundary endpoints accept.
	seg_base := Segment{endpoints = {{0, 0, 0, 1}, {1, 0, 0, 1}}, rgba = {0.5, 0.25, 0.125, 0.5}, clip = {0, 0, 8, 8}}
	testing.expect(t, segment_ok(seg_base))
	for ei in 0 ..< 2 {
		for bc in bad_corners {
			sg := seg_base
			sg.endpoints[ei] = bc
			testing.expectf(t, !segment_ok(sg), "endpoint %d bad %v", ei, bc)
		}
		for gc in good_corners {
			sg := seg_base
			sg.endpoints[ei] = gc
			testing.expectf(t, segment_ok(sg), "endpoint %d boundary %v", ei, gc)
		}
	}
	// Clip domain, one edge at a time past the i32 range (int is 64-bit).
	testing.expect(t, !clip_ok(gpu.Pixel_Box{int(i64(min(i32)) - 1), 0, 1, 1}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, int(i64(min(i32)) - 1), 1, 1}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, 0, int(i64(max(i32)) + 1), 1}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, 0, 1, int(i64(max(i32)) + 1)}))
	testing.expect(t, clip_ok(gpu.Pixel_Box{int(min(i32)), int(min(i32)), int(max(i32)), int(max(i32))}))
	testing.expect(t, !clip_ok(gpu.Pixel_Box{5, 0, 4, 8})) // reversed x
	testing.expect(t, !clip_ok(gpu.Pixel_Box{0, 5, 8, 4})) // reversed y
	testing.expect(t, clip_ok(gpu.Pixel_Box{4, 4, 4, 4})) // degenerate point
	// Reversed boxes also reject through plane_ok/segment_ok themselves.
	pl := good
	pl.clip = {0, 5, 8, 4}
	testing.expect(t, !plane_ok(pl))
	sg := seg_base
	sg.clip = {5, 0, 4, 8}
	testing.expect(t, !segment_ok(sg))
	sg = seg_base
	sg.clip = {4, 4, 4, 4}
	testing.expect(t, segment_ok(sg)) // equal edges are domain-valid
}

// ---- ownership: handle-guard partition and cross-slot generations ----------
// The all-zero check admits Closed only for a fully zero handle. Any
// partially populated handle whose self field does not name its own
// address is Owner (self is checked before thread and state), for stats
// and init alike, and init leaves such handles untouched. A zero pass_id
// is Stale even when it equals the state's, and a generation belonging
// to the other slot is Stale on this slot.

@(test)
test_ind_handle_guard_partition :: proc(t: ^testing.T) {
	st: State
	st.capacity = 4
	st.pass_id = 41
	st.life = lt.fresh(max(u64))
	st.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1}
	st.life.slots[1] = lt.Slot{ph = 1, gen = 3, extent = 1}

	// self nil, thread and state set: Owner, not Closed.
	qa: Pass
	qa.thread = thread_id()
	qa.state = rawptr(&st)
	_, ea := stats(&qa)
	testing.expect_value(t, ea, Error.Owner)
	testing.expect_value(t, init(&qa, nil, 4, context.allocator), Error.Owner)
	testing.expect(t, qa.self == nil && qa.state == rawptr(&st))
	// self nil, thread zero, state set: still Owner (not all-zero).
	qb: Pass
	qb.state = rawptr(&st)
	_, eb := stats(&qb)
	testing.expect_value(t, eb, Error.Owner)
	testing.expect_value(t, init(&qb, nil, 4, context.allocator), Error.Owner)
	// self correct and state set, thread zero: Owner when the real
	// thread id is nonzero.
	if thread_id() != 0 {
		qc: Pass
		qc.self = rawptr(&qc)
		qc.state = rawptr(&st)
		_, ec := stats(&qc)
		testing.expect_value(t, ec, Error.Owner)
		testing.expect_value(t, init(&qc, nil, 4, context.allocator), Error.Owner)
	}

	p: Pass
	p.self = rawptr(&p)
	p.thread = thread_id()
	p.state = rawptr(&st)
	// A generation issued on slot 1 is Stale on slot 0, and vice versa,
	// even though owner, pass_id and the other slot all match.
	cross_a := Token{owner = rawptr(&p), pass_id = 41, slot = 0, gen = 3}
	testing.expect_value(t, cancel(&p, cross_a), Error.Stale)
	testing.expect_value(t, encode(&p, cross_a, Frame{}, nil, nil), Error.Stale)
	cross_b := Token{owner = rawptr(&p), pass_id = 41, slot = 1, gen = 7}
	testing.expect_value(t, cancel(&p, cross_b), Error.Stale)
	testing.expect_value(t, submitted(&p, cross_b), Error.Stale)
	testing.expect(t, st.life.slots[0] == lt.Slot{ph = 1, gen = 7, extent = 1})
	testing.expect(t, st.life.slots[1] == lt.Slot{ph = 1, gen = 3, extent = 1})
	// Positive control: slot 1 with its own generation cancels once.
	tok_b := Token{owner = rawptr(&p), pass_id = 41, slot = 1, gen = 3}
	testing.expect_value(t, cancel(&p, tok_b), Error.None)
	testing.expect_value(t, cancel(&p, tok_b), Error.Busy)
	testing.expect(t, st.life.slots[1] == lt.Slot{ph = 0, gen = 3, extent = 1})
	testing.expect(t, st.life.slots[0] == lt.Slot{ph = 1, gen = 7, extent = 1})

	// Zero pass_id never matches, even against a state whose pass_id is
	// itself zero (production states never have pass_id 0, but the
	// guard must not depend on that).
	st0: State
	st0.capacity = 4
	st0.life = lt.fresh(max(u64))
	st0.life.slots[0] = lt.Slot{ph = 1, gen = 7, extent = 1}
	p0: Pass
	p0.self = rawptr(&p0)
	p0.thread = thread_id()
	p0.state = rawptr(&st0)
	tok0 := Token{owner = rawptr(&p0), pass_id = 0, slot = 0, gen = 7}
	testing.expect_value(t, cancel(&p0, tok0), Error.Stale)
	testing.expect_value(t, submitted(&p0, tok0), Error.Stale)
	testing.expect_value(t, encode(&p0, tok0, Frame{}, nil, nil), Error.Stale)
	testing.expect(t, st0.life.slots[0] == lt.Slot{ph = 1, gen = 7, extent = 1})
}

// ---- replay: slot-index and op tampering diverge at the mutated step -------
// Mutating the poll's slot turns the terminal code into Stale and keeps
// the submitted pin on the real slot. Mutating encode (op 1) into submit
// (op 3) is Busy from Reserved and derails every later code. Mutating
// the acquire's slot keeps step 0's code at 0 while the state already
// diverges (the other slot is Reserved), so a code-only replay that
// skipped state comparison would report the tamper one step late.

@(test)
test_ind_replay_slot_op_tamper :: proc(t: ^testing.T) {
	evs: [4]lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 0, token = 1, size = 1, obs = 1},
	}
	orig := lt.fresh(4)
	orig_codes: [4]int
	for ev, i in evs {
		orig_codes[i] = lt.apply(&orig, ev)
	}
	testing.expect(t, orig_codes == [4]int{0, 0, 0, 0})
	testing.expect(t, orig.slots[0].ph == 0 && orig.pins[0] == lt.NONE_HELD && orig.live)

	// Tamper 1: poll presented against slot 1, which never acquired.
	bad1: [4]lt.Event
	for ev, i in evs {
		bad1[i] = ev
	}
	bad1[3].i = 1
	b1 := lt.fresh(4)
	b1_codes: [4]int
	for ev, i in bad1 {
		b1_codes[i] = lt.apply(&b1, ev)
	}
	testing.expect(t, b1_codes == [4]int{0, 0, 0, 2})
	testing.expect(t, b1.slots[0].ph == 3 && b1.pins[0].gen == 1) // pin retained
	testing.expect(t, b1.slots[1] == lt.EMPTY_SLOT && b1 != orig)

	// Tamper 2: encode presented as submit (op 3) from Reserved.
	bad2: [4]lt.Event
	for ev, i in evs {
		bad2[i] = ev
	}
	bad2[1].op = 3
	b2 := lt.fresh(4)
	b2_codes: [4]int
	for ev, i in bad2 {
		b2_codes[i] = lt.apply(&b2, ev)
	}
	testing.expect(t, b2_codes == [4]int{0, 1, 1, 1})
	testing.expect(t, b2.slots[0] == lt.Slot{ph = 1, gen = 1, extent = 1} && b2.pins[0] == lt.NONE_HELD)
	div2 := -1
	for i in 0 ..< 4 {
		if div2 < 0 && b2_codes[i] != orig_codes[i] {
			div2 = i
		}
	}
	testing.expect_value(t, div2, 1)

	// Tamper 3: acquire presented against slot 1. Step 0's code is still
	// 0, but the state diverges immediately; codes diverge at step 1.
	bad3: [4]lt.Event
	for ev, i in evs {
		bad3[i] = ev
	}
	bad3[0].i = 1
	one_o := lt.fresh(4)
	one_b := lt.fresh(4)
	co := lt.apply(&one_o, evs[0])
	cb := lt.apply(&one_b, bad3[0])
	testing.expect(t, co == 0 && cb == 0)
	testing.expect(t, one_o.slots[0].ph == 1 && one_o.slots[1] == lt.EMPTY_SLOT)
	testing.expect(t, one_b.slots[1].ph == 1 && one_b.slots[0] == lt.EMPTY_SLOT)
	testing.expect(t, one_b != one_o)
	b3 := lt.fresh(4)
	b3_codes: [4]int
	for ev, i in bad3 {
		b3_codes[i] = lt.apply(&b3, ev)
	}
	testing.expect(t, b3_codes == [4]int{0, 2, 2, 2})
	div3 := -1
	for i in 0 ..< 4 {
		if div3 < 0 && b3_codes[i] != orig_codes[i] {
			div3 = i
		}
	}
	testing.expect_value(t, div3, 1) // code divergence lags state divergence
}

// ---- regression: Frame built from a renderer procedure parameter -----------
// Attempt-5 verify failed to compile `projected/projected_test.odin:326`
// (`&r` on the try_reject parameter `r: ^m.Renderer`). The nested helper
// below reproduces that exact shape -- a proc parameter renderer passed
// straight into Frame{renderer = r, ...} -- so the same compile failure
// class is pinned in this file too. Behaviorally: bad opacity through
// the helper is Bad_Input with counters unchanged, good opacity encodes.

@(test)
test_ind_nested_proc_frame_regression :: proc(t: ^testing.T) {
	fault_begin_overlay = false
	fault_after_open = false
	fault_overlay_pass = false
	fault_after_draws = 0
	fault_complete_error = false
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

	try_via :: proc(p: ^Pass, r: ^m.Renderer, tok: Token, tex: ^gpu.Texture, dst: ^gpu.Texture, opacity: f32) -> Error {
		cmd := r.queue->commandBuffer()
		frame := Frame{renderer = r, command = cmd, target = dst, pixels = {8, 8}}
		pl := test_plane(tex)
		pl.opacity = opacity
		return encode(p, tok, frame, []Plane{pl}, nil)
	}

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	before, _ := stats(&p)
	testing.expect_value(t, try_via(&p, &r, tok, src, dst, 2), Error.Bad_Input)
	after_bad, _ := stats(&p)
	testing.expect(t, after_bad.uploaded_bytes == before.uploaded_bytes && after_bad.plane_draws == before.plane_draws && after_bad.link_draws == before.link_draws)
	testing.expect_value(t, try_via(&p, &r, tok, src, dst, 1), Error.None)
	after_good, _ := stats(&p)
	testing.expect(t, after_good.uploaded_bytes == before.uploaded_bytes + 128 && after_good.plane_draws == before.plane_draws + 1)
	testing.expect_value(t, cancel(&p, tok), Error.None)
}

// ---- allocation failure: rollback on one handle leaves another untouched ---
// A refusal on the second handle's first reference array (twice in a
// row) leaves it exactly zero with balanced memory, while a live first
// handle on a separate counting allocator keeps its reservation, its
// counters and its balanced 3-allocation footprint through destroy.

@(test)
test_ind_allocation_two_handle_isolation :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	ctx_a := Ind_Alloc_Ctx{backing = context.allocator, fail_on = -1}
	alloc_a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx_a}
	pa: Pass
	testing.expect_value(t, init(&pa, &r, 4, alloc_a), Error.None)
	testing.expect_value(t, ctx_a.calls, 3)

	pb: Pass
	for attempt in 0 ..< 2 {
		ctx_b := Ind_Alloc_Ctx{backing = context.allocator, fail_on = 1}
		alloc_b := mem.Allocator{procedure = ind_factx_allocator, data = &ctx_b}
		testing.expectf(t, init(&pb, &r, 4, alloc_b) == .Allocation, "attempt %d handle %v", attempt, pb)
		testing.expectf(t, pb == Pass{}, "attempt %d handle %v", attempt, pb)
		testing.expectf(t, ctx_b.allocs_ok == ctx_b.frees, "attempt %d allocs %d frees %d", attempt, ctx_b.allocs_ok, ctx_b.frees)
		_, berr := stats(&pb)
		testing.expect_value(t, berr, Error.Closed)
	}

	// The live handle was not disturbed by the other handle's rollback.
	toka, aerr := acquire(&pa, 0, {8, 8})
	testing.expect_value(t, aerr, Error.None)
	testing.expect_value(t, cancel(&pa, toka), Error.None)
	sa, serr := stats(&pa)
	testing.expect(t, serr == .None && sa.capacity == 4 && sa.depth_allocations == 1 && sa.unsafe_reuse == 0)

	// The refused handle initializes cleanly afterwards; both destroy
	// balanced on their own allocators.
	testing.expect_value(t, init(&pb, &r, 4, context.allocator), Error.None)
	testing.expect_value(t, destroy(&pb), Error.None)
	testing.expect_value(t, destroy(&pa), Error.None)
	testing.expect(t, ctx_a.allocs_ok == 3 && ctx_a.frees == 3)
	testing.expect(t, pa == Pass{} && pb == Pass{})
}

// ---- regression: attempt-6 verify abort (exit -6) --------------------------
// The attempt-6 log ("$(bin/raven home)/projected-pass-verify.log", exit -6) shows
// `newSharedTextureWithDescriptor: Requested storage mode is not allowed
// for Shared Textures` aborting the whole test process before any test
// reported. Both shareable fixtures then set .Shared storage. The fix
// (already in source) uses .Private -- a shared texture's backing is
// GPU-private -- and production stage 6 still rejects it via the
// isShareable() arm. This test pins that exact fixture shape: creation
// must succeed (not abort), the deciding rejection arm is shareable
// (nil IOSurface), and the reservation survives untouched.

@(test)
test_ind_shareable_private_storage_regression :: proc(t: ^testing.T) {
	fault_begin_overlay = false
	fault_after_open = false
	fault_overlay_pass = false
	fault_after_draws = 0
	fault_complete_error = false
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

	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 4, 4, false)
	desc->setUsage({.ShaderRead, .RenderTarget})
	// Shared textures reject .Shared storage under Metal validation
	// ("Requested storage mode is not allowed for Shared Textures");
	// their backing is GPU-private. This is the attempt-6 regression line.
	desc->setStorageMode(.Private)
	shared := r.device->newSharedTextureWithDescriptor(desc)
	if !testing.expect(t, shared != nil) {return}
	defer shared->release()
	testing.expect(t, bool(shared->isShareable()))
	testing.expect(t, rawptr(shared->iosurface()) == nil) // shareable arm decides, not IOSurface
	testing.expect(t, storage_ok(shared)) // .Private passes stage 6 storage; rejection is shareable-only

	p: Pass
	testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
	defer destroy(&p)
	tok, _ := acquire(&p, 0, {8, 8})
	cmd := r.queue->commandBuffer()
	frame := Frame{renderer = &r, command = cmd, target = dst, pixels = {8, 8}}
	before, _ := stats(&p)
	testing.expect_value(t, encode(&p, tok, frame, []Plane{test_plane(shared)}, nil), Error.Unsupported)
	after, _ := stats(&p)
	testing.expect(t, after.uploaded_bytes == before.uploaded_bytes && after.plane_draws == before.plane_draws && after.link_draws == before.link_draws)
	_, busy_err := acquire(&p, 0, {8, 8})
	testing.expect_value(t, busy_err, Error.Busy) // reservation intact
	testing.expect_value(t, encode(&p, tok, frame, []Plane{test_plane(src)}, nil), Error.None)
	testing.expect_value(t, cancel(&p, tok), Error.None)
}

// ---- numerical: extent_code is injective and lexicographic -----------------
// extent_code(x, y) = x * 16384 + y, with y in 1..8192 on every acquire
// the production bounds check admits (and 0 <= y < 16384 in general), so
// distinct extents must never collide and x must dominate y. A collision
// would let the lifetime reducer's pin ledger (gen, extent) conflate two
// different reserved extents. The pin plumbing is checked end-to-end
// through the pure reducer at the largest admitted extent.

@(test)
test_ind_extent_code_injective_lexicographic :: proc(t: ^testing.T) {
	vals := [?][2]int{{1, 1}, {1, 8192}, {2, 1}, {8191, 8192}, {8192, 1}, {8192, 8192}}
	for a in vals {
		for b in vals {
			ca := extent_code(a)
			cb := extent_code(b)
			if a == b {
				testing.expect_value(t, ca, cb)
			} else {
				testing.expectf(t, ca != cb, "extent_code collision a=%v b=%v code=%d", a, b, ca)
			}
		}
	}
	testing.expect(t, extent_code({8192, 1}) > extent_code({8191, 8192})) // x dominates max y
	testing.expect(t, extent_code({1, 8192}) < extent_code({2, 1}))
	testing.expect(t, extent_code({5, 7}) < extent_code({5, 8}))
	testing.expect_value(t, extent_code({1, 1}), 16385)
	testing.expect_value(t, extent_code({8192, 8192}), 8192 * 16384 + 8192)

	// The code survives acquire -> encode -> submit as the pin extent.
	st := lt.fresh(max(u64))
	big := extent_code({8192, 8192})
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = big, obs = 1}), 0)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 1}), 0)
	testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 1, obs = 1}), 0)
	testing.expect(t, st.pins[0] == lt.Pin{gen = 1, extent = big})
	testing.expect(t, st.slots[0].extent == big && st.slots[0].ph == 3)
}

// ---- lifetime: out-of-domain obs values are total -------------------------
// The Quint model domains obs to 0/1/2 (production callers emit only
// those: acquire/cancel/submitted/poll in projected.odin). The reducer
// is nevertheless a total function on every int obs: nonzero means
// success evidence for ops 0/2/3, and for poll only obs == 2 is the
// terminal error while every other nonzero obs completes. Pin that
// totality against the independent oracle over the full phase x op x
// token table, plus the named poll cases, so a future guard change is
// a deliberate, visible decision rather than a silent one.

@(test)
test_ind_reducer_out_of_domain_obs :: proc(t: ^testing.T) {
	tokens := [?]u64{0, 1, 2, 3}
	obs_vals := [?]int{-2, -1, 0, 1, 2, 3, 99}
	for ph in 0 ..= 4 {
		for op in 0 ..= 6 {
			for tok in tokens {
				for obs in obs_vals {
					slot := lt.Slot{ph = ph, gen = 2, extent = 1}
					pin := lt.NONE_HELD
					if ph == 3 {
						pin = lt.Pin{gen = 2, extent = 1}
					}
					ev := lt.Event{op = op, i = 0, token = tok, size = 2, obs = obs}
					prod := lt.fresh(4)
					prod.slots = {slot, lt.EMPTY_SLOT}
					prod.pins = {pin, lt.NONE_HELD}
					ind := ind_fresh(4)
					ind.slots = {slot, lt.EMPTY_SLOT}
					ind.pins = {pin, lt.NONE_HELD}
					got := lt.apply(&prod, ev)
					want := ind_apply(&ind, ev)
					ok := got == want && prod.slots == ind.slots && prod.pins == ind.pins &&
						prod.live == ind.live && prod.status == ind.status && prod.legal == ind.legal
					testing.expectf(t, ok, "obs-domain ph=%d op=%d tok=%d obs=%d got=%d want=%d prod=%v ind=%v", ph, op, tok, obs, got, want, prod, ind)
				}
			}
		}
	}
	// Named cases: poll with obs 3 completes (only obs 2 is GPU error);
	// acquire with obs 99 succeeds (only obs 0 refuses).
	{
		st := lt.fresh(4)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 99}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 1, obs = 3}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = 3}), 0)
		testing.expect(t, st.slots[0].ph == 0 && st.pins[0] == lt.NONE_HELD)
	}
	{
		st := lt.fresh(4)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 0, i = 0, size = 1, obs = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 1, i = 0, token = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 3, i = 0, token = 1, obs = 1}), 0)
		testing.expect_value(t, lt.apply(&st, lt.Event{op = 4, i = 0, token = 1, obs = -1}), 0)
		testing.expect(t, st.slots[0].ph == 0 && st.pins[0] == lt.NONE_HELD && st.status == 0)
	}
}

// ---- replay: poll-obs tamper ----------------------------------------------
// Mutating the poll evidence 1 -> 2 turns a clean completion into a
// terminal GPU error at exactly that step. The subsequent acquire
// converges both runs to the identical final state, so only the
// per-step codes (not the final state) expose this tamper -- the
// codes are first-class replay evidence. The complementary 1 -> 0
// mutation (pending) diverges the state as well.

@(test)
test_ind_replay_poll_obs_tamper :: proc(t: ^testing.T) {
	evs: []lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 0, token = 1, size = 1, obs = 1},
		{op = 0, i = 0, size = 1, obs = 1},
	}
	orig := lt.fresh(4)
	orig_codes: [5]int
	for ev, i in evs {
		orig_codes[i] = lt.apply(&orig, ev)
	}
	testing.expect(t, orig_codes == [5]int{0, 0, 0, 0, 0})
	testing.expect(t, orig.slots[0] == lt.Slot{ph = 1, gen = 2, extent = 1})

	bad_evs: [5]lt.Event
	for ev, i in evs {
		bad_evs[i] = ev
	}
	bad_evs[3].obs = 2 // the single targeted mutation: completion -> terminal error
	bad := lt.fresh(4)
	bad_codes: [5]int
	for ev, i in bad_evs {
		bad_codes[i] = lt.apply(&bad, ev)
	}
	testing.expect(t, bad_codes == [5]int{0, 0, 0, 5, 0})
	diverge := -1
	for i in 0 ..< 5 {
		if diverge < 0 && bad_codes[i] != orig_codes[i] {
			diverge = i
		}
	}
	testing.expect_value(t, diverge, 3) // first divergence is the mutated poll
	// At the poll the tampered run retired with a terminal error...
	mid := lt.fresh(4)
	for ev in bad_evs[0:4] {
		lt.apply(&mid, ev)
	}
	testing.expect(t, mid.status == 5 && mid.slots[0] == lt.Slot{ph = 0, gen = 1, extent = 1} && mid.pins[0] == lt.NONE_HELD)
	// ...yet the final states converge exactly, so final-state-only
	// replay would miss this tamper entirely.
	testing.expect(t, bad == orig)

	// Complementary mutation: poll evidence withdrawn (1 -> 0) leaves
	// the slot Submitted with its pin held, and the next acquire is Busy.
	pend_evs: [5]lt.Event
	for ev, i in evs {
		pend_evs[i] = ev
	}
	pend_evs[3].obs = 0
	pend := lt.fresh(4)
	pend_codes: [5]int
	for ev, i in pend_evs {
		pend_codes[i] = lt.apply(&pend, ev)
	}
	testing.expect(t, pend_codes == [5]int{0, 0, 0, 3, 1})
	testing.expect(t, pend.slots[0] == lt.Slot{ph = 3, gen = 1, extent = 1} && pend.pins[0] == lt.Pin{gen = 1, extent = 1})
	testing.expect(t, pend != orig)
}

// ---- regression: attempt-7 controls Lean mutation --------------------------
// The attempt-7 verify log ("$(bin/raven home)/projected-pass-verify.log") passes Lean,
// Quint, deps.py, 58 unit tests in both modes, the consumer in both modes
// and 100 replay traces; only controls.py fails. Its scratch #eval copy
// kept the pinned `vector_values := by decide` theorem, so mutating a
// vector input aborted lean with a proof error before any comparison,
// and the chosen mutant (bytes 1 3 3) is rejected as 0 (p+c=4 exceeds
// cap=3), not the expected 512. The implement fix omits the theorem from
// the scratch copy and mutates bytes 1 2 3 -> bytes 1 1 3, requiring
// exactly LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256. This
// pure test pins those three production values (and the independent
// oracle's agreement) so the discrepancy constants controls.py asserts
// are regression-covered in the package tests themselves.

@(test)
test_ind_lean_vector_mutant_regression :: proc(t: ^testing.T) {
	testing.expect_value(t, checked_bytes(1, 2, 3), i64(384)) // vector index 1, original
	testing.expect_value(t, checked_bytes(1, 1, 3), i64(256)) // fixed mutant: 128 * (1+1)
	testing.expect_value(t, checked_bytes(1, 3, 3), i64(0)) // old mutant: total 4 > cap 3 rejects
	testing.expect_value(t, ind_bytes(1, 2, 3), i64(384))
	testing.expect_value(t, ind_bytes(1, 1, 3), i64(256))
	testing.expect_value(t, ind_bytes(1, 3, 3), i64(0))
	testing.expect(t, checked_bytes(1, 1, 3) != checked_bytes(1, 2, 3))
	testing.expect(t, checked_bytes(1, 3, 3) != checked_bytes(1, 2, 3))
}

// ---- numerical: single-field mutants of bytes(1, 2, 3) ---------------------
// A targeted mutation only makes a useful control if the mutated field
// actually changes (or, for a negative control, provably does not change)
// the production output. Mutating p or c by one crosses the cap boundary
// or changes the record count; mutating cap upward is invisible because
// the total still fits, and mutating cap below the total rejects to 0.

@(test)
test_ind_bytes_single_field_mutants :: proc(t: ^testing.T) {
	testing.expect_value(t, checked_bytes(1, 2, 3), i64(384)) // original: 128 * 3
	testing.expect_value(t, checked_bytes(2, 2, 3), i64(0)) // p+1: total 4 > cap 3
	testing.expect_value(t, checked_bytes(0, 2, 3), i64(256)) // p-1: 128 * 2
	testing.expect_value(t, checked_bytes(1, 3, 3), i64(0)) // c+1: total 4 > cap 3
	testing.expect_value(t, checked_bytes(1, 1, 3), i64(256)) // c-1: 128 * 2
	testing.expect_value(t, checked_bytes(1, 0, 3), i64(128)) // c to zero: 128 * 1
	testing.expect_value(t, checked_bytes(1, 2, 4), i64(384)) // cap+1: still fits, invisible
	testing.expect_value(t, checked_bytes(1, 2, 2), i64(0)) // cap-1: total 3 > cap 2
	testing.expect_value(t, checked_bytes(1, 2, 65536), i64(384)) // cap to max: unchanged
	for args in ([?][3]i64{{2, 2, 3}, {0, 2, 3}, {1, 3, 3}, {1, 1, 3}, {1, 0, 3}, {1, 2, 4}, {1, 2, 2}}) {
		testing.expectf(t, checked_bytes(args[0], args[1], args[2]) == ind_bytes(args[0], args[1], args[2]), "bytes mutant %v", args)
	}
}

// ---- numerical: axis mutant equivalence classes ----------------------------
// checked_axis(a, b, size) = max(0, min(b, size) - max(a, 0)) on the
// contracted i32 clip domain. Left-edge mutants at or below zero are
// indistinguishable (clamped to 0), right-edge and size mutants change
// the length, and a reversed box is exactly 0 rather than negative.

@(test)
test_ind_axis_mutant_classes :: proc(t: ^testing.T) {
	testing.expect_value(t, checked_axis(-2, 3, 10), i64(3)) // vector index 8
	testing.expect_value(t, checked_axis(0, 3, 10), i64(3)) // left mutant: clamped, same length
	testing.expect_value(t, checked_axis(-9, 3, 10), i64(3)) // left mutant further out: same
	testing.expect_value(t, checked_axis(2, 3, 10), i64(1)) // left mutant inside: shorter
	testing.expect_value(t, checked_axis(-2, 4, 10), i64(4)) // right mutant: longer by one
	testing.expect_value(t, checked_axis(-2, 3, 2), i64(2)) // size mutant: clamped to size
	testing.expect_value(t, checked_axis(12, 15, 10), i64(0)) // vector index 7: fully right of extent
	testing.expect_value(t, checked_axis(12, 9, 10), i64(0)) // reversed: exactly zero, never negative
	testing.expect_value(t, checked_axis(-2, 3, 0), i64(0)) // zero size: empty
}

// ---- replay: acquire-size tamper reaches the submitted pin -----------------
// Mutating only the acquire size (1 -> 2) changes no per-step code through
// encode, submit or poll, but the submitted pin carries the wrong extent
// for the whole Submitted phase, and the retired slot keeps it. Only a
// state/pin-comparing replay catches this tamper class.

@(test)
test_ind_replay_size_pin_tamper :: proc(t: ^testing.T) {
	evs: [4]lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, size = 1, obs = 1},
		{op = 4, i = 0, token = 1, size = 1, obs = 1},
	}
	orig := lt.fresh(4)
	orig_codes: [4]int
	for ev, i in evs {
		orig_codes[i] = lt.apply(&orig, ev)
	}
	testing.expect(t, orig_codes == [4]int{0, 0, 0, 0})

	bad_evs: [4]lt.Event
	for ev, i in evs {
		bad_evs[i] = ev
	}
	bad_evs[0].size = 2 // the single targeted mutation: reserved extent
	bad := lt.fresh(4)
	bad_codes: [4]int
	for ev, i in bad_evs {
		bad_codes[i] = lt.apply(&bad, ev)
	}
	testing.expect(t, bad_codes == orig_codes)
	testing.expect(t, bad != orig)
	testing.expect(t, bad.slots[0].extent == 2 && orig.slots[0].extent == 1)
	testing.expect(t, bad.slots[0].ph == 0 && bad.pins[0] == lt.NONE_HELD && orig.pins[0] == lt.NONE_HELD)

	// Mid-trace (Submitted), the divergence is in the pin ledger itself.
	mid_bad := lt.fresh(4)
	for ev in bad_evs[0:3] {
		lt.apply(&mid_bad, ev)
	}
	mid_orig := lt.fresh(4)
	for ev in evs[0:3] {
		lt.apply(&mid_orig, ev)
	}
	testing.expect(t, mid_bad.pins[0] == lt.Pin{gen = 1, extent = 2})
	testing.expect(t, mid_orig.pins[0] == lt.Pin{gen = 1, extent = 1})
	testing.expect(t, mid_bad.slots[0].ph == 3 && mid_bad != mid_orig)
}

// ---- numerical: cap-equality sweep for every small total -------------------
// The grid test samples totals; this pins the exact acceptance boundary:
// total == cap is admitted (128 * total bytes) at every split of the total
// between planes and links, while cap - 1 rejects to 0 and cap + 1 is
// indistinguishable. The 65536-record ceiling admits exactly 8388608 bytes.

@(test)
test_ind_bytes_cap_equality_sweep :: proc(t: ^testing.T) {
	for total in 1 ..= 64 {
		total64 := i64(total)
		for p64 in ([?]i64{0, total64 / 2, total64}) {
			c64 := total64 - p64
			want := 128 * total64
			testing.expectf(t, checked_bytes(p64, c64, total64) == want, "total=%d p=%d c=%d cap==total", total, p64, c64)
			testing.expectf(t, checked_bytes(p64, c64, total64 - 1) == 0, "total=%d p=%d c=%d cap-1", total, p64, c64)
			testing.expectf(t, checked_bytes(p64, c64, total64 + 1) == want, "total=%d p=%d c=%d cap+1", total, p64, c64)
			testing.expectf(t, checked_bytes(p64, c64, total64) == ind_bytes(p64, c64, total64), "oracle total=%d p=%d c=%d", total, p64, c64)
		}
	}
	testing.expect_value(t, checked_bytes(32768, 32768, 65536), i64(8388608)) // exact ceiling fill
	testing.expect_value(t, checked_bytes(65536, 0, 65536), i64(8388608))
	testing.expect_value(t, checked_bytes(0, 65536, 65536), i64(8388608))
	testing.expect_value(t, checked_bytes(32768, 32769, 65536), i64(0)) // one record over
	testing.expect_value(t, checked_bytes(65536, 1, 65536), i64(0))
}

// ---- numerical: two-axis partial clamps with exact returned boxes ----------
// test_ind_axis_clamp_membership proves each axis in isolation (the other
// axis full-size). Here both axes are partial at once: the returned box
// must clamp left/top/right/bottom independently, keep one-pixel corner
// slivers, and report empty when either axis alone is empty.

@(test)
test_ind_clamp_box_two_axis_partial :: proc(t: ^testing.T) {
	box, ok := clamp_box(gpu.Pixel_Box{left = -3, top = 2, right = 10, bottom = 20}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 0, top = 2, right = 8, bottom = 8})
	box, ok = clamp_box(gpu.Pixel_Box{left = 2, top = -3, right = 20, bottom = 10}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 2, top = 0, right = 8, bottom = 8})
	box, ok = clamp_box(gpu.Pixel_Box{left = -1, top = -1, right = 1, bottom = 1}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 0, top = 0, right = 1, bottom = 1}) // NW sliver
	box, ok = clamp_box(gpu.Pixel_Box{left = 7, top = 7, right = 100, bottom = 100}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 7, top = 7, right = 8, bottom = 8}) // SE sliver
	box, ok = clamp_box(gpu.Pixel_Box{left = 7, top = -100, right = 100, bottom = 1}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 7, top = 0, right = 8, bottom = 1}) // NE sliver
	box, ok = clamp_box(gpu.Pixel_Box{left = -100, top = 7, right = 1, bottom = 100}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 0, top = 7, right = 1, bottom = 8}) // SW sliver
	box, ok = clamp_box(gpu.Pixel_Box{left = 0, top = 0, right = 8, bottom = 8}, {8, 8})
	testing.expect(t, ok && box == gpu.Pixel_Box{left = 0, top = 0, right = 8, bottom = 8}) // exact fit

	_, ok = clamp_box(gpu.Pixel_Box{left = 8, top = 0, right = 9, bottom = 8}, {8, 8})
	testing.expect(t, !ok) // left edge touches extent: zero width
	_, ok = clamp_box(gpu.Pixel_Box{left = 0, top = 8, right = 8, bottom = 9}, {8, 8})
	testing.expect(t, !ok) // top edge touches extent: zero height
	_, ok = clamp_box(gpu.Pixel_Box{left = -9, top = 0, right = -1, bottom = 8}, {8, 8})
	testing.expect(t, !ok) // fully left of the extent
	_, ok = clamp_box(gpu.Pixel_Box{left = 0, top = -9, right = 8, bottom = -1}, {8, 8})
	testing.expect(t, !ok) // fully above the extent
	_, ok = clamp_box(gpu.Pixel_Box{left = 3, top = 3, right = 3, bottom = 8}, {8, 8})
	testing.expect(t, !ok) // zero-width box inside the extent
	_, ok = clamp_box(gpu.Pixel_Box{left = 3, top = 3, right = 8, bottom = 3}, {8, 8})
	testing.expect(t, !ok) // zero-height box inside the extent
	_, ok = clamp_box(gpu.Pixel_Box{left = 5, top = 5, right = 2, bottom = 9}, {8, 8})
	testing.expect(t, !ok) // reversed x is empty even with a nonempty y span
}

// ---- counterexample: map_code totality over ops and unknown codes ----------
// Code 3 is Allocation only for acquire (op 0) and Pending for every other
// op, including out-of-domain op values; unknown result codes are Busy for
// every op rather than leaking an unmapped error to the frame owner.

@(test)
test_ind_map_code_op_totality :: proc(t: ^testing.T) {
	ops := [?]int{-2, -1, 0, 1, 2, 3, 4, 5, 6, 7, 99}
	for op in ops {
		testing.expect_value(t, map_code(3, op), Error.Allocation if op == 0 else Error.Pending)
	}
	codes := [?]int{-100, -1, 8, 9, 99}
	for code in codes {
		for op in ops {
			testing.expectf(t, map_code(code, op) == .Busy, "code=%d op=%d got=%v", code, op, map_code(code, op))
		}
	}
}

// ---- ownership counters: saturating adds stay independent per counter ------
// sat_add saturates one counter at u64 max with a sticky state-wide
// overflow flag; the sibling counter's value is never disturbed, a zero
// delta at max is not overflow, and a 512-step LCG walk matches a
// saturating oracle exactly, including the step saturation begins.

@(test)
test_ind_sat_add_counter_isolation :: proc(t: ^testing.T) {
	st: State
	a := max(u64) - 3
	b := u64(7)
	sat_add(&st, &a, 3)
	testing.expect(t, a == max(u64) && !st.overflow) // exact fill: no overflow yet
	sat_add(&st, &a, 1)
	testing.expect(t, a == max(u64) && st.overflow) // saturated and sticky
	sat_add(&st, &b, 5)
	testing.expect(t, b == 12)                          // sibling value untouched
	testing.expect(t, st.overflow)                      // flag is state-wide sticky

	st2: State
	c := max(u64)
	sat_add(&st2, &c, 0)
	testing.expect(t, c == max(u64) && !st2.overflow) // zero delta at max: no overflow

	st3: State
	x := max(u64) - 100000
	y := u64(0)
	ox, oy, oov := x, y, false
	seed := u64(1442695040888963407)
	for step in 0 ..< 512 {
		d := ind_rand(&seed) % 1024
		if step % 2 == 0 {
			sat_add(&st3, &x, d)
			if max(u64) - ox < d {
				ox = max(u64)
				oov = true
			} else {
				ox += d
			}
		} else {
			sat_add(&st3, &y, d)
			if max(u64) - oy < d {
				oy = max(u64)
				oov = true
			} else {
				oy += d
			}
		}
		testing.expectf(t, x == ox && y == oy && st3.overflow == oov, "step=%d x=%d ox=%d y=%d oy=%d ov=%v oov=%v", step, x, ox, y, oy, st3.overflow, oov)
	}
	testing.expect(t, oov) // the walk really did saturate x
}

// ---- replay: independent-slot swaps commute, dependent swaps diverge -------
// Swapping the order of events on different slots (acquire/encode/submit
// for slot 0 vs slot 1 at distinct extents) must reach the identical final
// state with identical pins. Swapping a same-slot encode before its
// acquire diverges at step 0 (Stale), and the replayed submit then lands
// Busy from Reserved instead of pinning -- per-step codes are the evidence.

@(test)
test_ind_replay_slot_swap_commutation :: proc(t: ^testing.T) {
	evs_a: [6]lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 0, i = 1, size = 2, obs = 1},
		{op = 1, i = 0, token = 1},
		{op = 1, i = 1, token = 1},
		{op = 3, i = 0, token = 1, obs = 1},
		{op = 3, i = 1, token = 1, obs = 1},
	}
	evs_b: [6]lt.Event = {
		{op = 0, i = 1, size = 2, obs = 1},
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 1, token = 1},
		{op = 1, i = 0, token = 1},
		{op = 3, i = 1, token = 1, obs = 1},
		{op = 3, i = 0, token = 1, obs = 1},
	}
	sa := lt.fresh(4)
	sb := lt.fresh(4)
	codes_a: [6]int
	codes_b: [6]int
	for ev, i in evs_a {
		codes_a[i] = lt.apply(&sa, ev)
	}
	for ev, i in evs_b {
		codes_b[i] = lt.apply(&sb, ev)
	}
	testing.expect(t, codes_a == [6]int{0, 0, 0, 0, 0, 0})
	testing.expect(t, codes_b == codes_a)
	testing.expect(t, sa == sb)
	testing.expect(t, sa.pins == [2]lt.Pin{{gen = 1, extent = 1}, {gen = 1, extent = 2}})
	testing.expect(t, sa.slots[0].ph == 3 && sa.slots[1].ph == 3)

	orig := lt.fresh(4)
	ocodes: [3]int
	orig_evs: [3]lt.Event = {
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 1, i = 0, token = 1},
		{op = 3, i = 0, token = 1, obs = 1},
	}
	for ev, i in orig_evs {
		ocodes[i] = lt.apply(&orig, ev)
	}
	swapped := lt.fresh(4)
	scodes: [3]int
	swap_evs: [3]lt.Event = {
		{op = 1, i = 0, token = 1},
		{op = 0, i = 0, size = 1, obs = 1},
		{op = 3, i = 0, token = 1, obs = 1},
	}
	for ev, i in swap_evs {
		scodes[i] = lt.apply(&swapped, ev)
	}
	testing.expect(t, ocodes == [3]int{0, 0, 0} && orig.slots[0].ph == 3 && orig.pins[0] == lt.Pin{gen = 1, extent = 1})
	testing.expect(t, scodes == [3]int{2, 0, 1})
	testing.expect(t, swapped.slots[0] == lt.Slot{ph = 1, gen = 1, extent = 1} && swapped.pins[0] == lt.NONE_HELD)
	testing.expect(t, swapped != orig)
}

// ---- replay: discard exit by cancel, then destroy (oracle-compared) --------
// Enters Discard via op 5 from Reserved, proves destroy is Busy and an
// obs-0 cancel is Pending with the Discard phase preserved, exits by an
// obs-1 cancel retaining gen/extent, then destroys cleanly. Every step is
// field-compared against the Quint-transcribed ind_apply oracle.

@(test)
test_ind_replay_discard_exit_trace :: proc(t: ^testing.T) {
	evs: [6]lt.Event = {
		{op = 0, i = 0, size = 3, obs = 1},
		{op = 5, i = 0, token = 1},
		{op = 6, i = 0},
		{op = 2, i = 0, token = 1, obs = 0},
		{op = 2, i = 0, token = 1, obs = 1},
		{op = 6, i = 0},
	}
	want := [6]int{0, 4, 1, 3, 0, 0}
	prod := lt.fresh(4)
	ind := ind_fresh(4)
	for ev, i in evs {
		got := lt.apply(&prod, ev)
		wc := ind_apply(&ind, ev)
		testing.expectf(t, got == want[i] && wc == want[i], "step %d ev=%v got=%d oracle=%d want=%d", i, ev, got, wc, want[i])
		testing.expectf(t, prod.slots == ind.slots && prod.pins == ind.pins && prod.live == ind.live && prod.status == ind.status && prod.legal == ind.legal, "step %d state prod=%v ind=%v", i, prod, ind)
		if i == 3 {
			testing.expect(t, prod.slots[0] == lt.Slot{ph = 4, gen = 1, extent = 3}) // still Discard after Pending cancel
		}
		if i == 4 {
			testing.expect(t, prod.slots[0] == lt.Slot{ph = 0, gen = 1, extent = 3}) // Idle, gen/extent retained
		}
	}
	testing.expect(t, !prod.live && prod.slots == [2]lt.Slot{lt.EMPTY_SLOT, lt.EMPTY_SLOT})
}

// ---- allocation failure: destroy/stats on a rolled-back handle stay Closed -
// After an init refused at any allocation index the handle is exactly zero;
// destroy (which follows check_handle) must report Closed rather than
// freeing the zero handle's nil state, stats stays Closed, and the same
// handle then inits and destroys cleanly with a healthy allocator.

@(test)
test_ind_allocation_destroy_on_zero :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: m.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)

	for fail_on in 0 ..< 3 {
		ctx := Ind_Alloc_Ctx{backing = context.allocator, fail_on = fail_on}
		a := mem.Allocator{procedure = ind_factx_allocator, data = &ctx}
		p: Pass
		testing.expect_value(t, init(&p, &r, 4, a), Error.Allocation)
		testing.expect(t, p == Pass{})
		testing.expect_value(t, destroy(&p), Error.Closed)
		testing.expect(t, p == Pass{})
		_, serr := stats(&p)
		testing.expect_value(t, serr, Error.Closed)
		testing.expectf(t, ctx.allocs_ok == ctx.frees, "fail_on=%d allocs=%d frees=%d", fail_on, ctx.allocs_ok, ctx.frees)
		testing.expect_value(t, init(&p, &r, 4, context.allocator), Error.None)
		testing.expect_value(t, destroy(&p), Error.None)
	}
}
