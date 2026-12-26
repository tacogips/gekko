#+test
package ui

import "core:math"
import "core:testing"

@(private = "file")
XYWH :: struct {x, y, w, h: f64}
@(private = "file")
LTWH :: struct {left, top, width, height: f32}
@(private = "file")
Corners :: struct {x0, y0, x1, y1: f64}
@(private = "file")
Size :: struct {x, y, width, height: f64}
@(private = "file")
Corners32 :: struct {x0, y0, x1, y1: f32}

@(private = "file")
check_edges :: proc(t: ^testing.T, r: $R) {
	// r is {1, 2} to {5, 8}: every edge and corner of a half-open box.
	for x in ([]f64{1, 3, 5}) {
		for y in ([]f64{2, 4, 8}) {
			testing.expectf(t, area_contains(r, x, y) == (x != 5 && y != 8), "%v at %v %v", r, x, y)
		}
	}
	testing.expect(t, !area_contains(r, 0.5, 4) && !area_contains(r, 3, 1.5) && !area_contains(r, 5.5, 4) && !area_contains(r, 3, 8.5))
	testing.expect(t, !area_contains(r, math.nan_f64(), 4) && !area_contains(r, 3, math.nan_f64()))
	testing.expect(t, !area_empty(r))
}

@(test)
areas_rules :: proc(t: ^testing.T) {
	check_edges(t, XYWH{1, 2, 4, 6})
	check_edges(t, LTWH{1, 2, 4, 6})
	check_edges(t, Corners{1, 2, 5, 8})
	check_edges(t, Corners32{1, 2, 5, 8})
	check_edges(t, Size{1, 2, 4, 6})

	// Zero and negative extents are empty and hold nothing.
	for r in ([]XYWH{{1, 1, 0, 4}, {1, 1, 4, 0}, {1, 1, -1, 4}, {1, 1, 4, -1}}) {
		testing.expect(t, area_empty(r) && !area_contains(r, 1, 1))
		_, n := area_outside(r, XYWH{0, 0, 1, 1})
		testing.expect_value(t, n, 0)
		_, ok := area_intersect(r, XYWH{0, 0, 9, 9})
		testing.expect(t, !ok)
		_, ok = area_inset(r, -4)
		testing.expect(t, !ok)
		_, _, ok = area_clip_segment({0, 0}, {9, 9}, r)
		testing.expect(t, !ok)
	}

	// NaN in any position of either operand.
	nan := math.nan_f64()
	good := Corners{0, 0, 4, 4}
	for i in 0 ..< 4 {
		v := [4]f64{0, 0, 4, 4}
		v[i] = nan
		bad := Corners{v[0], v[1], v[2], v[3]}
		testing.expect(t, area_empty(bad))
		testing.expect(t, !area_contains(bad, 1, 1))
		_, ok := area_intersect(good, bad)
		testing.expectf(t, !ok, "right NaN %d", i)
		_, ok = area_intersect(bad, good)
		testing.expectf(t, !ok, "left NaN %d", i)
		o, n := area_outside(good, bad)
		testing.expect(t, n == 1 && o[0] == good)
		_, n = area_outside(bad, good)
		testing.expect_value(t, n, 0)
		w := [4]f32{0, 0, 4, 4}
		w[i] = math.nan_f32()
		testing.expect(t, area_empty(LTWH{w[0], w[1], w[2], w[3]}))
		testing.expect(t, area_empty(XYWH{v[0], v[1], v[2], v[3]}))
	}

	// Intersection keeps the type, touching edges do not meet, failures are zero.
	r, ok := area_intersect(LTWH{0, 0, 4, 4}, LTWH{2, 1, 4, 4})
	testing.expect(t, ok && r == LTWH{2, 1, 2, 3})
	r, ok = area_intersect(LTWH{0, 0, 4, 4}, LTWH{4, 0, 4, 4})
	testing.expect(t, !ok && r == LTWH{})

	// Infinite edges are allowed.
	inf := math.inf_f64(1)
	everywhere := Corners{-inf, -inf, inf, inf}
	testing.expect(t, !area_empty(everywhere) && area_contains(everywhere, f64(1e300), f64(-1e300)))
	m, mok := area_intersect(everywhere, good)
	testing.expect(t, mok && m == good)
	testing.expect(t, area_contains(XYWH{max(f64), 0, max(f64), 1}, max(f64), 0.5))
	_, _, sok := area_clip_segment({-max(f64), 0}, {max(f64), 0}, good)
	testing.expect(t, !sok)

	// Inset and grow.
	in_, iok := area_inset(Corners{0, 0, 10, 8}, 1)
	testing.expect(t, iok && in_ == Corners{1, 1, 9, 7})
	in_, iok = area_inset(Corners{0, 0, 10, 8}, -2)
	testing.expect(t, iok && in_ == Corners{-2, -2, 12, 10})
	_, iok = area_inset(Corners{0, 0, 10, 8}, 4)
	testing.expect(t, !iok)
	_, iok = area_inset(Corners{0, 0, 10, 8}, nan)
	testing.expect(t, !iok)

	// The frame.
	o, n := area_outside(Size{0, 0, 10, 8}, Size{1, 1, 8, 6})
	testing.expect_value(t, n, 4)
	testing.expect_value(t, o, [4]Size{{0, 0, 10, 1}, {0, 7, 10, 1}, {0, 1, 1, 6}, {9, 1, 1, 6}})
	o, n = area_outside(Size{0, 0, 10, 8}, Size{20, 0, 1, 1})
	testing.expect(t, n == 1 && o[0] == Size{0, 0, 10, 8})

	// A buffer that is too small.
	out: [3]Size
	count, fits := area_outside_all(Size{0, 0, 10, 8}, []Size{{1, 1, 8, 6}}, out[:])
	testing.expect(t, !fits && count == 0)
	big: [4]Size
	count, fits = area_outside_all(Size{0, 0, 10, 8}, []Size{{1, 1, 8, 6}}, big[:])
	testing.expect(t, fits && count == 4)
	count, fits = area_outside_all(Size{0, 0, 10, 8}, []Size{}, big[:0])
	testing.expect(t, !fits && count == 0)

	// A point segment inside, and one along the closed right edge.
	t0, t1, cok := area_clip_segment({1, 1}, {1, 1}, good)
	testing.expect(t, cok && t0 == 0 && t1 == 1)
	t0, t1, cok = area_clip_segment({4, -4}, {4, 8}, good)
	testing.expect(t, cok && abs(t0 - 1.0 / 3) < 1e-12 && abs(t1 - 2.0 / 3) < 1e-12)
}

// Every pair of holes with corners on 0..4 around the area 0.5..3.5. At each half step the
// number of pieces holding the point must be exactly the membership from the definition.
@(test)
areas_partition :: proc(t: ^testing.T) {
	G :: 4
	cases, most := 0, 0
	for hx0 in 0 ..= G {for hx1 in 0 ..= G {for hy0 in 0 ..= G {for hy1 in 0 ..= G {
		for kx0 in 0 ..= G {for kx1 in 0 ..= G {for ky0 in 0 ..= G {for ky1 in 0 ..= G {
			h := Corners{f64(hx0), f64(hy0), f64(hx1), f64(hy1)}
			k := Corners{f64(kx0), f64(ky0), f64(kx1), f64(ky1)}
			c := Corners{0.5, 0.5, 3.5, 3.5}
			out: [16]Corners
			n, ok := area_outside_all(c, {h, k}, out[:])
			bad := !ok
			for y in 0 ..< 2 * G {
				for x in 0 ..< 2 * G {
					px, py := f64(x) / 2, f64(y) / 2
					cover := 0
					for p in out[:n] {
						if px >= p.x0 && px < p.x1 && py >= p.y0 && py < p.y1 {cover += 1}
					}
					ih := px >= h.x0 && px < h.x1 && py >= h.y0 && py < h.y1
					ik := px >= k.x0 && px < k.x1 && py >= k.y0 && py < k.y1
					want := 1 if px >= 0.5 && px < 3.5 && py >= 0.5 && py < 3.5 && !ih && !ik else 0
					if cover != want {bad = true}
				}
			}
			if bad {
				testing.expectf(t, false, "holes %v %v gave %v", h, k, out[:n])
				return
			}
			most = max(most, n)
			cases += 1
		}}}}
	}}}}
	testing.expect_value(t, cases, 390625)
	// The maximum on this grid only: areas_two_holes_need_nine_pieces needs nine.
	testing.expect_value(t, most, 7)
}

// Oracle: integer arithmetic at 61 points along the segment. Every crossing parameter of
// these ends and boxes is a multiple of 1/60, so the sampled range is exact.
@(test)
areas_segment :: proc(t: ^testing.T) {
	N :: 60
	cases := 0
	for ax in 0 ..= 5 {for ay in 0 ..= 5 {for bx in 0 ..= 5 {for by in 0 ..= 5 {
		for x0 in 1 ..= 4 {for x1 in 1 ..= 4 {for y0 in 1 ..= 4 {for y1 in 1 ..= 4 {
			lo, hi := -1, -1
			if x0 < x1 && y0 < y1 {
				for k in 0 ..= N {
					x := N * ax + k * (bx - ax)
					y := N * ay + k * (by - ay)
					if x >= N * x0 && x <= N * x1 && y >= N * y0 && y <= N * y1 {
						if lo < 0 {lo = k}
						hi = k
					}
				}
			}
			t0, t1, ok := area_clip_segment({f64(ax), f64(ay)}, {f64(bx), f64(by)}, Corners{f64(x0), f64(y0), f64(x1), f64(y1)})
			if ok != (lo >= 0) || ok && (abs(t0 - f64(lo) / N) > 1e-12 || abs(t1 - f64(hi) / N) > 1e-12) {
				testing.expectf(t, false, "%v %v %v %v box %v %v %v %v got %v %v %v want %v %v", ax, ay, bx, by, x0, y0, x1, y1, t0, t1, ok, lo, hi)
				return
			}
			cases += 1
		}}}}
	}}}}
	testing.expect_value(t, cases, 331776)
}

// Applying two holes in order can need nine pieces: the second hole splits the first split's
// above and below pieces into three each, the left piece into two, and leaves the right one.
@(test)
areas_two_holes_need_nine_pieces :: proc(t: ^testing.T) {
	c := Corners{0, 0, 6, 6}
	holes := [2]Corners{{3, 2, 5, 4}, {1, 1, 2, 5}}
	out: [16]Corners
	for capacity in ([2]int{7, 8}) {
		n, ok := area_outside_all(c, holes[:], out[:capacity])
		testing.expectf(t, !ok && n == 0, "capacity %d gave %d %v", capacity, n, ok)
	}
	n, ok := area_outside_all(c, holes[:], out[:9])
	testing.expect(t, ok)
	testing.expect_value(t, n, 9)
	cells := 0
	for y in 0 ..< 6 {
		for x in 0 ..< 6 {
			px, py := f64(x) + 0.5, f64(y) + 0.5
			cover := 0
			for p in out[:n] {
				if area_contains(p, px, py) {cover += 1}
			}
			want := 0 if area_contains(holes[0], px, py) || area_contains(holes[1], px, py) else 1
			testing.expectf(t, cover == want, "cell %d %d covered %d times", x, y, cover)
			cells += cover
		}
	}
	testing.expect_value(t, cells, 28)
}

// An inset that is not empty in f64 can be empty once its edges are converted to the
// rectangle's own type. Success means the returned rectangle holds a point.
@(test)
areas_inset_checks_the_returned_type :: proc(t: ^testing.T) {
	// At 2^24 the f32 spacing is 2: 16777217.5 and 16777218.5 both become 16777218.
	big := Corners32{16777216, 0, 16777220, 8}
	r, ok := area_inset(big, 1.5)
	testing.expectf(t, !ok && r == Corners32{}, "collapsed inset gave %v %v", r, ok)
	l, lok := area_inset(LTWH{16777216, 0, 4, 8}, 1.5)
	testing.expectf(t, !lok && l == LTWH{}, "collapsed inset gave %v %v", l, lok)
	wide, wok := area_inset(Corners{16777216, 0, 16777220, 8}, 1.5)
	testing.expect(t, wok && wide == Corners{16777217.5, 1.5, 16777218.5, 6.5})
	// Below the spacing change f32 holds the half points.
	mid, mok := area_inset(Corners32{4194304, 0, 4194308, 8}, 1.5)
	testing.expect(t, mok && mid == Corners32{4194305.5, 1.5, 4194306.5, 6.5})
	low, sok := area_inset(Corners32{0, 0, 4, 8}, 1.5)
	testing.expect(t, sok && low == Corners32{1.5, 1.5, 2.5, 6.5})
	// Growth and infinite edges keep succeeding.
	grown, gok := area_inset(big, -2)
	testing.expect(t, gok && grown == Corners32{16777214, -2, 16777222, 10})
	inf := math.inf_f32(1)
	all, aok := area_inset(Corners32{-inf, -inf, inf, inf}, 1)
	testing.expect(t, aok && all == Corners32{-inf, -inf, inf, inf})
}
