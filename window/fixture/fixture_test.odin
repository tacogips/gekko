#+test
package fixture

// Pure and policy tests. No real window is opened: native paths are
// exercised by the consumer program, policy paths here and in replay.

import rt "base:runtime"
import NS "core:sys/darwin/Foundation"
import "core:math"
import "core:mem"
import "core:testing"
import "core:time"
import win "../"
import pol "policy"

good_sample :: proc() -> pol.Sample {
	return pol.Sample {
		target = 2, backing = 2, width = 320, height = 180, px = 640, py = 360,
		base_rev = 7, rev = 8, changed = true, floor_seq = 9, seq = 10,
		presented = true, coherent = true,
	}
}

@(test)
scalar_contract :: proc(t: ^testing.T) {
	good := good_sample()
	testing.expect(t, pol.fresh(good))
	testing.expect(t, pol.ready(good))
	testing.expect(t, pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, good, true))
	testing.expect(t, !pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, good, false))

	bad := good
	bad.target = 0
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.target = 3
	bad.backing = 3
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.backing = 1
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.width = 0
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.px = 639
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.py = 361
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.base_rev = 0
	testing.expect(t, !pol.fresh(bad))
	bad = good
	bad.rev = 6
	testing.expect(t, !pol.fresh(bad))
	bad = good
	bad.rev = 7
	testing.expect(t, !pol.fresh(bad)) // changed requires strict advance
	bad.changed = false
	testing.expect(t, pol.fresh(bad) && pol.ready(bad)) // same geometry may keep revision
	bad = good
	bad.seq = 9
	testing.expect(t, !pol.fresh(bad))
	bad = good
	bad.seq = 8
	testing.expect(t, !pol.fresh(bad))
	bad = good
	bad.presented = false
	testing.expect(t, !pol.ready(bad))
	bad = good
	bad.coherent = false
	testing.expect(t, !pol.ready(bad))
	// Bounds and extremes.
	testing.expect(t, pol.axis(8192, 16384, 2))
	testing.expect(t, !pol.axis(8193, 16386, 2))
	testing.expect(t, !pol.axis(8192, 16384, max(u64))) // checked product, no wrap
	bad = good
	bad.rev = max(u64)
	bad.seq = u64(max(u32))
	testing.expect(t, pol.ready(bad))
	// Independent 1x sample.
	one := good
	one.target = 1
	one.backing = 1
	one.px = 320
	one.py = 180
	testing.expect(t, pol.ready(one))
	testing.expect(t, pol.restored(pol.Saved{backing = 1, width = 320, height = 180}, one, true))
	testing.expect(t, !pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, one, true))
}

@(test)
decode_adversarial :: proc(t: ^testing.T) {
	neg_zero := transmute(f64)u64(0x8000000000000000)
	for v in ([?]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1), neg_zero, 0, -1, 1.5, 8192.5, 1e9}) {
		_, ok := pol.decode_points(v)
		testing.expect(t, !ok, "bad point axis rejected")
		_, okp := pol.decode_pixels_f64(v)
		testing.expect(t, !okp, "bad pixel axis rejected")
	}
	// 8193 is a valid pixel axis (1..16384) but not a point axis (1..8192).
	_, ok8193 := pol.decode_points(8193)
	testing.expect(t, !ok8193, "8193 rejected as points")
	_, okp8193 := pol.decode_pixels_f64(8193)
	testing.expect(t, okp8193, "8193 accepted as pixels")
	_, okp16385 := pol.decode_pixels_f64(16385)
	testing.expect(t, !okp16385, "16385 rejected as pixels")
	_, ok := pol.decode_points(1)
	testing.expect(t, ok)
	_, ok = pol.decode_points(8192)
	testing.expect(t, ok)
	_, ok = pol.decode_pixels_f64(16384)
	testing.expect(t, ok)
	_, ok = pol.decode_pixels_f64(16385)
	testing.expect(t, !ok)
	_, ok = pol.decode_pixels_u64(0)
	testing.expect(t, !ok)
	_, ok = pol.decode_pixels_u64(max(u64))
	testing.expect(t, !ok)
	for v in ([?]f64{0, 3, 1.5, -1, math.nan_f64()}) {
		_, oks := pol.decode_scale(v)
		testing.expect(t, !oks)
	}
	s1, ok1 := pol.decode_scale(1)
	s2, ok2 := pol.decode_scale(2)
	testing.expect(t, ok1 && s1 == 1 && ok2 && s2 == 2)
	testing.expect(t, pol.decode_coord(-1920))
	testing.expect(t, !pol.decode_coord(neg_zero))
	testing.expect(t, !pol.decode_coord(math.inf_f64(1)))
	// Published-tuple decoding used by the adapter.
	m := win.Metrics{width = 320.5, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 3}
	_, dec_ok := decode_published(m)
	testing.expect(t, !dec_ok)
	m.width = 320
	_, dec_ok = decode_published(m)
	testing.expect(t, dec_ok)
	m.pixel_w = -5
	_, dec_ok = decode_published(m)
	testing.expect(t, !dec_ok)
}

seed_act :: proc(op: pol.Op) -> pol.Act {
	return pol.Act {
		op = op, want = 2, available = true, applied = true,
		backing = 2, px = 6, py = 4, rev = 2, seq = 2,
		shown = true, coherent = true, original = false,
	}
}

step :: proc(s: pol.State, a: pol.Act) -> pol.Result {
	return pol.transition(s, a)
}

@(test)
directed_round_trip :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	testing.expect(t, r.status == .Pending && r.effect == .Move_Redraw && r.state.phase == .Seeking)
	r = step(r.state, seed_act(.Sample))
	testing.expect(t, r.status == .Ready && r.state.phase == .Held && r.effect == .None)
	r = step(r.state, pol.Act{op = .Finish})
	testing.expect(t, r.effect == .Restore_Redraw && r.state.phase == .Restoring && r.state.cause == .Complete)
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = true
	home.rev = 3
	home.seq = 3
	r = step(r.state, home)
	testing.expect(t, r.status == .Restored && r.state.phase == .Verified && r.state.cause == .Complete && r.effect == .Release)
	// A new action after terminal constructs a fresh owner.
	r2 := step(r.state, pol.Act{op = .New})
	testing.expect(t, r2.status == .Idle && r2.state == pol.zero_state())
}

@(test)
directed_unavailable :: proc(t: ^testing.T) {
	a := seed_act(.Begin)
	a.available = false
	r := step(pol.zero_state(), a)
	testing.expect(t, r.state.cause == .Unavailable && r.effect == .Redraw && r.state.phase == .Restoring)
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = true
	home.rev = 3
	home.seq = 3
	r = step(r.state, home)
	testing.expect(t, r.status == .Restored && r.state.cause == .Unavailable)
}

@(test)
directed_stale :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	a := seed_act(.Sample)
	a.rev = 1
	r = step(r.state, a)
	testing.expect(t, r.status == .Retry)
	r = step(r.state, seed_act(.Sample))
	r = step(r.state, seed_act(.Sample))
	testing.expect(t, r.state.cause == .Timeout && r.state.phase == .Restoring)
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = false
	home.rev = 3
	home.seq = 3
	r = step(r.state, home)
	testing.expect(t, r.status == .Retry)
	r = step(r.state, pol.Act{op = .Timeout})
	testing.expect(t, r.status == .Restore_Failed && r.state.phase == .Failed)
}

@(test)
directed_partial :: proc(t: ^testing.T) {
	a := seed_act(.Begin)
	a.applied = false
	r := step(pol.zero_state(), a)
	testing.expect(t, r.effect == .Restore_Redraw && r.state.cause == .Setup)
	r = step(r.state, pol.Act{op = .Close})
	testing.expect(t, r.status == .Closed && r.effect == .Undo_Release)
}

@(test)
directed_conflicting_revision :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = true
	home.rev = 2
	home.seq = 2
	r = step(r.state, home)
	testing.expect(t, r.status == .Retry)
	s2 := seed_act(.Sample)
	s2.seq = 3
	r = step(r.state, s2)
	testing.expect(t, r.status == .Retry) // new seq, still revision 2 with changed tuple
	s3 := seed_act(.Sample)
	s3.seq = 4
	s3.rev = 3
	r = step(r.state, s3)
	testing.expect(t, r.status == .Ready)
}

@(test)
directed_same_scale :: proc(t: ^testing.T) {
	a := seed_act(.Begin)
	a.want = 1
	r := step(pol.zero_state(), a)
	testing.expect(t, r.effect == .Redraw && !r.state.moved)
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = true
	home.rev = 1
	home.seq = 2
	r = step(r.state, home)
	testing.expect(t, r.status == .Ready)
	r = step(r.state, pol.Act{op = .Cancel})
	testing.expect(t, r.state.cause == .Cancel && r.state.phase == .Restoring)
	r = step(r.state, home)
	testing.expect(t, r.status == .Retry) // seq 2 no longer fresh after Ready raised the floor
	home.seq = 3
	r = step(r.state, home)
	testing.expect(t, r.status == .Restored && r.state.cause == .Cancel)
}

@(test)
transition_edges :: proc(t: ^testing.T) {
	// Invalid want leaves state untouched.
	z := pol.zero_state()
	a := seed_act(.Begin)
	a.want = 0
	r := step(z, a)
	testing.expect(t, r.status == .Invalid && r.state == z && r.effect == .None)
	a.want = 3
	r = step(z, a)
	testing.expect(t, r.status == .Invalid && r.state == z)
	// Wrong-phase ops are no-ops.
	r = step(z, seed_act(.Sample))
	testing.expect(t, r.status == .Phase && r.state == z)
	r = step(z, pol.Act{op = .Finish})
	testing.expect(t, r.status == .Phase && r.state == z)
	// Cancel during Restoring is a phase rejection (deadline cannot reset).
	b := step(z, seed_act(.Begin))
	c := step(b.state, pol.Act{op = .Cancel})
	testing.expect(t, c.state.phase == .Restoring)
	c2 := step(c.state, pol.Act{op = .Cancel})
	testing.expect(t, c2.status == .Phase && c2.state == c.state)
	// Fault from Seeking rolls back; fault from Restoring aborts.
	f := step(b.state, pol.Act{op = .Fault})
	testing.expect(t, f.state.cause == .Fault && f.state.phase == .Restoring && f.effect == .Restore_Redraw)
	f2 := step(f.state, pol.Act{op = .Fault})
	testing.expect(t, f2.status == .Restore_Failed && f2.state.phase == .Failed && f2.effect == .Undo_Release)
}

@(test)
fence_refresh :: proc(t: ^testing.T) {
	s := pol.zero_state()
	tuple2 := pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}
	testing.expect(t, pol.refresh_fence(&s, 2, tuple2, 7))
	testing.expect(t, s.last_rev == 2 && s.last_scale == 2 && s.floor_seq == 7)
	// Same revision, same tuple: accepted, seq still rises.
	testing.expect(t, pol.refresh_fence(&s, 2, tuple2, 9))
	testing.expect(t, s.floor_seq == 9)
	// Same revision, conflicting tuple: rejected, unchanged.
	bad_tuple := pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2}
	testing.expect(t, !pol.refresh_fence(&s, 2, bad_tuple, 12))
	testing.expect(t, s.floor_seq == 9 && s.last_scale == 2)
	// Regression rejected.
	testing.expect(t, !pol.refresh_fence(&s, 1, tuple2, 20))
	testing.expect(t, s.floor_seq == 9)
	// Saturation is visible to the caller.
	testing.expect(t, pol.refresh_fence(&s, 3, tuple2, max(u32)))
	testing.expect(t, s.floor_seq == max(u32))
}

@(test)
rect_and_screen_selection :: proc(t: ^testing.T) {
	screens_arr := [2]pol.Screen_Info {
		{id = 1, backing = 2, backing_ok = true, visible = {0, 0, 1920, 1040}, frame = {0, 0, 1920, 1080}},
		{id = 2, backing = 1, backing_ok = true, visible = {-1280.5, 40, 1280, 980}, frame = {-1280, 0, 1280, 1024}},
	}
	screens := screens_arr[:]
	// Negative secondary origin: the integral centered frame fits.
	idx, frame, found := pol.choose_screen(screens, 1, 320, 180)
	testing.expect(t, found && idx == 1)
	testing.expect(t, frame.x == math.floor(frame.x) && frame.y == math.floor(frame.y))
	// Current-screen 2x choice.
	idx2, _, found2 := pol.choose_screen(screens, 2, 320, 180)
	testing.expect(t, found2 && idx2 == 0)
	// Spanning window is contained by no single screen.
	testing.expect(t, pol.containing_screen(screens, pol.Rect{x = -100, y = 100, w = 400, h = 200}) == -1)
	testing.expect(t, pol.containing_screen(screens, pol.Rect{x = 100, y = 100, w = 320, h = 180}) == 0)
	// Mirrored twins: contained by both, choose rejects the overlap.
	mirrored_arr := [2]pol.Screen_Info {
		{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 800, 600}, frame = {0, 0, 800, 600}},
		{id = 2, backing = 1, backing_ok = true, visible = {0, 0, 800, 600}, frame = {0, 0, 800, 600}},
	}
	mirrored := mirrored_arr[:]
	testing.expect(t, pol.containing_screen(mirrored, pol.Rect{x = 10, y = 10, w = 100, h = 100}) == -1)
	_, _, found3 := pol.choose_screen(mirrored, 1, 100, 100)
	testing.expect(t, !found3)
	// Window larger than the visible frame cannot be placed there.
	_, _, found4 := pol.choose_screen(screens, 1, 2000, 180)
	testing.expect(t, !found4)
	// Edge-touching neighbours do not intersect.
	a := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	b := pol.Rect{x = 100, y = 0, w = 100, h = 100}
	testing.expect(t, !pol.rects_intersect(a, b))
	testing.expect(t, pol.rects_intersect(a, pol.Rect{x = 99, y = 0, w = 100, h = 100}))
}

@(test)
gate_and_close_idempotence :: proc(t: ^testing.T) {
	// Nil fixture/window are rejected through public return values.
	rep := begin(nil, nil, 1)
	testing.expect(t, rep.status == .Owner)
	rep = poll(nil, nil)
	testing.expect(t, rep.status == .Owner)
	rep = close(nil, nil)
	testing.expect(t, rep.status == .Closed)
	// Zeroed fixture: close is safe and idempotent with a nil window.
	f: Fixture
	rep = close(&f, nil)
	if main_thread() {
		testing.expect(t, rep.status == .Closed)
		rep = close(&f, nil)
		testing.expect(t, rep.status == .Closed)
	} else {
		testing.expect(t, rep.status == .Thread)
	}
	// Poll with no lease is a phase rejection (or thread on a worker).
	rep = poll(&f, nil)
	testing.expect(t, rep.status == .Owner)
	// Copied fixture identity is rejected.
	other: Fixture
	f2: Fixture
	f2.self = &other
	w: win.Window
	rep = begin(&f2, &w, 1)
	if main_thread() {
		testing.expect(t, rep.status == .Owner)
	} else {
		testing.expect(t, rep.status == .Thread)
	}
	// Invalid scale on a live (zeroed) window handle opens no lease.
	f3: Fixture
	rep = begin(&f3, &w, 3)
	if main_thread() {
		testing.expect(t, rep.status == .Invalid && !rep.active)
	} else {
		testing.expect(t, rep.status == .Thread)
	}
}

// ---- independent numerical oracle ----------------------------------------------
// Re-derived from design.md with division instead of multiplication, so a
// checked-product or wrap bug in production cannot hide behind the same
// formula. Sweeps assert agreement plus non-vacuity counts on both sides.

oracle_axis :: proc(n, pixels, scale: u64) -> bool {
	if scale == 0 || n == 0 || n > 8192 {
		return false
	}
	return pixels % scale == 0 && pixels / scale == n
}

oracle_fresh :: proc(s: pol.Sample) -> bool {
	return s.base_rev > 0 && s.base_rev <= s.rev && (!s.changed || s.base_rev < s.rev) && s.floor_seq < s.seq
}

oracle_ready :: proc(s: pol.Sample) -> bool {
	return (s.target == 1 || s.target == 2) && s.backing == s.target &&
		oracle_axis(s.width, s.px, s.target) && oracle_axis(s.height, s.py, s.target) &&
		oracle_fresh(s) && s.presented && s.coherent
}

oracle_restored :: proc(b: pol.Saved, s: pol.Sample, frame_eq: bool) -> bool {
	return oracle_ready(s) && frame_eq && s.target == b.backing && s.width == b.width && s.height == b.height
}

@(test)
axis_division_oracle_sweep :: proc(t: ^testing.T) {
	ns := [8]u64{0, 1, 2, 3, 320, 8191, 8192, 8193}
	scales := [5]u64{1, 2, 3, 8192, max(u64)}
	pxs := [15]u64{0, 1, 2, 3, 4, 6, 8, 180, 360, 639, 640, 641, 16384, max(u64) - 1, max(u64)}
	mismatch := 0
	accept := 0
	for n in ns {
		for scale in scales {
			for px in pxs {
				want := oracle_axis(n, px, scale)
				if pol.axis(n, px, scale) != want {
					mismatch += 1
				}
				if want {
					accept += 1
				}
			}
		}
	}
	testing.expect(t, mismatch == 0, "axis disagrees with division oracle")
	testing.expect(t, accept > 0, "axis sweep never accepts (vacuous)")
	// Wrapped-product counterexample pinned directly: 2 * max(u64) wraps to
	// max(u64)-1 in u64 arithmetic and must not read as equality.
	testing.expect(t, !pol.axis(2, max(u64) - 1, max(u64)))
	testing.expect(t, pol.axis(1, max(u64), max(u64)))
}

@(test)
ready_counterexample_sweep :: proc(t: ^testing.T) {
	targets := [4]u64{0, 1, 2, 3}
	widths := [5]u64{0, 1, 320, 8192, 8193}
	heights := [2]u64{0, 180}
	bases := [7]u64{7, 7, 7, 0, 8, 1, max(u64)}
	revs := [7]u64{8, 7, 7, 8, 7, 1, max(u64)}
	changeds := [7]bool{true, true, false, true, false, false, true}
	floors := [3]u64{9, 10, 11}
	seqs := [3]u64{10, 10, 9}
	bools := [2]bool{true, false}
	mismatch := 0
	acc_ready, rej_ready, acc_fresh, acc_restored := 0, 0, 0, 0
	for target in targets {
		for backing in targets {
			for width in widths {
				wt := width * target
				pxs := [3]u64{0, wt, wt + 1}
				for height in heights {
					ht := height * target
					pys := [2]u64{ht, ht + 1}
					for px in pxs {
						for py in pys {
							for ci in 0 ..< 7 {
								for si in 0 ..< 3 {
									for pres in bools {
										for coh in bools {
											s := pol.Sample {
												target = target, backing = backing, width = width, height = height,
												px = px, py = py, base_rev = bases[ci], rev = revs[ci], changed = changeds[ci],
												floor_seq = floors[si], seq = seqs[si], presented = pres, coherent = coh,
											}
											if pol.ready(s) != oracle_ready(s) {
												mismatch += 1
											}
											if pol.fresh(s) != oracle_fresh(s) {
												mismatch += 1
											}
											saved := pol.Saved{backing = target, width = width, height = height}
											for fe in bools {
												if pol.restored(saved, s, fe) != oracle_restored(saved, s, fe) {
													mismatch += 1
												}
											}
											saved_bad := pol.Saved{backing = target, width = width + 1, height = height}
											if pol.restored(saved_bad, s, true) != oracle_restored(saved_bad, s, true) {
												mismatch += 1
											}
											if oracle_ready(s) {
												acc_ready += 1
											} else {
												rej_ready += 1
											}
											if oracle_fresh(s) {
												acc_fresh += 1
											}
											if oracle_restored(saved, s, true) {
												acc_restored += 1
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}
	testing.expect(t, mismatch == 0, "ready/fresh/restored disagree with independent oracle")
	testing.expect(t, acc_ready > 0 && rej_ready > 0, "ready sweep must see both verdicts")
	testing.expect(t, acc_fresh > 0, "fresh sweep never accepts")
	testing.expect(t, acc_restored > 0, "restored sweep never accepts")
}

ulp_up :: proc(v: f64) -> f64 {
	return transmute(f64)(transmute(u64)v + 1)
}

ulp_down :: proc(v: f64) -> f64 {
	return transmute(f64)(transmute(u64)v - 1)
}

@(test)
decode_integer_sweeps :: proc(t: ^testing.T) {
	bad := 0
	for i in -2 ..< 9003 {
		v, ok := pol.decode_points(f64(i))
		if ok != (i >= 1 && i <= 8192) {
			bad += 1
		}
		if ok && v != u64(i) {
			bad += 1
		}
		if !ok && v != 0 {
			bad += 1
		}
	}
	for i in -2 ..< 17003 {
		v, ok := pol.decode_pixels_f64(f64(i))
		if ok != (i >= 1 && i <= 16384) {
			bad += 1
		}
		if ok && v != u64(i) {
			bad += 1
		}
		if !ok && v != 0 {
			bad += 1
		}
	}
	for i in 0 ..< 17003 {
		v, ok := pol.decode_pixels_u64(u64(i))
		if ok != (i >= 1 && i <= 16384) {
			bad += 1
		}
		if ok && v != u64(i) {
			bad += 1
		}
		if !ok && v != 0 {
			bad += 1
		}
	}
	for i in -2 ..< 100 {
		v, ok := pol.decode_points(f64(i) + 0.5)
		if ok || v != 0 {
			bad += 1
		}
		_, okp := pol.decode_pixels_f64(f64(i) + 0.5)
		if okp {
			bad += 1
		}
	}
	for i in -2 ..< 6 {
		v, ok := pol.decode_scale(f64(i))
		if ok != (i == 1 || i == 2) {
			bad += 1
		}
		if ok && v != u64(i) {
			bad += 1
		}
		if !ok && v != 0 {
			bad += 1
		}
	}
	testing.expect(t, bad == 0, "integer decode sweep disagrees with the 1..8192 / 1..16384 / {1,2} bounds")
}

@(test)
decode_bitpattern_counterexamples :: proc(t: ^testing.T) {
	negz := transmute(f64)u64(0x8000000000000000)
	posz := f64(0)
	tiny := transmute(f64)u64(1) // smallest positive subnormal
	maxf := transmute(f64)u64(0x7FEFFFFFFFFFFFFF)
	negmax := transmute(f64)u64(0xFFEFFFFFFFFFFFFF)
	// One ulp either side of an integer is fractional / out of range.
	for v in ([?]f64{ulp_up(320), ulp_down(320), ulp_down(1), ulp_up(8192), ulp_up(1)}) {
		_, ok := pol.decode_points(v)
		testing.expect(t, !ok, "ulp neighbours of point bounds rejected")
	}
	_, ok := pol.decode_pixels_f64(ulp_up(16384))
	testing.expect(t, !ok)
	_, ok = pol.decode_pixels_f64(ulp_down(1))
	testing.expect(t, !ok)
	_, ok = pol.decode_scale(ulp_up(1))
	testing.expect(t, !ok)
	_, ok = pol.decode_scale(ulp_down(2))
	testing.expect(t, !ok)
	_, ok = pol.decode_scale(ulp_up(2))
	testing.expect(t, !ok)
	_, ok = pol.decode_scale(tiny)
	testing.expect(t, !ok)
	// Subnormals and signed zero.
	_, ok = pol.decode_points(tiny)
	testing.expect(t, !ok && !pol.decode_coord(negz))
	testing.expect(t, pol.decode_coord(posz) && pol.decode_coord(tiny) && pol.decode_coord(-tiny))
	testing.expect(t, pol.decode_extent(tiny, 1) && !pol.decode_extent(-tiny, 1))
	testing.expect(t, !pol.decode_extent(posz, 10) && !pol.decode_extent(negz, 10))
	testing.expect(t, pol.signed_zero(negz) && !pol.signed_zero(posz) && !pol.signed_zero(tiny) && !pol.signed_zero(f64(-1)))
	// Largest finite values are finite but outside every bounded decoder.
	testing.expect(t, pol.finite_f64(maxf) && pol.finite_f64(negmax) && pol.finite_f64(negz))
	_, ok = pol.decode_points(maxf)
	testing.expect(t, !ok)
	_, ok = pol.decode_pixels_f64(maxf)
	testing.expect(t, !ok)
	testing.expect(t, !pol.decode_coord(maxf) && !pol.decode_coord(negmax))
	testing.expect(t, pol.decode_extent(maxf, maxf) && !pol.decode_extent(maxf, 10))
	// Coordinate bounds are inclusive and fractional values are allowed.
	testing.expect(t, pol.decode_coord(1000000) && pol.decode_coord(f64(-1000000)))
	testing.expect(t, !pol.decode_coord(ulp_up(1000000)))
	neg_below := transmute(f64)(transmute(u64)f64(-1000000) + 1) // magnitude up: just under -1e6
	testing.expect(t, !pol.decode_coord(neg_below))
	testing.expect(t, pol.decode_coord(123.75) && pol.decode_coord(-0.5))
	// Extent bound is inclusive; a NaN bound rejects everything.
	testing.expect(t, pol.decode_extent(10, 10) && !pol.decode_extent(ulp_up(10), 10))
	testing.expect(t, !pol.decode_extent(10, ulp_down(10)) && !pol.decode_extent(1, math.nan_f64()))
	testing.expect(t, !pol.decode_extent(math.nan_f64(), 10) && !pol.decode_extent(5, -1))
	// Successful decodes return the exact value.
	v1, ok1 := pol.decode_points(8192)
	v2, ok2 := pol.decode_pixels_f64(16384)
	testing.expect(t, ok1 && v1 == 8192 && ok2 && v2 == 16384)
}

@(test)
rect_counterexamples :: proc(t: ^testing.T) {
	negz := transmute(f64)u64(0x8000000000000000)
	good := pol.Rect{x = -1280, y = 40, w = 1280, h = 980}
	testing.expect(t, pol.rect_finite(good))
	testing.expect(t, pol.rect_finite(pol.Rect{x = -1000000, y = -1000000, w = 1000000, h = 1000000}))
	// Signed zero in any single component is rejected.
	for comp in 0 ..< 4 {
		r := good
		switch comp {
		case 0: r.x = negz
		case 1: r.y = negz
		case 2: r.w = negz
		case 3: r.h = negz
		}
		testing.expect(t, !pol.rect_finite(r), "rect with -0 component rejected")
	}
	bad := good
	bad.w = 0
	testing.expect(t, !pol.rect_finite(bad))
	bad = good
	bad.h = -1
	testing.expect(t, !pol.rect_finite(bad))
	bad = good
	bad.x = 1000001
	testing.expect(t, !pol.rect_finite(bad))
	bad = good
	bad.w = 1000001
	testing.expect(t, !pol.rect_finite(bad))
	bad = good
	bad.x = math.nan_f64()
	testing.expect(t, !pol.rect_finite(bad))
	bad = good
	bad.y = math.inf_f64(1)
	testing.expect(t, !pol.rect_finite(bad))
	// Equality is plain f64 equality: -0.0 equals 0.0 here even though
	// rect_finite rejects it. choose_screen gates on rect_finite first.
	testing.expect(t, pol.rect_equal(pol.Rect{x = negz, y = 0, w = 1, h = 1}, pol.Rect{x = 0, y = 0, w = 1, h = 1}))
	testing.expect(t, !pol.rect_equal(good, pol.Rect{x = good.x, y = good.y, w = good.w + 1, h = good.h}))
	testing.expect(t, !pol.rect_equal(good, pol.Rect{x = good.x, y = good.y + 1, w = good.w, h = good.h}))
	// Containment includes coincident edges on every side.
	outer := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	testing.expect(t, pol.rect_contains(outer, outer))
	testing.expect(t, pol.rect_contains(outer, pol.Rect{x = 90, y = 90, w = 10, h = 10}))
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = 90, y = 90, w = 11, h = 10}))
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = -1, y = 0, w = 10, h = 10}))
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = 0, y = 0, w = 100, h = 101}))
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = 0, y = 101, w = 10, h = 10}))
	// Centered frames floor to an integral origin, including negative ones.
	cf := pol.centered_frame(pol.Rect{x = -100, y = -50, w = 333, h = 222}, 100, 100)
	testing.expect(t, cf.x == 16 && cf.y == 11 && cf.w == 100 && cf.h == 100)
	cf2 := pol.centered_frame(pol.Rect{x = 0, y = 0, w = 101, h = 51}, 10, 10)
	testing.expect(t, cf2.x == 45 && cf2.y == 20)
	// Intersection needs positive-area overlap.
	testing.expect(t, !pol.rects_intersect(outer, pol.Rect{x = 100, y = 100, w = 10, h = 10}))
	testing.expect(t, !pol.rects_intersect(outer, pol.Rect{x = 200, y = 0, w = 10, h = 10}))
	testing.expect(t, pol.rects_intersect(outer, pol.Rect{x = 50, y = 50, w = 10, h = 10}))
	testing.expect(t, pol.rects_intersect(outer, pol.Rect{x = 99, y = 99, w = 10, h = 10}))
	// Formula consequence pinned: a zero-size rect strictly inside another
	// intersects by the comparison formula; rect_finite excludes such rects
	// on every production path that relies on positive area.
	testing.expect(t, pol.rects_intersect(pol.Rect{x = 0, y = 0, w = 0, h = 0}, pol.Rect{x = -1, y = -1, w = 2, h = 2}))
}

@(test)
screen_selection_counterexamples :: proc(t: ^testing.T) {
	// Empty and nil enumerations find nothing.
	idx0, _, found0 := pol.choose_screen(nil, 1, 320, 180)
	testing.expect(t, !found0 && idx0 == -1)
	empty_arr: [0]pol.Screen_Info
	_, _, found_e := pol.choose_screen(empty_arr[:], 1, 10, 10)
	testing.expect(t, !found_e)
	testing.expect(t, pol.containing_screen(nil, pol.Rect{x = 0, y = 0, w = 10, h = 10}) == -1)
	// Skipped in order: backing not ok, then a valid candidate, then NaN visible.
	skipped := pol.Screen_Info{id = 2, backing = 1, backing_ok = false, visible = {1920, 0, 800, 600}, frame = {1920, 0, 800, 600}}
	valid := pol.Screen_Info{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1920, 1080}, frame = {0, 0, 1920, 1080}}
	nan_vis := pol.Screen_Info{id = 3, backing = 1, backing_ok = true, visible = {math.nan_f64(), 0, 800, 600}, frame = {3000, 0, 800, 600}}
	arr := [3]pol.Screen_Info{skipped, valid, nan_vis}
	idx, _, found := pol.choose_screen(arr[:], 1, 320, 180)
	testing.expect(t, found && idx == 1)
	// Exact visible fit is contained; one point wider is not.
	exact := pol.Screen_Info{id = 1, backing = 2, backing_ok = true, visible = {0, 0, 320, 180}, frame = {0, 0, 320, 180}}
	exact_arr := [1]pol.Screen_Info{exact}
	_, _, found_x := pol.choose_screen(exact_arr[:], 2, 320, 180)
	testing.expect(t, found_x)
	_, _, found_w := pol.choose_screen(exact_arr[:], 2, 321, 180)
	testing.expect(t, !found_w)
	// A candidate whose centered frame intersects any other screen frame is
	// skipped (even a backing-invalid blocker's frame), and the next clean
	// candidate wins.
	cand1 := pol.Screen_Info{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1000, 1000}, frame = {0, 0, 1000, 1000}}
	blocker := pol.Screen_Info{id = 9, backing = 2, backing_ok = false, visible = {400, 400, 400, 400}, frame = {400, 400, 400, 400}}
	cand2 := pol.Screen_Info{id = 2, backing = 1, backing_ok = true, visible = {2000, 0, 1000, 1000}, frame = {2000, 0, 1000, 1000}}
	arr2 := [3]pol.Screen_Info{cand1, blocker, cand2}
	idx2, frame2, found2 := pol.choose_screen(arr2[:], 1, 200, 200)
	testing.expect(t, found2 && idx2 == 2 && frame2.x == 2400 && frame2.y == 400)
	// Mutual conflict: each candidate's centered frame hits the other screen.
	mut1 := pol.Screen_Info{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1000, 1000}, frame = {0, 0, 1000, 1000}}
	mut2 := pol.Screen_Info{id = 2, backing = 1, backing_ok = true, visible = {500, 0, 1000, 1000}, frame = {500, 0, 1000, 1000}}
	arr3 := [2]pol.Screen_Info{mut1, mut2}
	_, _, found3 := pol.choose_screen(arr3[:], 1, 200, 200)
	testing.expect(t, !found3)
	// Containment: exact frame, unique owner in an overlap, spanning, none.
	a := pol.Screen_Info{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1000, 1000}, frame = {0, 0, 1000, 1000}}
	b := pol.Screen_Info{id = 2, backing = 1, backing_ok = true, visible = {500, 0, 1000, 1000}, frame = {500, 0, 1000, 1000}}
	arr4 := [2]pol.Screen_Info{a, b}
	testing.expect(t, pol.containing_screen(arr4[:], a.frame) == 0) // exact frame: only a contains it (b starts at x=500)
	testing.expect(t, pol.containing_screen(arr4[:], pol.Rect{x = 100, y = 100, w = 100, h = 100}) == 0)
	testing.expect(t, pol.containing_screen(arr4[:], pol.Rect{x = 1200, y = 100, w = 100, h = 100}) == 1)
	testing.expect(t, pol.containing_screen(arr4[:], pol.Rect{x = 400, y = 100, w = 800, h = 100}) == -1)
	testing.expect(t, pol.containing_screen(arr4[:], pol.Rect{x = -50, y = 100, w = 100, h = 100}) == -1)
	// A screen with a non-finite frame is ignored, not a container.
	nan_frame := pol.Screen_Info{id = 3, backing = 1, backing_ok = true, visible = {0, 0, 1000, 1000}, frame = {math.nan_f64(), 0, 1000, 1000}}
	arr5 := [2]pol.Screen_Info{nan_frame, a}
	testing.expect(t, pol.containing_screen(arr5[:], pol.Rect{x = 100, y = 100, w = 100, h = 100}) == 1)
}

@(test)
fence_counterexamples :: proc(t: ^testing.T) {
	tuple_home := pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2}
	tuple2 := pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}
	testing.expect(t, !pol.refresh_fence(nil, 1, tuple_home, 1))
	s := pol.zero_state()
	before := s
	// Regression and equal-revision conflict leave the whole state unchanged.
	testing.expect(t, !pol.refresh_fence(&s, 0, tuple2, 20) && s == before)
	testing.expect(t, !pol.refresh_fence(&s, 1, tuple2, 20) && s == before)
	// Equal revision with the recorded tuple only raises the sequence floor.
	testing.expect(t, pol.refresh_fence(&s, 1, tuple_home, 20))
	testing.expect(t, s.floor_seq == 20 && s.last_rev == 1 && s.last_tuple == tuple_home && s.last_scale == 1)
	// Advance installs the new tuple even when the sequence does not rise.
	testing.expect(t, pol.refresh_fence(&s, 5, tuple2, 3))
	testing.expect(t, s.floor_seq == 20 && s.last_rev == 5 && s.last_tuple == tuple2 && s.last_scale == 2 && s.tuple_valid)
	testing.expect(t, pol.refresh_fence(&s, 5, tuple2, 20) && s.floor_seq == 20)
	// Invalid recorded tuple: equal-revision updates are accepted without
	// installing a tuple; the first strict advance installs it.
	m: pol.State
	m.floor_seq = 4
	testing.expect(t, pol.refresh_fence(&m, 0, tuple2, 9))
	testing.expect(t, m.floor_seq == 9 && m.last_rev == 0 && !m.tuple_valid && m.last_tuple == pol.Tuple{})
	other := pol.Tuple{backing = 2, width = 9, height = 9, px = 18, py = 18}
	testing.expect(t, pol.refresh_fence(&m, 0, other, 12))
	testing.expect(t, m.floor_seq == 12 && m.last_tuple == pol.Tuple{} && !m.tuple_valid)
	testing.expect(t, pol.refresh_fence(&m, 2, other, 1))
	testing.expect(t, m.floor_seq == 12 && m.last_rev == 2 && m.tuple_valid && m.last_tuple == other && m.last_scale == 2)
	// A backing value outside {1,2} is recorded verbatim on advance; the
	// transition layer, not the fence, is what rejects such samples.
	tuple3 := pol.Tuple{backing = 3, width = 3, height = 2, px = 9, py = 6}
	testing.expect(t, pol.refresh_fence(&m, 3, tuple3, 13) && m.last_scale == 3)
}

fx_home :: proc(rev: u64, seq: u32, original: bool) -> pol.Act {
	return pol.Act {
		op = .Sample, want = 2, available = true, applied = true,
		backing = 1, px = 3, py = 2, rev = rev, seq = seq,
		shown = true, coherent = true, original = original,
	}
}

@(test)
transition_begin_precedence :: proc(t: ^testing.T) {
	z := pol.zero_state()
	// Invalid want wins over unavailable and not-applied, state untouched.
	for want in ([?]i64{-1, 0, 3, 99}) {
		a := seed_act(.Begin)
		a.want = want
		a.available = false
		a.applied = false
		r := step(z, a)
		testing.expect(t, r.status == .Invalid && r.state == z && r.effect == .None)
	}
	// Unavailable wins over not-applied when a move would be required.
	a := seed_act(.Begin)
	a.available = false
	a.applied = false
	r := step(z, a)
	testing.expect(t, r.state.cause == .Unavailable && r.state.phase == .Restoring && r.effect == .Redraw)
	// Same-scale requests never move, so unavailable is irrelevant...
	a = seed_act(.Begin)
	a.want = 1
	a.available = false
	r = step(z, a)
	testing.expect(t, r.status == .Pending && r.effect == .Redraw && !r.state.moved && !r.state.changed)
	// ...but a failed same-scale setup still rolls back with cause Setup.
	a.applied = false
	r = step(z, a)
	testing.expect(t, r.state.cause == .Setup && r.state.phase == .Restoring && r.effect == .Redraw && !r.state.moved)
	// Moved partial setup records rollback responsibility.
	a = seed_act(.Begin)
	a.applied = false
	r = step(z, a)
	testing.expect(t, r.state.cause == .Setup && r.effect == .Restore_Redraw && r.state.moved)
	// Rollback from a non-trivial Idle state fences at its high-water marks:
	// base_rev jumps to last_rev and changed reflects the recorded scale.
	idle := z
	idle.last_rev = 5
	idle.last_scale = 2
	idle.floor_seq = 7
	idle.last_tuple = pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}
	a = seed_act(.Begin)
	a.available = false
	r = step(idle, a)
	testing.expect(t, r.state.phase == .Restoring && r.state.cause == .Unavailable)
	testing.expect(t, r.state.base_rev == 5 && r.state.target == 1 && r.state.changed && r.state.floor_seq == 7 && r.state.left == 3)
}

@(test)
transition_exhaustion_and_close :: proc(t: ^testing.T) {
	// Exactly three resolved invalid samples exhaust a leg; a valid sample
	// on the last attempt still succeeds (left == 1 boundary).
	r := step(pol.zero_state(), seed_act(.Begin))
	stale := seed_act(.Sample)
	stale.seq = 1 // floor_seq is 1 after Begin on the zero state
	r = step(r.state, stale)
	testing.expect(t, r.status == .Retry && r.state.left == 2 && r.state.phase == .Seeking)
	r = step(r.state, stale)
	testing.expect(t, r.status == .Retry && r.state.left == 1)
	r = step(r.state, seed_act(.Sample))
	testing.expect(t, r.status == .Ready && r.state.phase == .Held && r.state.left == 0)
	// Held rejections: Sample/Begin/Init are phase no-ops; Finish rolls back.
	for op in ([?]pol.Op{.Sample, .Begin, .Init, .New}) {
		r2 := step(r.state, seed_act(op))
		testing.expect(t, r2.status == .Phase && r2.state == r.state, "Held rejects non-terminal ops unchanged")
	}
	// Restore leg: two invalid home samples leave one attempt, then valid wins.
	r = step(r.state, pol.Act{op = .Finish})
	for _ in 0 ..< 2 {
		r = step(r.state, fx_home(3, 3, false))
		testing.expect(t, r.status == .Retry && r.state.phase == .Restoring)
	}
	r = step(r.state, fx_home(3, 4, true))
	testing.expect(t, r.status == .Restored && r.state.phase == .Verified && r.state.cause == .Complete && r.effect == .Release)
	// Terminal exhaustion: every op except New is a phase no-op at Verified.
	verified := r.state
	for op in ([?]pol.Op{.Init, .Begin, .Sample, .Cancel, .Close, .Finish, .Fault, .Timeout}) {
		r2 := step(verified, pol.Act{op = op})
		testing.expect(t, r2.status == .Phase && r2.state == verified, "terminal Verified rejects unchanged")
	}
	r2 := step(verified, pol.Act{op = .New})
	testing.expect(t, r2.status == .Idle && r2.state == pol.zero_state() && r2.effect == .None)
	// Close from each live phase: moved legs undo, unmoved legs just release.
	begin2 := step(pol.zero_state(), seed_act(.Begin))
	c := step(begin2.state, pol.Act{op = .Close})
	testing.expect(t, c.status == .Closed && c.effect == .Undo_Release && c.state.phase == .Failed)
	a1 := seed_act(.Begin)
	a1.want = 1
	begin1 := step(pol.zero_state(), a1)
	c1 := step(begin1.state, pol.Act{op = .Close})
	testing.expect(t, c1.status == .Closed && c1.effect == .Release && c1.state.phase == .Failed)
	held := step(begin2.state, seed_act(.Sample))
	ch := step(held.state, pol.Act{op = .Close})
	testing.expect(t, ch.status == .Closed && ch.effect == .Undo_Release)
	restoring := step(held.state, pol.Act{op = .Finish})
	cr := step(restoring.state, pol.Act{op = .Close})
	testing.expect(t, cr.status == .Closed && cr.effect == .Undo_Release && cr.state.phase == .Failed)
	// Failed is terminal too: Close does not re-close, New resets.
	for op in ([?]pol.Op{.Begin, .Sample, .Close, .Fault}) {
		r3 := step(cr.state, pol.Act{op = op})
		testing.expect(t, r3.status == .Phase && r3.state == cr.state, "terminal Failed rejects unchanged")
	}
	r3 := step(cr.state, pol.Act{op = .New})
	testing.expect(t, r3.state == pol.zero_state())
	// Fault/Timeout/Cancel from Held roll back (not abort) with their cause.
	held_ops := [3]pol.Op{.Fault, .Timeout, .Cancel}
	held_causes := [3]pol.Cause{.Fault, .Timeout, .Cancel}
	for hi in 0 ..< 3 {
		rf := step(held.state, pol.Act{op = held_ops[hi]})
		testing.expect(t, rf.state.phase == .Restoring && rf.state.cause == held_causes[hi] && rf.effect == .Restore_Redraw)
	}
	// Finish is Held-only; from Seeking it is a phase no-op.
	rf := step(begin2.state, pol.Act{op = .Finish})
	testing.expect(t, rf.status == .Phase && rf.state == begin2.state)
	rf = step(restoring.state, pol.Act{op = .Finish})
	testing.expect(t, rf.status == .Phase && rf.state == restoring.state)
}

@(test)
transition_observe_high_water :: proc(t: ^testing.T) {
	// A rejected sample still raises the fences it legitimately observed,
	// including when its tuple cannot be recorded (negative backing).
	r := step(pol.zero_state(), seed_act(.Begin))
	neg := seed_act(.Sample)
	neg.backing = -1
	neg.px = -6
	neg.rev = 5
	neg.seq = 5
	r = step(r.state, neg)
	testing.expect(t, r.status == .Retry && r.state.left == 2)
	testing.expect(t, r.state.last_rev == 5 && r.state.last_scale == -1 && !r.state.tuple_valid)
	testing.expect(t, r.state.last_tuple.backing == 0 && r.state.last_tuple.px == 0 && r.state.last_tuple.py == 4)
	testing.expect(t, r.state.floor_seq == 5)
	// At the same revision the target backing now conflicts with the
	// recorded last_scale (-1), so a correct tuple at rev 5 still fails...
	same_rev := seed_act(.Sample)
	same_rev.rev = 5
	same_rev.seq = 6
	r = step(r.state, same_rev)
	testing.expect(t, r.status == .Retry && r.state.left == 1)
	// ...and only a strictly newer revision can succeed.
	same_rev.rev = 6
	same_rev.seq = 7
	r = step(r.state, same_rev)
	testing.expect(t, r.status == .Ready && r.state.last_scale == 2 && r.state.tuple_valid)
	// shown/coherent each consume an attempt when false.
	r = step(pol.zero_state(), seed_act(.Begin))
	bad := seed_act(.Sample)
	bad.shown = false
	r = step(r.state, bad)
	testing.expect(t, r.status == .Retry && r.state.left == 2)
	bad = seed_act(.Sample)
	bad.coherent = false
	bad.seq = 3
	r = step(r.state, bad)
	testing.expect(t, r.status == .Retry && r.state.left == 1)
	// Each pixel axis independently gates validity (no epsilon).
	for axis_i in 0 ..< 2 {
		rb := step(pol.zero_state(), seed_act(.Begin))
		off := seed_act(.Sample)
		if axis_i == 0 {
			off.px = 5
		} else {
			off.py = 5
		}
		rb = step(rb.state, off)
		testing.expect(t, rb.status == .Retry)
	}
	// original=true outside Restoring is ignored: a Seeking sample with the
	// flag set (and the original tuple) still needs backing == target.
	r = step(pol.zero_state(), seed_act(.Begin))
	orig_flag := fx_home(2, 2, true)
	r = step(r.state, orig_flag)
	testing.expect(t, r.status == .Retry)
	// Sequence boundary: seq == floor_seq is stale, floor_seq+1 is fresh.
	r = step(pol.zero_state(), seed_act(.Begin))
	eq := seed_act(.Sample)
	eq.seq = 1
	r = step(r.state, eq)
	testing.expect(t, r.status == .Retry && r.state.floor_seq == 1)
	eq.seq = 2
	r = step(r.state, eq)
	testing.expect(t, r.status == .Ready)
}

// ---- replay: name round-trips and a deterministic invariant sweep -------------

@(test)
name_round_trips :: proc(t: ^testing.T) {
	phases := [6]pol.Phase{.Idle, .Seeking, .Held, .Restoring, .Verified, .Failed}
	for i in 0 ..< 6 {
		ni := pol.phase_name(phases[i])
		testing.expect(t, ni != "?" && ni != "")
		for j in i + 1 ..< 6 {
			testing.expect(t, pol.phase_name(phases[j]) != ni, "phase names are distinct")
		}
	}
	statuses := [10]pol.Status{.Idle, .Invalid, .Pending, .Restoring, .Retry, .Ready, .Restored, .Phase, .Closed, .Restore_Failed}
	for s in statuses {
		back, ok := pol.parse_status(pol.status_name(s))
		testing.expect(t, ok && back == s, "status name round-trips")
	}
	causes := [9]pol.Cause{.None, .Unavailable, .Setup, .Cancel, .Complete, .Timeout, .Fault, .Close, .Restore_Failed}
	for c in causes {
		back, ok := pol.parse_cause(pol.cause_name(c))
		testing.expect(t, ok && back == c, "cause name round-trips")
	}
	ops := [9]pol.Op{.Init, .Begin, .Sample, .Cancel, .Close, .Finish, .Fault, .Timeout, .New}
	for o in ops {
		back, ok := pol.parse_op(pol.op_name(o))
		testing.expect(t, ok && back == o, "op name round-trips")
	}
	// Parsers are exact and case-sensitive: whitespace or case drift fails.
	for bad_str in ([?]string{"", "Ready", "ready ", " ready", "unknown", "0", "RESTORED"}) {
		_, ok := pol.parse_status(bad_str)
		testing.expect(t, !ok, "status parser rejects inexact names")
	}
	_, ok := pol.parse_op("Begin")
	testing.expect(t, !ok)
	_, ok = pol.parse_op("sample ")
	testing.expect(t, !ok)
	_, ok = pol.parse_cause("None")
	testing.expect(t, !ok)
	_, ok = pol.parse_cause("closed ")
	testing.expect(t, !ok)
}

Fx_Lcg :: struct {
	s: u64,
}

fx_lcg_next :: proc(r: ^Fx_Lcg) -> u64 {
	r.s = r.s * 6364136223846793005 + 1442695040888963407
	return r.s >> 11
}

fx_random_act :: proc(rng: ^Fx_Lcg, st: pol.State) -> pol.Act {
	a: pol.Act
	a.want = 2
	a.available = true
	a.applied = true
	switch fx_lcg_next(rng) % 12 {
	case 0:
		a.op = .Begin
		a.want = 1 + i64(fx_lcg_next(rng) % 3)
		a.available = fx_lcg_next(rng) % 4 != 0
		a.applied = fx_lcg_next(rng) % 4 != 0
	case 1, 2, 3, 4:
		a.op = .Sample
		tgt := st.target
		if tgt < 1 || tgt > 2 {
			tgt = 1
		}
		a.backing = tgt
		if fx_lcg_next(rng) % 5 == 0 {
			a.backing = i64(fx_lcg_next(rng) % 4)
		}
		a.px = st.width * tgt
		a.py = st.height * tgt
		if fx_lcg_next(rng) % 5 == 0 {
			a.px += 1
		}
		a.rev = st.last_rev + fx_lcg_next(rng) % 2
		if a.rev == 0 {
			a.rev = 1
		}
		a.seq = st.floor_seq + 1 + u32(fx_lcg_next(rng) % 2)
		a.shown = fx_lcg_next(rng) % 6 != 0
		a.coherent = fx_lcg_next(rng) % 6 != 0
		a.original = st.phase == .Restoring && a.backing == st.orig_scale
	case 5:
		a.op = .Cancel
	case 6:
		a.op = .Finish
	case 7:
		a.op = .Fault
	case 8:
		a.op = .Timeout
	case 9:
		a.op = .Close
	case 10:
		a.op = .New
	case 11:
		a.op = .Init
	}
	return a
}

@(test)
replay_invariant_sweep :: proc(t: ^testing.T) {
	// Structured prelude fixes Ready/Restored coverage independent of the
	// pseudo-random path that follows.
	st := pol.zero_state()
	r := step(st, seed_act(.Begin))
	st = r.state
	r = step(st, seed_act(.Sample))
	testing.expect(t, r.status == .Ready && st.phase == .Seeking)
	st = r.state
	r = step(st, pol.Act{op = .Finish})
	st = r.state
	r = step(st, fx_home(3, 3, true))
	testing.expect(t, r.status == .Restored && r.state.phase == .Verified)
	st = r.state
	rng := Fx_Lcg{s = 0x243F6A8885A308D3}
	prev_floor := st.floor_seq
	prev_rev := st.last_rev
	bad := 0
	steps := 0
	for _ in 0 ..< 20000 {
		steps += 1
		a := fx_random_act(&rng, st)
		before := st
		res := pol.transition(st, a)
		again := pol.transition(before, a)
		if again != res {
			bad += 1 // transition is a pure, deterministic function
		}
		if res.status == .Invalid || res.status == .Phase {
			if res.state != before {
				bad += 1
			}
		}
		if res.status == .Ready && res.state.phase != .Held {
			bad += 1
		}
		if res.status == .Restored && res.state.phase != .Verified {
			bad += 1
		}
		if (res.status == .Restore_Failed || res.status == .Closed) && res.state.phase != .Failed {
			bad += 1
		}
		if res.effect == .Release || res.effect == .Undo_Release {
			if res.state.phase != .Verified && res.state.phase != .Failed {
				bad += 1
			}
		}
		if res.state.phase == .Seeking || res.state.phase == .Restoring {
			if res.state.left < 1 || res.state.left > 3 {
				bad += 1
			}
		}
		if res.state.phase == .Held || res.state.phase == .Verified || res.state.phase == .Failed || res.state.phase == .Idle {
			if res.state.left != 0 {
				bad += 1
			}
		}
		if res.state.last_rev < res.state.base_rev {
			bad += 1
		}
		if a.op == .New && res.status == .Idle {
			// Fresh owner: fences restart from the zero state by design.
			if res.state != pol.zero_state() {
				bad += 1
			}
		} else {
			if res.state.floor_seq < prev_floor || res.state.last_rev < prev_rev {
				bad += 1 // fences never weaken outside a New reset
			}
		}
		prev_floor = res.state.floor_seq
		prev_rev = res.state.last_rev
		st = res.state
	}
	testing.expect(t, steps == 20000 && bad == 0, "transition invariant sweep found a violation")
}

@(test)
report_mapping :: proc(t: ^testing.T) {
	f: Fixture
	f.requested = 2
	f.generation = 7
	obs := Obs {
		screen_id = 3, screen_ok = true, backing = 2, backing_ok = true,
		width = 320, height = 180, points_ok = true, pixel_w = 640, pixel_h = 360, pixels_ok = true,
		revision = 8, revision_ok = true, seq = 10, seq_ok = true, presented = 1.5, presented_ok = true,
	}
	f.begin_diag = 500
	f.sample_diag = 1024
	rep := build_report(&f, .Ready, obs)
	testing.expect(t, rep.begin_diag == 500 && rep.sample_diag == 1024)
	testing.expect(t, rep.requested_scale == 2 && rep.generation == 7 && rep.screen_id == 3 && rep.screen_valid)
	testing.expect(t, rep.backing == 2 && rep.backing_valid && rep.points_valid && rep.pixels_valid && rep.revision_valid && rep.sequence_valid && rep.presented_valid)
	testing.expect(t, rep.pixel_w == 640 && rep.pixel_h == 360 && rep.revision == 8 && rep.sequence == 10 && rep.presented_time == 1.5)
	testing.expect(t, rep.cleanup == .None && !rep.verified && !rep.captured_valid)
	f.ready_valid = true
	testing.expect(t, build_report(&f, .Ready, obs).captured_valid)
	testing.expect(t, !build_report(&f, .Pending, obs).captured_valid) // Ready-only capture
	rep = build_report(&f, .Restoring, obs)
	testing.expect(t, rep.cleanup == .Pending && !rep.verified)
	rep = build_report(&f, .Restored, obs)
	testing.expect(t, rep.cleanup == .Restored && rep.verified)
	rep = build_report(&f, .Restore_Failed, obs)
	testing.expect(t, rep.cleanup == .Restore_Failed && !rep.verified)
	rep = build_report(&f, .Closed, obs)
	testing.expect(t, rep.cleanup == .Closed_Unverified && !rep.verified)
	// Every policy status maps to exactly one public status.
	testing.expect(t, map_status(.Idle) == .None && map_status(.Invalid) == .Invalid && map_status(.Pending) == .Pending)
	testing.expect(t, map_status(.Restoring) == .Restoring && map_status(.Retry) == .Retry && map_status(.Ready) == .Ready)
	testing.expect(t, map_status(.Restored) == .Restored && map_status(.Phase) == .Phase && map_status(.Closed) == .Closed)
	testing.expect(t, map_status(.Restore_Failed) == .Restore_Failed)
	// reject(): nil fixture yields a bare status; live fixture keeps identity.
	rn := reject(nil, .Busy)
	testing.expect(t, rn.status == .Busy && rn.generation == 0 && !rn.active)
	f.last_report = Report{status = .Ready, generation = 99}
	rr := reject(&f, .Phase)
	testing.expect(t, rr.status == .Phase && rr.generation == 7 && rr.active == f.active)
}

@(test)
ownership_gates :: proc(t: ^testing.T) {
	w: win.Window
	w2: win.Window
	fr: win.Frame
	mt := main_thread()
	// nil fixture/window are Owner through every mutating entry point.
	testing.expect(t, begin(nil, &w, 1).status == .Owner)
	testing.expect(t, poll(nil, &w).status == .Owner)
	testing.expect(t, finish(nil, &w).status == .Owner)
	testing.expect(t, cancel(nil, &w).status == .Owner)
	testing.expect(t, observe_draw(nil, &w, fr).status == .Owner)
	testing.expect(t, close(nil, &w).status == .Closed)
	zero: Fixture
	testing.expect(t, begin(&zero, nil, 1).status == .Owner)
	testing.expect(t, poll(&zero, nil).status == .Owner)
	// Copied-fixture identity (self pointing elsewhere) is Owner everywhere.
	other: Fixture
	copied: Fixture
	copied.self = &other
	want_copy := Status.Thread if !mt else Status.Owner
	testing.expect(t, begin(&copied, &w, 1).status == want_copy)
	testing.expect(t, poll(&copied, &w).status == want_copy)
	testing.expect(t, finish(&copied, &w).status == want_copy)
	testing.expect(t, cancel(&copied, &w).status == want_copy)
	testing.expect(t, observe_draw(&copied, &w, fr).status == want_copy)
	testing.expect(t, close(&copied, &w).status == want_copy)
	testing.expect(t, !install_tick(&copied, &w, nil, nil))
	// Busy (reentrant) calls are Busy on the main thread, Thread off it.
	busy_f: Fixture
	busy_f.busy = true
	want_busy := Status.Thread if !mt else Status.Busy
	testing.expect(t, begin(&busy_f, &w, 1).status == want_busy)
	testing.expect(t, poll(&busy_f, &w).status == want_busy)
	testing.expect(t, finish(&busy_f, &w).status == want_busy)
	testing.expect(t, cancel(&busy_f, &w).status == want_busy)
	testing.expect(t, observe_draw(&busy_f, &w, fr).status == want_busy)
	testing.expect(t, close(&busy_f, &w).status == want_busy)
	testing.expect(t, !install_tick(&busy_f, &w, nil, nil))
	// Inactive but well-formed fixture: Phase, and no lease is opened.
	idle_f: Fixture
	want_phase := Status.Thread if !mt else Status.Phase
	testing.expect(t, poll(&idle_f, &w).status == want_phase)
	testing.expect(t, finish(&idle_f, &w).status == want_phase)
	testing.expect(t, cancel(&idle_f, &w).status == want_phase)
	testing.expect(t, observe_draw(&idle_f, &w, fr).status == want_phase)
	// gate() directly: zeroed fixture + live handle passes on main thread.
	if mt {
		_, gok := gate(&idle_f, &w)
		testing.expect(t, gok)
		_, gok2 := gate(nil, &w)
		testing.expect(t, !gok2)
		_, gok3 := gate(&busy_f, &w)
		testing.expect(t, !gok3)
	}
	// Active lease bound to w: a different window is Owner and the lease,
	// including a rejected close, is left completely untouched.
	active_f: Fixture
	active_f.self = &active_f
	active_f.active = true
	active_f.token = rawptr(&w)
	active_f.generation = 3
	want_owner := Status.Thread if !mt else Status.Owner
	testing.expect(t, poll(&active_f, &w2).status == want_owner)
	testing.expect(t, finish(&active_f, &w2).status == want_owner)
	testing.expect(t, cancel(&active_f, &w2).status == want_owner)
	testing.expect(t, observe_draw(&active_f, &w2, fr).status == want_owner)
	testing.expect(t, begin(&active_f, &w2, 1).status == want_owner)
	testing.expect(t, close(&active_f, &w2).status == want_owner)
	testing.expect(t, active_f.active && !active_f.terminal && active_f.token == rawptr(&w))
	// Correct window while active: begin is a Phase rejection (one lease).
	if mt {
		testing.expect(t, begin(&active_f, &w, 1).status == .Phase)
	}
	// Generation exhaustion is a checked Invalid: no wrap, no lease.
	gen_f: Fixture
	gen_f.generation = max(u64)
	rep := begin(&gen_f, &w, 2)
	if mt {
		testing.expect(t, rep.status == .Invalid && !rep.active && gen_f.generation == max(u64))
	} else {
		testing.expect(t, rep.status == .Thread)
	}
	testing.expect(t, !gen_f.active)
}

@(test)
ownership_terminal_and_reset :: proc(t: ^testing.T) {
	w: win.Window
	fr: win.Frame
	mt := main_thread()
	if !mt {
		// Terminal fast paths are main-thread-gated like everything else;
		// on a worker the gate rejects first.
		f: Fixture
		f.terminal = true
		f.last_report = Report{status = .Closed}
		testing.expect(t, poll(&f, &w).status == .Thread)
		return
	}
	// Terminal fixture: poll/finish/cancel/observe_draw/close all return
	// the stored terminal report by value without touching the window.
	f: Fixture
	f.self = &f
	f.terminal = true
	f.last_report = Report{status = .Closed, cleanup = .Closed_Unverified, generation = 9}
	for rep in ([?]Report{poll(&f, &w), finish(&f, &w), cancel(&f, &w), observe_draw(&f, &w, fr), close(&f, &w)}) {
		testing.expect(t, rep.status == .Closed && rep.generation == 9, "terminal report is replayed verbatim")
	}
	testing.expect(t, f.last_report.generation == 9)
	// terminalize() drops identities and remembers the final report.
	tf: Fixture
	tf.self = &tf
	tf.active = true
	tf.token = rawptr(&w)
	tf.window_ptr = &w
	tf.ready_valid = true
	tf.draw_invalidated = true
	final := terminalize(&tf, Report{status = .Restored, generation = 4})
	testing.expect(t, !final.active && tf.terminal && !tf.active && tf.token == nil && tf.window_ptr == nil)
	testing.expect(t, !tf.ready_valid && !tf.draw_invalidated && tf.candidate == nil)
	testing.expect(t, tf.last_report.status == final.status && tf.last_report.generation == final.generation)
	// reset_txn clears the transaction but preserves generation and self.
	rf: Fixture
	rf.self = &rf
	rf.generation = 42
	rf.active = true
	rf.token = rawptr(&w)
	rf.requested = 2
	rf.source = .Display
	reset_txn(&rf)
	testing.expect(t, rf.generation == 42 && rf.self == &rf)
	testing.expect(t, !rf.active && rf.token == nil && rf.window_ptr == nil && rf.requested == 0 && rf.source == .None)
	testing.expect(t, rf.candidate == nil && rf.key_string == nil)
	// Release helpers are idempotent no-ops on a zeroed fixture.
	zf: Fixture
	release_candidate(&zf)
	release_candidate(&zf)
	release_key(&zf)
	stop_tick(&zf)
	stop_tick(&zf)
	testing.expect(t, zf.candidate == nil && zf.key_string == nil && zf.timer == nil && zf.timer_block == nil)
	// install_tick refuses nil arguments on any thread.
	testing.expect(t, !install_tick(nil, &w, nil, nil))
	testing.expect(t, !install_tick(&zf, nil, nil, nil))
	// screen_by_id: hit, miss, and empty enumeration.
	screens := [2]pol.Screen_Info {
		{id = 11, backing = 2, backing_ok = true},
		{id = 22, backing = 1, backing_ok = true},
	}
	hit, hit_ok := screen_by_id(screens[:], 22)
	testing.expect(t, hit_ok && hit.backing == 1)
	_, miss_ok := screen_by_id(screens[:], 33)
	testing.expect(t, !miss_ok)
	_, empty_ok := screen_by_id(nil, 11)
	testing.expect(t, !empty_ok)
}

// ---- allocation failure ---------------------------------------------------------
// Counting allocator in the shape of window/retained_test.odin. With fail
// set it refuses every allocation, so any production path that allocated
// would either fail or show up in the attempt counter.

Fx_Count_Alloc :: struct {
	backing:  mem.Allocator,
	attempts: int,
	allocs:   int,
	fail:     bool,
}

fx_count_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old_memory: rawptr, old_size: int, loc: rt.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	a := (^Fx_Count_Alloc)(data)
	is_alloc := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if is_alloc {
		a.attempts += 1
	}
	if a.fail && is_alloc {
		return nil, .Out_Of_Memory
	}
	p, err := a.backing.procedure(a.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if is_alloc && p != nil {
		a.allocs += 1
	}
	return p, err
}

@(test)
allocation_failure_paths :: proc(t: ^testing.T) {
	mt := main_thread()
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	// Non-vacuity probe: the failing allocator really refuses.
	probe_ptr, probe_err := mem.alloc(32, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	attempts_after_probe := cnt.attempts
	// Production paths under total allocation failure. Outcomes are stored
	// now and asserted after the allocator is restored, so the test
	// framework itself never allocates through the failing allocator.
	good := good_sample()
	rdy := pol.ready(good)
	frs := pol.fresh(good)
	res := pol.transition(pol.zero_state(), seed_act(.Begin))
	fence_st := pol.zero_state()
	fence_ok := pol.refresh_fence(&fence_st, 2, pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}, 7)
	_, dec_ok := pol.decode_points(320)
	_, _, scr_ok := pol.choose_screen(nil, 1, 320, 180)
	rep_nil := begin(nil, nil, 1)
	rep_close := close(nil, nil)
	af: Fixture
	aw: win.Window
	rep_inv := begin(&af, &aw, 3)
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_after_probe == 1, "failing allocator probe must be refused")
	testing.expect(t, rdy && frs && res.status == .Pending && fence_ok && dec_ok && !scr_ok)
	testing.expect(t, rep_nil.status == .Owner && rep_close.status == .Closed)
	if mt {
		testing.expect(t, rep_inv.status == .Invalid && !rep_inv.active)
	} else {
		testing.expect(t, rep_inv.status == .Thread)
	}
	// Only the deliberate probe ever reached the allocator: every path
	// above (including the invalid-scale begin) is allocation-free.
	testing.expect(t, attempts_total == 1 && allocs_total == 0, "production paths must not allocate")
	// No arena-exhaustion assertion here: mem.Arena falls back to its
	// backup allocator (the restored default) once the fixed buffer is
	// full, so an exhausted arena allocation succeeds rather than
	// refusing. The counting-allocator probe above is the refusal proof.
}

// ---- regression: trailing clauses of the parenthesized predicates ------------
// The first verify run failed to compile policy.odin because the four
// parenthesized predicates (fresh, ready, rect_finite, rect_contains)
// ended their clause lists with a dangling && before the closing ')'.
// Each case below flips exactly the final clause of one predicate while
// every earlier clause holds, so dropping or short-circuiting that
// trailing operand would change the verdict and fail here.

@(test)
paren_predicate_trailing_clauses :: proc(t: ^testing.T) {
	good := good_sample()
	// fresh: final clause is the strict sequence advance.
	testing.expect(t, pol.fresh(good))
	stale_seq := good
	stale_seq.seq = stale_seq.floor_seq
	testing.expect(t, !pol.fresh(stale_seq), "fresh trailing seq clause gates")
	stale_seq.seq = stale_seq.floor_seq + 1
	testing.expect(t, pol.fresh(stale_seq))
	// ready: final clause is coherence (presented already held).
	incoherent := good
	incoherent.coherent = false
	testing.expect(t, pol.fresh(incoherent) && !pol.ready(incoherent), "ready trailing coherent clause gates")
	unpresented := good
	unpresented.presented = false
	testing.expect(t, !pol.ready(unpresented))
	// rect_finite: final clauses bound h (positivity then extent).
	rect := pol.Rect{x = -10, y = -10, w = 100, h = 100}
	testing.expect(t, pol.rect_finite(rect))
	rect.h = 1_000_000
	testing.expect(t, pol.rect_finite(rect))
	rect.h = 1_000_001
	testing.expect(t, !pol.rect_finite(rect), "rect_finite trailing h bound gates")
	rect.h = 0
	testing.expect(t, !pol.rect_finite(rect), "rect_finite trailing h positivity gates")
	// rect_contains: final clause is the bottom edge, independently of
	// the left/top/right clauses that all hold here.
	outer := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	testing.expect(t, pol.rect_contains(outer, pol.Rect{x = 10, y = 90, w = 10, h = 10}))
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = 10, y = 91, w = 10, h = 10}), "rect_contains trailing bottom clause gates")
	testing.expect(t, !pol.rect_contains(outer, pol.Rect{x = 10, y = 10, w = 10, h = 91}))
}

// ---- exhaustive axis bounds ------------------------------------------------------

@(test)
axis_exhaustive_bounds :: proc(t: ^testing.T) {
	bad := 0
	accept := 0
	for n in 1 ..< 8193 {
		un := u64(n)
		if pol.axis(un, un, 1) {
			accept += 1
		} else {
			bad += 1
		}
		if pol.axis(un, 2 * un, 2) {
			accept += 1
		} else {
			bad += 1
		}
		if pol.axis(un, un + 1, 1) || pol.axis(un, 2 * un - 1, 2) || pol.axis(un, 2 * un + 1, 2) || pol.axis(un, un, 2) {
			bad += 1
		}
	}
	testing.expect(t, bad == 0, "axis disagrees at some point bound in 1..8192")
	testing.expect(t, accept == 16384, "axis bound sweep is vacuous")
	testing.expect(t, pol.axis(8192, 24576, 3) && !pol.axis(8192, 24577, 3))
	testing.expect(t, !pol.axis(8193, 8193, 1) && !pol.axis(0, 0, 1))
}

// ---- published-tuple decoding counterexamples --------------------------------------

@(test)
decode_published_counterexamples :: proc(t: ^testing.T) {
	negz := transmute(f64)u64(0x8000000000000000)
	base := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 3}
	tuple, ok := decode_published(base)
	testing.expect(t, ok && tuple == pol.Tuple{backing = 2, width = 320, height = 180, px = 640, py = 360})
	for v in ([?]f64{0, 3, 1.5, -1, negz, math.nan_f64(), math.inf_f64(1)}) {
		m := base
		m.scale = v
		got, ok2 := decode_published(m)
		testing.expect(t, !ok2 && got == pol.Tuple{}, "bad published scale rejected with zero tuple")
	}
	for v in ([?]f64{0, -1, 320.5, 8193, negz, math.nan_f64(), math.inf_f64(-1)}) {
		m := base
		m.width = v
		got, ok2 := decode_published(m)
		testing.expect(t, !ok2 && got == pol.Tuple{}, "bad published width rejected with zero tuple")
		m = base
		m.height = v
		got3, ok3 := decode_published(m)
		testing.expect(t, !ok3 && got3 == pol.Tuple{}, "bad published height rejected with zero tuple")
	}
	for v in ([?]int{-5, 0, 16385}) {
		m := base
		m.pixel_w = v
		got, ok2 := decode_published(m)
		testing.expect(t, !ok2 && got == pol.Tuple{}, "bad published pixel width rejected")
		m = base
		m.pixel_h = v
		got4, ok4 := decode_published(m)
		testing.expect(t, !ok4 && got4 == pol.Tuple{}, "bad published pixel height rejected")
	}
	// Inclusive extremes decode exactly; revision is not gated here (the
	// caller rejects revision zero separately).
	m := base
	m.width = 1
	m.height = 8192
	m.scale = 1
	m.pixel_w = 1
	m.pixel_h = 16384
	tuple, ok = decode_published(m)
	testing.expect(t, ok && tuple == pol.Tuple{backing = 1, width = 1, height = 8192, px = 1, py = 16384})
	m = base
	m.revision = 0
	_, ok = decode_published(m)
	testing.expect(t, ok, "decode_published does not gate revision (caller does)")
	m.revision = max(u64)
	_, ok = decode_published(m)
	testing.expect(t, ok)
}

// ---- adapter pure helpers on a zero window -------------------------------------------

@(test)
adapter_pure_helpers :: proc(t: ^testing.T) {
	f: Fixture
	f.state = pol.zero_state()
	w: win.Window
	m := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 9}
	// Unpublished metrics: backing falls back to the fence scale, every
	// validity bit stays clear except the always-present GPU snapshot.
	obs := obs_from_published(&f, &w, m, false)
	testing.expect(t, !obs.backing_ok && obs.backing == 1 && obs.revision == 9 && !obs.revision_ok)
	testing.expect(t, !obs.points_ok && !obs.pixels_ok && !obs.seq_ok && !obs.screen_ok)
	testing.expect(t, obs.gpu_ok && obs.gpu.submitted == 0)
	// No valid published metrics on a zero window: fence refresh fails
	// closed and leaves the whole state (including the floor) untouched.
	f.state.floor_seq = 5
	before := f.state
	testing.expect(t, !refresh_from_published(&f, &w) && f.state == before)
	// A saturated sequence fence short-circuits before any other work.
	f.state.floor_seq = max(u32)
	before2 := f.state
	testing.expect(t, !refresh_from_published(&f, &w) && f.state == before2)
}

// ---- report cleanup table and parser failure defaults ---------------------------------

@(test)
report_table_and_parse_defaults :: proc(t: ^testing.T) {
	f: Fixture
	obs: Obs
	statuses := [14]Status{.None, .Invalid, .Unsupported, .Owner, .Thread, .Busy, .Phase, .Pending, .Ready, .Retry, .Restoring, .Restored, .Restore_Failed, .Closed}
	cleanups := [14]Cleanup{.None, .None, .None, .None, .None, .None, .None, .None, .None, .None, .Pending, .Restored, .Restore_Failed, .Closed_Unverified}
	for i in 0 ..< 14 {
		rep := build_report(&f, statuses[i], obs)
		testing.expect(t, rep.status == statuses[i] && rep.cleanup == cleanups[i], "cleanup mapping per status")
		testing.expect(t, rep.verified == (statuses[i] == .Restored), "verified only on Restored")
	}
	// captured_valid is Ready-only even when a ready report is stored.
	f.ready_valid = true
	for s in statuses {
		testing.expect(t, build_report(&f, s, obs).captured_valid == (s == .Ready), "captured_valid Ready-only")
	}
	// Parser failures return the zero enumerant alongside ok=false, so
	// callers keying only on the value still see a defined fallback.
	sv, sok := pol.parse_status("bogus")
	testing.expect(t, !sok && sv == .Idle)
	cv, cok := pol.parse_cause("bogus")
	testing.expect(t, !cok && cv == .None)
	ov, ook := pol.parse_op("bogus")
	testing.expect(t, !ook && ov == .Init)
	// The zero-valued names themselves parse successfully.
	_, sok2 := pol.parse_status("idle")
	_, cok2 := pol.parse_cause("none")
	_, ook2 := pol.parse_op("init")
	testing.expect(t, sok2 && cok2 && ook2)
}

// ---- invalid-scale begin has no effects ------------------------------------------------

@(test)
begin_invalid_no_effects :: proc(t: ^testing.T) {
	mt := main_thread()
	for scale in ([?]int{-1, 0, 3, 99}) {
		f: Fixture
		f.generation = 7
		w: win.Window
		rep := begin(&f, &w, scale)
		if mt {
			testing.expect(t, rep.status == .Invalid && !rep.active && !f.active)
			testing.expect(t, rep.generation == 7 && f.generation == 7, "invalid begin consumes no generation")
			testing.expect(t, rep.requested_scale == i64(scale) && rep.cleanup == .None && rep.source == .None)
		} else {
			testing.expect(t, rep.status == .Thread)
		}
		testing.expect(t, !f.active && f.generation == 7 && f.token == nil && f.window_ptr == nil)
	}
}

// ---- gate precedence -----------------------------------------------------------------

@(test)
gate_precedence :: proc(t: ^testing.T) {
	mt := main_thread()
	w: win.Window
	w2: win.Window
	other: Fixture
	// Nil window is Owner before thread, busy and self checks, on any
	// thread, and a rejected gate mutates nothing.
	busy_copy: Fixture
	busy_copy.busy = true
	busy_copy.self = &other
	testing.expect(t, poll(&busy_copy, nil).status == .Owner, "nil window wins over busy/self")
	testing.expect(t, busy_copy.busy && busy_copy.self == &other, "rejected gate mutates nothing")
	if mt {
		// Busy is checked before copied-self identity (and in close too).
		testing.expect(t, poll(&busy_copy, &w).status == .Busy, "busy wins over copied self")
		testing.expect(t, close(&busy_copy, &w).status == .Busy, "close busy wins over copied self")
		// The terminal fast path sits behind the gate: a busy terminal
		// fixture is Busy, not a replayed terminal report.
		tf: Fixture
		tf.self = &tf
		tf.terminal = true
		tf.busy = true
		tf.last_report = Report{status = .Closed, generation = 9}
		testing.expect(t, poll(&tf, &w).status == .Busy, "gate wins over terminal replay")
		// Wrong window on an active terminal fixture: Owner from the
		// gate, lease and stored report untouched.
		wf: Fixture
		wf.self = &wf
		wf.active = true
		wf.terminal = true
		wf.token = rawptr(&w)
		wf.generation = 3
		wf.last_report = Report{status = .Closed, generation = 9}
		testing.expect(t, poll(&wf, &w2).status == .Owner, "wrong window wins over terminal replay")
		testing.expect(t, wf.active && wf.terminal && wf.token == rawptr(&w) && wf.last_report.generation == 9)
	} else {
		testing.expect(t, poll(&busy_copy, &w).status == .Thread, "thread wins over busy off main")
	}
}

// ---- active close on the correct window, then idempotent replays ------------------------

@(test)
close_active_idempotent :: proc(t: ^testing.T) {
	mt := main_thread()
	w: win.Window
	f: Fixture
	f.self = &f
	f.active = true
	f.token = rawptr(&w)
	f.window_ptr = &w
	f.generation = 5
	f.state = pol.zero_state()
	rep := close(&f, &w)
	if !mt {
		testing.expect(t, rep.status == .Thread && f.active && !f.terminal && f.token == rawptr(&w))
		return
	}
	testing.expect(t, rep.status == .Closed && rep.cleanup == .Closed_Unverified && rep.cause == .Close)
	testing.expect(t, !rep.verified && !rep.active && rep.generation == 5)
	testing.expect(t, f.terminal && !f.active && f.token == nil && f.window_ptr == nil)
	// Idempotent: the terminal report replays verbatim, with or without
	// a window argument, and stays generation-stable.
	rep2 := close(&f, &w)
	testing.expect(t, rep2.status == .Closed && rep2.generation == 5 && rep2.cause == .Close)
	rep3 := close(&f, nil)
	testing.expect(t, rep3.status == .Closed && rep3.generation == 5 && rep3.cause == .Close)
	// An inactive fixture with a stored non-None report keeps it
	// verbatim on close (only a None report is synthesised Closed).
	g: Fixture
	g.last_report = Report{status = .Ready, generation = 3}
	rep4 := close(&g, nil)
	testing.expect(t, rep4.status == .Ready && rep4.generation == 3)
}

// ---- allocation failure over the wider pure surface -------------------------------------

@(test)
allocation_failure_pure_paths_extended :: proc(t: ^testing.T) {
	mt := main_thread()
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(16, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	// Wider pure surface under total allocation failure; outcomes are
	// captured now and asserted after the allocator is restored.
	good_metrics := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 3}
	_, dec_good := decode_published(good_metrics)
	bad_metrics := good_metrics
	bad_metrics.scale = 1.5
	_, dec_bad := decode_published(bad_metrics)
	af: Fixture
	af.state = pol.zero_state()
	aw: win.Window
	obs := obs_from_published(&af, &aw, good_metrics, false)
	rep := build_report(&af, .Ready, obs)
	rep_rej := reject(&af, .Phase)
	screens := [2]pol.Screen_Info{{id = 1, backing = 1, backing_ok = true}, {id = 2, backing = 2, backing_ok = true}}
	hit, hit_ok := screen_by_id(screens[:], 2)
	_, miss_ok := screen_by_id(screens[:], 9)
	rep_phase := poll(&af, &aw)
	// A full directed round trip through production policy.
	r := step(pol.zero_state(), seed_act(.Begin))
	r = step(r.state, seed_act(.Sample))
	r = step(r.state, pol.Act{op = .Finish})
	r = step(r.state, fx_home(3, 3, true))
	round_trip_ok := r.status == .Restored && r.state.phase == .Verified
	attempts_failing := cnt.attempts
	allocs_failing := cnt.allocs
	// With allocation allowed again the same paths still allocate
	// nothing: attempts and successes both stay put.
	cnt.fail = false
	_, dec_good2 := decode_published(good_metrics)
	r2 := step(pol.zero_state(), seed_act(.Begin))
	attempts_allowed := cnt.attempts
	allocs_allowed := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_failing == 1, "failing allocator probe must be the only attempt")
	testing.expect(t, allocs_failing == 0 && allocs_allowed == 0, "pure paths never allocate")
	testing.expect(t, attempts_allowed == 1, "pure paths attempt no allocation even when allowed")
	testing.expect(t, dec_good && !dec_bad && dec_good2 && r2.status == .Pending)
	testing.expect(t, rep.status == .Ready && rep_rej.status == .Phase)
	testing.expect(t, hit_ok && hit.backing == 2 && !miss_ok)
	testing.expect(t, round_trip_ok, "directed round trip under allocation failure")
	if mt {
		testing.expect(t, rep_phase.status == .Phase)
	} else {
		testing.expect(t, rep_phase.status == .Thread)
	}
}

// ---- saturated fences in transitions -----------------------------------------------------

@(test)
transition_saturation_boundaries :: proc(t: ^testing.T) {
	// Sequence saturation: a max(u32) floor never wraps, stale samples
	// exhaust the seek leg into a timeout rollback, then exhaust the
	// restore leg into Restore_Failed with the undo effect.
	r := step(pol.zero_state(), seed_act(.Begin))
	st := r.state
	st.floor_seq = max(u32)
	stale := seed_act(.Sample)
	stale.seq = max(u32)
	for _ in 0 ..< 3 {
		r = step(st, stale)
		st = r.state
		testing.expect(t, st.floor_seq == max(u32), "sequence floor must not wrap")
	}
	testing.expect(t, r.status == .Restoring && st.phase == .Restoring && st.cause == .Timeout && st.left == 3)
	r = step(st, fx_home(3, max(u32), true))
	testing.expect(t, r.status == .Retry && r.state.left == 2)
	r = step(r.state, fx_home(3, max(u32), true))
	testing.expect(t, r.status == .Retry && r.state.left == 1)
	r = step(r.state, fx_home(3, max(u32), true))
	testing.expect(t, r.status == .Restore_Failed && r.state.phase == .Failed && r.effect == .Undo_Release)
	testing.expect(t, r.state.floor_seq == max(u32))
	// Revision saturation: an equal-revision sample at max(u64) still
	// succeeds when every other clause holds (tuple matches the fence).
	r2 := step(pol.zero_state(), seed_act(.Begin))
	st2 := r2.state
	st2.last_rev = max(u64)
	st2.last_scale = 2
	st2.floor_seq = 10
	good := seed_act(.Sample)
	good.rev = max(u64)
	good.seq = 11
	r2 = step(st2, good)
	testing.expect(t, r2.status == .Ready && r2.state.last_rev == max(u64) && r2.state.floor_seq == 11)
	// refresh_fence at max revision: advance once, then regression and
	// equal-revision conflict are both rejected with state unchanged.
	fs := pol.zero_state()
	tup := pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}
	testing.expect(t, pol.refresh_fence(&fs, max(u64), tup, 7) && fs.last_rev == max(u64) && fs.floor_seq == 7)
	snap := fs
	testing.expect(t, !pol.refresh_fence(&fs, max(u64) - 1, tup, 9) && fs == snap)
	testing.expect(t, !pol.refresh_fence(&fs, max(u64), pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2}, 12) && fs == snap)
	testing.expect(t, pol.refresh_fence(&fs, max(u64), tup, 9) && fs.floor_seq == 9)
}

// ---- phase x op matrix against the Quint safe clause ---------------------------------------

fx_independent_valid :: proc(x: pol.State, a: pol.Act) -> bool {
	return a.shown && a.coherent && a.seq > x.floor_seq && a.rev >= x.last_rev &&
		(a.rev > x.last_rev || a.backing == x.last_scale) && (!x.changed || a.rev > x.base_rev) &&
		a.backing == x.target && a.px == x.width * x.target && a.py == x.height * x.target &&
		(x.phase != .Restoring || a.original)
}

fx_sample_for :: proc(x: pol.State, fresh: bool) -> pol.Act {
	a := seed_act(.Sample)
	a.backing = x.target
	a.px = x.width * x.target
	a.py = x.height * x.target
	a.rev = x.last_rev + 1
	a.seq = x.floor_seq + 1
	if !fresh {
		a.seq = x.floor_seq
	}
	a.shown = true
	a.coherent = true
	a.original = x.phase == .Restoring
	return a
}

@(test)
phase_op_matrix_oracle :: proc(t: ^testing.T) {
	z := pol.zero_state()
	seek_moved := step(z, seed_act(.Begin)).state
	a1 := seed_act(.Begin)
	a1.want = 1
	seek_unmoved := step(z, a1).state
	held_moved := step(seek_moved, seed_act(.Sample)).state
	held_unmoved := step(seek_unmoved, fx_sample_for(seek_unmoved, true)).state
	rest_moved := step(held_moved, pol.Act{op = .Finish}).state
	rest_unmoved := step(held_unmoved, pol.Act{op = .Cancel}).state
	au := seed_act(.Begin)
	au.available = false
	rest_unavail := step(z, au).state
	verified := step(rest_moved, fx_sample_for(rest_moved, true)).state
	failed_moved := step(rest_moved, pol.Act{op = .Close}).state
	failed_unmoved := step(rest_unmoved, pol.Act{op = .Close}).state
	rows := [11]pol.State{z, seek_moved, seek_unmoved, held_moved, held_unmoved, rest_moved, rest_unmoved, rest_unavail, verified, failed_moved, failed_unmoved}
	row_phases := [11]pol.Phase{.Idle, .Seeking, .Seeking, .Held, .Held, .Restoring, .Restoring, .Restoring, .Verified, .Failed, .Failed}
	for i in 0 ..< 11 {
		testing.expect(t, rows[i].phase == row_phases[i], "matrix row construction")
	}
	testing.expect(t, rest_unavail.cause == .Unavailable && rest_unavail.target == 1 && !rest_unavail.moved)
	testing.expect(t, verified.cause == .Complete && failed_moved.moved && !failed_unmoved.moved)
	seen_idle, seen_invalid, seen_pending, seen_restoring, seen_retry := false, false, false, false, false
	seen_ready, seen_restored, seen_phase, seen_closed, seen_restore_failed := false, false, false, false, false
	bad := 0
	combos := 0
	for row in rows {
		acts: [12]pol.Act
		ops := [9]pol.Op{.Init, .Begin, .Sample, .Cancel, .Close, .Finish, .Fault, .Timeout, .New}
		for oi in 0 ..< 9 {
			acts[oi] = seed_act(ops[oi])
		}
		acts[9] = fx_sample_for(row, true)
		acts[10] = fx_sample_for(row, false)
		bad_begin := seed_act(.Begin)
		bad_begin.want = 0
		acts[11] = bad_begin
		for act in acts {
			combos += 1
			res := pol.transition(row, act)
			if pol.transition(row, act) != res {
				bad += 1
			}
			st := res.state
			switch res.status {
			case .Idle: seen_idle = true
			case .Invalid: seen_invalid = true
			case .Pending: seen_pending = true
			case .Restoring: seen_restoring = true
			case .Retry: seen_retry = true
			case .Ready: seen_ready = true
			case .Restored: seen_restored = true
			case .Phase: seen_phase = true
			case .Closed: seen_closed = true
			case .Restore_Failed: seen_restore_failed = true
			}
			if res.status == .Phase || res.status == .Invalid {
				if st != row || res.effect != .None {
					bad += 1
				}
			}
			if res.status == .Idle && !(act.op == .New && i64(row.phase) >= i64(pol.Phase.Verified) && st == pol.zero_state() && res.effect == .None) {
				bad += 1
			}
			if res.status == .Ready && !(row.phase == .Seeking && act.op == .Sample && fx_independent_valid(row, act) && st.phase == .Held && res.effect == .None && st.left == 0) {
				bad += 1
			}
			if res.status == .Restored && !(row.phase == .Restoring && act.op == .Sample && fx_independent_valid(row, act) && act.original && st.phase == .Verified && res.effect == .Release && st.left == 0) {
				bad += 1
			}
			if res.status == .Retry && !(act.op == .Sample && (row.phase == .Seeking || row.phase == .Restoring) && st.phase == row.phase && res.effect == .Redraw && st.left == row.left - 1) {
				bad += 1
			}
			if res.status == .Pending {
				if !(row.phase == .Idle && act.op == .Begin && st.phase == .Seeking && st.left == 3) {
					bad += 1
				}
				if st.moved {
					if res.effect != .Move_Redraw {
						bad += 1
					}
				} else if res.effect != .Redraw {
					bad += 1
				}
			}
			if res.status == .Restoring && !(st.phase == .Restoring && st.left == 3 && st.target == st.orig_scale && st.cause != .None) {
				bad += 1
			}
			if res.status == .Closed || res.status == .Restore_Failed {
				if !(st.phase == .Failed && st.left == 0) {
					bad += 1
				}
				if st.moved {
					if res.effect != .Undo_Release {
						bad += 1
					}
				} else if res.effect != .Release {
					bad += 1
				}
			}
			switch res.effect {
			case .None:
				if !(res.status == .Ready || res.status == .Phase || res.status == .Invalid || res.status == .Idle) {
					bad += 1
				}
			case .Redraw:
			case .Move_Redraw:
				if !(res.status == .Pending && st.moved) {
					bad += 1
				}
			case .Restore_Redraw:
				if !(st.phase == .Restoring && st.moved) {
					bad += 1
				}
			case .Release:
				if !(st.phase == .Verified || st.phase == .Failed) {
					bad += 1
				}
			case .Undo_Release:
				if !(st.phase == .Failed && st.moved) {
					bad += 1
				}
			}
			if st.left < 0 || st.left > 3 {
				bad += 1
			}
			if ((st.phase == .Seeking || st.phase == .Restoring) != (st.left > 0)) {
				bad += 1
			}
			if !(st.target == 1 || st.target == 2) {
				bad += 1
			}
			if (st.phase == .Restoring || st.phase == .Verified) && !(st.target == st.orig_scale && st.cause != .None) {
				bad += 1
			}
			if st.last_rev < st.base_rev {
				bad += 1
			}
			if !(act.op == .New && res.status == .Idle) && (st.floor_seq < row.floor_seq || st.last_rev < row.last_rev) {
				bad += 1
			}
		}
	}
	testing.expect(t, combos == 132 && bad == 0, "phase/op matrix violates the Quint safe clause")
	testing.expect(t, seen_idle && seen_invalid && seen_pending && seen_restoring && seen_retry, "matrix misses a status")
	testing.expect(t, seen_ready && seen_restored && seen_phase && seen_closed && seen_restore_failed, "matrix misses a status")
}

// ---- Lean axis at scale zero and product-wrap counterexamples ---------------------
// The Lean axis is decide (0 < n /\ n <= 8192 /\ pixels = n * scale) with no
// restriction on scale, so scale 0 matches exactly when pixels is 0. A
// division-based oracle cannot express that case (and must not divide by
// zero), so it is pinned directly here. ready() still rejects target 0
// through its own target clause, composed below.

@(test)
axis_lean_wrap_and_fresh_extremes :: proc(t: ^testing.T) {
	testing.expect(t, pol.axis(320, 0, 0), "Lean axis: scale 0 admits pixels 0")
	testing.expect(t, pol.axis(8192, 0, 0))
	testing.expect(t, !pol.axis(320, 1, 0))
	testing.expect(t, !pol.axis(0, 0, 0) && !pol.axis(8193, 0, 0))
	// Wrapped products must not read as equalities: 8192 * 2^61 wraps to 0.
	testing.expect(t, !pol.axis(8192, 0, u64(1) << 61), "wrapped product is not equality")
	testing.expect(t, !pol.axis(2, max(u64) - 1, max(u64)))
	testing.expect(t, !pol.axis(3, max(u64), max(u64)))
	testing.expect(t, pol.axis(1, max(u64), max(u64)))
	// The scale-0 axis truth does not leak into ready: target is gated first.
	s := good_sample()
	s.target = 0
	s.backing = 0
	s.px = 0
	s.py = 0
	testing.expect(t, !pol.ready(s) && !pol.restored(pol.Saved{backing = 0, width = 320, height = 180}, s, true))
	// fresh at the u64 revision ceiling.
	f := good_sample()
	f.base_rev = max(u64)
	f.rev = max(u64)
	f.changed = true
	testing.expect(t, !pol.fresh(f), "changed geometry needs strict revision advance even at max")
	f.changed = false
	testing.expect(t, pol.fresh(f))
	f.rev = max(u64) - 1
	testing.expect(t, !pol.fresh(f), "revision below base_rev ceiling rejected")
	// fresh at the u64 sequence ceiling.
	g := good_sample()
	g.floor_seq = max(u64)
	g.seq = max(u64)
	testing.expect(t, !pol.fresh(g), "sequence must strictly advance at max")
	g.floor_seq = max(u64) - 1
	testing.expect(t, pol.fresh(g))
}

// ---- geometry properties against independent formulations -------------------------
// rect_contains is checked against an explicit edge formulation and
// rects_intersect against positive-overlap-length arithmetic (a different
// formulation from the production inequality chain). centered_frame is
// checked by its defining properties (size preserved, integral origin,
// floor of the ideal centered origin, containment exactly when the window
// fits) rather than by recomputing the same expression.

@(test)
geometry_property_sweep :: proc(t: ^testing.T) {
	rng := Fx_Lcg{s = 0x9E3779B97F4A7C15}
	bad := 0
	contained, not_contained := 0, 0
	contains_yes, contains_no := 0, 0
	inter_yes, inter_no := 0, 0
	for iter in 0 ..< 4000 {
		vx := f64(i64(fx_lcg_next(&rng) % 4001) - 2000)
		vy := f64(i64(fx_lcg_next(&rng) % 4001) - 2000)
		vw := 10 + f64(fx_lcg_next(&rng) % 2500)
		vh := 10 + f64(fx_lcg_next(&rng) % 2500)
		ww := 10 + f64(fx_lcg_next(&rng) % 2500)
		wh := 10 + f64(fx_lcg_next(&rng) % 2500)
		outer := pol.Rect{x = vx, y = vy, w = vw, h = vh}
		cf := pol.centered_frame(outer, ww, wh)
		ideal_x := vx + (vw - ww) / 2
		ideal_y := vy + (vh - wh) / 2
		if cf.w != ww || cf.h != wh {
			bad += 1
		}
		if cf.x != math.floor(cf.x) || cf.y != math.floor(cf.y) {
			bad += 1
		}
		if !(cf.x <= ideal_x && ideal_x < cf.x + 1) || !(cf.y <= ideal_y && ideal_y < cf.y + 1) {
			bad += 1
		}
		// Integral visible origins: containment holds exactly when it fits.
		exp_contained := ww <= vw && wh <= vh
		if pol.rect_contains(outer, cf) != exp_contained {
			bad += 1
		}
		if exp_contained {
			contained += 1
		} else {
			not_contained += 1
		}
		ix := f64(i64(fx_lcg_next(&rng) % 4001) - 2000)
		iy := f64(i64(fx_lcg_next(&rng) % 4001) - 2000)
		// Positive inner sizes: the overlap-length formulation below is
		// equivalent to rects_intersect only for positive-area rects. A
		// zero-size rect strictly inside another intersects by the
		// production inequality chain (pinned in rect_counterexamples),
		// while its overlap length is zero, so zero sizes are excluded
		// from this sweep and covered there instead.
		iw := 1 + f64(fx_lcg_next(&rng) % 500)
		ih := 1 + f64(fx_lcg_next(&rng) % 500)
		if iter == 0 {
			// Coincident inner rect: containment/intersection are true by
			// construction, so those verdict counts cannot be vacuous.
			ix = vx
			iy = vy
			iw = vw
			ih = vh
		}
		inner := pol.Rect{x = ix, y = iy, w = iw, h = ih}
		exp_contains := ix >= vx && iy >= vy && ix + iw <= vx + vw && iy + ih <= vy + vh
		if pol.rect_contains(outer, inner) != exp_contains {
			bad += 1
		}
		if exp_contains {
			contains_yes += 1
		} else {
			contains_no += 1
		}
		overlap_w := min(ix + iw, vx + vw) - max(ix, vx)
		overlap_h := min(iy + ih, vy + vh) - max(iy, vy)
		exp_inter := overlap_w > 0 && overlap_h > 0
		if pol.rects_intersect(outer, inner) != exp_inter || pol.rects_intersect(inner, outer) != exp_inter {
			bad += 1
		}
		if exp_inter {
			inter_yes += 1
		} else {
			inter_no += 1
		}
		if !pol.rect_contains(outer, outer) || !pol.rect_equal(outer, outer) {
			bad += 1
		}
		if pol.rect_equal(outer, pol.Rect{x = vx, y = vy, w = vw + 1, h = vh}) {
			bad += 1
		}
	}
	testing.expect(t, bad == 0, "geometry predicates disagree with independent formulations")
	testing.expect(t, contained > 0 && not_contained > 0, "centered containment sweep is vacuous")
	testing.expect(t, contains_yes > 0 && contains_no > 0, "contains sweep is vacuous")
	testing.expect(t, inter_yes > 0 && inter_no > 0, "intersect sweep is vacuous")
}

// ---- screen choice property sweep --------------------------------------------------
// For generated two-screen layouts the first-match result is verified
// directly: every property of the chosen screen is rechecked from the
// spec, every earlier screen must fail eligibility, and a miss requires
// every screen to fail. containing_screen is verified by counting
// containers independently. Layouts cycle overlap / far / skip-first so
// both verdicts occur by construction.

fx_screen_eligible :: proc(screens: []pol.Screen_Info, i: int, want: i64, ww, wh: f64) -> bool {
	s := screens[i]
	if !s.backing_ok || s.backing != want {
		return false
	}
	if !pol.rect_finite(s.visible) || !pol.rect_finite(s.frame) {
		return false
	}
	target := pol.centered_frame(s.visible, ww, wh)
	if !pol.rect_finite(target) || !pol.rect_contains(s.visible, target) {
		return false
	}
	for o, j in screens {
		if j != i && pol.rect_finite(o.frame) && pol.rects_intersect(target, o.frame) {
			return false
		}
	}
	return true
}

fx_container_count :: proc(screens: []pol.Screen_Info, frame: pol.Rect) -> int {
	n := 0
	for s in screens {
		if pol.rect_finite(s.frame) && pol.rect_contains(s.frame, frame) {
			n += 1
		}
	}
	return n
}

@(test)
choose_screen_property_sweep :: proc(t: ^testing.T) {
	bad := 0
	found_n, miss_n := 0, 0
	hit_n, cont_miss_n := 0, 0
	w_ws := [3]f64{320, 100, 640}
	w_hs := [3]f64{180, 100, 360}
	for iter in 0 ..< 1200 {
		mode := iter % 3
		want := i64(1 + iter % 2)
		ww := w_ws[iter % 3]
		wh := w_hs[iter % 3]
		s0 := pol.Screen_Info{id = 1, backing = want, backing_ok = true, visible = {0, 0, 2000, 1200}, frame = {0, 0, 2000, 1200}}
		s1 := pol.Screen_Info{id = 2, backing = want, backing_ok = true, visible = {3000, 0, 2000, 1200}, frame = {3000, 0, 2000, 1200}}
		switch mode {
		case 0:
			// Overlapping frames: each centered target hits the other screen.
			s1.visible = {500, 0, 2000, 1200}
			s1.frame = {500, 0, 2000, 1200}
		case 1:
			// Far second screen with the other scale: first screen wins.
			s1.backing = i64(3) - want
		case 2:
			// First screen skipped (backing not decoded): second wins.
			s0.backing_ok = false
		}
		screens := [2]pol.Screen_Info{s0, s1}
		exp_idx := -1
		for i in 0 ..< 2 {
			if exp_idx == -1 && fx_screen_eligible(screens[:], i, want, ww, wh) {
				exp_idx = i
			}
		}
		idx, frame, found := pol.choose_screen(screens[:], want, ww, wh)
		if found != (exp_idx >= 0) {
			bad += 1
		}
		if found {
			found_n += 1
			if idx != exp_idx {
				bad += 1
			}
			chosen := screens[idx]
			if !chosen.backing_ok || chosen.backing != want {
				bad += 1
			}
			if !pol.rect_contains(chosen.visible, frame) {
				bad += 1
			}
			if frame != pol.centered_frame(chosen.visible, ww, wh) {
				bad += 1
			}
			if frame.x != math.floor(frame.x) || frame.y != math.floor(frame.y) {
				bad += 1
			}
			for o, j in screens {
				if j != idx && pol.rect_finite(o.frame) && pol.rects_intersect(frame, o.frame) {
					bad += 1
				}
			}
		} else {
			miss_n += 1
			if idx != -1 {
				bad += 1
			}
		}
		// containing_screen agrees with the independent container count.
		for probe in ([2]pol.Rect{{0, 0, 2000, 1200}, {400, 0, 2000, 1200}}) {
			got := pol.containing_screen(screens[:], probe)
			n := fx_container_count(screens[:], probe)
			if n == 1 {
				hit_n += 1
				if got < 0 {
					bad += 1
				} else if !pol.rect_contains(screens[got].frame, probe) {
					bad += 1
				}
			} else {
				cont_miss_n += 1
				if got != -1 {
					bad += 1
				}
			}
		}
	}
	testing.expect(t, bad == 0, "screen choice disagrees with independent eligibility/container counts")
	testing.expect(t, found_n > 0 && miss_n > 0, "choose_screen sweep is vacuous")
	testing.expect(t, hit_n > 0 && cont_miss_n > 0, "containing_screen sweep is vacuous")
}

// ---- independent Quint transition oracle and LCG replay -------------------------------
// fx_qnt_* is re-derived from scale.qnt and design.md (generalized width,
// height and orig_scale read from State) in the test, then compared
// field-for-field against production transition on a structured prelude
// covering every status and effect, a negative-backing sample, and a
// 20,000-step deterministic LCG replay. Unlike replay_invariant_sweep,
// which checks invariants, this checks exact Result equality per step.

fx_qnt_rollback :: proc(x: pol.State, why: pol.Cause) -> pol.Result {
	n := x
	n.phase = .Restoring
	n.cause = why
	n.target = x.orig_scale
	n.left = 3
	n.base_rev = x.last_rev
	n.changed = x.last_scale != x.orig_scale
	return pol.Result{state = n, status = .Restoring, effect = .Restore_Redraw if x.moved else .Redraw}
}

fx_qnt_abort :: proc(x: pol.State, st: pol.Status) -> pol.Result {
	n := x
	n.phase = .Failed
	n.left = 0
	return pol.Result{state = n, status = st, effect = .Undo_Release if x.moved else .Release}
}

fx_qnt_observe :: proc(x: pol.State, a: pol.Act) -> pol.Result {
	valid :=
		a.shown && a.coherent && a.seq > x.floor_seq && a.rev >= x.last_rev &&
		(a.rev > x.last_rev || a.backing == x.last_scale) && (!x.changed || a.rev > x.base_rev) &&
		a.backing == x.target && a.px == x.width * x.target && a.py == x.height * x.target &&
		(x.phase != .Restoring || a.original)
	seen := x
	if a.seq > seen.floor_seq {
		seen.floor_seq = a.seq
	}
	if a.rev > x.last_rev {
		seen.last_scale = a.backing
		seen.last_rev = a.rev
		seen.last_tuple = pol.Tuple {
			backing = u64(a.backing) if a.backing >= 0 else 0,
			width = u64(x.width),
			height = u64(x.height),
			px = u64(a.px) if a.px >= 0 else 0,
			py = u64(a.py) if a.py >= 0 else 0,
		}
		seen.tuple_valid = a.backing >= 0 && a.px >= 0 && a.py >= 0
	}
	if valid {
		next := seen
		next.left = 0
		if x.phase == .Restoring {
			next.phase = .Verified
			return pol.Result{state = next, status = .Restored, effect = .Release}
		}
		next.phase = .Held
		return pol.Result{state = next, status = .Ready, effect = .None}
	}
	if x.left > 1 {
		next := seen
		next.left = x.left - 1
		return pol.Result{state = next, status = .Retry, effect = .Redraw}
	}
	if x.phase == .Restoring {
		return fx_qnt_abort(seen, .Restore_Failed)
	}
	return fx_qnt_rollback(seen, .Timeout)
}

fx_qnt_transition :: proc(x: pol.State, a: pol.Act) -> pol.Result {
	if i64(x.phase) >= i64(pol.Phase.Verified) && a.op == .New {
		return pol.Result{state = pol.zero_state(), status = .Idle, effect = .None}
	}
	if x.phase == .Idle && a.op == .Begin {
		seek := x
		seek.phase = .Seeking
		seek.target = a.want
		seek.changed = a.want != x.orig_scale
		seek.moved = a.want != x.orig_scale
		seek.left = 3
		if a.want != 1 && a.want != 2 {
			return pol.Result{state = x, status = .Invalid, effect = .None}
		}
		if seek.moved && !a.available {
			return fx_qnt_rollback(x, .Unavailable)
		}
		if !a.applied {
			return fx_qnt_rollback(seek, .Setup)
		}
		return pol.Result{state = seek, status = .Pending, effect = .Move_Redraw if seek.moved else .Redraw}
	}
	if x.phase == .Idle || i64(x.phase) >= i64(pol.Phase.Verified) {
		return pol.Result{state = x, status = .Phase, effect = .None}
	}
	if a.op == .Close {
		return fx_qnt_abort(x, .Closed)
	}
	if a.op == .Fault || a.op == .Timeout {
		if x.phase == .Restoring {
			return fx_qnt_abort(x, .Restore_Failed)
		}
		return fx_qnt_rollback(x, .Fault if a.op == .Fault else .Timeout)
	}
	if a.op == .Cancel && x.phase != .Restoring {
		return fx_qnt_rollback(x, .Cancel)
	}
	if a.op == .Finish && x.phase == .Held {
		return fx_qnt_rollback(x, .Complete)
	}
	if a.op == .Sample && (x.phase == .Seeking || x.phase == .Restoring) {
		return fx_qnt_observe(x, a)
	}
	return pol.Result{state = x, status = .Phase, effect = .None}
}

@(test)
transition_oracle_lcg_replay :: proc(t: ^testing.T) {
	bad := 0
	seen_idle, seen_invalid, seen_pending, seen_restoring, seen_retry := false, false, false, false, false
	seen_ready, seen_restored, seen_phase, seen_closed, seen_restore_failed := false, false, false, false, false
	eff := [6]int{}
	st := pol.zero_state()
	neg_sample := seed_act(.Sample)
	neg_sample.backing = -2
	neg_sample.px = -6
	neg_sample.rev = 5
	neg_sample.seq = 5
	unavail := seed_act(.Begin)
	unavail.available = false
	bad_begin := seed_act(.Begin)
	bad_begin.want = 0
	stale_sample := seed_act(.Sample)
	stale_sample.seq = 1
	// Structured prelude: every status and every effect occurs here.
	prelude := [15]pol.Act {
		{op = .Sample},
		bad_begin,
		seed_act(.Begin),
		stale_sample,
		seed_act(.Sample),
		{op = .Finish},
		fx_home(6, 6, true),
		{op = .New},
		seed_act(.Begin),
		{op = .Fault},
		{op = .Fault},
		{op = .New},
		unavail,
		{op = .Close},
		{op = .New},
	}
	for act in prelude {
		res := pol.transition(st, act)
		if res != fx_qnt_transition(st, act) {
			bad += 1
		}
		switch res.status {
		case .Idle: seen_idle = true
		case .Invalid: seen_invalid = true
		case .Pending: seen_pending = true
		case .Restoring: seen_restoring = true
		case .Retry: seen_retry = true
		case .Ready: seen_ready = true
		case .Restored: seen_restored = true
		case .Phase: seen_phase = true
		case .Closed: seen_closed = true
		case .Restore_Failed: seen_restore_failed = true
		}
		eff[int(res.effect)] += 1
		st = res.state
	}
	// Negative-backing sample on a side thread (it would poison the main
	// thread fences): oracle agreement on the clamped tuple recording.
	side := step(pol.zero_state(), seed_act(.Begin)).state
	side_res := pol.transition(side, neg_sample)
	if side_res != fx_qnt_transition(side, neg_sample) {
		bad += 1
	}
	if side_res.state.last_scale != -2 || side_res.state.last_tuple.backing != 0 || side_res.state.last_tuple.px != 0 {
		bad += 1
	}
	rng := Fx_Lcg{s = 0x243F6A8885A308D3}
	for _ in 0 ..< 20000 {
		act := fx_random_act(&rng, st)
		res := pol.transition(st, act)
		if res != fx_qnt_transition(st, act) {
			bad += 1
		}
		// A second run from the same pre-step state agrees (determinism).
		if pol.transition(st, act) != res {
			bad += 1
		}
		switch res.status {
		case .Idle: seen_idle = true
		case .Invalid: seen_invalid = true
		case .Pending: seen_pending = true
		case .Restoring: seen_restoring = true
		case .Retry: seen_retry = true
		case .Ready: seen_ready = true
		case .Restored: seen_restored = true
		case .Phase: seen_phase = true
		case .Closed: seen_closed = true
		case .Restore_Failed: seen_restore_failed = true
		}
		eff[int(res.effect)] += 1
		st = res.state
	}
	testing.expect(t, bad == 0, "production transition disagrees with the independent Quint oracle")
	testing.expect(t, seen_idle && seen_invalid && seen_pending && seen_restoring && seen_retry, "replay misses a status")
	testing.expect(t, seen_ready && seen_restored && seen_phase && seen_closed && seen_restore_failed, "replay misses a status")
	testing.expect(t, eff[0] > 0 && eff[1] > 0 && eff[2] > 0 && eff[3] > 0 && eff[4] > 0 && eff[5] > 0, "replay misses an effect")
}

// ---- ownership: value copies and window aliasing --------------------------------------
// A by-value copy of a bound Fixture still points its self identity at the
// original, so every entry point rejects it and leaves both objects
// untouched. A distinct Fixture whose self is re-pointed is an independent
// (inactive) owner. Window identity is by address: a value-equal copy of
// the Window struct is a different window to the token gate.

@(test)
ownership_value_copy_and_aliasing :: proc(t: ^testing.T) {
	mt := main_thread()
	want_owner := Status.Thread if !mt else Status.Owner
	w: win.Window
	w_value_copy := w
	fr: win.Frame
	f: Fixture
	f.self = &f
	f.active = true
	f.token = rawptr(&w)
	f.generation = 11
	f.last_report = Report{status = .Ready, generation = 11}
	copied := f
	testing.expect(t, copied.self == &f && &copied != &f, "value copy aliases the original self identity")
	testing.expect(t, begin(&copied, &w, 1).status == want_owner)
	testing.expect(t, poll(&copied, &w).status == want_owner)
	testing.expect(t, finish(&copied, &w).status == want_owner)
	testing.expect(t, cancel(&copied, &w).status == want_owner)
	testing.expect(t, observe_draw(&copied, &w, fr).status == want_owner)
	testing.expect(t, close(&copied, &w).status == want_owner)
	testing.expect(t, !install_tick(&copied, &w, nil, nil))
	// Neither the copy nor the original was disturbed by the rejections.
	testing.expect(t, copied.active && copied.token == rawptr(&w) && copied.generation == 11)
	testing.expect(t, f.active && f.token == rawptr(&w) && f.generation == 11 && f.last_report.status == .Ready)
	// Window aliasing: the value-equal Window copy is not the bound window.
	testing.expect(t, poll(&f, &w_value_copy).status == want_owner)
	testing.expect(t, close(&f, &w_value_copy).status == want_owner)
	testing.expect(t, f.active && f.token == rawptr(&w) && !f.terminal)
	// Re-pointing self makes the copy a distinct, independent fixture:
	// inactive, so poll is Phase on the main thread, and f is unaffected.
	copied.self = &copied
	copied.active = false
	copied.token = nil
	rep := poll(&copied, &w)
	if mt {
		testing.expect(t, rep.status == .Phase)
	} else {
		testing.expect(t, rep.status == .Thread)
	}
	testing.expect(t, f.active && f.token == rawptr(&w) && f.generation == 11)
	// A second active fixture bound to the other window address rejects
	// the first window, and the first fixture still rejects it too.
	g: Fixture
	g.self = &g
	g.active = true
	g.token = rawptr(&w_value_copy)
	g.generation = 4
	testing.expect(t, poll(&g, &w).status == want_owner)
	testing.expect(t, g.active && g.token == rawptr(&w_value_copy) && g.generation == 4)
	testing.expect(t, f.active && f.token == rawptr(&w))
}

// ---- allocation failure over geometry, decoding and name paths -------------------------
// Extends allocation_failure_pure_paths_extended to the remaining pure
// surface: scalar predicates at extremes, every f64 decoder, rectangle
// geometry, screen choice/containment, published decoding, fence refresh,
// gate/reject/report and all replay name tables. Everything is captured
// under the failing allocator and asserted only after it is restored.

@(test)
allocation_failure_geometry_and_names :: proc(t: ^testing.T) {
	mt := main_thread()
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	negz := transmute(f64)u64(0x8000000000000000)
	good := good_sample()
	ax0 := pol.axis(320, 0, 0)
	ax_wrap := pol.axis(8192, 0, u64(1) << 61)
	rdy := pol.ready(good)
	frs := pol.fresh(good)
	res_ok := pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, good, true)
	_, dp_ok := pol.decode_points(8192)
	_, df_ok := pol.decode_pixels_f64(16384)
	_, du_ok := pol.decode_pixels_u64(16384)
	_, ds_ok := pol.decode_scale(2)
	coord_ok := pol.decode_coord(-1000000) && !pol.decode_coord(negz)
	extent_ok := pol.decode_extent(10, 10) && !pol.decode_extent(0, 10)
	sz_ok := pol.signed_zero(negz) && pol.finite_f64(negz)
	rect := pol.Rect{x = -10, y = -10, w = 100, h = 100}
	rect_ok := pol.rect_finite(rect) && pol.rect_equal(rect, rect)
	rect_bad := pol.rect_finite(pol.Rect{x = negz, y = 0, w = 1, h = 1})
	cf := pol.centered_frame(pol.Rect{x = 0, y = 0, w = 101, h = 51}, 10, 10)
	contains_ok := pol.rect_contains(pol.Rect{x = 0, y = 0, w = 100, h = 100}, cf)
	inter_ok := pol.rects_intersect(rect, pol.Rect{x = 0, y = 0, w = 10, h = 10})
	screens := [2]pol.Screen_Info {
		{id = 1, backing = 2, backing_ok = true, visible = {0, 0, 1920, 1080}, frame = {0, 0, 1920, 1080}},
		{id = 2, backing = 1, backing_ok = true, visible = {1920, 0, 1280, 1024}, frame = {1920, 0, 1280, 1024}},
	}
	chosen_idx, _, chosen_found := pol.choose_screen(screens[:], 2, 320, 180)
	contained_idx := pol.containing_screen(screens[:], pol.Rect{x = 10, y = 10, w = 100, h = 100})
	spanning_idx := pol.containing_screen(screens[:], pol.Rect{x = 1900, y = 10, w = 100, h = 100})
	m := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 3}
	_, pub_ok := decode_published(m)
	bad_m := m
	bad_m.scale = 1.5
	_, pub_bad := decode_published(bad_m)
	fence_st := pol.zero_state()
	fence_ok := pol.refresh_fence(&fence_st, 2, pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4}, 7)
	names_ok := true
	for st in ([?]pol.Status{.Idle, .Invalid, .Pending, .Restoring, .Retry, .Ready, .Restored, .Phase, .Closed, .Restore_Failed}) {
		back, okp := pol.parse_status(pol.status_name(st))
		if !okp || back != st {
			names_ok = false
		}
	}
	for c in ([?]pol.Cause{.None, .Unavailable, .Setup, .Cancel, .Complete, .Timeout, .Fault, .Close, .Restore_Failed}) {
		back, okp := pol.parse_cause(pol.cause_name(c))
		if !okp || back != c {
			names_ok = false
		}
	}
	for o in ([?]pol.Op{.Init, .Begin, .Sample, .Cancel, .Close, .Finish, .Fault, .Timeout, .New}) {
		back, okp := pol.parse_op(pol.op_name(o))
		if !okp || back != o {
			names_ok = false
		}
	}
	for ph in ([?]pol.Phase{.Idle, .Seeking, .Held, .Restoring, .Verified, .Failed}) {
		nm := pol.phase_name(ph)
		if nm == "?" || nm == "" {
			names_ok = false
		}
	}
	_, bad_status := pol.parse_status("bogus")
	_, bad_cause := pol.parse_cause("Ready")
	_, bad_op := pol.parse_op("sample ")
	names_ok = names_ok && !bad_status && !bad_cause && !bad_op
	af: Fixture
	af.state = pol.zero_state()
	aw: win.Window
	obs := obs_from_published(&af, &aw, m, false)
	rep := build_report(&af, .Ready, obs)
	rep_rej := reject(nil, .Busy)
	_, gate_ok := gate(&af, &aw)
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "geometry/name paths must not allocate")
	testing.expect(t, ax0 && !ax_wrap && rdy && frs && res_ok)
	testing.expect(t, dp_ok && df_ok && du_ok && ds_ok && coord_ok && extent_ok && sz_ok)
	testing.expect(t, rect_ok && !rect_bad && contains_ok && inter_ok)
	testing.expect(t, cf.x == 45 && cf.y == 20 && cf.w == 10 && cf.h == 10)
	testing.expect(t, chosen_found && chosen_idx == 0 && contained_idx == 0 && spanning_idx == -1)
	testing.expect(t, pub_ok && !pub_bad && fence_ok && fence_st.floor_seq == 7)
	testing.expect(t, names_ok, "name tables round-trip under allocation failure")
	testing.expect(t, rep.status == .Ready && rep_rej.status == .Busy && rep_rej.generation == 0)
	if mt {
		testing.expect(t, gate_ok, "gate passes for a well-formed fixture")
	} else {
		testing.expect(t, !gate_ok)
	}
}

// ---- transition revision-regression replay -----------------------------------------
// fx_random_act only samples rev >= last_rev, so the rev < last_rev branch
// of observe (invalid sample, floor still rises, recorded tuple untouched)
// and negative-pixel-axis tuple recording are pinned here step by step.

@(test)
transition_regression_replay :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	home_tuple := pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2}
	// Revision regression (rev 0 < last_rev 1) with a fresh sequence: the
	// sample is invalid and consumes an attempt, the sequence floor rises
	// to the observed seq, and the recorded tuple/revision are untouched.
	regressed := seed_act(.Sample)
	regressed.rev = 0
	regressed.seq = 9
	r = step(r.state, regressed)
	testing.expect(t, r.status == .Retry && r.state.left == 2 && r.state.phase == .Seeking)
	testing.expect(t, r.state.floor_seq == 9 && r.state.last_rev == 1 && r.state.last_scale == 1)
	testing.expect(t, r.state.tuple_valid && r.state.last_tuple == home_tuple, "regressed sample must not overwrite the recorded tuple")
	// A negative pixel axis at a newer revision is recorded clamped to 0
	// with tuple_valid cleared, while the other axis records verbatim.
	neg_py := seed_act(.Sample)
	neg_py.py = -4
	neg_py.rev = 2
	neg_py.seq = 10
	r = step(r.state, neg_py)
	testing.expect(t, r.status == .Retry && r.state.left == 1)
	testing.expect(t, r.state.last_rev == 2 && r.state.last_scale == 2 && !r.state.tuple_valid)
	testing.expect(t, r.state.last_tuple == pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 0})
	// The next well-formed sample at a strictly newer revision succeeds
	// and reinstalls a valid recorded tuple.
	good := seed_act(.Sample)
	good.rev = 3
	good.seq = 11
	r = step(r.state, good)
	testing.expect(t, r.status == .Ready && r.state.phase == .Held && r.state.left == 0)
	testing.expect(t, r.state.tuple_valid && r.state.last_tuple == pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 4})
	// Restore leg: a home sample below last_rev cannot verify restoration
	// even with original=true; the floor still rises and the leg retries.
	r = step(r.state, pol.Act{op = .Finish})
	testing.expect(t, r.state.phase == .Restoring && r.state.left == 3)
	r = step(r.state, fx_home(1, 12, true))
	testing.expect(t, r.status == .Retry && r.state.phase == .Restoring && r.state.left == 2)
	testing.expect(t, r.state.floor_seq == 12 && r.state.last_rev == 3, "regressed restore sample raises only the sequence floor")
}

// ---- fractional centering, invalid window sizes, pinned zero state -------------------

@(test)
centered_frame_fractional_and_invalid_names :: proc(t: ^testing.T) {
	// Fractional visible origins floor toward -inf (not truncation):
	// ideal x = -1280.5 + 480 = -800.5 -> -801; ideal y = 440.25 -> 440.
	cf := pol.centered_frame(pol.Rect{x = -1280.5, y = 40.25, w = 1280, h = 980}, 320, 180)
	testing.expect(t, cf.x == -801 && cf.y == 440 && cf.w == 320 && cf.h == 180, "fractional origin floors toward -inf")
	// Oversize window: ideal x = -116.5 -> -117 (truncation would give -116).
	cf2 := pol.centered_frame(pol.Rect{x = 0, y = 0, w = 100, h = 100}, 333, 50)
	testing.expect(t, cf2.x == -117 && cf2.y == 25 && cf2.w == 333 && cf2.h == 50)
	// Non-finite, negative and zero window sizes can never be placed: the
	// centered target fails rect_finite on every candidate.
	one_arr := [1]pol.Screen_Info{{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1920, 1080}, frame = {0, 0, 1920, 1080}}}
	size_failures := 0
	for sz in ([?][2]f64{{math.nan_f64(), 180}, {320, math.inf_f64(1)}, {-5, 180}, {0, 180}}) {
		zi, _, zfound := pol.choose_screen(one_arr[:], 1, sz[0], sz[1])
		if zfound || zi != -1 {
			size_failures += 1
		}
	}
	testing.expect(t, size_failures == 0, "invalid window sizes must find no screen")
	// A NaN probe frame is contained by no screen.
	testing.expect(t, pol.containing_screen(one_arr[:], pol.Rect{x = math.nan_f64(), y = 0, w = 10, h = 10}) == -1)
	// Out-of-range enum values fall through every name table to "?", and
	// "?" itself parses as nothing.
	testing.expect(t, pol.phase_name(pol.Phase(99)) == "?")
	testing.expect(t, pol.status_name(pol.Status(99)) == "?")
	testing.expect(t, pol.cause_name(pol.Cause(99)) == "?")
	testing.expect(t, pol.op_name(pol.Op(99)) == "?")
	_, q_ok := pol.parse_op("?")
	testing.expect(t, !q_ok)
	// The Quint zero state is pinned field-for-field: every oracle in this
	// file is built on it, so a silent default change must fail here.
	expected_zero := pol.State {
		phase = .Idle, target = 1, orig_scale = 1, width = 3, height = 2,
		base_rev = 1, last_rev = 1, last_scale = 1,
		last_tuple = pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2},
		tuple_valid = true, floor_seq = 1, changed = false, left = 0, moved = false, cause = .None,
	}
	testing.expect(t, pol.zero_state() == expected_zero, "Quint zero state pinned exactly")
}

// ---- published-ok observation, rejection preservation, close synthesis ---------------
// Existing tests exercise obs_from_published only on the unpublished
// fallback. Production callers pass pub_ok && dec_ok, so the published-ok
// path (all validity bits from the decoded tuple) is pinned here, along
// with reject() preserving the stored outcome and close() synthesising a
// Closed report without losing the stored generation.

@(test)
adapter_published_ok_and_rejection_preservation :: proc(t: ^testing.T) {
	mt := main_thread()
	f: Fixture
	f.state = pol.zero_state()
	w: win.Window
	m2 := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 9}
	obs := obs_from_published(&f, &w, m2, true)
	testing.expect(t, obs.backing == 2 && obs.backing_ok, "published backing populates the observation")
	testing.expect(t, obs.width == 320 && obs.height == 180 && obs.points_ok)
	testing.expect(t, obs.pixel_w == 640 && obs.pixel_h == 360 && obs.pixels_ok)
	testing.expect(t, obs.revision == 9 && obs.revision_ok && obs.gpu_ok)
	testing.expect(t, !obs.seq_ok && !obs.screen_ok, "sequence/screen bits are set by later sampling, not publication")
	m1 := win.Metrics{width = 320, height = 180, scale = 1, pixel_w = 320, pixel_h = 180, revision = 4}
	obs1 := obs_from_published(&f, &w, m1, true)
	testing.expect(t, obs1.backing == 1 && obs1.backing_ok && obs1.pixel_w == 320 && obs1.pixel_h == 180 && obs1.revision == 4)
	// reject() overrides only status/active/generation; the stored
	// outcome (verified, cleanup, cause, observations) survives intact.
	rf: Fixture
	rf.generation = 7
	rf.active = true
	rf.last_report = Report {
		status = .Restored, cleanup = .Restored, cause = .Complete, verified = true,
		generation = 99, requested_scale = 2, backing = 2, backing_valid = true,
		pixel_w = 640, pixel_h = 360, revision = 8, revision_valid = true,
	}
	rr := reject(&rf, .Phase)
	testing.expect(t, rr.status == .Phase && rr.generation == 7 && rr.active, "reject overrides status/identity only")
	testing.expect(t, rr.verified && rr.cleanup == .Restored && rr.cause == .Complete, "reject preserves the stored outcome")
	testing.expect(t, rr.requested_scale == 2 && rr.backing == 2 && rr.backing_valid && rr.pixel_w == 640 && rr.pixel_h == 360)
	testing.expect(t, rr.revision == 8 && rr.revision_valid)
	// close() on an inactive fixture whose stored report is the zero
	// report synthesises Closed but keeps the stored generation, and the
	// synthesis is what later closes replay verbatim.
	gf: Fixture
	gf.last_report = Report{generation = 5}
	crep := close(&gf, nil)
	if mt {
		testing.expect(t, crep.status == .Closed && crep.cleanup == .Closed_Unverified && crep.cause == .Close)
		testing.expect(t, crep.generation == 5 && !crep.verified && !crep.active)
		crep2 := close(&gf, nil)
		testing.expect(t, crep2.status == .Closed && crep2.generation == 5 && crep2.cause == .Close, "synthesised close replays verbatim")
	} else {
		testing.expect(t, crep.status == .Thread)
	}
}

// ---- allocation failure over the regression paths above --------------------------------
// The new pure paths (zero-state pin, fractional centering, invalid window
// sizes, invalid enum names, published-ok observation, rejection
// preservation, revision-regression transition) under total allocation
// failure: correct captured verdicts, exactly one (probe) attempt.

@(test)
allocation_failure_regression_paths :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	expected_zero := pol.State {
		phase = .Idle, target = 1, orig_scale = 1, width = 3, height = 2,
		base_rev = 1, last_rev = 1, last_scale = 1,
		last_tuple = pol.Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2},
		tuple_valid = true, floor_seq = 1, changed = false, left = 0, moved = false, cause = .None,
	}
	zero_ok := pol.zero_state() == expected_zero
	cf := pol.centered_frame(pol.Rect{x = -1280.5, y = 40.25, w = 1280, h = 980}, 320, 180)
	cf_ok := cf.x == -801 && cf.y == 440
	one_arr := [1]pol.Screen_Info{{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1920, 1080}, frame = {0, 0, 1920, 1080}}}
	_, _, nan_found := pol.choose_screen(one_arr[:], 1, math.nan_f64(), 180)
	names_ok := pol.phase_name(pol.Phase(99)) == "?" && pol.status_name(pol.Status(99)) == "?" &&
		pol.cause_name(pol.Cause(99)) == "?" && pol.op_name(pol.Op(99)) == "?"
	af: Fixture
	af.state = pol.zero_state()
	aw: win.Window
	m := win.Metrics{width = 320, height = 180, scale = 2, pixel_w = 640, pixel_h = 360, revision = 9}
	obs := obs_from_published(&af, &aw, m, true)
	obs_ok := obs.backing == 2 && obs.backing_ok && obs.points_ok && obs.pixels_ok && obs.revision_ok && obs.gpu_ok
	af.generation = 7
	af.active = true
	af.last_report = Report{status = .Restored, cleanup = .Restored, verified = true, generation = 99, pixel_w = 640}
	rr := reject(&af, .Phase)
	rej_ok := rr.status == .Phase && rr.generation == 7 && rr.verified && rr.cleanup == .Restored && rr.pixel_w == 640
	br := step(pol.zero_state(), seed_act(.Begin))
	regressed := seed_act(.Sample)
	regressed.rev = 0
	regressed.seq = 9
	br = step(br.state, regressed)
	trans_ok := br.status == .Retry && br.state.floor_seq == 9 && br.state.last_rev == 1 && br.state.tuple_valid
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "regression paths must not allocate")
	testing.expect(t, zero_ok && cf_ok && !nan_found && names_ok, "numeric/name regression verdicts under allocation failure")
	testing.expect(t, obs_ok && rej_ok && trans_ok, "adapter/transition regression verdicts under allocation failure")
}

// ---- point/pixel boundary regression (latest verify failures) -----------------------
// Regression pin for the fifth-run failures: pixel axes run 1..16384 while
// point axes stop at 8192, so 8193 decodes as pixels but never as points,
// and `axis` rejects every n > 8192 even when the product is exact. Kept
// separate from decode_adversarial so a future edit there cannot silently
// lose the distinction that failed the verify gate.

@(test)
point_pixel_boundary_regression :: proc(t: ^testing.T) {
	p8191, p8191_ok := pol.decode_points(8191)
	testing.expect(t, p8191_ok && p8191 == 8191)
	p8192, p8192_ok := pol.decode_points(8192)
	testing.expect(t, p8192_ok && p8192 == 8192)
	p8193, p8193_ok := pol.decode_points(8193)
	testing.expect(t, !p8193_ok && p8193 == 0, "8193 rejected as points with zero value")
	x8192, x8192_ok := pol.decode_pixels_f64(8192)
	testing.expect(t, x8192_ok && x8192 == 8192)
	x8193, x8193_ok := pol.decode_pixels_f64(8193)
	testing.expect(t, x8193_ok && x8193 == 8193, "8193 accepted as pixels")
	x16383, x16383_ok := pol.decode_pixels_f64(16383)
	testing.expect(t, x16383_ok && x16383 == 16383)
	x16384, x16384_ok := pol.decode_pixels_f64(16384)
	testing.expect(t, x16384_ok && x16384 == 16384)
	x16385, x16385_ok := pol.decode_pixels_f64(16385)
	testing.expect(t, !x16385_ok && x16385 == 0, "16385 rejected as pixels with zero value")
	testing.expect(t, pol.axis(8192, 16384, 2), "largest point axis at 2x")
	testing.expect(t, pol.axis(8192, 8192, 1), "largest point axis at 1x")
	testing.expect(t, !pol.axis(8193, 16386, 2), "exact product cannot rescue n over 8192")
	testing.expect(t, !pol.axis(8193, 8193, 1), "point bound applies at 1x too")
}

// ---- zero-size intersection boundaries ----------------------------------------------
// Companion pin for the geometry_property_sweep repair: the production
// inequality chain makes a zero-size rect strictly inside another
// intersect (overlap length zero), while zero-size rects on an edge or
// coincident with another zero-size rect do not. rect_contains treats
// the corner zero-size case as contained, so the two predicates differ
// there by formula, not by accident.

@(test)
zero_size_intersect_boundaries :: proc(t: ^testing.T) {
	outer := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	inside := pol.Rect{x = 50, y = 50, w = 0, h = 0}
	testing.expect(t, pol.rects_intersect(outer, inside) && pol.rects_intersect(inside, outer), "zero-size strictly inside intersects")
	testing.expect(t, pol.rect_contains(outer, inside), "zero-size strictly inside is contained")
	zero_w := pol.Rect{x = 50, y = 0, w = 0, h = 100}
	testing.expect(t, pol.rects_intersect(outer, zero_w) && pol.rects_intersect(zero_w, outer), "zero-width strip inside intersects")
	zero_h := pol.Rect{x = 0, y = 50, w = 100, h = 0}
	testing.expect(t, pol.rects_intersect(outer, zero_h) && pol.rects_intersect(zero_h, outer), "zero-height strip spanning the interior intersects")
	left_edge := pol.Rect{x = 0, y = 50, w = 0, h = 10}
	testing.expect(t, !pol.rects_intersect(outer, left_edge) && !pol.rects_intersect(left_edge, outer), "zero-size on the left edge does not intersect")
	right_edge := pol.Rect{x = 100, y = 50, w = 0, h = 10}
	testing.expect(t, !pol.rects_intersect(outer, right_edge) && !pol.rects_intersect(right_edge, outer), "zero-size on the right edge does not intersect")
	top_edge := pol.Rect{x = 50, y = 0, w = 10, h = 0}
	testing.expect(t, !pol.rects_intersect(outer, top_edge) && !pol.rects_intersect(top_edge, outer), "zero-size on the top edge does not intersect")
	testing.expect(t, !pol.rects_intersect(inside, inside), "coincident zero-size rects do not intersect")
	testing.expect(t, !pol.rects_intersect(outer, pol.Rect{x = 150, y = 50, w = 0, h = 0}), "zero-size outside does not intersect")
	corner := pol.Rect{x = 100, y = 100, w = 0, h = 0}
	testing.expect(t, pol.rect_contains(outer, corner), "zero-size at the far corner is contained")
	testing.expect(t, !pol.rects_intersect(outer, corner), "zero-size at the far corner does not intersect")
	testing.expect(t, pol.rects_intersect(outer, pol.Rect{x = 99, y = 99, w = 1, h = 1}), "1x1 overlap at the corner intersects")
	testing.expect(t, !pol.rects_intersect(outer, pol.Rect{x = 100, y = 99, w = 1, h = 1}), "edge-touching positive rect does not intersect")
}

// ---- replay determinism with a regressed sample --------------------------------------
// Drives production policy.transition twice over Begin / regressed Sample /
// valid Sample / Finish / home Sample and requires field-for-field Result
// equality at every step, plus value purity: the input State copy handed to
// each step is unchanged afterwards (no aliasing through the by-value
// contract). A sample at exactly the raised sequence floor must stay
// Retry, proving the freshness gate the replay depends on.

@(test)
replay_determinism_with_regression_sample :: proc(t: ^testing.T) {
	first_st := pol.zero_state()
	second_st := pol.zero_state()
	for_one := true
	for step_i in 0 ..< 5 {
		act: pol.Act
		if step_i == 0 {
			act = seed_act(.Begin)
		} else if step_i == 1 {
			act = seed_act(.Sample)
			act.rev = 0
			act.seq = 9
		} else if step_i == 2 {
			act = seed_act(.Sample)
			act.seq = 10
		} else if step_i == 3 {
			act = pol.Act{op = .Finish}
		} else {
			act = seed_act(.Sample)
			act.backing = 1
			act.px = 3
			act.py = 2
			act.original = true
			act.rev = 3
			act.seq = 11
		}
		before_first := first_st
		before_second := second_st
		r_first := step(first_st, act)
		r_second := step(second_st, act)
		testing.expect(t, first_st == before_first && second_st == before_second, "transition must not mutate its input state")
		testing.expect(t, r_first == r_second, "identical acts from identical states must replay identically")
		if step_i == 0 {
			for_one = r_first.status == .Pending && r_first.state.phase == .Seeking
		} else if step_i == 1 {
			for_one = for_one && r_first.status == .Retry && r_first.state.floor_seq == 9 && r_first.state.last_rev == 1
		} else if step_i == 2 {
			for_one = for_one && r_first.status == .Ready && r_first.state.phase == .Held && r_first.state.floor_seq == 10
		} else if step_i == 3 {
			for_one = for_one && r_first.status == .Restoring && r_first.state.phase == .Restoring && r_first.state.cause == .Complete
		} else {
			for_one = for_one && r_first.status == .Restored && r_first.state.phase == .Verified && r_first.state.left == 0
		}
		first_st = r_first.state
		second_st = r_second.state
	}
	testing.expect(t, for_one, "regression replay statuses/phases diverge from the pinned sequence")
	// Freshness boundary on the same path: seq equal to the floor is stale.
	stale_st := step(pol.zero_state(), seed_act(.Begin)).state
	reg := seed_act(.Sample)
	reg.rev = 0
	reg.seq = 9
	stale_st = step(stale_st, reg).state
	at_floor := seed_act(.Sample)
	at_floor.seq = 9
	r_floor := step(stale_st, at_floor)
	testing.expect(t, r_floor.status == .Retry && r_floor.state.phase == .Seeking, "sample at the sequence floor must not reach Ready")
}

// ---- allocation failure over the boundary/replay paths above ------------------------
// The new boundary decoders, zero-size geometry and replay sequence under
// total allocation failure: captured verdicts stay correct with exactly
// one (probe) attempt and zero successes.

@(test)
allocation_failure_boundary_replay :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	_, bp_ok := pol.decode_points(8193)
	bx_val, bx_ok := pol.decode_pixels_f64(8193)
	ax_ok := pol.axis(8192, 16384, 2) && !pol.axis(8193, 16386, 2)
	outer := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	zero_inter := pol.rects_intersect(outer, pol.Rect{x = 50, y = 50, w = 0, h = 0})
	zero_edge := pol.rects_intersect(outer, pol.Rect{x = 100, y = 50, w = 0, h = 10})
	rp_st := step(pol.zero_state(), seed_act(.Begin)).state
	reg := seed_act(.Sample)
	reg.rev = 0
	reg.seq = 9
	rp_mid := step(rp_st, reg)
	good := seed_act(.Sample)
	good.seq = 10
	rp_ready := step(rp_mid.state, good)
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "boundary/replay paths must not allocate")
	testing.expect(t, !bp_ok && bx_ok && bx_val == 8193 && ax_ok, "boundary verdicts under allocation failure")
	testing.expect(t, zero_inter && !zero_edge, "zero-size verdicts under allocation failure")
	testing.expect(t, rp_mid.status == .Retry && rp_ready.status == .Ready, "replay verdicts under allocation failure")
}

// ---- occlusion / visible-frame regression (latest consumer failure) --------------
// Regression pin for the verify run where the consumer failed at
// `begin(2)` with status Unsupported before any lease opened: occlusion
// (a clear Visible bit) and visibleFrame containment of the original
// frame were rejecting a legitimate live window. The design rejects
// non-visible/minimized/fullscreen/detached/spanning windows, not
// covered ones, and placement equality against the chosen target
// already encodes visibleFrame containment for a chosen target while
// the original frame needs only to lie on its one display. At the pure
// policy layer that means: containing_screen judges the full frame,
// never visibleFrame, and choose_screen's centered target is contained
// in both. The native half (isVisible vs the occlusion bit) is pinned
// by the bit constants and the zero-snapshot behaviour below; the live
// half remains the consumer's job under the verify gate.

@(test)
occlusion_visible_frame_regression :: proc(t: ^testing.T) {
	screens := [1]pol.Screen_Info {
		{id = 7, backing = 2, backing_ok = true, visible = {0, 25, 1920, 1055}, frame = {0, 0, 1920, 1080}},
	}
	// Original frame at the screen origin, extending above visibleFrame
	// into the menu-bar strip: NOT contained in visibleFrame, but fully
	// on its one display. begin must not reject this shape.
	orig := pol.Rect{x = 0, y = 0, w = 320, h = 180}
	testing.expect(t, !pol.rect_contains(screens[0].visible, orig), "fixture shape: original frame escapes visibleFrame")
	testing.expect(t, pol.containing_screen(screens[:], orig) == 0, "original frame is contained by its full display frame")
	testing.expect(t, pol.containing_screen(screens[:], pol.Rect{x = 1800, y = 0, w = 320, h = 180}) == -1, "frame escaping the full display frame finds no screen")
	// The chosen target, by contrast, is centered inside visibleFrame
	// and therefore inside the full frame as well.
	idx, tframe, found := pol.choose_screen(screens[:], 2, 320, 180)
	testing.expect(t, found && idx == 0, "target screen chosen on the 2x display")
	testing.expect(t, pol.rect_contains(screens[0].visible, tframe) && pol.rect_contains(screens[0].frame, tframe), "chosen target inside visible and full frames")
	testing.expect(t, tframe.x == math.floor(tframe.x) && tframe.y == math.floor(tframe.y), "chosen target origin is integral")
	testing.expect(t, OCCLUSION_VISIBLE == 2 && FULLSCREEN_MASK == (NS.UInteger(1) << 14), "native status bit constants pinned")
}

// ---- diagnostic lifecycle: propagation, preservation, reset -----------------------
// begin_diag/sample_diag are the only evidence distinguishing why a
// live begin or sample rejected, so their lifecycle is pinned pure:
// build_report copies them from the fixture, reject preserves them
// (it overrides status/active/generation only), terminalize stores
// them verbatim, and reset_txn clears them while preserving the
// generation and self identity that survive a transaction.

@(test)
diag_lifecycle_and_reset :: proc(t: ^testing.T) {
	f: Fixture
	f.generation = 7
	f.active = true
	f.begin_diag = 32
	f.sample_diag = 128 + 256 + 1024
	f.last_report = Report {
		status = .Ready, generation = 99, verified = true, pixel_w = 640,
		begin_diag = 32, sample_diag = 128 + 256 + 1024,
	}
	rep := reject(&f, .Busy)
	testing.expect(t, rep.status == .Busy && rep.generation == 7 && rep.active, "reject overrides status/generation/active only")
	testing.expect(t, rep.begin_diag == 32 && rep.sample_diag == 128 + 256 + 1024, "reject preserves diagnostics")
	testing.expect(t, rep.verified && rep.pixel_w == 640, "reject preserves the stored outcome fields")
	built := build_report(&f, .Unsupported, Obs{})
	testing.expect(t, built.begin_diag == 32 && built.sample_diag == 128 + 256 + 1024, "build_report propagates both diagnostics")
	term_in := Report{status = .Restore_Failed, generation = 7, begin_diag = 500, sample_diag = 2048}
	term := terminalize(&f, term_in)
	testing.expect(t, term.begin_diag == 500 && term.sample_diag == 2048 && !term.active, "terminalize returns diagnostics verbatim, inactive")
	testing.expect(t, f.last_report.begin_diag == 500 && f.last_report.sample_diag == 2048 && f.terminal, "terminalize stores diagnostics verbatim")
	f.self = &f
	reset_txn(&f)
	testing.expect(t, f.begin_diag == 0 && f.sample_diag == 0, "reset_txn clears diagnostics")
	testing.expect(t, f.generation == 7 && f.self == &f, "reset_txn preserves generation and self identity")
}

// ---- native nil guards and rect conversion -------------------------------------------
// Every literal-selector helper in native.odin is nil-guarded before
// its send; on a zero window the snapshot/accessor chain short-circuits
// to zero values. These paths touch no ObjC object and allocate
// nothing, so they are pinned here without a real window. Rect
// conversion round-trips exactly for f32-representable values,
// including negative secondary-display origins.

@(test)
native_nil_guards_and_rect_conversion :: proc(t: ^testing.T) {
	testing.expect(t, id_device_description(nil) == nil && id_screen(nil) == nil && id_window(nil) == nil, "nil id helpers return nil")
	testing.expect(t, id_content_view(nil) == nil && id_current_drawable(nil) == nil && id_texture(nil) == nil, "nil id helpers return nil (view/drawable/texture)")
	testing.expect(t, f64_backing_scale_factor(nil) == 0 && !bool_is_visible(nil) && !bool_is_miniaturized(nil), "nil scalar helpers return zero")
	testing.expect(t, uint_count(nil) == 0 && uint_autoresizing_mask(nil) == 0 && uint_occlusion_state(nil) == 0, "nil uint helpers return zero")
	testing.expect(t, uint_width(nil) == 0 && uint_height(nil) == 0 && uint_style_mask(nil) == 0, "nil uint helpers return zero (texture/style)")
	testing.expect(t, rect_frame(nil) == NS.Rect{} && rect_visible_frame(nil) == NS.Rect{} && rect_bounds(nil) == NS.Rect{}, "nil rect helpers return the zero rect")
	testing.expect(t, !responds(nil, "frame"), "responds on nil is false")
	retain_id(nil)
	release_id(nil)
	send_invalidate(nil)
	testing.expect(t, presented_time(nil) == 0, "presented_time on nil is zero")
	testing.expect(t, drawable_texture(nil) == nil, "drawable_texture on nil is nil")
	tw, th, tok := texture_extent(nil)
	testing.expect(t, !tok && tw == 0 && th == 0, "texture_extent on nil fails closed")
	testing.expect(t, attachment_texture(nil) == nil, "attachment_texture on nil pass is nil")
	sid, sid_ok := screen_number(nil, nil)
	testing.expect(t, !sid_ok && sid == 0, "screen_number on nil screen fails closed")
	w: win.Window
	testing.expect(t, snapshot_native(&w, nil) == Native_Snap{}, "zero window snapshot is the zero snap")
	testing.expect(t, current_drawable(&w) == nil, "zero window has no current drawable")
	testing.expect(t, backing_size(&w) == NS.Size{}, "zero window backing size is zero")
	set_frame(&w, pol.Rect{x = 10, y = 20, w = 320, h = 180})
	testing.expect(t, snapshot_native(&w, nil) == Native_Snap{}, "set_frame on a zero window is a no-op")
	r := pol.Rect{x = -1920, y = 100.5, w = 320.25, h = 180}
	testing.expect(t, to_rect(from_rect(r)) == r, "rect conversion round-trips negative/fractional origins")
	testing.expect(t, from_rect(to_rect(from_rect(r))) == from_rect(r), "native rect conversion round-trips")
	big := pol.Rect{x = -1000000, y = 1000000, w = 1, h = 8192}
	testing.expect(t, to_rect(from_rect(big)) == big, "rect conversion round-trips bound extremes")
}

// ---- allocation failure over the diagnostic/native-guard paths ---------------------
// The diagnostic lifecycle, nil guards, rect conversions and the
// visible-frame regression shapes under total allocation failure:
// captured verdicts stay correct with exactly one (probe) attempt.

@(test)
allocation_failure_diag_and_native_guards :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	screens := [1]pol.Screen_Info {
		{id = 7, backing = 2, backing_ok = true, visible = {0, 25, 1920, 1055}, frame = {0, 0, 1920, 1080}},
	}
	orig := pol.Rect{x = 0, y = 0, w = 320, h = 180}
	contained_idx := pol.containing_screen(screens[:], orig)
	_, tframe, found := pol.choose_screen(screens[:], 2, 320, 180)
	guards_ok := id_screen(nil) == nil && f64_backing_scale_factor(nil) == 0 && !bool_is_visible(nil) &&
		uint_occlusion_state(nil) == 0 && rect_frame(nil) == NS.Rect{} && !responds(nil, "frame") &&
		presented_time(nil) == 0 && attachment_texture(nil) == nil
	_, _, tex_ok := texture_extent(nil)
	r := pol.Rect{x = -1920, y = 100.5, w = 320.25, h = 180}
	conv_ok := to_rect(from_rect(r)) == r
	f: Fixture
	f.generation = 7
	f.active = true
	f.begin_diag = 32
	f.sample_diag = 384
	f.last_report = Report{status = .Ready, generation = 99, begin_diag = 32, sample_diag = 384}
	rr := reject(&f, .Busy)
	built_diag_ok := build_report(&f, .Unsupported, Obs{}).begin_diag == 32
	term := terminalize(&f, Report{status = .Restore_Failed, generation = 7, begin_diag = 500, sample_diag = 2048})
	term_diag_ok := term.begin_diag == 500 && term.sample_diag == 2048 && f.last_report.sample_diag == 2048
	f.self = &f
	reset_txn(&f)
	reset_ok := f.begin_diag == 0 && f.sample_diag == 0 && f.generation == 7 && f.self == &f
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "diagnostic/native-guard paths must not allocate")
	testing.expect(t, contained_idx == 0 && found && pol.rect_contains(screens[0].visible, tframe), "visible-frame regression verdicts under allocation failure")
	testing.expect(t, guards_ok && !tex_ok && conv_ok, "nil-guard and conversion verdicts under allocation failure")
	testing.expect(t, rr.status == .Busy && rr.begin_diag == 32 && rr.sample_diag == 384 && built_diag_ok, "diagnostic propagation under allocation failure")
	testing.expect(t, term_diag_ok && reset_ok, "diagnostic terminalize/reset verdicts under allocation failure")
}

// ---- replay wire names: exact Quint spellings (latest verify regression) ----------
// Regression pin for the latest verify failure, where the replay runner's
// --negative record did not compile because bare string literals were
// ambiguous conversions to the quint_odin.Value union. The fixture-level
// half of that contract is the exact wire spelling: name_round_trips only
// proves round-trips and distinctness, so a spelling drift such as
// "pend" for Pending would still pass there while breaking replay's
// typed-ITF decoding. These pins fix every Quint literal string, the
// cross-table rejections ("begin" is an op, "pending" is a status), and
// the ordered effect codes 0..5 from scale.qnt.

@(test)
replay_wire_names_exact_regression :: proc(t: ^testing.T) {
	testing.expect(t, pol.op_name(.Begin) == "begin" && pol.status_name(.Pending) == "pending", "replay negative-record literals pinned")
	op_back, op_ok := pol.parse_op("begin")
	st_back, st_ok := pol.parse_status("pending")
	testing.expect(t, op_ok && op_back == .Begin && st_ok && st_back == .Pending, "wire literals parse in their own tables")
	_, cross_op_ok := pol.parse_op("pending")
	_, cross_st_ok := pol.parse_status("begin")
	testing.expect(t, !cross_op_ok && !cross_st_ok, "op/status wire names are not interchangeable")
	phases := [6]pol.Phase{.Idle, .Seeking, .Held, .Restoring, .Verified, .Failed}
	phase_wire := [6]string{"idle", "seeking", "held", "restoring", "verified", "failed"}
	for i in 0 ..< 6 {
		testing.expect(t, pol.phase_name(phases[i]) == phase_wire[i], "phase wire spelling matches Quint")
	}
	statuses := [10]pol.Status{.Idle, .Invalid, .Pending, .Restoring, .Retry, .Ready, .Restored, .Phase, .Closed, .Restore_Failed}
	status_wire := [10]string{"idle", "invalid", "pending", "restoring", "retry", "ready", "restored", "phase", "closed", "restore_failed"}
	for i in 0 ..< 10 {
		testing.expect(t, pol.status_name(statuses[i]) == status_wire[i], "status wire spelling matches Quint")
	}
	causes := [9]pol.Cause{.None, .Unavailable, .Setup, .Cancel, .Complete, .Timeout, .Fault, .Close, .Restore_Failed}
	cause_wire := [9]string{"none", "unavailable", "setup", "cancel", "complete", "timeout", "fault", "closed", "restore_failed"}
	for i in 0 ..< 9 {
		testing.expect(t, pol.cause_name(causes[i]) == cause_wire[i], "cause wire spelling matches Quint")
	}
	ops := [9]pol.Op{.Init, .Begin, .Sample, .Cancel, .Close, .Finish, .Fault, .Timeout, .New}
	op_wire := [9]string{"init", "begin", "sample", "cancel", "close", "finish", "fault", "timeout", "new"}
	for i in 0 ..< 9 {
		testing.expect(t, pol.op_name(ops[i]) == op_wire[i], "op wire spelling matches Quint")
	}
	closed_st, closed_st_ok := pol.parse_status("closed")
	closed_cs, closed_cs_ok := pol.parse_cause("closed")
	testing.expect(t, closed_st_ok && closed_st == .Closed && closed_cs_ok && closed_cs == .Close, "\"closed\" is both a status and a cause")
	testing.expect(t, i64(pol.Effect.None) == 0 && i64(pol.Effect.Redraw) == 1 && i64(pol.Effect.Move_Redraw) == 2, "effect codes 0..2 match Quint")
	testing.expect(t, i64(pol.Effect.Restore_Redraw) == 3 && i64(pol.Effect.Release) == 4 && i64(pol.Effect.Undo_Release) == 5, "effect codes 3..5 match Quint")
	r := step(pol.zero_state(), seed_act(.Begin))
	testing.expect(t, pol.status_name(r.status) == "pending" && pol.phase_name(r.state.phase) == "seeking", "begin from zero state reports pending/seeking on the wire")
}

// ---- fresh boundary matrix against an independent oracle ---------------------------
// Exhaustive small cross-product for Lean fresh, with the expected verdict
// re-derived from the Fixture.lean clause as an implication chain rather
// than by calling fresh: 0 < baseRev, baseRev <= rev, changed geometry
// needs baseRev < rev, and floorSeq < seq. The u32 sequence ceiling is
// included because Sample.seq is a u64 Nat in Lean even though the
// transition carries u32 sequences: seq = max(u32)+1 must be fresh.

@(test)
fresh_boundary_matrix_independent_oracle :: proc(t: ^testing.T) {
	accepted := 0
	rejected := 0
	for base_rev in ([?]u64{0, 1, 2}) {
		for rev in ([?]u64{0, 1, 2, 3}) {
			for changed in ([?]bool{false, true}) {
				for floor_seq in ([?]u64{0, 9, max(u64) - 1}) {
					for seq in ([?]u64{0, 9, 10, max(u64)}) {
						s := good_sample()
						s.base_rev = base_rev
						s.rev = rev
						s.changed = changed
						s.floor_seq = floor_seq
						s.seq = seq
						want_fresh := base_rev > 0 && base_rev <= rev && (!changed || base_rev < rev) && floor_seq < seq
						testing.expect(t, pol.fresh(s) == want_fresh, "fresh matches the Lean clause on the boundary matrix")
						testing.expect(t, pol.ready(s) == want_fresh, "ready tracks fresh exactly when every other clause holds")
						if want_fresh {
							accepted += 1
						} else {
							rejected += 1
						}
					}
				}
			}
		}
	}
	testing.expect(t, accepted > 0 && rejected > 0, "fresh matrix is non-vacuous in both verdicts")
	ceil := good_sample()
	ceil.floor_seq = u64(max(u32))
	ceil.seq = u64(max(u32)) + 1
	testing.expect(t, pol.fresh(ceil) && pol.ready(ceil), "seq past the u32 ceiling is fresh at the Lean layer")
	ceil.seq = u64(max(u32))
	testing.expect(t, !pol.fresh(ceil), "seq equal to the u32 ceiling floor is stale")
}

// ---- ownership: nil reject synthesis and terminal isolation between leases --------
// reject(nil, st) synthesises a zero report carrying only the status, for
// every Status value. Two fixtures faked active on the same window token
// are independent leases: terminalize on one must drop only its own
// token/active/report and leave the other's lease, token and stored
// report byte-for-byte intact.

@(test)
ownership_reject_nil_and_terminal_isolation :: proc(t: ^testing.T) {
	all_statuses := [14]Status{.None, .Invalid, .Unsupported, .Owner, .Thread, .Busy, .Phase, .Pending, .Ready, .Retry, .Restoring, .Restored, .Restore_Failed, .Closed}
	for st in all_statuses {
		rep := reject(nil, st)
		testing.expect(t, rep.status == st && rep.phase == .Idle && rep.cause == .None, "nil reject carries only the requested status")
		testing.expect(t, !rep.active && !rep.verified && !rep.captured_valid && rep.generation == 0 && rep.requested_scale == 0, "nil reject synthesises the zero report")
	}
	w: win.Window
	first: Fixture
	second: Fixture
	first.self = &first
	second.self = &second
	first.active = true
	second.active = true
	first.token = rawptr(&w)
	second.token = rawptr(&w)
	first.generation = 3
	second.generation = 5
	second.last_report = Report{status = .Ready, generation = 5, verified = true, pixel_w = 640, begin_diag = 32}
	term := terminalize(&first, Report{status = .Restore_Failed, generation = 3, begin_diag = 7})
	testing.expect(t, term.status == .Restore_Failed && !term.active && first.terminal && first.token == nil, "terminalize drops the first lease")
	testing.expect(t, second.active && !second.terminal && second.token == rawptr(&w), "second lease on the same token survives terminalize")
	testing.expect(t, second.generation == 5 && second.last_report.status == .Ready && second.last_report.verified && second.last_report.pixel_w == 640 && second.last_report.begin_diag == 32, "second lease report is untouched")
	testing.expect(t, first.last_report.begin_diag == 7 && first.last_report.generation == 3, "first lease stores its terminal report")
}

// ---- directed replay observed on the wire ------------------------------------------
// The six directed Quint runs asserted through their wire status names,
// the exact strings the typed-ITF replay compares against scale.qnt
// status values at every step. Round trip must read
// pending/ready/restoring/restored/idle; the stale run must read
// pending/retry/retry/restoring/retry/restore_failed.

@(test)
directed_replay_wire_status_sequence :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	testing.expect(t, pol.status_name(r.status) == "pending", "round trip wire step 0")
	r = step(r.state, seed_act(.Sample))
	testing.expect(t, pol.status_name(r.status) == "ready", "round trip wire step 1")
	r = step(r.state, pol.Act{op = .Finish})
	testing.expect(t, pol.status_name(r.status) == "restoring" && pol.cause_name(r.state.cause) == "complete", "round trip wire step 2")
	home := seed_act(.Sample)
	home.backing = 1
	home.px = 3
	home.py = 2
	home.original = true
	home.rev = 3
	home.seq = 3
	r = step(r.state, home)
	testing.expect(t, pol.status_name(r.status) == "restored" && pol.phase_name(r.state.phase) == "verified", "round trip wire step 3")
	r = step(r.state, pol.Act{op = .New})
	testing.expect(t, pol.status_name(r.status) == "idle" && pol.phase_name(r.state.phase) == "idle", "new-after-terminal wire resets to idle")
	s := step(pol.zero_state(), seed_act(.Begin))
	testing.expect(t, pol.status_name(s.status) == "pending", "stale wire step 0")
	stale_rev := seed_act(.Sample)
	stale_rev.rev = 1
	s = step(s.state, stale_rev)
	testing.expect(t, pol.status_name(s.status) == "retry", "stale wire step 1")
	s = step(s.state, seed_act(.Sample))
	testing.expect(t, pol.status_name(s.status) == "retry", "stale wire step 2")
	s = step(s.state, seed_act(.Sample))
	testing.expect(t, pol.status_name(s.status) == "restoring" && pol.cause_name(s.state.cause) == "timeout", "stale wire step 3 exhausts into timeout rollback")
	no_orig := seed_act(.Sample)
	no_orig.backing = 1
	no_orig.px = 3
	no_orig.py = 2
	no_orig.original = false
	no_orig.rev = 3
	no_orig.seq = 3
	s = step(s.state, no_orig)
	testing.expect(t, pol.status_name(s.status) == "retry", "stale wire step 4 non-original home sample retries")
	s = step(s.state, pol.Act{op = .Timeout})
	testing.expect(t, pol.status_name(s.status) == "restore_failed" && pol.phase_name(s.state.phase) == "failed", "stale wire step 5 aborts restore")
}

// ---- allocation failure over the wire-name, fresh-matrix and isolation paths -------
// The exact wire spellings, one fresh-boundary verdict per clause and the
// nil-reject synthesis under total allocation failure: captured verdicts
// stay correct with exactly one (probe) attempt and zero successes.

@(test)
allocation_failure_wire_fresh_and_isolation :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	wire_ok := pol.op_name(.Begin) == "begin" && pol.status_name(.Pending) == "pending" && pol.cause_name(.Close) == "closed" && pol.phase_name(.Seeking) == "seeking"
	op_back, op_ok := pol.parse_op("begin")
	st_back, st_ok := pol.parse_status("pending")
	_, cross_ok := pol.parse_op("pending")
	effect_ok := i64(pol.Effect.Move_Redraw) == 2 && i64(pol.Effect.Undo_Release) == 5
	eq_rev := good_sample()
	eq_rev.rev = eq_rev.base_rev
	changed_eq := pol.fresh(eq_rev)
	eq_rev.changed = false
	unchanged_eq := pol.fresh(eq_rev)
	ceil := good_sample()
	ceil.floor_seq = u64(max(u32))
	ceil.seq = u64(max(u32)) + 1
	ceil_fresh := pol.fresh(ceil)
	nil_rep := reject(nil, .Busy)
	nil_ok := nil_rep.status == .Busy && nil_rep.generation == 0 && !nil_rep.active && !nil_rep.verified
	w: win.Window
	keep: Fixture
	keep.self = &keep
	keep.active = true
	keep.token = rawptr(&w)
	keep.generation = 5
	keep.last_report = Report{status = .Ready, generation = 5, verified = true}
	drop: Fixture
	drop.self = &drop
	drop.active = true
	drop.token = rawptr(&w)
	drop.generation = 3
	_ = terminalize(&drop, Report{status = .Closed, generation = 3})
	keep_ok := keep.active && !keep.terminal && keep.token == rawptr(&w) && keep.last_report.verified
	begin_r := step(pol.zero_state(), seed_act(.Begin))
	wire_begin_ok := pol.status_name(begin_r.status) == "pending"
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "wire/fresh/isolation paths must not allocate")
	testing.expect(t, wire_ok && op_ok && op_back == .Begin && st_ok && st_back == .Pending && !cross_ok && effect_ok, "wire verdicts under allocation failure")
	testing.expect(t, !changed_eq && unchanged_eq && ceil_fresh, "fresh boundary verdicts under allocation failure")
	testing.expect(t, nil_ok && keep_ok && wire_begin_ok, "ownership and begin wire verdicts under allocation failure")
}

// ---- consumer timeout leg-budget regression -------------------------------------
// Regression pin for the eighth verify run: the consumer began at the
// first settled publication, inside the freshly fronted window's layout
// settling, and the seek leg burned its three resolved samples on
// superseded/incoherent early samples, ending `Restored cause=Timeout`
// with `presented=0`. The settled contrast (one valid sample then
// Ready) and the last-attempt boundary are pinned alongside the exact
// budget: rejected samples step left 3,2,1, exhaustion rolls back with
// a fresh restore-leg budget (left 3), and a valid sample lands at 0.

@(test)
consumer_timeout_leg_budget_regression :: proc(t: ^testing.T) {
	r := step(pol.zero_state(), seed_act(.Begin))
	testing.expect(t, r.status == .Pending && r.state.phase == .Seeking && r.state.left == 3, "seek leg starts with three attempts")
	bad := seed_act(.Sample)
	bad.coherent = false
	bad.seq = 2
	r = step(r.state, bad)
	testing.expect(t, r.status == .Retry && r.state.left == 2 && r.state.phase == .Seeking, "first incoherent sample consumes one attempt")
	bad.seq = 3
	r = step(r.state, bad)
	testing.expect(t, r.status == .Retry && r.state.left == 1 && r.state.phase == .Seeking, "second incoherent sample consumes one attempt")
	bad.seq = 4
	r = step(r.state, bad)
	testing.expect(t, pol.status_name(r.status) == "restoring" && r.state.left == 3 && r.state.phase == .Restoring, "third incoherent sample exhausts the seek leg into a fresh restore budget")
	testing.expect(t, r.state.cause == .Timeout && pol.cause_name(r.state.cause) == "timeout", "exhaustion rolls back with cause timeout")
	r = step(r.state, fx_home(3, 5, true))
	testing.expect(t, r.status == .Restored && r.state.phase == .Verified && r.state.cause == .Timeout && r.effect == .Release, "timeout rollback frame verifies restored")
	// Settled contrast: a valid first sample reaches Ready with budget spare.
	s := step(pol.zero_state(), seed_act(.Begin))
	s = step(s.state, seed_act(.Sample))
	testing.expect(t, s.status == .Ready && s.state.phase == .Held && s.state.left == 0, "valid first sample reaches Ready")
	// Two rejected samples still leave the last attempt usable.
	u := step(pol.zero_state(), seed_act(.Begin))
	hidden := seed_act(.Sample)
	hidden.shown = false
	hidden.seq = 2
	u = step(u.state, hidden)
	hidden.seq = 3
	u = step(u.state, hidden)
	testing.expect(t, u.status == .Retry && u.state.left == 1, "two unshown samples leave one attempt")
	last := seed_act(.Sample)
	last.rev = 3
	last.seq = 4
	u = step(u.state, last)
	testing.expect(t, u.status == .Ready && u.state.left == 0, "valid sample on the last attempt reaches Ready")
}

@(test)
timeout_state_copy_isolation :: proc(t: ^testing.T) {
	// State is a value: advancing a copy to timeout must not move the
	// original, and stepping the original must be pure and repeatable.
	base := step(pol.zero_state(), seed_act(.Begin)).state
	clone := base
	bad := seed_act(.Sample)
	bad.coherent = false
	bad.seq = 2
	first := step(clone, bad)
	clone = first.state
	bad.seq = 3
	clone = step(clone, bad).state
	bad.seq = 4
	clone = step(clone, bad).state
	testing.expect(t, clone.phase == .Restoring && clone.cause == .Timeout && clone.left == 3, "copy exhausts into timeout rollback")
	testing.expect(t, base.phase == .Seeking && base.left == 3 && base.cause == .None, "original state is untouched by the copy")
	again := step(base, seed_act(.Sample))
	testing.expect(t, again.status == .Ready && again.state.phase == .Held, "original still reaches Ready")
	repeat := step(base, seed_act(.Sample))
	testing.expect(t, repeat.status == again.status && repeat.state == again.state && repeat.effect == again.effect, "stepping the same value state is deterministic")
	testing.expect(t, base.phase == .Seeking && base.left == 3, "repeated steps leave the input state pure")
}

@(test)
allocation_failure_timeout_regression :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	r := step(pol.zero_state(), seed_act(.Begin))
	bad := seed_act(.Sample)
	bad.coherent = false
	bad.seq = 2
	r = step(r.state, bad)
	left1 := r.state.left
	bad.seq = 3
	r = step(r.state, bad)
	left2 := r.state.left
	bad.seq = 4
	r = step(r.state, bad)
	timed_out := r.state.phase == .Restoring && r.state.cause == .Timeout && r.state.left == 3
	r = step(r.state, fx_home(3, 5, true))
	restored_ok := r.status == .Restored && r.state.phase == .Verified && r.state.cause == .Timeout
	settled := step(pol.zero_state(), seed_act(.Begin))
	settled = step(settled.state, seed_act(.Sample))
	settled_ok := settled.status == .Ready && settled.state.left == 0
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "timeout regression paths must not allocate")
	testing.expect(t, left1 == 2 && left2 == 1 && timed_out && restored_ok, "timeout leg budget under allocation failure")
	testing.expect(t, settled_ok, "settled ready path under allocation failure")
}

@(test)
restore_leg_exhaustion_after_finish :: proc(t: ^testing.T) {
	// Moved leg: Finish opens a fresh three-attempt restore budget, and
	// exhausting it aborts (Restore_Failed/Failed) rather than rolling
	// back again, preserving the Complete cause and undoing the move.
	r := step(pol.zero_state(), seed_act(.Begin))
	r = step(r.state, seed_act(.Sample))
	testing.expect(t, r.status == .Ready && r.state.phase == .Held && r.state.moved, "moved leg reaches Ready")
	r = step(r.state, pol.Act{op = .Finish})
	testing.expect(t, r.status == .Restoring && r.state.phase == .Restoring && r.state.left == 3 && r.state.cause == .Complete && r.effect == .Restore_Redraw, "Finish opens a fresh restore budget")
	r = step(r.state, fx_home(3, 3, false))
	testing.expect(t, r.status == .Retry && r.state.left == 2 && r.state.phase == .Restoring, "first invalid home consumes one restore attempt")
	r = step(r.state, fx_home(3, 4, false))
	testing.expect(t, r.status == .Retry && r.state.left == 1 && r.state.phase == .Restoring, "second invalid home leaves one restore attempt")
	r = step(r.state, fx_home(3, 5, false))
	testing.expect(t, r.status == .Restore_Failed && r.state.phase == .Failed && r.state.left == 0 && r.state.cause == .Complete && r.effect == .Undo_Release, "third invalid home exhausts the restore leg, preserving cause and undoing the move")
	reset := step(r.state, pol.Act{op = .New})
	testing.expect(t, reset.status == .Idle && reset.state == pol.zero_state(), "Failed resets only via New")
	// Unmoved leg: the same exhaustion releases without an undo.
	a1 := seed_act(.Begin)
	a1.want = 1
	u := step(pol.zero_state(), a1)
	u = step(u.state, fx_home(1, 2, true))
	testing.expect(t, u.status == .Ready && !u.state.moved, "same-scale leg reaches Ready unmoved")
	u = step(u.state, pol.Act{op = .Finish})
	testing.expect(t, u.status == .Restoring && u.state.left == 3 && u.effect == .Redraw, "unmoved Finish redraws without a restore move")
	u = step(u.state, fx_home(2, 3, false))
	u = step(u.state, fx_home(2, 4, false))
	u = step(u.state, fx_home(2, 5, false))
	testing.expect(t, u.status == .Restore_Failed && u.state.phase == .Failed && u.effect == .Release && u.state.cause == .Complete, "unmoved restore exhaustion releases without undo")
}

@(test)
restore_leg_axis_counterexamples :: proc(t: ^testing.T) {
	// Each invalid home below differs from a valid home in exactly one
	// axis group (pixel height, pixel width, backing) while shown,
	// coherent, original, revision and sequence all stay valid, so
	// each observe axis clause is load-bearing on the restore leg.
	r := step(pol.zero_state(), seed_act(.Begin))
	r = step(r.state, seed_act(.Sample))
	r = step(r.state, pol.Act{op = .Finish})
	bad_py := fx_home(3, 3, true)
	bad_py.py = 3
	r = step(r.state, bad_py)
	testing.expect(t, r.status == .Retry && r.state.left == 2, "home with wrong pixel height consumes one restore attempt")
	bad_px := fx_home(3, 4, true)
	bad_px.px = 4
	r = step(r.state, bad_px)
	testing.expect(t, r.status == .Retry && r.state.left == 1, "home with wrong pixel width consumes one restore attempt")
	bad_backing := fx_home(3, 5, true)
	bad_backing.backing = 2
	bad_backing.px = 6
	bad_backing.py = 4
	r = step(r.state, bad_backing)
	testing.expect(t, r.status == .Restore_Failed && r.state.phase == .Failed && r.effect == .Undo_Release, "home at the sought scale is not the original backing")
}

@(test)
restore_exhaustion_copy_isolation :: proc(t: ^testing.T) {
	base_r := step(pol.zero_state(), seed_act(.Begin))
	base_r = step(base_r.state, seed_act(.Sample))
	base_r = step(base_r.state, pol.Act{op = .Finish})
	base := base_r.state
	clone := base
	clone = step(clone, fx_home(3, 3, false)).state
	clone = step(clone, fx_home(3, 4, false)).state
	exhausted := step(clone, fx_home(3, 5, false))
	testing.expect(t, exhausted.status == .Restore_Failed && exhausted.state.phase == .Failed, "copy exhausts its restore leg")
	testing.expect(t, base.phase == .Restoring && base.left == 3 && base.cause == .Complete, "original restoring state is untouched by copy exhaustion")
	done := step(base, fx_home(3, 3, true))
	testing.expect(t, done.status == .Restored && done.state.phase == .Verified && done.state.cause == .Complete, "original still reaches Restored")
	repeat := step(base, fx_home(3, 3, true))
	testing.expect(t, repeat == done && base.phase == .Restoring && base.left == 3, "stepping the original is pure and repeatable")
}

@(test)
allocation_failure_restore_exhaustion :: proc(t: ^testing.T) {
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	r := step(pol.zero_state(), seed_act(.Begin))
	r = step(r.state, seed_act(.Sample))
	r = step(r.state, pol.Act{op = .Finish})
	r = step(r.state, fx_home(3, 3, false))
	left1 := r.state.left
	r = step(r.state, fx_home(3, 4, false))
	left2 := r.state.left
	r = step(r.state, fx_home(3, 5, false))
	exhausted_ok := r.status == .Restore_Failed && r.state.phase == .Failed && r.state.cause == .Complete && r.effect == .Undo_Release
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "restore exhaustion paths must not allocate")
	testing.expect(t, left1 == 2 && left2 == 1 && exhausted_ok, "restore exhaustion verdicts under allocation failure")
}

// ---- adapter ops seam: deterministic lifecycle tests --------------------------
// Fake ops drive begin/observe_draw/poll/finish/cancel/close/apply_result/
// resolve_sample without any real window, on any test thread: the seam
// injects the main-thread verdict and the monotonic clock, records the
// ordered native effects, and counts retain/release balance. These are
// the fault-injection/adapter tests the design requires (both
// directions, no move, stale samples, wrong pixels, partial move, early
// close, wrong owner/thread, reentry, cancellation, timeout).

fw_snap_sentinel: int
fw_draw_sentinel: int
fw_tex_sentinel: int
fw_key_sentinel: int
fw_timer_sentinel: int
fw_block_sentinel: int

Fake_World :: struct {
	main_ok:            bool,
	base:               time.Time,
	advanced:           time.Duration,
	metrics:            win.Metrics,
	metrics_ok:         bool,
	gpu:                win.Gpu_Snapshot,
	snap:               Native_Snap,
	screens_store:      [20]pol.Screen_Info,
	n_screens:          int,
	backing_w:          f64,
	backing_h:          f64,
	presented:          f64,
	presented_supported: bool,
	drawable:           Id,
	texture:            Id,
	key_id:             Id,
	tex_w:              u64,
	tex_h:              u64,
	retains:            int,
	rel_drawable:       int,
	rel_key:            int,
	requests:           int,
	set_frames:         int,
	invalidates:        int,
	make_keys:          int,
	log_codes:          [64]int,
	log_len:            int,
	fail_set:           bool,
	dead_after_set:     bool,
	snap_dead:          bool,
	bump_on_set:        bool,
}

fw_record :: proc(w: ^Fake_World, code: int) {
	if w.log_len < len(w.log_codes) {
		w.log_codes[w.log_len] = code
		w.log_len += 1
	}
}

fw_log_index :: proc(w: ^Fake_World, code: int) -> int {
	for i in 0 ..< w.log_len {
		if w.log_codes[i] == code {
			return i
		}
	}
	return -1
}

fw_main :: proc(user: rawptr) -> bool {
	return (^Fake_World)(user).main_ok
}

fw_now :: proc(user: rawptr) -> time.Time {
	return (^Fake_World)(user).base
}

fw_since :: proc(user: rawptr, t: time.Time) -> time.Duration {
	return time.since(t) + (^Fake_World)(user).advanced
}

fw_metrics :: proc(user: rawptr, w: ^win.Window) -> (win.Metrics, bool) {
	fw := (^Fake_World)(user)
	return fw.metrics, fw.metrics_ok
}

fw_gpu_op :: proc(user: rawptr, w: ^win.Window) -> win.Gpu_Snapshot {
	return (^Fake_World)(user).gpu
}

fw_snap_op :: proc(user: rawptr, w: ^win.Window, key: Id) -> Native_Snap {
	fw := (^Fake_World)(user)
	s := fw.snap
	if fw.snap_dead {
		s.win_ptr = nil
	}
	return s
}

fw_screens_op :: proc(user: rawptr, key: Id, out: []pol.Screen_Info) -> int {
	fw := (^Fake_World)(user)
	n := min(fw.n_screens, len(out))
	for i in 0 ..< n {
		out[i] = fw.screens_store[i]
	}
	return fw.n_screens
}

fw_backing_op :: proc(user: rawptr, w: ^win.Window) -> NS.Size {
	fw := (^Fake_World)(user)
	return NS.Size{NS.Float(fw.backing_w), NS.Float(fw.backing_h)}
}

fw_set_frame_op :: proc(user: rawptr, w: ^win.Window, frame: pol.Rect) {
	fw := (^Fake_World)(user)
	fw_record(fw, 1)
	fw.set_frames += 1
	if fw.bump_on_set {
		fw.metrics.revision += 4
		fw.gpu.submitted += 8
	}
	if fw.fail_set {
		return
	}
	fw.snap.frame = frame
	for s in fw.screens_store[:min(fw.n_screens, 20)] {
		if pol.rect_contains(s.frame, frame) {
			fw.snap.screen_id = s.id
			fw.snap.screen_ok = true
			fw.snap.backing = f64(s.backing)
			fw.snap.drawable_w = frame.w * f64(s.backing)
			fw.snap.drawable_h = frame.h * f64(s.backing)
			fw.backing_w = frame.w * f64(s.backing)
			fw.backing_h = frame.h * f64(s.backing)
			break
		}
	}
	if fw.dead_after_set {
		fw.snap_dead = true
	}
}

fw_request_op :: proc(user: rawptr, w: ^win.Window) {
	fw := (^Fake_World)(user)
	fw_record(fw, 2)
	fw.requests += 1
}

fw_drawable_op :: proc(user: rawptr, w: ^win.Window) -> Id {
	fw := (^Fake_World)(user)
	fw_record(fw, 3)
	return fw.drawable
}

fw_attach_op :: proc(user: rawptr, frame: win.Frame) -> Id {
	return (^Fake_World)(user).texture
}

fw_dtex_op :: proc(user: rawptr, d: Id) -> Id {
	return (^Fake_World)(user).texture
}

fw_texext_op :: proc(user: rawptr, tex: Id) -> (u64, u64, bool) {
	fw := (^Fake_World)(user)
	return fw.tex_w, fw.tex_h, fw.texture != nil
}

fw_presented_op :: proc(user: rawptr, d: Id) -> f64 {
	return (^Fake_World)(user).presented
}

fw_presented_ok_op :: proc(user: rawptr, d: Id) -> bool {
	return (^Fake_World)(user).presented_supported
}

fw_retain_op :: proc(user: rawptr, o: Id) {
	fw := (^Fake_World)(user)
	fw_record(fw, 4)
	fw.retains += 1
}

fw_release_op :: proc(user: rawptr, o: Id) {
	fw := (^Fake_World)(user)
	fw_record(fw, 5)
	if o == fw.key_id {
		fw.rel_key += 1
	} else {
		fw.rel_drawable += 1
	}
}

fw_invalidate_op :: proc(user: rawptr, o: Id) {
	fw := (^Fake_World)(user)
	fw_record(fw, 6)
	fw.invalidates += 1
}

fw_make_key_op :: proc(user: rawptr) -> Id {
	fw := (^Fake_World)(user)
	fw.make_keys += 1
	return fw.key_id
}

fw_setup :: proc(f: ^Fixture, w: ^Fake_World) {
	w^ = Fake_World {
		main_ok             = true,
		base                = time.now(),
		metrics_ok          = true,
		presented_supported = true,
		drawable            = to_id(rawptr(&fw_draw_sentinel)),
		texture             = to_id(rawptr(&fw_tex_sentinel)),
		key_id              = to_id(rawptr(&fw_key_sentinel)),
		tex_w               = 320,
		tex_h               = 180,
		backing_w           = 320,
		backing_h           = 180,
	}
	w.metrics = win.Metrics{width = 320, height = 180, scale = 1, pixel_w = 320, pixel_h = 180, revision = 1}
	w.gpu = win.Gpu_Snapshot{submitted = 0, finished = 0, completed = 0, failed = 0, settled = true}
	w.snap = Native_Snap {
		win_ptr      = rawptr(&fw_snap_sentinel),
		screen_id    = 1,
		screen_ok    = true,
		backing      = 1,
		bounds       = pol.Rect{x = 0, y = 0, w = 320, h = 180},
		bounds_ok    = true,
		drawable_w   = 320,
		drawable_h   = 180,
		autoresize   = 0,
		auto_ok      = true,
		auto_resize  = true,
		visible      = true,
		hierarchy_ok = true,
	}
	w.snap.frame = pol.Rect{x = 0, y = 0, w = 320, h = 180}
	w.screens_store[0] = pol.Screen_Info{id = 1, backing = 1, backing_ok = true, visible = {0, 0, 1920, 1080}, frame = {0, 0, 1920, 1080}}
	w.screens_store[1] = pol.Screen_Info{id = 2, backing = 2, backing_ok = true, visible = {1920, 0, 1920, 1080}, frame = {1920, 0, 1920, 1080}}
	w.n_screens = 2
	f.ops = Ops {
		is_main          = fw_main,
		now              = fw_now,
		since            = fw_since,
		metrics          = fw_metrics,
		gpu              = fw_gpu_op,
		snap             = fw_snap_op,
		screens          = fw_screens_op,
		backing          = fw_backing_op,
		set_frame        = fw_set_frame_op,
		request_display  = fw_request_op,
		drawable         = fw_drawable_op,
		attach_texture   = fw_attach_op,
		drawable_texture = fw_dtex_op,
		texture_extent   = fw_texext_op,
		presented        = fw_presented_op,
		presented_ok     = fw_presented_ok_op,
		retain           = fw_retain_op,
		release          = fw_release_op,
		invalidate       = fw_invalidate_op,
		make_key         = fw_make_key_op,
	}
	f.ops_user = rawptr(w)
}

fw_publish :: proc(w: ^Fake_World, scale: int, revision: u64) {
	w.metrics.scale = f64(scale)
	w.metrics.pixel_w = 320 * scale
	w.metrics.pixel_h = 180 * scale
	w.metrics.revision = revision
	w.snap.backing = f64(scale)
	w.snap.drawable_w = f64(320 * scale)
	w.snap.drawable_h = f64(180 * scale)
	w.backing_w = f64(320 * scale)
	w.backing_h = f64(180 * scale)
	w.tex_w = u64(320 * scale)
	w.tex_h = u64(180 * scale)
}

fw_frame :: proc(sequence: u32, scale: int, revision: u64) -> win.Frame {
	return win.Frame {
		metrics = win.Metrics{width = 320, height = 180, scale = f64(scale), pixel_w = 320 * scale, pixel_h = 180 * scale, revision = revision},
		sequence = sequence,
	}
}

// Capture a draw at presentedTime 0, then present it with a settled
// GPU at the same sequence and publish the live tuple.
fw_present_draw :: proc(f: ^Fixture, win_: ^win.Window, w: ^Fake_World, sequence: u32, scale: int, revision: u64) {
	// Publish the live tuple and texture extent before the draw, as a
	// real draw at the new scale would: observe_draw validates the
	// drawable texture extent against the frame pixels, so publishing
	// only afterwards would reject every moved-scale draw.
	fw_publish(w, scale, revision)
	w.presented = 0
	_ = observe_draw(f, win_, fw_frame(sequence, scale, revision))
	w.presented = 3
	w.gpu.submitted = sequence
	w.gpu.finished = sequence
	w.gpu.completed = sequence
	w.gpu.failed = 0
	w.gpu.settled = true
	fw_publish(w, scale, revision)
}

fw_to_ready :: proc(t: ^testing.T, f: ^Fixture, win_: ^win.Window, w: ^Fake_World, sequence: u32, scale: int, revision: u64) {
	fw_present_draw(f, win_, w, sequence, scale, revision)
	rep := poll(f, win_)
	testing.expect(t, rep.status == .Ready, "adapter sample reaches Ready")
}

@(test)
adapter_lifecycle_no_move_and_move :: proc(t: ^testing.T) {
	// No-move (same scale) round trip through the full adapter.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Pending && rep.active && f.state.phase == .Seeking, "no-move begin opens seeking lease")
		testing.expect(t, f.generation == 1 && fw.make_keys == 1 && fw.set_frames == 0, "lease consumes one generation and one key")
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		testing.expect(t, f.candidate != nil && fw.retains == 1, "draw retains exactly one candidate")
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Ready && f.state.phase == .Held, "no-move sample reaches Ready")
		testing.expect(t, f.candidate == nil && fw.rel_drawable == 1, "candidate released promptly at Ready")
		testing.expect(t, f.held_valid && f.held_seq == 1 && f.held_presented == 3, "held witness kept by value after release")
		rep = finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Complete, "finish revalidates held witness and restores")
		fw_present_draw(&f, &win_, &fw, 2, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Complete, "no-move restore verifies")
		testing.expect(t, fw.retains == 2 && fw.rel_drawable == 2 && fw.rel_key == 1, "retain/release balanced on terminal")
		rep = close(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified, "close preserves the terminal restored report")
	}
	// Move to the 2x display and restore, with ordered effects.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		rep := begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Pending && f.moved_attempted && fw.set_frames == 1, "move begin sets the target frame once")
		testing.expect(t, fw_log_index(&fw, 1) == 0 && fw_log_index(&fw, 2) > 0, "move precedes the redraw request")
		fw_to_ready(t, &f, &win_, &fw, 1, 2, 2)
		testing.expect(t, f.candidate == nil && fw.rel_drawable == 1, "moved candidate released at Ready")
		rep = finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Complete && fw.set_frames == 2, "finish restores the original frame")
		fw_present_draw(&f, &win_, &fw, 2, 1, 3)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Complete, "moved restore verifies at the original")
		testing.expect(t, fw.retains == 2 && fw.rel_drawable == 2 && fw.rel_key == 1, "moved retain/release balanced")
	}
}

@(test)
adapter_retry_release_and_unmoved_restore_failure :: proc(t: ^testing.T) {
	win_: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	_ = begin(&f, &win_, 1)
	// Wrong live pixels: the resolved sample is rejected (Retry).
	fw_present_draw(&f, &win_, &fw, 1, 1, 1)
	fw.metrics.pixel_w = 319
	rep := poll(&f, &win_)
	testing.expect(t, rep.status == .Retry && f.state.left == 2, "wrong-pixel sample consumes one attempt")
	testing.expect(t, f.candidate == nil && fw.rel_drawable == fw.retains, "Retry releases the resolved candidate immediately")
	// The next poll before any new draw must not burn another attempt
	// on the stale sequence.
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Pending && f.state.left == 2, "stale candidate is not re-evaluated after Retry")
	fw_to_ready(t, &f, &win_, &fw, 2, 1, 1)
	rep = finish(&f, &win_)
	testing.expect(t, rep.status == .Restoring && rep.cause == .Complete, "finish opens the restore leg")
	// Exhaust the unmoved restore leg with wrong-scale samples: the
	// terminal report must be Restore_Failed/unverified, never a
	// fabricated verified restore.
	for seq in ([?]u32{3, 4, 5}) {
		fw_present_draw(&f, &win_, &fw, seq, 2, 2)
		rep = poll(&f, &win_)
	}
	testing.expect(t, rep.status == .Restore_Failed && !rep.verified && rep.cleanup == .Restore_Failed, "unmoved restore exhaustion is Restore_Failed, not Restored")
	testing.expect(t, rep.phase == .Failed && fw.rel_drawable == fw.retains, "exhaustion terminalizes with balanced retains")
	testing.expect(t, fw.set_frames == 0, "unmoved leg never sets a frame")
}

@(test)
adapter_unavailable_and_partial_setup :: proc(t: ^testing.T) {
	// Unavailable: no 2x screen; recovery presentation verifies.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.n_screens = 1
		rep := begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Unavailable && rep.active, "unavailable opens recovery restoring")
		testing.expect(t, fw.set_frames == 0 && !f.moved_attempted, "unavailable attempts no move")
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Unavailable && rep.source == .None, "unavailable recovery verifies with source none")
	}
	// Partial setup: the setter readback fails, fences are refreshed
	// from the bumped publication before rollback, then restore works.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.fail_set = true
		fw.bump_on_set = true
		rep := begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Setup, "partial setup rolls back with Setup cause")
		testing.expect(t, f.state.base_rev == 5 && f.state.floor_seq >= 8, "fences refreshed before undo, not the pre-move counters")
		fw.fail_set = false
		fw.bump_on_set = false
		fw_present_draw(&f, &win_, &fw, 17, 1, 9)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Setup, "partial setup restore verifies")
	}
}

@(test)
adapter_begin_guards :: proc(t: ^testing.T) {
	// A manually scaled view (autoResizeDrawable=false) is rejected at
	// begin with no lease, even though its sizes agree: Unsupported,
	// no generation consumed, no key retained, no move, and a prior
	// terminal report preserved exactly.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.snap.auto_resize = false
		f.generation = 41
		f.last_report = Report{status = .Restored, verified = true, generation = 41}
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && !rep.active, "manual scaling rejects at begin")
		testing.expect(t, (rep.begin_diag & 1024) != 0, "manual scaling sets diag bit 1024")
		testing.expect(t, f.generation == 41 && fw.make_keys == 0 && fw.set_frames == 0 && f.key_string == nil && f.token == nil && !f.active, "manual-scaling rejection consumes no generation, key or lease")
		testing.expect(t, f.last_report.status == .Restored && f.last_report.verified && f.last_report.generation == 41, "manual-scaling rejection preserves the prior terminal report")
		// The same rejection applies when a move would be required.
		rep = begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Unsupported && !rep.active && fw.set_frames == 0, "manual scaling rejects a moved begin too")
	}
	// Unqueryable automatic sizing state is unsupported; a queryable
	// enabled value (the window-owned MTKView default is true) is saved
	// and required unchanged, so flipping it to false mid-leg (manual
	// scaling switched on) is incoherent.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.snap.auto_ok = false
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && !rep.active && fw.set_frames == 0 && fw.make_keys == 0, "unqueryable autoResizeDrawable rejects with no lease, key or move")
	}
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.snap.auto_resize = false
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 64) != 0, "true->false auto sizing flip mid-leg is incoherent")
	}
	// Backing-converted size disagreeing with published pixels.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.backing_w = 999
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && !rep.active, "backing size mismatch rejects")
	}
	// Published tuple violating exact axis equality.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.metrics.pixel_w = 641
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && rep.begin_diag == 210, "axis-inconsistent publication rejects")
		// A failed begin validation changes nothing: a prior terminal
		// report, the generation, the key and the (unopened) lease are
		// all preserved exactly.
		f.generation = 41
		f.last_report = Report{status = .Restored, verified = true, generation = 41}
		rep = begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && rep.begin_diag == 210 && !rep.active, "repeated axis-inconsistent begin rejects")
		testing.expect(t, f.generation == 41 && fw.make_keys == 0 && f.key_string == nil && f.token == nil && !f.active, "failed validation consumes no generation and retains no key")
		testing.expect(t, f.last_report.status == .Restored && f.last_report.verified && f.last_report.generation == 41, "failed validation preserves the prior terminal report")
	}
	// Truncated screen enumeration (> MAX_SCREENS).
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.n_screens = MAX_SCREENS + 1
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && !rep.active, "truncated enumeration rejects at begin")
	}
	// Changed leg at max revision can never advance: Invalid, no lease.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.metrics.revision = max(u64)
		rep := begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Invalid && !rep.active && f.generation == 0 && fw.set_frames == 0, "changed max-revision begin fails closed")
	}
	// Unpublished metrics: retryable Pending, no generation or key.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fw.metrics_ok = false
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Pending && !rep.active && f.generation == 0 && fw.make_keys == 0 && f.key_string == nil, "unpublished begin consumes nothing")
	}
	// Invalid scale and generation exhaustion preserve a prior
	// terminal report and consume nothing.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		f.generation = 41
		f.last_report = Report{status = .Restored, verified = true, generation = 41}
		rep := begin(&f, &win_, 3)
		testing.expect(t, rep.status == .Invalid && f.generation == 41 && fw.make_keys == 0 && fw.set_frames == 0, "invalid scale consumes no generation or key")
		testing.expect(t, f.last_report.status == .Restored && f.last_report.verified, "invalid scale does not destroy the prior terminal report")
		f.generation = max(u64)
		rep = begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Invalid && f.generation == max(u64) && fw.make_keys == 0, "generation exhaustion is checked Invalid")
	}
	// Presentation evidence: unsupported or already-presented drawables
	// are never retained as candidates.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw.presented_supported = false
		fw.presented = 0
		_ = observe_draw(&f, &win_, fw_frame(1, 1, 1))
		testing.expect(t, f.candidate == nil && fw.retains == 0, "missing presentedTime support fails closed")
		fw.presented_supported = true
		fw.presented = 2
		_ = observe_draw(&f, &win_, fw_frame(1, 1, 1))
		testing.expect(t, f.candidate == nil && fw.retains == 0, "already-presented drawable is not a candidate")
		fw.presented = 0
		_ = observe_draw(&f, &win_, fw_frame(1, 1, 1))
		testing.expect(t, f.candidate != nil && fw.retains == 1 && fw.rel_drawable == 0, "initially unpresented drawable is retained")
	}
	// Truncated enumeration during a sample forces incoherence.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.n_screens = MAX_SCREENS + 1
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 4096) != 0, "truncated sample enumeration is incoherent")
	}
}

@(test)
adapter_gates_deterministic :: proc(t: ^testing.T) {
	win_: win.Window
	win2: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	// Off-main-thread (injected): Thread with no native effects.
	fw.main_ok = false
	rep := begin(&f, &win_, 1)
	testing.expect(t, rep.status == .Thread && fw.log_len == 0 && fw.set_frames == 0, "off-main begin has no effects")
	testing.expect(t, !install_tick(&f, &win_, nil, nil), "off-main install_tick refuses")
	fw.main_ok = true
	// Inactive fixture: Phase at every entry point.
	testing.expect(t, poll(&f, &win_).status == .Phase, "inactive poll is Phase")
	testing.expect(t, finish(&f, &win_).status == .Phase, "inactive finish is Phase")
	testing.expect(t, cancel(&f, &win_).status == .Phase, "inactive cancel is Phase")
	// Copied fixture (self points elsewhere): Owner.
	other: Fixture
	f.self = &other
	testing.expect(t, poll(&f, &win_).status == .Owner, "copied fixture is Owner")
	f.self = &f
	// Busy (reentrant): Busy at every entry point.
	f.busy = true
	testing.expect(t, poll(&f, &win_).status == .Busy, "busy poll is Busy")
	testing.expect(t, begin(&f, &win_, 1).status == .Busy, "busy begin is Busy")
	testing.expect(t, close(&f, &win_).status == .Busy, "busy close is Busy")
	f.busy = false
	// Active lease: wrong window is Owner, lease untouched; a second
	// begin on the bound window is Phase; install_tick mismatched
	// window refuses.
	rep = begin(&f, &win_, 1)
	testing.expect(t, rep.active, "gate fixture lease opens")
	testing.expect(t, poll(&f, &win2).status == .Owner && f.active, "wrong window is Owner, lease untouched")
	testing.expect(t, begin(&f, &win_, 1).status == .Phase, "second begin while active is Phase")
	testing.expect(t, !install_tick(&f, &win2, nil, nil), "install_tick rejects mismatched active window")
	testing.expect(t, finish(&f, &win_).status == .Phase, "finish while seeking is Phase")
	// Cancel during Restoring is Phase (deadline cannot reset).
	{
		win3: win.Window
		fw3: Fake_World
		f3: Fixture
		fw_setup(&f3, &fw3)
		fw3.n_screens = 1
		_ = begin(&f3, &win3, 2)
		testing.expect(t, f3.state.phase == .Restoring, "unavailable fixture is restoring")
		testing.expect(t, cancel(&f3, &win3).status == .Phase, "cancel during restoring is Phase")
	}
}

@(test)
adapter_timeouts_cancel_close_and_faults :: proc(t: ^testing.T) {
	// Seek-leg timeout (injected monotonic advance) rolls back.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw.advanced += 6 * time.Second
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Timeout, "leg timeout rolls back with Timeout cause")
	}
	// Cancel from Seeking and from Held both enter Restoring/Cancel.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		rep := cancel(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Cancel, "cancel while seeking restores with Cancel cause")
	}
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_to_ready(t, &f, &win_, &fw, 1, 1, 1)
		rep := cancel(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Cancel, "cancel while held restores with Cancel cause")
	}
	// A draw during Held invalidates; the next poll faults back.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_to_ready(t, &f, &win_, &fw, 1, 1, 1)
		_ = observe_draw(&f, &win_, fw_frame(9, 1, 1))
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Fault, "held draw invalidation faults on poll")
	}
	// Finish revalidation failure (intervening submission) is a Fault
	// rollback, never Complete.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_to_ready(t, &f, &win_, &fw, 1, 1, 1)
		fw.gpu.submitted = 99
		rep := finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Fault, "finish with intervening submission faults, not Complete")
	}
	// Hold expiry (injected advance past the hold budget) faults.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_to_ready(t, &f, &win_, &fw, 1, 1, 1)
		fw.advanced += 11 * time.Second
		rep := finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Fault, "expired hold faults at finish")
	}
	// GPU failure at poll faults back without burning an attempt sample.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw.gpu.failed = 1
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Fault, "GPU failure faults the seek leg")
	}
	// Abandoned/superseded candidate: released, redraw requested, no
	// attempt consumed.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.gpu.submitted = 2
		req_before := fw.requests
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Pending && f.candidate == nil && f.state.left == 3, "superseded candidate is abandoned without consuming an attempt")
		testing.expect(t, fw.requests == req_before + 1, "abandoned candidate requests a fresh draw")
	}
	// Expected screen vanishing mid-leg is a fault, not a retry.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.screens_store[0].id = 99
		fw.screens_store[1].id = 98
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Fault, "vanished expected screen faults")
	}
	// Early close on a moved lease: Close transition (phase Failed),
	// tick invalidated before the best-effort undo frame.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 2)
		testing.expect(t, f.moved_attempted && fw.set_frames == 1, "moved lease open for close")
		f.timer = to_id(rawptr(&fw_timer_sentinel))
		f.timer_block = to_id(rawptr(&fw_block_sentinel))
		f.tick_window = &win_
		fw.log_len = 0
		rep := close(&f, &win_)
		testing.expect(t, rep.status == .Closed && rep.phase == .Failed && !rep.verified && !rep.active, "active close reports Closed/Failed unverified")
		inv_i := fw_log_index(&fw, 6)
		set_i := fw_log_index(&fw, 1)
		testing.expect(t, inv_i >= 0 && set_i > inv_i, "tick invalidated before the undo set_frame")
		testing.expect(t, fw.set_frames == 2 && f.token == nil && f.timer == nil, "undo attempted once, lease and timer dropped")
		rep2 := close(&f, &win_)
		testing.expect(t, rep2.status == .Closed && fw.set_frames == 2, "second close is idempotent, no second undo")
	}
	// Early close on a detached window: no undo frame is attempted.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 2)
		fw.snap.hierarchy_ok = false
		rep := close(&f, &win_)
		testing.expect(t, rep.status == .Closed && fw.set_frames == 1, "detached close skips the undo frame")
	}
	// Restore readback fault (window vanished during the restore move)
	// aborts Restore_Failed/unverified on the next poll.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 2)
		fw_to_ready(t, &f, &win_, &fw, 1, 2, 2)
		fw.dead_after_set = true
		rep := finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && f.restore_fault, "vanished restore readback latches the fault")
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restore_Failed && !rep.verified && rep.phase == .Failed, "latched restore fault aborts unverified")
		testing.expect(t, fw.set_frames == 2, "undo is guarded off on the vanished window")
	}
}

// ---- restored saved/clause counterexamples -----------------------------------
// Every clause of `restored` is load-bearing: flipping exactly one clause
// from a base sample/saved pair that restores must reject. Includes the
// target-0 case, where axis/fresh pass (0 == n*0) and only the target gate
// in `ready` rejects, and the target-3 case with axis-exact pixels.

@(test)
restored_saved_clause_counterexamples :: proc(t: ^testing.T) {
	good := good_sample()
	saved := pol.Saved{backing = 2, width = 320, height = 180}
	testing.expect(t, pol.restored(saved, good, true), "base sample restores")
	// Saved-tuple clauses, one flip at a time.
	for sb in ([?]u64{0, 1, 3, max(u64)}) {
		s := saved
		s.backing = sb
		testing.expect(t, !pol.restored(s, good, true), "saved backing mismatch rejects")
	}
	for sw in ([?]u64{0, 319, 321}) {
		s := saved
		s.width = sw
		testing.expect(t, !pol.restored(s, good, true), "saved width mismatch rejects")
	}
	for sh in ([?]u64{0, 179, 181}) {
		s := saved
		s.height = sh
		testing.expect(t, !pol.restored(s, good, true), "saved height mismatch rejects")
	}
	testing.expect(t, !pol.restored(saved, good, false), "frame_eq false rejects")
	// Ready clauses, one flip at a time, saved tuple still matching points.
	bad := good
	bad.px = 639
	testing.expect(t, !pol.restored(saved, bad, true), "px one under rejects")
	bad = good
	bad.px = 641
	testing.expect(t, !pol.restored(saved, bad, true), "px one over rejects")
	bad = good
	bad.py = 359
	testing.expect(t, !pol.restored(saved, bad, true), "py one under rejects")
	bad = good
	bad.py = 361
	testing.expect(t, !pol.restored(saved, bad, true), "py one over rejects")
	bad = good
	bad.backing = 1
	testing.expect(t, !pol.restored(saved, bad, true), "backing != target rejects")
	bad = good
	bad.presented = false
	testing.expect(t, !pol.restored(saved, bad, true), "unpresented rejects")
	bad = good
	bad.coherent = false
	testing.expect(t, !pol.restored(saved, bad, true), "incoherent rejects")
	bad = good
	bad.seq = bad.floor_seq
	testing.expect(t, !pol.restored(saved, bad, true), "seq at floor rejects")
	bad = good
	bad.rev = bad.base_rev
	testing.expect(t, !pol.restored(saved, bad, true), "changed at equal revision rejects")
	bad = good
	bad.base_rev = 0
	testing.expect(t, !pol.restored(saved, bad, true), "zero base_rev rejects")
	// Target gate isolated: target 0 with backing 0 and zero pixels passes
	// axis (pixels == n*0) and fresh, yet ready/restored must reject.
	t0 := good
	t0.target = 0
	t0.backing = 0
	t0.px = 0
	t0.py = 0
	testing.expect(t, pol.axis(t0.width, t0.px, t0.target) && pol.fresh(t0), "target-0 passes axis/fresh")
	testing.expect(t, !pol.ready(t0) && !pol.restored(pol.Saved{backing = 0, width = 320, height = 180}, t0, true), "target-0 gate rejects restored")
	// Target 3 with exact axis products: only the {1,2} gate rejects.
	t3 := good
	t3.target = 3
	t3.backing = 3
	t3.px = 960
	t3.py = 540
	testing.expect(t, pol.axis(t3.width, t3.px, 3) && !pol.ready(t3), "target-3 axis-exact sample is not ready")
	testing.expect(t, !pol.restored(pol.Saved{backing = 3, width = 320, height = 180}, t3, true), "target-3 gate rejects restored")
	// Independent 1x base and its saved-height flip.
	one := good
	one.target = 1
	one.backing = 1
	one.px = 320
	one.py = 180
	testing.expect(t, pol.restored(pol.Saved{backing = 1, width = 320, height = 180}, one, true), "1x base restores")
	testing.expect(t, !pol.restored(pol.Saved{backing = 1, width = 320, height = 179}, one, true), "1x saved height flip rejects")
}

@(test)
rect_nonfinite_equality_and_containment_counterexamples :: proc(t: ^testing.T) {
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	ninf := math.inf_f64(-1)
	outer := pol.Rect{x = 0, y = 0, w = 100, h = 100}
	inner := pol.Rect{x = 10, y = 10, w = 10, h = 10}
	// Plain f64 equality: a NaN component is unequal even to itself; equal
	// infinities compare equal. rect_finite remains the production gate.
	nan_rect := pol.Rect{x = nan, y = 0, w = 10, h = 10}
	testing.expect(t, !pol.rect_equal(nan_rect, nan_rect), "NaN rect is not equal to itself")
	inf_rect := pol.Rect{x = inf, y = ninf, w = inf, h = 10}
	testing.expect(t, pol.rect_equal(inf_rect, inf_rect), "infinite rect equals itself componentwise")
	// Containment with a non-finite component on either side.
	bad_inner := inner
	bad_inner.x = nan
	testing.expect(t, !pol.rect_contains(outer, bad_inner), "NaN inner x is contained by nothing")
	bad_inner = inner
	bad_inner.w = nan
	testing.expect(t, !pol.rect_contains(outer, bad_inner), "NaN inner width is contained by nothing")
	bad_inner = inner
	bad_inner.w = inf
	testing.expect(t, !pol.rect_contains(outer, bad_inner), "infinite inner width escapes a finite outer")
	testing.expect(t, !pol.rect_contains(pol.Rect{x = nan, y = 0, w = 100, h = 100}, inner), "NaN outer contains nothing")
	testing.expect(t, pol.rect_contains(pol.Rect{x = 0, y = 0, w = inf, h = 100}, inner), "infinite outer width contains a finite inner")
	testing.expect(t, !pol.rect_contains(pol.Rect{x = ninf, y = 0, w = inf, h = 100}, inner), "-inf origin plus inf width has a NaN right edge and contains nothing")
	// Intersection formula with non-finite components (callers gate with
	// rect_finite on production paths; this pins the raw formula).
	testing.expect(t, !pol.rects_intersect(outer, nan_rect), "NaN rect intersects nothing")
	testing.expect(t, !pol.rects_intersect(nan_rect, outer), "NaN rect is intersected by nothing")
	testing.expect(t, pol.rects_intersect(outer, pol.Rect{x = 50, y = 50, w = inf, h = 10}), "infinite-width rect starting inside intersects by the formula")
	testing.expect(t, !pol.rects_intersect(outer, pol.Rect{x = 200, y = 50, w = inf, h = 10}), "infinite-width rect starting outside does not intersect")
	// Centered frame propagates a NaN visible origin to x only.
	cf := pol.centered_frame(pol.Rect{x = nan, y = 0, w = 100, h = 100}, 10, 10)
	testing.expect(t, math.is_nan(cf.x) && cf.y == 45, "NaN visible origin centers to NaN x, finite y")
}

@(test)
replay_interleaved_traces_and_result_copy_isolation :: proc(t: ^testing.T) {
	acts_a := [4]pol.Act{seed_act(.Begin), seed_act(.Sample), pol.Act{op = .Finish}, fx_home(3, 3, true)}
	b1 := seed_act(.Sample)
	b1.rev = 0
	b1.seq = 9
	b2 := seed_act(.Sample)
	b2.seq = 10
	acts_b := [3]pol.Act{seed_act(.Begin), b1, b2}
	// Solo replays.
	solo_a: [4]pol.Result
	st_a := pol.zero_state()
	for i in 0 ..< 4 {
		solo_a[i] = step(st_a, acts_a[i])
		st_a = solo_a[i].state
	}
	solo_b: [3]pol.Result
	st_b := pol.zero_state()
	for i in 0 ..< 3 {
		solo_b[i] = step(st_b, acts_b[i])
		st_b = solo_b[i].state
	}
	testing.expect(t, solo_a[0].status == .Pending && solo_a[1].status == .Ready && solo_a[2].status == .Restoring && solo_a[3].status == .Restored, "solo trace A statuses")
	testing.expect(t, solo_a[0].effect == .Move_Redraw && solo_a[1].effect == .None && solo_a[2].effect == .Restore_Redraw && solo_a[3].effect == .Release, "solo trace A effects")
	testing.expect(t, solo_b[0].status == .Pending && solo_b[1].status == .Retry && solo_b[2].status == .Ready, "solo trace B statuses")
	// Interleaved replay: each step must match its solo replay exactly,
	// and stepping must not mutate the input state value.
	ia := pol.zero_state()
	ib := pol.zero_state()
	inter_ok := true
	for i in 0 ..< 4 {
		before_a := ia
		ra := step(ia, acts_a[i])
		inter_ok = inter_ok && ia == before_a && ra == solo_a[i]
		ia = ra.state
		if i < 3 {
			before_b := ib
			rb := step(ib, acts_b[i])
			inter_ok = inter_ok && ib == before_b && rb == solo_b[i]
			ib = rb.state
		}
	}
	testing.expect(t, inter_ok, "interleaved traces diverge from solo replays")
	// Mutating a copied Result (state fields, status, effect) must not
	// touch the original result value.
	final_a := solo_a[3]
	mutated := final_a
	mutated.state.left = 99
	mutated.state.last_tuple.px = 999
	mutated.state.phase = .Seeking
	mutated.status = .Retry
	mutated.effect = .Redraw
	testing.expect(t, mutated.state.left == 99 && mutated.state.last_tuple.px == 999 && mutated.status == .Retry && mutated.effect == .Redraw, "mutation applies to the copy")
	testing.expect(t, final_a.state.left == 0 && final_a.state.last_tuple.px == 3 && final_a.state.phase == .Verified && final_a.status == .Restored && final_a.effect == .Release, "copied Result mutation must not alias the original")
}

@(test)
ownership_install_tick_rebind_and_busy :: proc(t: ^testing.T) {
	// Pre-seeded timer identity exercises the idempotent rebind path of
	// install_tick without creating a real timer: a copied fixture, a
	// busy fixture, and a tick bound to another window must refuse with
	// no field changes; rebinding the same window updates only cb/user.
	win1: win.Window
	win2: win.Window
	fw: Fake_World
	f: Fixture
	other: Fixture
	fw_setup(&f, &fw)
	f.timer = to_id(rawptr(&fw_timer_sentinel))
	f.tick_window = &win1
	f.self = &other
	testing.expect(t, !install_tick(&f, &win1, nil, nil) && f.tick_window == &win1 && f.tick_user == nil, "copied fixture install_tick refuses")
	f.self = nil
	f.busy = true
	testing.expect(t, !install_tick(&f, &win1, nil, nil) && f.tick_window == &win1, "busy install_tick refuses")
	f.busy = false
	testing.expect(t, !install_tick(&f, &win2, nil, nil) && f.tick_window == &win1 && f.tick_user == nil, "install_tick bound to another window refuses")
	testing.expect(t, install_tick(&f, &win1, nil, rawptr(&fw_block_sentinel)), "install_tick rebinds the bound window idempotently")
	testing.expect(t, f.self == &f && f.window_ptr == &win1 && f.tick_window == &win1 && f.tick_user == rawptr(&fw_block_sentinel), "rebind sets self/window and updates only the user datum")
	testing.expect(t, f.timer == to_id(rawptr(&fw_timer_sentinel)) && fw.set_frames == 0 && fw.requests == 0, "rebind creates no timer and touches no native effect")
	testing.expect(t, install_tick(&f, &win1, nil, rawptr(&fw_timer_sentinel)) && f.tick_user == rawptr(&fw_timer_sentinel), "second rebind updates the user datum again")
}

@(test)
allocation_failure_restored_rect_replay_tick :: proc(t: ^testing.T) {
	win1: win.Window
	win2: win.Window
	fw: Fake_World
	f: Fixture
	other: Fixture
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	restored_base := pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, good_sample(), true)
	restored_flip := pol.restored(pol.Saved{backing = 2, width = 321, height = 180}, good_sample(), true)
	t0 := good_sample()
	t0.target = 0
	t0.backing = 0
	t0.px = 0
	t0.py = 0
	target0_refused := !pol.restored(pol.Saved{backing = 0, width = 320, height = 180}, t0, true)
	nan_rect := pol.Rect{x = math.nan_f64(), y = 0, w = 10, h = 10}
	rect_nan_ok := !pol.rect_equal(nan_rect, nan_rect) && !pol.rect_contains(pol.Rect{x = 0, y = 0, w = 100, h = 100}, nan_rect)
	rect_inf_ok := pol.rect_contains(pol.Rect{x = 0, y = 0, w = math.inf_f64(1), h = 100}, pol.Rect{x = 10, y = 10, w = 10, h = 10})
	cf := pol.centered_frame(pol.Rect{x = math.nan_f64(), y = 0, w = 100, h = 100}, 10, 10)
	cf_nan_ok := math.is_nan(cf.x) && cf.y == 45
	rp := step(pol.zero_state(), seed_act(.Begin))
	rp = step(rp.state, seed_act(.Sample))
	replay_ok := rp.status == .Ready && rp.state.phase == .Held
	fw_setup(&f, &fw)
	f.timer = to_id(rawptr(&fw_timer_sentinel))
	f.tick_window = &win1
	f.self = &other
	copied_refused := !install_tick(&f, &win1, nil, nil)
	f.self = nil
	f.busy = true
	busy_refused := !install_tick(&f, &win1, nil, nil)
	f.busy = false
	mismatch_refused := !install_tick(&f, &win2, nil, nil)
	tick_ok := install_tick(&f, &win1, nil, rawptr(&fw_block_sentinel)) && f.tick_user == rawptr(&fw_block_sentinel) && f.self == &f
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "restored/rect/replay/tick paths must not allocate")
	testing.expect(t, restored_base && !restored_flip && target0_refused, "restored clause verdicts under allocation failure")
	testing.expect(t, rect_nan_ok && rect_inf_ok && cf_nan_ok, "non-finite rect verdicts under allocation failure")
	testing.expect(t, replay_ok, "replay verdict under allocation failure")
	testing.expect(t, copied_refused && busy_refused && mismatch_refused && tick_ok, "install_tick gate verdicts under allocation failure")
}

// ---- regression: moved-draw publication order and begin preservation ----
// The eleventh verify run failed three adapter tests because the fake
// draw helper published the live tuple/texture extent only after
// observe_draw, so every moved-scale (2x) draw was correctly rejected
// on texture-extent mismatch (320x180 retained extent against 640x360
// frame pixels) and no candidate was captured. The first test below
// pins both directions inline (stale extent rejected with no attempt
// burned; publication before the draw retained and reaching Ready)
// instead of trusting the helper's internal order. The second pins
// the accompanying begin hardening: every pre-lease validation
// failure preserves a prior terminal report, consumes no generation
// and retains no key.

fx_seed_prior_terminal :: proc(f: ^Fixture) {
	f.generation = 41
	f.last_report = Report{status = .Restored, verified = true, generation = 41, cause = .Complete}
}

fx_prior_terminal_preserved :: proc(f: ^Fixture, fw: ^Fake_World) -> bool {
	return(
		f.generation == 41 &&
		f.last_report.status == .Restored && f.last_report.verified &&
		f.last_report.generation == 41 && f.last_report.cause == .Complete &&
		!f.active && f.token == nil && f.key_string == nil && f.state.phase == .Idle &&
		fw.make_keys == 0 && fw.set_frames == 0
	)
}

@(test)
moved_draw_extent_publication_order_regression :: proc(t: ^testing.T) {
	win_: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	rep := begin(&f, &win_, 2)
	testing.expect(t, rep.status == .Pending && f.moved_attempted && fw.set_frames == 1, "moved begin opens the seek leg")
	// Stale extent, as in the failing helper: the texture is still
	// 320x180 while the frame at the moved scale is 640x360, so the
	// draw must not be retained and must burn no seek attempt.
	fw.presented = 0
	_ = observe_draw(&f, &win_, fw_frame(1, 2, 2))
	testing.expect(t, f.candidate == nil && fw.retains == 0, "draw with stale texture extent is not retained")
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Pending && f.state.left == 3, "rejected draw burns no seek attempt")
	// Publication before the draw, as a real draw at the new scale
	// would: the same sequence is now retained and reaches Ready.
	fw_publish(&fw, 2, 2)
	fw.presented = 0
	_ = observe_draw(&f, &win_, fw_frame(1, 2, 2))
	testing.expect(t, f.candidate != nil && fw.retains == 1, "draw after publication is retained")
	fw.presented = 3
	fw.gpu.submitted = 1
	fw.gpu.finished = 1
	fw.gpu.completed = 1
	fw.gpu.failed = 0
	fw.gpu.settled = true
	fw_publish(&fw, 2, 2)
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Ready && f.candidate == nil && fw.rel_drawable == 1, "published moved sample reaches Ready and releases its candidate")
	rep = finish(&f, &win_)
	testing.expect(t, rep.status == .Restoring && fw.set_frames == 2, "finish restores the original frame")
	fw_present_draw(&f, &win_, &fw, 2, 1, 3)
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Restored && rep.verified && fw.retains == 2 && fw.rel_drawable == 2 && fw.rel_key == 1, "moved round trip restores verified with balanced retains")
}

@(test)
begin_validation_preservation_matrix :: proc(t: ^testing.T) {
	// Unqueryable automatic sizing state.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.snap.auto_ok = false
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && fx_prior_terminal_preserved(&f, &fw), "auto-size failure preserves the prior terminal report")
	}
	// Manually scaled view (autoResizeDrawable=false) with agreeing sizes.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.snap.auto_resize = false
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && (rep.begin_diag & 1024) != 0 && fx_prior_terminal_preserved(&f, &fw), "manual scaling preserves the prior terminal report")
		rep = begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Unsupported && fx_prior_terminal_preserved(&f, &fw), "manual scaling with a required move preserves the prior terminal report")
	}
	// Backing-converted size disagreeing with published pixels.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.backing_w = 999
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && fx_prior_terminal_preserved(&f, &fw), "backing-size failure preserves the prior terminal report")
	}
	// Published tuple violating exact axis equality.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.metrics.pixel_w = 641
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && rep.begin_diag == 210 && fx_prior_terminal_preserved(&f, &fw), "axis failure preserves the prior terminal report")
	}
	// Truncated screen enumeration.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.n_screens = MAX_SCREENS + 1
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Unsupported && fx_prior_terminal_preserved(&f, &fw), "truncated enumeration preserves the prior terminal report")
	}
	// Changed leg at max revision can never advance.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.metrics.revision = max(u64)
		rep := begin(&f, &win_, 2)
		testing.expect(t, rep.status == .Invalid && fx_prior_terminal_preserved(&f, &fw), "max-revision failure preserves the prior terminal report")
	}
	// Unpublished metrics: retryable Pending, nothing consumed.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		fw.metrics_ok = false
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Pending && fx_prior_terminal_preserved(&f, &fw), "unpublished begin preserves the prior terminal report")
	}
	// Invalid scales (3 and 0).
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		rep3 := begin(&f, &win_, 3)
		rep0 := begin(&f, &win_, 0)
		testing.expect(t, rep3.status == .Invalid && rep0.status == .Invalid && fx_prior_terminal_preserved(&f, &fw), "invalid scales preserve the prior terminal report")
	}
	// Generation exhaustion: checked Invalid; the stored report and
	// its generation field survive, no key is retained.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		f.generation = max(u64)
		rep := begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Invalid && f.generation == max(u64) && f.last_report.status == .Restored && f.last_report.verified && f.last_report.generation == 41 && !f.active && f.key_string == nil && fw.make_keys == 0 && fw.set_frames == 0, "generation exhaustion preserves the prior terminal report")
	}
	// Ownership: a by-value copy of the seeded fixture is rejected
	// with both objects untouched, and the original still begins.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		fx_seed_prior_terminal(&f)
		f.self = &f
		copy_f := f
		rep := begin(&copy_f, &win_, 1)
		testing.expect(t, rep.status == .Owner && copy_f.generation == 41 && copy_f.last_report.status == .Restored && f.generation == 41 && f.last_report.verified && fw.make_keys == 0 && fw.set_frames == 0 && fw.log_len == 0, "copied fixture begin is Owner with no effects on either object")
		rep = begin(&f, &win_, 1)
		testing.expect(t, rep.status == .Pending && rep.active && f.generation == 42 && fw.make_keys == 1 && copy_f.generation == 41, "original fixture still begins after the copied rejection")
	}
}

@(test)
cross_decoder_axis_consistency_sweep :: proc(t: ^testing.T) {
	// The integer sweeps exercise each f64 decoder alone; here the
	// three decoders must agree with each other and with axis at the
	// same boundary values, with zero-on-failure verified throughout.
	neg_zero := transmute(f64)u64(0x8000000000000000)
	accepts := 0
	for n_u in ([?]u64{1, 2, 3, 17, 319, 320, 321, 1024, 4095, 4096, 8191, 8192}) {
		pv, pok := pol.decode_points(f64(n_u))
		testing.expect(t, pok && pv == n_u, "point boundary decodes exactly")
		bv, bok := pol.decode_points(ulp_down(f64(n_u)))
		testing.expect(t, !bok && bv == 0, "one ulp below a point boundary rejects with zero")
		hv, hok := pol.decode_points(f64(n_u) + 0.5)
		testing.expect(t, !hok && hv == 0, "half-step above a point boundary rejects with zero")
		xv2, xok2 := pol.decode_pixels_f64(f64(n_u) + 0.5)
		testing.expect(t, !xok2 && xv2 == 0, "half-step pixel fraction rejects with zero")
		for s_u in ([?]u64{1, 2}) {
			px := n_u * s_u
			xv, xok := pol.decode_pixels_f64(f64(px))
			testing.expect(t, xok && xv == px, "pixel product decodes exactly")
			sv, sok := pol.decode_scale(f64(s_u))
			testing.expect(t, sok && sv == s_u && pol.axis(pv, xv, sv), "decoders agree with axis")
			accepts += 1
			if px < 16384 {
				nv, nok := pol.decode_pixels_f64(f64(px + 1))
				testing.expect(t, nok && nv == px + 1 && !pol.axis(pv, nv, sv), "off-by-one pixel decodes but breaks axis")
			} else {
				nv, nok := pol.decode_pixels_f64(f64(px + 1))
				testing.expect(t, !nok && nv == 0, "one pixel past the ceiling rejects with zero")
			}
		}
	}
	// Pixel-only range beyond the point ceiling.
	for px_u in ([?]u64{8193, 16383, 16384}) {
		xv, xok := pol.decode_pixels_f64(f64(px_u))
		testing.expect(t, xok && xv == px_u, "wide pixel axis decodes")
		pv, pok := pol.decode_points(f64(px_u))
		testing.expect(t, !pok && pv == 0, "the same value is not a point axis")
	}
	// Non-finite, signed-zero, non-positive and fractional inputs
	// reject in every decoder with a zero value.
	for bad in ([?]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1), neg_zero, 0, -1, 1.5, 2.5}) {
		bpv, bpok := pol.decode_points(bad)
		testing.expect(t, !bpok && bpv == 0, "bad point input rejects with zero")
		bxv, bxok := pol.decode_pixels_f64(bad)
		testing.expect(t, !bxok && bxv == 0, "bad pixel input rejects with zero")
		bsv, bsok := pol.decode_scale(bad)
		testing.expect(t, !bsok && bsv == 0, "bad scale input rejects with zero")
	}
	// Scale neighbours at one ulp reject with zero.
	s1v, s1ok := pol.decode_scale(ulp_up(1))
	testing.expect(t, !s1ok && s1v == 0, "one ulp above scale 1 rejects")
	s2v, s2ok := pol.decode_scale(ulp_down(2))
	testing.expect(t, !s2ok && s2v == 0, "one ulp below scale 2 rejects")
	testing.expect(t, accepts == 24, "cross-decoder sweep is non-vacuous")
}

@(test)
restore_leg_revision_regression_replay :: proc(t: ^testing.T) {
	// Restore-leg counterpart of transition_regression_replay (which
	// drives the regressed sample on the seek leg): a home sample
	// whose revision regressed below last_rev consumes one restore
	// attempt and raises the sequence floor without touching the
	// recorded tuple or last_rev; the next home sample verifies.
	r1 := step(pol.zero_state(), seed_act(.Begin))
	r1 = step(r1.state, seed_act(.Sample))
	testing.expect(t, r1.status == .Ready && pol.status_name(r1.status) == "ready" && pol.phase_name(r1.state.phase) == "held", "moved sample reaches Ready on the wire names")
	r1 = step(r1.state, pol.Act{op = .Finish})
	testing.expect(t, r1.state.phase == .Restoring && r1.state.left == 3 && r1.state.base_rev == 2 && r1.state.changed && r1.state.cause == .Complete, "finish opens the restore leg at revision 2")
	restoring := r1.state
	regressed := step(restoring, fx_home(1, 3, true))
	testing.expect(t, regressed.status == .Retry && pol.status_name(regressed.status) == "retry", "revision-regressed home sample retries")
	testing.expect(t, regressed.state.left == 2 && regressed.state.floor_seq == 3 && regressed.state.last_rev == 2 && regressed.state.phase == .Restoring, "regression consumes one attempt, rises the floor and keeps last_rev")
	testing.expect(t, regressed.state.last_tuple == restoring.last_tuple, "regression does not reinstall the recorded tuple")
	testing.expect(t, restoring.left == 3 && restoring.floor_seq == 2 && restoring.last_rev == 2, "stepping is pure: the input state is untouched")
	home := step(regressed.state, fx_home(3, 4, true))
	testing.expect(t, home.status == .Restored && pol.phase_name(home.state.phase) == "verified" && pol.cause_name(home.state.cause) == "complete" && home.effect == .Release, "next home sample verifies the restore")
	// The whole trace replays field-identically a second time.
	r2 := step(pol.zero_state(), seed_act(.Begin))
	r2 = step(r2.state, seed_act(.Sample))
	r2 = step(r2.state, pol.Act{op = .Finish})
	r2 = step(r2.state, fx_home(1, 3, true))
	r2 = step(r2.state, fx_home(3, 4, true))
	testing.expect(t, r2 == home, "replayed restore-regression trace is field-identical")
}

@(test)
allocation_failure_begin_preservation_and_cross_decode :: proc(t: ^testing.T) {
	win_: win.Window
	fw: Fake_World
	f: Fixture
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	fw_setup(&f, &fw)
	fx_seed_prior_terminal(&f)
	f.self = &f
	rep_inv := begin(&f, &win_, 3)
	preserved_inv := fx_prior_terminal_preserved(&f, &fw)
	fw.metrics.pixel_w = 641
	rep_axis := begin(&f, &win_, 1)
	preserved_axis := fx_prior_terminal_preserved(&f, &fw)
	fw.metrics.pixel_w = 320
	fw.snap.auto_ok = false
	rep_auto := begin(&f, &win_, 1)
	preserved_auto := fx_prior_terminal_preserved(&f, &fw)
	fw.snap.auto_ok = true
	fw.snap.auto_resize = false
	rep_manual := begin(&f, &win_, 1)
	preserved_manual := fx_prior_terminal_preserved(&f, &fw)
	fw.snap.auto_resize = true
	pv, pok := pol.decode_points(320)
	xv, xok := pol.decode_pixels_f64(640)
	sv, sok := pol.decode_scale(2)
	cross_ok := pok && xok && sok && pol.axis(pv, xv, sv)
	bv, bok := pol.decode_points(320.5)
	cross_bad_ok := !bok && bv == 0
	r := step(pol.zero_state(), seed_act(.Begin))
	r = step(r.state, seed_act(.Sample))
	replay_ok := r.status == .Ready && r.state.phase == .Held
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "begin-preservation and cross-decode paths must not allocate")
	testing.expect(t, rep_inv.status == .Invalid && rep_axis.status == .Unsupported && rep_axis.begin_diag == 210 && rep_auto.status == .Unsupported && rep_manual.status == .Unsupported && (rep_manual.begin_diag & 1024) != 0, "begin-fail verdicts under allocation failure")
	testing.expect(t, preserved_inv && preserved_axis && preserved_auto && preserved_manual, "prior terminal report preserved under allocation failure")
	testing.expect(t, cross_ok && cross_bad_ok, "cross-decoder verdicts under allocation failure")
	testing.expect(t, replay_ok, "replay verdict under allocation failure")
}

// ---- review-retry required cases: reverse direction, axis/screen/origin
// coherence through the adapter, and repeated stale samples -------------------

@(test)
policy_reverse_direction_2x_to_1x_to_2x :: proc(t: ^testing.T) {
	// The Quint zero state starts at 1x; this transaction starts at 2x
	// (320x180 points, 640x360 pixels, revision/sequence 1) and seeks 1x.
	st := pol.State {
		phase = .Idle, target = 2, orig_scale = 2, width = 320, height = 180,
		base_rev = 1, last_rev = 1, last_scale = 2,
		last_tuple = pol.Tuple{backing = 2, width = 320, height = 180, px = 640, py = 360},
		tuple_valid = true, floor_seq = 1,
	}
	r := step(st, pol.Act{op = .Begin, want = 1, available = true, applied = true})
	testing.expect(t, r.status == .Pending && r.effect == .Move_Redraw && r.state.phase == .Seeking, "2x->1x begin moves and seeks")
	testing.expect(t, r.state.target == 1 && r.state.orig_scale == 2 && r.state.changed && r.state.moved && r.state.left == 3, "2x->1x begin records target, change and budget")
	one := pol.Act{op = .Sample, backing = 1, px = 320, py = 180, rev = 2, seq = 2, shown = true, coherent = true}
	r = step(r.state, one)
	testing.expect(t, r.status == .Ready && r.state.phase == .Held, "exact 1x pixels (320x180) reach Ready")
	testing.expect(t, pol.ready(pol.Sample{target = 1, backing = 1, width = 320, height = 180, px = 320, py = 180, base_rev = 1, rev = 2, changed = true, floor_seq = 1, seq = 2, presented = true, coherent = true}), "scalar 1x sample is ready at 2x backsolve")
	r = step(r.state, pol.Act{op = .Finish})
	testing.expect(t, r.effect == .Restore_Redraw && r.state.phase == .Restoring && r.state.cause == .Complete, "finish restores toward 2x")
	testing.expect(t, r.state.target == 2 && r.state.base_rev == 2 && r.state.changed && r.state.left == 3, "restore leg targets the 2x original from revision 2")
	home := pol.Act{op = .Sample, backing = 2, px = 640, py = 360, rev = 3, seq = 3, shown = true, coherent = true, original = true}
	r = step(r.state, home)
	testing.expect(t, r.status == .Restored && r.state.phase == .Verified && r.state.cause == .Complete && r.effect == .Release, "exact 2x pixels (640x360) verify the restore")
	testing.expect(t, pol.restored(pol.Saved{backing = 2, width = 320, height = 180}, pol.Sample{target = 2, backing = 2, width = 320, height = 180, px = 640, py = 360, base_rev = 2, rev = 3, changed = true, floor_seq = 2, seq = 3, presented = true, coherent = true}, true), "scalar 2x home sample restores")
}

fw_setup_2x :: proc(f: ^Fixture, w: ^Fake_World) {
	fw_setup(f, w)
	w.metrics.scale = 2
	w.metrics.pixel_w = 640
	w.metrics.pixel_h = 360
	w.snap.backing = 2
	w.snap.drawable_w = 640
	w.snap.drawable_h = 360
	w.backing_w = 640
	w.backing_h = 360
	w.tex_w = 640
	w.tex_h = 360
	w.screens_store[0].backing = 2
	w.screens_store[1].backing = 1
}

@(test)
adapter_reverse_direction_2x_to_1x_to_2x :: proc(t: ^testing.T) {
	win_: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup_2x(&f, &fw)
	rep := begin(&f, &win_, 1)
	testing.expect(t, rep.status == .Pending && rep.active && f.moved_attempted && fw.set_frames == 1, "2x->1x begin moves to the 1x screen")
	testing.expect(t, f.orig_scale == 2 && f.auto_resize, "original 2x state and enabled auto sizing are saved")
	testing.expect(t, fw_log_index(&fw, 1) == 0 && fw_log_index(&fw, 2) == 1, "move precedes the redraw request")
	fw_to_ready(t, &f, &win_, &fw, 1, 1, 2)
	testing.expect(t, f.held_valid && f.held_seq == 1, "1x candidate witnessed at Ready")
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Ready && rep.backing == 1 && rep.pixel_w == 320 && rep.pixel_h == 180, "Ready report carries exact 1x pixels")
	testing.expect(t, f.candidate == nil && fw.rel_drawable == 1, "1x candidate released promptly at Ready")
	rep = finish(&f, &win_)
	testing.expect(t, rep.status == .Restoring && rep.cause == .Complete && fw.set_frames == 2, "finish restores the 2x original frame")
	testing.expect(t, fw_log_index(&fw, 1) == 0, "restore set_frame is the second recorded move")
	fw_present_draw(&f, &win_, &fw, 2, 2, 3)
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Complete, "2x restore verifies")
	testing.expect(t, rep.backing == 2 && rep.pixel_w == 640 && rep.pixel_h == 360, "Restored report carries exact 2x pixels")
	testing.expect(t, fw.retains == 2 && fw.rel_drawable == 2 && fw.rel_key == 1, "reverse round trip retain/release balanced")
}

@(test)
adapter_wrong_pixel_h_seek_and_restore :: proc(t: ^testing.T) {
	win_: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	_ = begin(&f, &win_, 1)
	// Seek leg: published pixel height one short of the candidate tuple.
	fw_present_draw(&f, &win_, &fw, 1, 1, 1)
	fw.metrics.pixel_h = 179
	rep := poll(&f, &win_)
	testing.expect(t, rep.status == .Retry && f.state.left == 2, "wrong pixel_h on seek consumes one attempt")
	testing.expect(t, f.candidate == nil && fw.rel_drawable == fw.retains, "wrong pixel_h candidate released on Retry")
	fw_to_ready(t, &f, &win_, &fw, 2, 1, 1)
	rep = finish(&f, &win_)
	testing.expect(t, rep.status == .Restoring && rep.cause == .Complete && fw.set_frames == 0, "finish opens the unmoved restore leg")
	// Restore leg: the same one-short pixel height must reject, not verify.
	fw_present_draw(&f, &win_, &fw, 3, 1, 1)
	fw.metrics.pixel_h = 179
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Retry && f.state.left == 2, "wrong pixel_h on restore consumes one attempt")
	fw_present_draw(&f, &win_, &fw, 4, 1, 1)
	rep = poll(&f, &win_)
	testing.expect(t, rep.status == .Restored && rep.verified && rep.cause == .Complete, "exact pixel_h restores after the rejection")
	testing.expect(t, fw.rel_drawable == fw.retains, "pixel_h leg retain/release balanced")
}

@(test)
adapter_changed_origin_and_screen :: proc(t: ^testing.T) {
	// Changed origin (frame x on seek, frame y on restore).
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.snap.frame.x = 10
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 256) != 0, "changed origin x on seek is incoherent")
		fw.snap.frame.x = 0
		fw_to_ready(t, &f, &win_, &fw, 2, 1, 1)
		rep = finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Complete, "origin fixture reaches restore")
		fw_present_draw(&f, &win_, &fw, 3, 1, 1)
		fw.snap.frame.y = 5
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 256) != 0, "changed origin y on restore is incoherent")
		fw.snap.frame.y = 0
		fw_present_draw(&f, &win_, &fw, 4, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified, "exact origin restores after the rejection")
	}
	// Changed screen while both screens remain attached (seek and restore).
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.snap.screen_id = 2
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 128) != 0, "changed screen on seek is incoherent")
		testing.expect(t, fw.n_screens == 2, "both screens were still attached on seek rejection")
		fw.snap.screen_id = 1
		fw_to_ready(t, &f, &win_, &fw, 2, 1, 1)
		rep = finish(&f, &win_)
		testing.expect(t, rep.status == .Restoring && rep.cause == .Complete, "screen fixture reaches restore")
		fw_present_draw(&f, &win_, &fw, 3, 1, 1)
		fw.snap.screen_id = 2
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && (rep.sample_diag & 128) != 0, "changed screen on restore is incoherent")
		testing.expect(t, fw.n_screens == 2, "both screens were still attached on restore rejection")
		fw.snap.screen_id = 1
		fw_present_draw(&f, &win_, &fw, 4, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Restored && rep.verified, "original screen restores after the rejection")
		testing.expect(t, fw.rel_drawable == fw.retains, "origin/screen leg retain/release balanced")
	}
}

@(test)
adapter_repeated_stale_revision_and_sequence :: proc(t: ^testing.T) {
	// Repeated stale revision: two draws still publishing the entry
	// revision on a changed (moved) leg each consume one attempt; the
	// third attempt at a fresh revision succeeds.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 2)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && f.state.left == 2, "first stale-revision sample retries")
		testing.expect(t, f.candidate == nil && fw.rel_drawable == fw.retains, "stale-revision candidate released")
		fw_present_draw(&f, &win_, &fw, 2, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && f.state.left == 1, "second stale-revision sample retries")
		fw_present_draw(&f, &win_, &fw, 3, 2, 2)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Ready && rep.pixel_w == 640 && rep.pixel_h == 360, "fresh revision on the third attempt reaches Ready")
	}
	// Repeated stale sequence: a redrawn candidate reusing the consumed
	// sequence number is rejected again; the next sequence succeeds.
	{
		win_: win.Window
		fw: Fake_World
		f: Fixture
		fw_setup(&f, &fw)
		_ = begin(&f, &win_, 1)
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		fw.metrics.pixel_w = 319
		rep := poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && f.state.left == 2, "wrong-pixel sample raises the sequence floor")
		fw_present_draw(&f, &win_, &fw, 1, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Retry && f.state.left == 1, "reused sequence 1 is stale and retries again")
		testing.expect(t, f.candidate == nil && fw.rel_drawable == fw.retains, "stale-sequence candidate released")
		fw_present_draw(&f, &win_, &fw, 2, 1, 1)
		rep = poll(&f, &win_)
		testing.expect(t, rep.status == .Ready && rep.pixel_w == 320 && rep.pixel_h == 180, "next sequence reaches Ready")
	}
}

// ---- independent numerical / replay / ownership gaps -------------------------
// Scale-0 axis exhaustion, coordinate/extent bound sweeps, an integer
// floor-division oracle for centered_frame, single-negative-axis replay
// on both legs, inactive-token gate semantics, and allocation-failure
// repeats of the new paths. The division oracle in
// axis_division_oracle_sweep cannot express scale 0, and the earlier
// negative-sample replay set backing and px negative together.

fx_floor_half :: proc(d: i64) -> i64 {
	if d >= 0 {
		return d / 2
	}
	return -((-d + 1) / 2)
}

@(test)
axis_scale_zero_exhaustive_and_coord_extent_bounds :: proc(t: ^testing.T) {
	// Lean axis at scale 0: product is 0 for every admissible n, so
	// pixels == 0 accepts exactly n in 1..8192 and pixels == 1 never does.
	accepts := 0
	for n in 0 ..< 8195 {
		if pol.axis(u64(n), 0, 0) {
			accepts += 1
		}
		if pol.axis(u64(n), 1, 0) {
			accepts += 100000
		}
	}
	testing.expect(t, accepts == 8192, "scale-0 axis accepts exactly the 8192 admissible point axes at pixels 0")
	testing.expect(t, !pol.axis(8192, 16384, 0) && !pol.axis(1, 2, 0), "scale-0 axis rejects every nonzero pixel count")
	// Coordinate decoder: every integer in just past both inclusive
	// bounds, plus the adjacent fractions.
	bad := 0
	for i in -1_000_002 ..< 1_000_003 {
		if pol.decode_coord(f64(i)) != (i >= -1_000_000 && i <= 1_000_000) {
			bad += 1
		}
	}
	testing.expect(t, bad == 0, "decode_coord accepts exactly -1000000..1000000 integers")
	testing.expect(t, pol.decode_coord(999999.5) && pol.decode_coord(-999999.5), "fractional coordinates inside the bound accept")
	testing.expect(t, !pol.decode_coord(1000000.5) && !pol.decode_coord(-1000000.5), "half-step fractions past the bound reject")
	// Extent decoder: inclusive bound, zero/negative bound, infinite bound.
	testing.expect(t, pol.decode_extent(0.5, 0.5) && !pol.decode_extent(ulp_up(0.5), 0.5), "extent bound is inclusive at half scale")
	testing.expect(t, !pol.decode_extent(5, 0) && !pol.decode_extent(5, -1), "nonpositive extent bound rejects a positive extent")
	testing.expect(t, pol.decode_extent(5, math.inf_f64(1)), "infinite extent bound accepts a finite extent")
	testing.expect(t, !pol.decode_extent(math.inf_f64(1), math.inf_f64(1)), "infinite extent rejects even under an infinite bound")
	maxf := transmute(f64)u64(0x7FEFFFFFFFFFFFFF)
	testing.expect(t, pol.decode_extent(maxf, math.inf_f64(1)), "largest finite extent accepts under an infinite bound")
	testing.expect(t, pol.finite_f64(f64(0)) && !pol.signed_zero(f64(0)), "positive zero is finite and unsigned")
}

@(test)
centered_frame_integer_oracle_sweep :: proc(t: ^testing.T) {
	// Independent integer oracle: every quantity is a small integer, so
	// f64 arithmetic is exact and the origin must equal the visible
	// origin plus floor((visible_size - window_size) / 2) per axis.
	checked := 0
	bad := 0
	for vx in ([?]i64{-1920, -3, -1, 0, 1, 7, 100}) {
		for vw in ([?]i64{1, 2, 3, 10, 101, 1920}) {
			for ww in ([?]i64{1, 2, 3, 10, 101, 2000}) {
				for vy in ([?]i64{-1080, -1, 0, 5}) {
					for vh in ([?]i64{1, 2, 9, 1080}) {
						for wh in ([?]i64{1, 2, 9, 1081}) {
							got := pol.centered_frame(pol.Rect{x = f64(vx), y = f64(vy), w = f64(vw), h = f64(vh)}, f64(ww), f64(wh))
							want := pol.Rect {
								x = f64(vx + fx_floor_half(vw - ww)),
								y = f64(vy + fx_floor_half(vh - wh)),
								w = f64(ww),
								h = f64(wh),
							}
							checked += 1
							if got != want {
								bad += 1
							}
						}
					}
				}
			}
		}
	}
	testing.expect(t, checked == 7 * 6 * 6 * 4 * 4 * 4, "centered sweep is non-vacuous")
	testing.expect(t, bad == 0, "centered_frame matches the integer floor oracle on every case")
}

@(test)
transition_negative_single_axis_replay :: proc(t: ^testing.T) {
	// Negative px only (backing valid): bounds fold into incoherence,
	// the attempt is consumed, fences rise, the clamped tuple records
	// px == 0 with tuple_valid cleared, and because last_scale still
	// matches, a valid sample at the same revision can reach Ready.
	{
		r := step(pol.zero_state(), seed_act(.Begin))
		neg := seed_act(.Sample)
		neg.px = -6
		r = step(r.state, neg)
		testing.expect(t, r.status == .Retry && r.state.left == 2 && r.state.floor_seq == 2, "negative px consumes one seek attempt")
		testing.expect(t, r.state.last_rev == 2 && r.state.last_scale == 2 && !r.state.tuple_valid, "negative px records revision/scale but no valid tuple")
		testing.expect(t, r.state.last_tuple == pol.Tuple{backing = 2, width = 3, height = 2, px = 0, py = 4}, "negative px is clamped to 0 in the recorded tuple")
		good := seed_act(.Sample)
		good.seq = 3
		r2 := step(r.state, good)
		testing.expect(t, r2.status == .Ready && r2.state.phase == .Held, "same-revision valid sample recovers after negative px")
		// Restore leg: a negative-px home sample burns one restore
		// attempt, then the exact home sample verifies at that revision.
		r2 = step(r2.state, pol.Act{op = .Finish})
		testing.expect(t, r2.status == .Restoring && r2.state.cause == .Complete && r2.state.left == 3, "finish opens a fresh restore budget")
		home_neg := fx_home(3, 4, true)
		home_neg.px = -3
		r3 := step(r2.state, home_neg)
		testing.expect(t, r3.status == .Retry && r3.state.left == 2 && r3.state.floor_seq == 4, "negative home px consumes one restore attempt")
		testing.expect(t, !r3.state.tuple_valid && r3.state.last_tuple.px == 0 && r3.state.last_tuple.py == 2, "negative home px recorded clamped with py intact")
		r4 := step(r3.state, fx_home(3, 5, true))
		testing.expect(t, r4.status == .Restored && r4.state.phase == .Verified && r4.state.cause == .Complete, "exact home sample verifies after negative px")
		// Determinism: the px-only seek trace replays field-identically.
		s1 := step(pol.zero_state(), seed_act(.Begin))
		s1 = step(s1.state, neg)
		s2 := step(pol.zero_state(), seed_act(.Begin))
		s2 = step(s2.state, neg)
		testing.expect(t, s1.state == s2.state && s1.status == s2.status && s1.effect == s2.effect, "negative-px trace is deterministic")
	}
	// Negative py only: mirror image on the seek leg.
	{
		r := step(pol.zero_state(), seed_act(.Begin))
		neg := seed_act(.Sample)
		neg.py = -4
		r = step(r.state, neg)
		testing.expect(t, r.status == .Retry && r.state.left == 2, "negative py consumes one seek attempt")
		testing.expect(t, r.state.last_tuple == pol.Tuple{backing = 2, width = 3, height = 2, px = 6, py = 0} && !r.state.tuple_valid, "negative py is clamped to 0 in the recorded tuple")
		good := seed_act(.Sample)
		good.seq = 3
		r = step(r.state, good)
		testing.expect(t, r.status == .Ready && r.state.phase == .Held, "same-revision valid sample recovers after negative py")
	}
}

@(test)
ownership_inactive_token_and_nil_self_gates :: proc(t: ^testing.T) {
	win_: win.Window
	other: win.Window
	fw: Fake_World
	f: Fixture
	fw_setup(&f, &fw)
	f.self = &f
	// Inactive fixture: the stored token is not consulted by gate, so
	// a mismatched token passes the gate and poll rejects on phase
	// alone, leaving the token and the world untouched.
	f.token = rawptr(&other)
	_, gok := gate(&f, &win_)
	testing.expect(t, gok, "inactive fixture passes gate regardless of stored token")
	rep := poll(&f, &win_)
	testing.expect(t, rep.status == .Phase && f.token == rawptr(&other) && fw.set_frames == 0, "inactive poll is a phase rejection with no effects")
	// Nil self on an active fixture: the self check is skipped (a
	// zeroed fixture has no self identity yet), the token check still
	// applies in both directions.
	fw2: Fake_World
	f2: Fixture
	fw_setup(&f2, &fw2)
	f2.self = nil
	f2.active = true
	f2.token = rawptr(&win_)
	_, gok2 := gate(&f2, &win_)
	testing.expect(t, gok2, "nil-self active fixture with matching token passes gate")
	f2.token = rawptr(&other)
	rep2, gok3 := gate(&f2, &win_)
	testing.expect(t, !gok3 && rep2.status == .Owner, "nil-self active fixture with mismatched token is Owner")
	// Out-of-range policy statuses map to the adapter None status.
	testing.expect(t, map_status(pol.Status(99)) == .None && map_status(pol.Status(-1)) == .None, "out-of-range policy status maps to None")
}

@(test)
allocation_failure_axis_zero_centered_and_negative_axis :: proc(t: ^testing.T) {
	win_: win.Window
	other: win.Window
	fw: Fake_World
	f: Fixture
	cnt := Fx_Count_Alloc{backing = context.allocator, fail = true}
	saved := context.allocator
	context.allocator = mem.Allocator{procedure = fx_count_alloc, data = &cnt}
	probe_ptr, probe_err := mem.alloc(24, 8, context.allocator)
	probe_refused := probe_ptr == nil && probe_err == .Out_Of_Memory
	axis0_ok := pol.axis(8192, 0, 0) && !pol.axis(8192, 1, 0)
	coord_ok := pol.decode_coord(-1000000) && !pol.decode_coord(1000000.5)
	extent_ok := pol.decode_extent(0.5, 0.5) && !pol.decode_extent(5, 0)
	c := pol.centered_frame(pol.Rect{x = -3, y = -1, w = 10, h = 10}, 3, 3)
	centered_ok := c == pol.Rect{x = 0, y = 2, w = 3, h = 3}
	r := step(pol.zero_state(), seed_act(.Begin))
	neg := seed_act(.Sample)
	neg.px = -6
	r = step(r.state, neg)
	neg_retry_ok := r.status == .Retry && r.state.left == 2 && !r.state.tuple_valid && r.state.last_tuple.px == 0
	good := seed_act(.Sample)
	good.seq = 3
	r = step(r.state, good)
	neg_ready_ok := r.status == .Ready && r.state.phase == .Held
	fw_setup(&f, &fw)
	f.self = &f
	f.token = rawptr(&win_)
	_, gate_ok := gate(&f, &win_)
	f.token = rawptr(&other)
	_, gate_bad_ok := gate(&f, &win_)
	attempts_total := cnt.attempts
	allocs_total := cnt.allocs
	context.allocator = saved
	testing.expect(t, probe_refused && attempts_total == 1 && allocs_total == 0, "axis-zero/centered/negative-axis paths must not allocate")
	testing.expect(t, axis0_ok && coord_ok && extent_ok && centered_ok, "numerical verdicts under allocation failure")
	testing.expect(t, neg_retry_ok && neg_ready_ok, "negative-axis replay verdicts under allocation failure")
	testing.expect(t, gate_ok && gate_bad_ok, "inactive-token gate verdicts under allocation failure")
}
