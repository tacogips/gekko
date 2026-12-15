#+test
package layout

// Independent tests. Every expectation is derived from the stated inputs by arithmetic written
// in this file (whole points, greedy line packing, floor division, exact proportional shares).
// Nothing here calls a private production helper to decide what is right. The helpers env_make,
// run, leaf_node, root_node, vp_of, pt and line_shares come from layout_test.odin and only build
// inputs or read results.
//
// Names referenced by check.py's mutation controls: ind_wrapped_line_alignment,
// ind_growth_shares_exact_and_proportional, ind_hits_partition_and_match_paint.

import "core:testing"

// ---- reference arithmetic -------------------------------------------------------------------

ind_floor_div :: proc(a, b: i64) -> i64 {
	q := a / b
	if a % b != 0 && (a < 0) != (b < 0) {
		q -= 1
	}
	return q
}

// Pixel edge for scale k of a tick coordinate: floor((k * v + 128) / 256).
ind_edge :: proc(v, k: i64) -> i64 {
	return ind_floor_div(k * v + 128, 256)
}

ind_snap_rect :: proc(t: Tick_Rect, k: i64) -> Rect {
	x0 := ind_edge(t.left, k)
	x1 := ind_edge(t.left + t.width, k)
	y0 := ind_edge(t.top, k)
	y1 := ind_edge(t.top + t.height, k)
	s := f32(k)
	return Rect{f32(x0) / s, f32(y0) / s, f32(x1 - x0) / s, f32(y1 - y0) / s}
}

// Half-open containment, the rule both paint coverage and hit testing use.
ind_inside :: proc(r: Rect, x, y: f64) -> bool {
	l, t := f64(r.left), f64(r.top)
	return x >= l && x < l + f64(r.width) && y >= t && y < t + f64(r.height)
}

// ---- wrapping row of fixed controls above a growing canvas ----------------------------------

ind_widths := [16]f64{56, 56, 56, 56, 56, 56, 74, 74, 74, 68, 68, 68, 68, 54, 54, 54}

// Greedy packing in ticks with a gap of six points: a control starts a new line only when the
// line is occupied and the line would exceed `inner`.
ind_wrap :: proc(inner: i64) -> (line_of: [16]int, rows: int) {
	used := i64(0)
	count := 0
	for i in 0 ..< 16 {
		w := i64(ind_widths[i]) * TICK
		if count > 0 && used + 6 * TICK + w > inner {
			rows += 1
			used = 0
			count = 0
		}
		if count > 0 {
			used += 6 * TICK
		}
		used += w
		count += 1
		line_of[i] = rows
	}
	rows += 1
	return
}

// Root column (stretch) > toolbar column (padding 8, gap 6, stretch) > wrapping row (gap 6) of
// sixteen fixed controls, then a status leaf 24 high; the canvas is a sibling of the toolbar and grows.
ind_emaki :: proc(ns: ^[21]Node) {
	ns[0] = Node{kind = .Column, parent = -1, align = .Stretch}
	ns[1] = Node{kind = .Column, parent = 0, insets = {8, 8, 8, 8}, gap = 6, align = .Stretch}
	ns[2] = Node{kind = .Row, parent = 1, wrap = true, gap = 6}
	for i in 0 ..< 16 {
		ns[3 + i] = Node{kind = .Leaf, parent = 2, x = {intrinsic = ind_widths[i]}, y = {intrinsic = 30}}
	}
	ns[19] = Node{kind = .Leaf, parent = 1, y = {intrinsic = 24}}
	ns[20] = Node{kind = .Leaf, parent = 0, grow = 1}
}

@(test)
ind_emaki_geometry_exact :: proc(tt: ^testing.T) {
	ns: [21]Node
	ind_emaki(&ns)
	e := env_make(21)
	defer env_free(&e)
	Case :: struct {
		w, h: f64,
	}
	// 1098 is the exact one-line width (16 controls, 15 gaps, padding): one tick less wraps one control.
	cases := [?]Case{{1100, 720}, {1098, 720}, {1098 - 1.0 / 256, 720}, {360, 240}, {360, 100}, {97, 60}, {20, 50}}
	for c, ci in cases {
		wt := i64(c.w * TICK)
		ht := i64(c.h * TICK)
		line_of, rows := ind_wrap(wt - 16 * TICK)
		row_h := i64(rows) * 30 * TICK + i64(rows - 1) * 6 * TICK
		tb_h := 16 * TICK + row_h + 6 * TICK + 24 * TICK
		want: [21]Tick_Rect
		want[0] = Tick_Rect{0, 0, wt, ht}
		want[1] = Tick_Rect{0, 0, wt, tb_h}
		want[2] = Tick_Rect{8 * TICK, 8 * TICK, wt - 16 * TICK, row_h}
		x := i64(0)
		prev_line := -1
		for i in 0 ..< 16 {
			w := i64(ind_widths[i]) * TICK
			if line_of[i] != prev_line {
				x = 8 * TICK
				prev_line = line_of[i]
			} else {
				x += 6 * TICK
			}
			want[3 + i] = Tick_Rect{x, 8 * TICK + i64(line_of[i]) * 36 * TICK, w, 30 * TICK}
			x += w
		}
		want[19] = Tick_Rect{8 * TICK, 8 * TICK + row_h + 6 * TICK, wt - 16 * TICK, 24 * TICK}
		want[20] = Tick_Rect{0, tb_h, wt, max(i64(0), ht - tb_h)}
		for k in 1 ..= 2 {
			d := run(&e, ns[:], vp_of(c.w, c.h), k)
			if !testing.expectf(tt, d.code == .None, "emaki case %d scale %d: %v", ci, k, d) {
				continue
			}
			r := view(e.pub)
			if !testing.expectf(tt, len(r) == 21, "emaki case %d scale %d: %d results", ci, k, len(r)) {
				continue
			}
			for i in 0 ..< 21 {
				if r[i].logical != want[i] {
					testing.expectf(tt, false, "emaki case %d scale %d node %d logical %v, want %v", ci, k, i, r[i].logical, want[i])
				}
				if r[i].snapped != ind_snap_rect(want[i], i64(k)) {
					testing.expectf(tt, false, "emaki case %d scale %d node %d snapped %v, want %v", ci, k, i, r[i].snapped, ind_snap_rect(want[i], i64(k)))
				}
			}
			for i in 0 ..< 16 {
				testing.expectf(tt, r[3 + i].line == line_of[i], "emaki case %d control %d line %d, want %d", ci, i, r[3 + i].line, line_of[i])
			}
		}
	}
	// Literal anchors for the 360 x 240 frame, independent of the reference loop above:
	// lines are 5, 4, 4 and 3 controls, rows 138 high, toolbar 184, canvas 56 at y 184.
	testing.expect_value(tt, run(&e, ns[:], vp_of(360, 240)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[3 + 15].line, 3)
	testing.expect_value(tt, r[1].logical.height, pt(184))
	testing.expect_value(tt, r[20].logical, Tick_Rect{0, pt(184), pt(360), pt(56)})
	testing.expect_value(tt, r[3 + 5].logical.left, pt(8)) // the sixth control opens line 1
	testing.expect_value(tt, r[3 + 6].logical.left, pt(8 + 56 + 6))
}

// ---- toolbar with a growing entry and fixed controls ----------------------------------------

ind_fixed :: proc(parent: int, width, height: f64) -> Node {
	return Node {
		kind = .Leaf,
		parent = parent,
		x = {mode = .Explicit, explicit_size = width},
		y = {mode = .Explicit, explicit_size = height},
	}
}

@(test)
ind_toolbar_growing_entry :: proc(tt: ^testing.T) {
	// Row with 8 point side padding, centered across a 44 point height: entry (grows, 28 high),
	// 4 spacer, 28 button, 8 spacer, two 64 buttons.
	ns := [7]Node {
		root_node(.Row),
		Node{kind = .Leaf, parent = 0, grow = 1, y = {mode = .Explicit, explicit_size = 28}},
		Node{kind = .Leaf, parent = 0, x = {mode = .Explicit, explicit_size = 4}},
		ind_fixed(0, 28, 28),
		Node{kind = .Leaf, parent = 0, x = {mode = .Explicit, explicit_size = 8}},
		ind_fixed(0, 64, 28),
		ind_fixed(0, 64, 28),
	}
	ns[0].insets = {
		left  = 8,
		right = 8,
	}
	ns[0].align = .Center
	e := env_make(7)
	defer env_free(&e)
	fixed_w := [6]i64{0, 4, 28, 8, 64, 64} // entry width is decided per frame
	heights := [6]i64{28, 0, 28, 0, 28, 28}
	// 600 grows the entry; 184 is the exact fit (entry 0); 100 overflows toward +x and never shrinks.
	for w in ([?]f64{600, 184, 100, 1000.5, 183.99609375}) {
		wt := i64(w * TICK)
		entry := max(i64(0), wt - 16 * TICK - 168 * TICK)
		for k in 1 ..= 2 {
			d := run(&e, ns[:], vp_of(w, 44), k)
			if !testing.expectf(tt, d.code == .None, "toolbar width %v scale %d: %v", w, k, d) {
				continue
			}
			r := view(e.pub)
			x := i64(8 * TICK)
			for i in 0 ..< 6 {
				cw := fixed_w[i] * TICK
				if i == 0 {
					cw = entry
				}
				top := (44 - heights[i]) * TICK / 2
				want := Tick_Rect{x, top, cw, heights[i] * TICK}
				if r[i + 1].logical != want {
					testing.expectf(tt, false, "toolbar width %v scale %d child %d logical %v, want %v", w, k, i, r[i + 1].logical, want)
				}
				if r[i + 1].snapped != ind_snap_rect(want, i64(k)) {
					testing.expectf(tt, false, "toolbar width %v scale %d child %d snapped %v", w, k, i, r[i + 1].snapped)
				}
				x += cw
			}
		}
	}
	// Literal anchor at 600: entry [8, 424), last button ends at 592 = 600 - 8.
	testing.expect_value(tt, run(&e, ns[:], vp_of(600, 44)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].logical, Tick_Rect{pt(8), pt(8), pt(416), pt(28)})
	testing.expect_value(tt, r[6].logical.left + r[6].logical.width, pt(592))
}

// ---- vertical body with reserved header and footer ------------------------------------------

@(test)
ind_header_body_footer :: proc(tt: ^testing.T) {
	ns := [4]Node {
		root_node(.Column),
		Node{kind = .Leaf, parent = 0, y = {mode = .Explicit, explicit_size = 40}},
		Node{kind = .Leaf, parent = 0, grow = 1},
		Node{kind = .Leaf, parent = 0, y = {mode = .Explicit, explicit_size = 30}},
	}
	ns[0].align = .Stretch
	e := env_make(4)
	defer env_free(&e)
	// 70 is the exact reserve; one tick below it, and anything shorter, never moves the header and
	// the footer follows the body at its base height, past the viewport.
	for h in ([?]f64{300, 70, 69.99609375, 50, 0, 1000.5}) {
		ht := i64(h * TICK)
		body_h := max(i64(0), ht - 70 * TICK)
		want := [4]Tick_Rect {
			{0, 0, pt(200), ht},
			{0, 0, pt(200), pt(40)},
			{0, pt(40), pt(200), body_h},
			{0, pt(40) + body_h, pt(200), pt(30)},
		}
		for k in 1 ..= 2 {
			d := run(&e, ns[:], vp_of(200, h), k)
			if !testing.expectf(tt, d.code == .None, "header/footer height %v scale %d: %v", h, k, d) {
				continue
			}
			r := view(e.pub)
			for i in 0 ..< 4 {
				if r[i].logical != want[i] || r[i].snapped != ind_snap_rect(want[i], i64(k)) {
					testing.expectf(tt, false, "header/footer height %v scale %d node %d: %v %v, want %v", h, k, i, r[i].logical, r[i].snapped, want[i])
				}
			}
		}
	}
}

// ---- alignment inside wrapped lines ---------------------------------------------------------

@(test)
ind_wrapped_line_alignment :: proc(tt: ^testing.T) {
	// Width 10: leaves 4x3 and 4x5 share line 0 (5 tall); the 9x2 leaf is alone on line 1 (2 tall).
	e := env_make(4)
	defer env_free(&e)
	nodes := []Node{root_node(.Row), leaf_node(0, 4, 3), leaf_node(0, 4, 5), leaf_node(0, 9, 2)}
	nodes[0].wrap = true
	Want :: struct {
		align:  Align,
		top:    [3]i64,
		height: [3]i64,
	}
	wants := [?]Want {
		{.Start, {0, 0, 5}, {3, 5, 2}},
		{.Center, {1, 0, 5}, {3, 5, 2}},
		{.End, {2, 0, 5}, {3, 5, 2}},
		{.Stretch, {0, 0, 5}, {5, 5, 2}},
	}
	for wc in wants {
		nodes[0].align = wc.align
		d := run(&e, nodes, vp_of(10, 100))
		if !testing.expectf(tt, d.code == .None, "wrapped-line alignment %v: %v", wc.align, d) {
			continue
		}
		r := view(e.pub)
		for i in 0 ..< 3 {
			ok := r[i + 1].logical.top == pt(wc.top[i]) && r[i + 1].logical.height == pt(wc.height[i])
			testing.expectf(tt, ok, "wrapped-line alignment %v child %d: top %d height %d", wc.align, i, r[i + 1].logical.top, r[i + 1].logical.height)
		}
		testing.expect_value(tt, r[1].logical.left, i64(0))
		testing.expect_value(tt, r[2].logical.left, pt(4))
		testing.expect_value(tt, r[3].logical.left, i64(0))
		testing.expect_value(tt, r[3].line, 1)
		testing.expect_value(tt, r[0].measured[1], pt(7)) // 5 + 2, no gap
	}
}

// ---- flexible growth ------------------------------------------------------------------------

ind_check_shares :: proc(tt: ^testing.T, e: ^Env, weights: []i64, inner: i64) {
	n := len(weights)
	bases := make([]i64, n)
	caps := make([]i64, n)
	defer delete(bases)
	defer delete(caps)
	total := i64(0)
	for i in 0 ..< n {
		caps[i] = -1 // no maximum
		total += weights[i]
	}
	shares, code := line_shares(e, bases, caps, weights, 0, inner)
	testing.expectf(tt, code == .None, "growth update failed: %v", code)
	sum := i64(0)
	for i in 0 ..< n {
		sum += shares[i]
		// exact share is inner * w / total; prefix rounding stays strictly within one tick of it
		off := shares[i] * total - inner * weights[i]
		testing.expectf(tt, abs(off) < total, "growth share %d of %v in %d ticks is %d", i, weights, inner, shares[i])
	}
	testing.expectf(tt, sum == inner, "growth sum %d != %d for weights %v", sum, inner, weights)
}

@(test)
ind_growth_shares_exact_and_proportional :: proc(tt: ^testing.T) {
	e := env_make(9)
	defer env_free(&e)
	inners := [?]i64{1, 2, 7, 100, 25600, 99999}
	for inner in inners {
		ind_check_shares(tt, &e, []i64{1, 2, 4}, inner)
		ind_check_shares(tt, &e, []i64{3, 5, 7, 11}, inner)
		ind_check_shares(tt, &e, []i64{255, 1}, inner)
		ind_check_shares(tt, &e, []i64{1, 1, 1}, inner)
		ind_check_shares(tt, &e, []i64{255, 255, 255, 255}, inner)
	}
	// Hand-solved water levels with caps 5, 100, 7 and weights 1, 2, 3:
	//   60 ticks: level 24, the first and last saturate -> 5, 48, 7
	//   20 ticks: level 13/3 with only the last saturated: residual 13 over weights 1 and 2 -> 4, 9, 7
	//   200 ticks: more room than the 112 of capacity -> every child at its cap
	cases := [?]struct {
		inner: i64,
		want:  [3]i64,
	}{{60, {5, 48, 7}}, {20, {4, 9, 7}}, {200, {5, 100, 7}}}
	for c in cases {
		shares, code := line_shares(&e, []i64{0, 0, 0}, []i64{5, 100, 7}, []i64{1, 2, 3}, 0, c.inner)
		testing.expectf(tt, code == .None, "capped growth failed: %v", code)
		for i in 0 ..< 3 {
			testing.expectf(tt, shares[i] == c.want[i], "capped growth sum check, inner %d child %d: %d, want %d", c.inner, i, shares[i], c.want[i])
		}
	}
}

// ---- hits and paint agree -------------------------------------------------------------------

@(test)
ind_hits_partition_and_match_paint :: proc(tt: ^testing.T) {
	// Three equal flexible children share one origin and width. Paint coverage and hit testing
	// both read the snapped half-open rectangles, so every pixel center inside the parent belongs
	// to exactly one child, and no center outside it belongs to any.
	nodes := []Node{root_node(.Row), leaf_node(0, 0, 1), leaf_node(0, 0, 1), leaf_node(0, 0, 1)}
	for i in 1 ..< 4 {
		nodes[i].grow = 1
	}
	e := env_make(4)
	defer env_free(&e)
	Frame :: struct {
		left, w: f64,
	}
	// 3.7 + 1 yields two children whose snapped boxes are empty at 1x
	frames := [?]Frame{{0, 10}, {0.3, 10}, {-0.5, 7.3}, {3.7, 1}, {0, 0}, {-2.25, 9.5}, {10, 3}}
	for f, fi in frames {
		for k in 1 ..= 2 {
			d := run(&e, nodes, Viewport{f.left, 0, f.w, 1}, k)
			if !testing.expectf(tt, d.code == .None, "partition frame %d scale %d: %v", fi, k, d) {
				continue
			}
			r := view(e.pub)
			bad := 0
			for step in -40 * k ..< 40 * k {
				x := (f64(step) + 0.5) / f64(k)
				hits := 0
				for i in 1 ..< 4 {
					if ind_inside(r[i].snapped, x, 0.5) {
						hits += 1
					}
				}
				want := 1 if ind_inside(r[0].snapped, x, 0.5) else 0
				if hits != want {
					bad += 1
				}
			}
			testing.expectf(tt, bad == 0, "partition frame %d scale %d: %d pixel centers hit the wrong number of children", fi, k, bad)
			for i in 1 ..< 3 {
				edge := r[i].snapped.left + r[i].snapped.width
				testing.expectf(tt, edge == r[i + 1].snapped.left, "partition frame %d scale %d: edge %v != next left %v", fi, k, edge, r[i + 1].snapped.left)
			}
			testing.expect_value(tt, r[1].snapped.left, r[0].snapped.left)
			testing.expect_value(tt, r[3].snapped.left + r[3].snapped.width, r[0].snapped.left + r[0].snapped.width)
		}
	}
}

// ---- resize sequences -----------------------------------------------------------------------

@(test)
ind_resize_round_trip_and_failed_resize :: proc(tt: ^testing.T) {
	ns: [21]Node
	ind_emaki(&ns)
	e := env_make(21)
	defer env_free(&e)
	first: [21]Result
	testing.expect_value(tt, run(&e, ns[:], vp_of(1100, 720), 2).code, Code.None)
	copy(first[:], view(e.pub))
	sizes := [?][2]f64{{360, 240}, {360, 100}, {97, 60}, {1100, 720}}
	for s, si in sizes {
		testing.expectf(tt, run(&e, ns[:], vp_of(s[0], s[1]), 2).code == .None, "resize %d failed", si)
	}
	// the same viewport again reproduces the first publication field for field
	r := view(e.pub)
	for i in 0 ..< 21 {
		testing.expectf(tt, r[i] == first[i], "round trip changed node %d: %v, first %v", i, r[i], first[i])
	}
	// a rejected resize changes neither the used count nor any byte of the backing
	saved: [21]Result
	copy(saved[:], e.backing)
	bad := [?]Viewport{{0, 0, -1, 720}, {0, 0, 1100, -1}, {0, 0, 16777217, 720}, {16777216, 0, 1, 1}}
	for b, bi in bad {
		d := run(&e, ns[:], b, 2)
		testing.expectf(tt, d.code != .None, "bad viewport %d unexpectedly succeeded", bi)
		testing.expect_value(tt, e.pub.used, 21)
		for i in 0 ..< 21 {
			testing.expectf(tt, e.backing[i] == saved[i], "bad viewport %d changed node %d", bi, i)
		}
	}
	// and the next valid resize recovers
	testing.expect_value(tt, run(&e, ns[:], vp_of(360, 240), 2).code, Code.None)
	testing.expect_value(tt, view(e.pub)[20].logical, Tick_Rect{0, pt(184), pt(360), pt(56)})
}

// ---- malformed trees ------------------------------------------------------------------------

@(test)
ind_wrap_axis_and_primary :: proc(tt: ^testing.T) {
	e := env_make(2)
	defer env_free(&e)
	nodes := []Node{root_node(.Column), leaf_node(0, 1, 1)}
	nodes[0].wrap = true
	// wrapping flows along the request's primary axis only
	d := run(&e, nodes, vp_of(10, 10))
	testing.expect_value(tt, d.code, Code.Incompatible_Option)
	testing.expect_value(tt, d.field, Field.Wrap)
	testing.expect_value(tt, d.axis, Diag_Axis.Y)
	testing.expect_value(tt, d.index, 0)
	testing.expect_value(tt, run(&e, nodes, vp_of(10, 10), 1, .Y).code, Code.None)
	// a rejection leaves nothing published for a fresh publication
	fresh := env_make(2)
	defer env_free(&fresh)
	testing.expect_value(tt, run(&fresh, nodes, vp_of(10, 10)).code, Code.Incompatible_Option)
	testing.expect_value(tt, len(view(fresh.pub)), 0)
}
