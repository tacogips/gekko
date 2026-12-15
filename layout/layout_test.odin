#+test
package layout

// Package tests. Expected values here are written from the design's worked examples and from
// arithmetic done by hand, never from production helpers. Decisions that public output masks
// (growth shares, counters) are checked through private procedures.

import "core:math"
import "core:testing"

TICK :: 256

Env :: struct {
	work:    []Work,
	backing: []Result,
	pub:     Publication,
}

env_make :: proc(n: int) -> Env {
	e: Env
	e.work = make([]Work, n)
	e.backing = make([]Result, n)
	e.pub = publication_make(e.backing)
	return e
}

env_free :: proc(e: ^Env) {
	delete(e.work)
	delete(e.backing)
}

run :: proc(e: ^Env, nodes: []Node, vp: Viewport, scale := 1, primary := Axis.X) -> Diagnostic {
	return update(Request{nodes = nodes, viewport = vp, scale = scale, primary = primary}, e.work, &e.pub)
}

leaf_node :: proc(parent: int, w, h: f64) -> Node {
	return Node{kind = .Leaf, parent = parent, x = {intrinsic = w}, y = {intrinsic = h}}
}

box_node :: proc(kind: Kind, parent: int) -> Node {
	return Node{kind = kind, parent = parent}
}

root_node :: proc(kind: Kind) -> Node {
	return Node{kind = kind, parent = -1}
}

vp_of :: proc(w, h: f64) -> Viewport {
	return Viewport{0, 0, w, h}
}

// Whole points as ticks.
pt :: proc(v: i64) -> i64 {
	return v * TICK
}

@(test)
simple_row :: proc(tt: ^testing.T) {
	nodes := []Node{root_node(.Row), leaf_node(0, 10, 4), leaf_node(0, 20, 6), leaf_node(0, 5, 2)}
	e := env_make(len(nodes))
	defer env_free(&e)
	d := run(&e, nodes, vp_of(100, 50))
	testing.expect_value(tt, d.code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, len(r), 4)
	testing.expect_value(tt, r[0].logical, Tick_Rect{0, 0, pt(100), pt(50)})
	testing.expect_value(tt, r[0].measured, [2]i64{pt(35), pt(6)})
	testing.expect_value(tt, r[1].logical, Tick_Rect{0, 0, pt(10), pt(4)})
	testing.expect_value(tt, r[2].logical, Tick_Rect{pt(10), 0, pt(20), pt(6)})
	testing.expect_value(tt, r[3].logical, Tick_Rect{pt(30), 0, pt(5), pt(2)})
	testing.expect_value(tt, r[3].snapped, Rect{30, 0, 5, 2})
}

@(test)
inclusive_exact_fit_and_strict_break :: proc(tt: ^testing.T) {
	// Bases 4 and 5 with gap 1: exactly 10 fits, one tick less wraps (even when both snap to 10).
	nodes := []Node{root_node(.Row), leaf_node(0, 4, 1), leaf_node(0, 5, 1)}
	nodes[0].wrap = true
	nodes[0].gap = 1
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(10, 10)).code, Code.None)
	testing.expect_value(tt, view(e.pub)[1].line, 0)
	testing.expect_value(tt, view(e.pub)[2].line, 0)
	testing.expect_value(tt, run(&e, nodes, vp_of(9.99609375, 10)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[2].line, 1)
	testing.expect_value(tt, r[2].logical.left, 0)
	testing.expect_value(tt, r[2].logical.top, pt(1) + pt(1))
	testing.expect_value(tt, r[0].logical.width, pt(10) - 1)
	testing.expect_value(tt, r[0].snapped.width, 10)
}

@(test)
wrapping_lines_and_oversized_first :: proc(tt: ^testing.T) {
	nodes := []Node {
		root_node(.Row),
		leaf_node(0, 30, 3), // wider than the span: alone on line 0, no empty predecessor
		leaf_node(0, 4, 5),
		leaf_node(0, 4, 2),
		leaf_node(0, 4, 7),
	}
	nodes[0].wrap = true
	nodes[0].gap = 2
	nodes[0].insets = {left = 1, top = 1, right = 1, bottom = 1}
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(20, 100)).code, Code.None)
	r := view(e.pub)
	// inner width 18: line 0 = [30]; line 1 = 4,4,4 (4+2+4+2+4 = 16 <= 18)
	lines := [5]int{0, 0, 1, 1, 1}
	for i in 0 ..< 5 {
		testing.expect_value(tt, r[i].line, lines[i])
	}
	testing.expect_value(tt, r[1].logical, Tick_Rect{pt(1), pt(1), pt(30), pt(3)})
	testing.expect_value(tt, r[2].logical, Tick_Rect{pt(1), pt(1 + 3 + 2), pt(4), pt(5)})
	testing.expect_value(tt, r[3].logical.left, pt(1 + 4 + 2))
	testing.expect_value(tt, r[4].logical.left, pt(1 + 8 + 4))
	// row measured width: one unbroken line 30+4+4+4 plus 3 gaps and 2 insets; height at assigned width.
	testing.expect_value(tt, r[0].measured[0], pt(42 + 6 + 2))
	testing.expect_value(tt, r[0].measured[1], pt(3 + 2 + 7 + 2))
}

@(test)
nonwrapping_row_overflows_toward_positive_axis :: proc(tt: ^testing.T) {
	nodes := []Node{root_node(.Row), leaf_node(0, 60, 1), leaf_node(0, 60, 1)}
	nodes[0].gap = 4
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(50, 10)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].logical.left, 0)
	testing.expect_value(tt, r[2].logical.left, pt(64))
	testing.expect_value(tt, r[2].logical.width, pt(60)) // never shrunk
	testing.expect_value(tt, r[2].line, 0)
}

// Builds a single row line of leaves with given bases, caps (ticks above base, <0 for none) and
// weights, in a viewport of `inner` ticks, and returns the shares reconstructed from the widths.
line_shares :: proc(e: ^Env, bases, caps, weights: []i64, gap, inner: i64) -> (shares: [8]i64, code: Code) {
	n := len(bases)
	nodes := make([]Node, n + 1)
	defer delete(nodes)
	nodes[0] = root_node(.Row)
	nodes[0].gap = f64(gap) / TICK
	for i in 0 ..< n {
		lf := leaf_node(0, f64(bases[i]) / TICK, 1)
		lf.grow = int(weights[i])
		if caps[i] >= 0 {
			lf.x.has_max = true
			lf.x.max = f64(bases[i] + caps[i]) / TICK
		}
		nodes[i + 1] = lf
	}
	d := run(e, nodes, vp_of(f64(inner) / TICK, 10))
	if d.code != .None {
		return {}, d.code
	}
	r := view(e.pub)
	for i in 0 ..< n {
		shares[i] = r[i + 1].logical.width - bases[i]
	}
	return shares, .None
}

@(test)
water_filling_witnesses :: proc(tt: ^testing.T) {
	e := env_make(9)
	defer env_free(&e)
	// weights [100,200], caps [1000,10], spend 15 -> [5,10]; 14 -> [4,10]; 16 -> [6,10]
	for want in ([3][2]i64{{15, 5}, {14, 4}, {16, 6}}) {
		got, code := line_shares(&e, {0, 0}, {1000, 10}, {100, 200}, 0, want[0])
		testing.expect_value(tt, code, Code.None)
		testing.expect_value(tt, got[0], want[1])
		testing.expect_value(tt, got[1], i64(10))
	}
	// all saturated: capacities 3 and 4, plenty of room
	got, _ := line_shares(&e, {0, 0}, {3, 4}, {1, 1}, 0, 100)
	testing.expect_value(tt, got[0], i64(3))
	testing.expect_value(tt, got[1], i64(4))
	// one tick shared by three equal weights goes to the last child
	got, _ = line_shares(&e, {0, 0, 0}, {-1, -1, -1}, {1, 1, 1}, 0, 1)
	testing.expect_value(tt, got[0], i64(0))
	testing.expect_value(tt, got[1], i64(0))
	testing.expect_value(tt, got[2], i64(1))
	// bases 2,2 weights 1,3 in span 12 -> 4,8 (widths); capping the second at 5 -> 7,5
	got, _ = line_shares(&e, {2, 2}, {-1, -1}, {1, 3}, 0, 12)
	testing.expect_value(tt, got[0] + 2, i64(4))
	testing.expect_value(tt, got[1] + 2, i64(8))
	got, _ = line_shares(&e, {2, 2}, {-1, 3}, {1, 3}, 0, 12)
	testing.expect_value(tt, got[0] + 2, i64(7))
	testing.expect_value(tt, got[1] + 2, i64(5))
	// shortage never shrinks
	got, _ = line_shares(&e, {2, 2}, {-1, -1}, {1, 3}, 0, 3)
	testing.expect_value(tt, got[0], i64(0))
	testing.expect_value(tt, got[1], i64(0))
	// duplicate breakpoints: two children saturate at the same level, one stays open
	got, _ = line_shares(&e, {0, 0, 0}, {10, 20, 1000}, {1, 2, 1}, 0, 100)
	testing.expect_value(tt, got[0], i64(10))
	testing.expect_value(tt, got[1], i64(20))
	testing.expect_value(tt, got[2], i64(70))
}

@(test)
zero_basis_grow_takes_residual_after_later_fixed_siblings :: proc(tt: ^testing.T) {
	nodes := []Node{root_node(.Row), leaf_node(0, 0, 1), leaf_node(0, 10, 1), leaf_node(0, 5, 1)}
	nodes[1].grow = 1
	nodes[0].gap = 1
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(40, 5)).code, Code.None)
	r := view(e.pub)
	// 40 - gaps 2 - fixed 15 = 23
	testing.expect_value(tt, r[1].logical.width, pt(23))
	testing.expect_value(tt, r[2].logical.left, pt(24))
	testing.expect_value(tt, r[3].logical.left, pt(35))
}

@(test)
private_fill_shares_matches_full_comparison :: proc(tt: ^testing.T) {
	// distribute() on a prepared line: weights 100,200 caps 1000,10 spend 15.
	w := make([]Work, 2)
	defer delete(w)
	w[0] = Work {
		first = -1,
		last = -1,
		next = 1,
		weight = 100,
		cap = 1000,
	}
	w[1] = Work {
		first = -1,
		last = -1,
		next = -1,
		weight = 200,
		cap = 10,
	}
	distribute(w, 0, -1, 15, 1010)
	testing.expect_value(tt, w[0].share, i64(5))
	testing.expect_value(tt, w[1].share, i64(10))
	// early exit equals the full comparison: level_fits agrees with a plain sum at probes
	for p in i64(0) ..= 40 {
		total := min(i64(1) * w[0].cap, p * w[0].weight) + min(i64(1) * w[1].cap, p * w[1].weight)
		testing.expect_value(tt, level_fits(w, 0, -1, p, 1, 15), total <= 15)
	}
}

@(test)
column_alignment :: proc(tt: ^testing.T) {
	build :: proc(a: Align) -> [5]Node {
		ns := [5]Node{root_node(.Column), leaf_node(0, 10, 4), leaf_node(0, 10, 4), leaf_node(0, 10, 4), leaf_node(0, 70, 4)}
		ns[0].align = a
		ns[2].x.mode = .Explicit
		ns[2].x.explicit_size = 10
		ns[3].x.has_max = true
		ns[3].x.max = 30
		return ns
	}
	e := env_make(5)
	defer env_free(&e)
	nodes := build(.Center)
	testing.expect_value(tt, run(&e, nodes[:], vp_of(50, 100)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].logical.left, pt(20)) // (50-10)/2
	testing.expect_value(tt, r[4].logical.left, 0) // overflow: slack negative -> start
	testing.expect_value(tt, r[4].logical.width, pt(70))
	nodes = build(.End)
	testing.expect_value(tt, run(&e, nodes[:], vp_of(50, 100)).code, Code.None)
	testing.expect_value(tt, view(e.pub)[1].logical.left, pt(40))
	nodes = build(.Stretch)
	testing.expect_value(tt, run(&e, nodes[:], vp_of(50, 100)).code, Code.None)
	r = view(e.pub)
	testing.expect_value(tt, r[1].logical.width, pt(50)) // auto stretches
	testing.expect_value(tt, r[2].logical.width, pt(10)) // explicit anchors at start
	testing.expect_value(tt, r[2].logical.left, 0)
	testing.expect_value(tt, r[3].logical.width, pt(30)) // capped stretch anchors at start
	testing.expect_value(tt, r[3].logical.left, 0)
	// odd slack floors in ticks
	nodes = build(.Center)
	nodes[1].x.intrinsic = 10
	testing.expect_value(tt, run(&e, nodes[:], Viewport{0, 0, 10 + 1.0 / 256, 100}).code, Code.None)
	testing.expect_value(tt, view(e.pub)[1].logical.left, 0)
}

@(test)
transposed_primary_axis :: proc(tt: ^testing.T) {
	// Primary Y: a wrapping column forms lines along Y; the row-major X result follows.
	nodes := []Node{root_node(.Column), leaf_node(0, 3, 4), leaf_node(0, 5, 4), leaf_node(0, 2, 4)}
	nodes[0].wrap = true
	nodes[0].gap = 1
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 9), 1, .Y).code, Code.None)
	r := view(e.pub)
	// inner height 9: 4 + 1 + 4 fits, third wraps
	testing.expect_value(tt, r[1].line, 0)
	testing.expect_value(tt, r[2].line, 0)
	testing.expect_value(tt, r[3].line, 1)
	testing.expect_value(tt, r[2].logical.top, pt(5))
	testing.expect_value(tt, r[3].logical.top, 0)
	// second line's x follows the first line's natural width (max 5) and one gap
	testing.expect_value(tt, r[3].logical.left, pt(6))
	// Wrap on the other main axis is rejected for this primary
	nodes[0].kind = .Row
	d := run(&e, nodes, vp_of(100, 9), 1, .Y)
	testing.expect_value(tt, d.code, Code.Incompatible_Option)
	testing.expect_value(tt, d.field, Field.Wrap)
}

@(test)
interleaved_subtrees_keep_index_order :: proc(tt: ^testing.T) {
	nodes := []Node {
		root_node(.Row), // 0
		box_node(.Column, 0), // 1 A
		box_node(.Column, 0), // 2 B
		leaf_node(1, 3, 1), // 3 a1
		leaf_node(2, 4, 1), // 4 b1
		leaf_node(1, 5, 1), // 5 a2
	}
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 100)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].logical.width, pt(5)) // A holds a1, a2 stacked
	testing.expect_value(tt, r[2].logical.left, pt(5))
	testing.expect_value(tt, r[3].logical.top, 0)
	testing.expect_value(tt, r[5].logical.top, pt(1)) // a2 after a1 regardless of b1 between
}

@(test)
explicit_and_constrained_sizes :: proc(tt: ^testing.T) {
	nodes := []Node{root_node(.Row), leaf_node(0, 5, 5), leaf_node(0, 5, 5), leaf_node(0, 50, 5)}
	nodes[1].x.mode = .Explicit
	nodes[1].x.explicit_size = 12
	nodes[1].x.min = 15 // explicit sizes clamp: min raises
	nodes[2].x.min = 9 // auto intrinsic 5 raised to 9
	nodes[3].x.has_max = true
	nodes[3].x.max = 0 // zero is a real cap
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 10)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].logical.width, pt(15))
	testing.expect_value(tt, r[2].logical.width, pt(9))
	testing.expect_value(tt, r[3].logical.width, i64(0))
	testing.expect_value(tt, r[3].measured[0], i64(0))
}

@(test)
nested_containers_measure_and_inset :: proc(tt: ^testing.T) {
	// root column > row with padding > two leaves
	nodes := []Node{root_node(.Column), box_node(.Row, 0), leaf_node(1, 10, 20), leaf_node(1, 6, 8)}
	nodes[1].insets = {left = 2, top = 3, right = 4, bottom = 5}
	nodes[1].gap = 1
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 100)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[1].measured, [2]i64{pt(2 + 10 + 1 + 6 + 4), pt(3 + 20 + 5)})
	testing.expect_value(tt, r[1].logical, Tick_Rect{0, 0, pt(23), pt(28)})
	testing.expect_value(tt, r[2].logical, Tick_Rect{pt(2), pt(3), pt(10), pt(20)})
	testing.expect_value(tt, r[3].logical, Tick_Rect{pt(13), pt(3), pt(6), pt(8)})
	// padding that exhausts the box still starts children at origin + inset
	nodes[1].x.mode = .Explicit
	nodes[1].x.explicit_size = 3
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 100)).code, Code.None)
	r = view(e.pub)
	testing.expect_value(tt, r[2].logical.left, pt(2))
	testing.expect_value(tt, r[3].logical.left, pt(13))
}

@(test)
snapping_edges_and_scales :: proc(tt: ^testing.T) {
	// signed ties: -129,-128,-127 ticks at 1x -> -1,0,0 ; -65,-64,-63 at 2x -> -1,0,0
	for c in ([6][3]i64{{1, -129, -1}, {1, -128, 0}, {1, -127, 0}, {2, -65, -1}, {2, -64, 0}, {2, -63, 0}}) {
		testing.expect_value(tt, snap_edge(int(c[0]), c[1]), c[2])
	}
	// three equal flexible children across 10 points: edges 3 and 7 at 1x, 3.5 and 6.5 at 2x
	nodes := []Node{root_node(.Row), leaf_node(0, 0, 1), leaf_node(0, 0, 1), leaf_node(0, 0, 1)}
	for i in 1 ..< 4 {
		nodes[i].grow = 1
	}
	e := env_make(len(nodes))
	defer env_free(&e)
	testing.expect_value(tt, run(&e, nodes, vp_of(10, 1), 1).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[2].snapped.left, 3)
	testing.expect_value(tt, r[3].snapped.left, 7)
	testing.expect_value(tt, run(&e, nodes, vp_of(10, 1), 2).code, Code.None)
	r = view(e.pub)
	testing.expect_value(tt, r[2].snapped.left, 3.5)
	testing.expect_value(tt, r[3].snapped.left, 6.5)
	// equal logical edges stay equal; adjacent boxes share one snapped edge
	for i in 1 ..< 3 {
		testing.expect_value(tt, r[i].snapped.left + r[i].snapped.width, r[i + 1].snapped.left)
	}
	// a negative origin
	testing.expect_value(tt, run(&e, nodes, Viewport{-0.5, -0.25, 10, 1}, 1).code, Code.None)
	r = view(e.pub)
	testing.expect_value(tt, r[0].snapped.left, 0) // -128 ticks -> 0
	testing.expect_value(tt, r[0].snapped.top, 0) // -64 ticks -> floor(64/256) = 0
	testing.expect_value(tt, run(&e, nodes, Viewport{-0.50390625, 0, 10, 1}, 1).code, Code.None) // -129 ticks
	testing.expect_value(tt, view(e.pub)[0].snapped.left, -1)
}

@(test)
quantization_rules :: proc(tt: ^testing.T) {
	testing.expect_value(tt, ticks(1.0 / 512), i64(1)) // equality gives one tick
	testing.expect_value(tt, ticks(1.0 / 512 - 1e-9), i64(0))
	testing.expect_value(tt, ticks(0), i64(0))
	testing.expect_value(tt, ticks(math.copy_sign(f64(0), f64(-1))), i64(0))
	testing.expect_value(tt, ticks(-1.0 / 512), i64(0)) // negative tie toward +infinity
	testing.expect_value(tt, ticks(-1.0 / 512 - 1e-9), i64(-1))
	testing.expect_value(tt, ticks(3.0 / 512), i64(2)) // 1.5 ticks -> 2
	testing.expect_value(tt, ticks(-3.0 / 512), i64(-1)) // -1.5 ticks -> -1
	testing.expect_value(tt, ticks(16777216), i64(1) << 32)
}

@(test)
scalar_validation_order :: proc(tt: ^testing.T) {
	inf := math.inf_f64(1)
	nan := math.nan_f64()
	e := env_make(2)
	defer env_free(&e)
	nodes := []Node{root_node(.Row), leaf_node(0, 1, 1)}
	cases := [?]struct {
		vp:    Viewport,
		code:  Code,
		field: Field,
	} {
		{Viewport{nan, 0, 1, 1}, .Nonfinite, .Viewport_Left},
		{Viewport{0, inf, 1, 1}, .Nonfinite, .Viewport_Top},
		{Viewport{0, 0, -inf, 1}, .Nonfinite, .Viewport_Width},
		{Viewport{0, 0, 1, nan}, .Nonfinite, .Viewport_Height},
		{Viewport{0, 0, -1, 1}, .Negative_Extent, .Viewport_Width},
		{Viewport{0, 0, 1, -1e-300}, .Negative_Extent, .Viewport_Height},
		{Viewport{16777217, 0, 1, 1}, .Numeric_Range, .Viewport_Left},
		{Viewport{-16777217, 0, 1, 1}, .Numeric_Range, .Viewport_Left},
		{Viewport{0, 0, 16777217, 1}, .Numeric_Range, .Viewport_Width},
		{Viewport{16777216, 0, 1, 1}, .Invalid_Viewport, .Viewport}, // far edge beyond 2^32 ticks
		{Viewport{0, 16777216, 0, 1}, .Invalid_Viewport, .Viewport},
	}
	for c, i in cases {
		d := run(&e, nodes, c.vp)
		testing.expectf(tt, d.code == c.code && d.field == c.field && d.index == -1, "case %d: %v", i, d)
	}
	// valid extremes
	testing.expect_value(tt, run(&e, nodes, Viewport{-16777216, -16777216, 16777216, 0}).code, Code.None)
	testing.expect_value(tt, run(&e, nodes, Viewport{0, 0, 0, 0}).code, Code.None)
	neg_zero := math.copy_sign(f64(0), f64(-1))
	testing.expect_value(tt, run(&e, nodes, Viewport{neg_zero, neg_zero, neg_zero, neg_zero}).code, Code.None)
	// node scalars carry the node index, field and axis; X is checked before Y
	bad := nodes
	bad[1].y.min = nan
	bad[1].x.max = -1
	d := run(&e, bad, vp_of(1, 1))
	testing.expect_value(tt, d.code, Code.Negative_Extent)
	testing.expect_value(tt, d.field, Field.Max)
	testing.expect_value(tt, d.axis, Diag_Axis.X)
	testing.expect_value(tt, d.index, 1)
	bad[1].x.max = 0
	d = run(&e, bad, vp_of(1, 1))
	testing.expect_value(tt, d.code, Code.Nonfinite)
	testing.expect_value(tt, d.axis, Diag_Axis.Y)
	// unused fields are checked too
	bad[1].y.min = 0
	bad[1].y.explicit_size = 1e9
	testing.expect_value(tt, run(&e, bad, vp_of(1, 1)).code, Code.Numeric_Range)
}

@(test)
every_diagnostic_code :: proc(tt: ^testing.T) {
	e := env_make(3)
	defer env_free(&e)
	good := []Node{root_node(.Row), leaf_node(0, 1, 1), leaf_node(0, 2, 2)}
	vp := vp_of(10, 10)
	expect :: proc(tt: ^testing.T, d: Diagnostic, code: Code, index: int, field: Field, label: string) {
		testing.expectf(tt, d.code == code && d.index == index && d.field == field, "%s: got %v", label, d)
	}
	// publication, primary, scale
	d := update(Request{nodes = good, viewport = vp, scale = 1}, e.work, nil)
	expect(tt, d, .Invalid_Publication, -1, .Publication, "nil publication")
	bad_pub := Publication{backing = e.backing, used = 4}
	d = update(Request{nodes = good, viewport = vp, scale = 1}, e.work, &bad_pub)
	expect(tt, d, .Invalid_Publication, -1, .Publication, "used beyond backing")
	bad_pub.used = -1
	d = update(Request{nodes = good, viewport = vp, scale = 1}, e.work, &bad_pub)
	expect(tt, d, .Invalid_Publication, -1, .Publication, "negative used")
	d = update(Request{nodes = good, viewport = vp, scale = 1, primary = transmute(Axis)u8(2)}, e.work, &e.pub)
	expect(tt, d, .Invalid_Primary_Axis, -1, .Primary, "forged primary")
	for sc in ([3]int{0, 3, -1}) {
		d = run(&e, good, vp, sc)
		expect(tt, d, .Invalid_Scale, -1, .Scale, "scale")
	}
	// capacities, with required and available
	d = run(&e, good[:0], vp)
	expect(tt, d, .Empty_Tree, -1, .Nodes, "empty")
	d = update(Request{nodes = good, viewport = vp, scale = 1}, e.work[:2], &e.pub)
	expect(tt, d, .Work_Capacity, -1, .Work, "work")
	testing.expect_value(tt, d.required, 3)
	testing.expect_value(tt, d.available, 2)
	small := publication_make(e.backing[:2])
	d = update(Request{nodes = good, viewport = vp, scale = 1}, e.work, &small)
	expect(tt, d, .Output_Capacity, -1, .Output, "output")
	testing.expect_value(tt, d.required, 3)
	testing.expect_value(tt, d.available, 2)
	// structure
	nodes := make([]Node, 3)
	defer delete(nodes)
	copy(nodes, good)
	nodes[0].kind = transmute(Kind)u8(9)
	expect(tt, run(&e, nodes, vp), .Invalid_Tag, 0, .Kind, "forged kind")
	copy(nodes, good)
	nodes[0].kind = .Leaf
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Kind, "leaf root")
	copy(nodes, good)
	nodes[0].parent = 0
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Parent, "root parent")
	for p in ([4]int{-1, 2, 5, -7}) {
		copy(nodes, good)
		nodes[1].parent = p
		expect(tt, run(&e, nodes, vp), .Invalid_Parent, 1, .Parent, "parent range")
	}
	copy(nodes, good)
	nodes[1].parent = 1 // self
	expect(tt, run(&e, nodes, vp), .Invalid_Parent, 1, .Parent, "self parent")
	copy(nodes, good)
	nodes[1].parent = 2 // forward: a cycle 1 -> 2 -> 1 is impossible to express
	nodes[2].parent = 1
	expect(tt, run(&e, nodes, vp), .Invalid_Parent, 1, .Parent, "cycle")
	copy(nodes, good)
	nodes[2].parent = -1 // second root
	expect(tt, run(&e, nodes, vp), .Invalid_Parent, 2, .Parent, "second root")
	copy(nodes, good)
	nodes[2].parent = 1 // leaf parent
	expect(tt, run(&e, nodes, vp), .Leaf_Parent, 2, .Parent, "leaf parent")
	copy(nodes, good)
	nodes[1].x.mode = transmute(Mode)u8(5)
	expect(tt, run(&e, nodes, vp), .Invalid_Tag, 1, .Mode, "mode x")
	copy(nodes, good)
	nodes[1].y.mode = transmute(Mode)u8(5)
	expect(tt, run(&e, nodes, vp), .Invalid_Tag, 1, .Mode, "mode y")
	copy(nodes, good)
	nodes[0].align = transmute(Align)u8(4)
	expect(tt, run(&e, nodes, vp), .Invalid_Tag, 0, .Align, "align")
	// limits and options
	copy(nodes, good)
	nodes[1].x.has_max = true
	nodes[1].x.max = 1
	nodes[1].x.min = 2
	expect(tt, run(&e, nodes, vp), .Reversed_Limits, 1, .Min, "reversed")
	copy(nodes, good)
	nodes[1].x.min = 100 // no max present: stored zero max is valid
	testing.expect_value(tt, run(&e, nodes, vp).code, Code.None)
	copy(nodes, good)
	nodes[1].grow = 256
	expect(tt, run(&e, nodes, vp), .Numeric_Range, 1, .Grow, "grow high")
	nodes[1].grow = -1
	expect(tt, run(&e, nodes, vp), .Numeric_Range, 1, .Grow, "grow low")
	copy(nodes, good)
	nodes[1].x.explicit_size = 5 // auto with a stored explicit size
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Explicit_Size, "explicit on auto")
	copy(nodes, good)
	nodes[1].y.max = 5 // max without has_max
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Max, "max without flag")
	copy(nodes, good)
	nodes[1].grow = 1
	nodes[1].x.mode = .Explicit
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Grow, "grow on explicit main")
	copy(nodes, good)
	nodes[0].x.mode = .Explicit
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Mode, "root explicit")
	copy(nodes, good)
	nodes[0].y.min = 1
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Min, "root min")
	copy(nodes, good)
	nodes[0].x.has_max = true
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Max, "root max")
	copy(nodes, good)
	nodes[0].grow = 1
	expect(tt, run(&e, nodes, vp), .Invalid_Root, 0, .Grow, "root grow")
	copy(nodes, good)
	nodes[1].insets.top = 1
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Inset_Top, "leaf inset")
	copy(nodes, good)
	nodes[1].wrap = true
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Wrap, "leaf wrap")
	copy(nodes, good)
	nodes[1].align = .End
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Align, "leaf align")
	copy(nodes, good)
	nodes[1].gap = 1
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 1, .Gap, "leaf gap")
	nodes[1].gap = math.inf_f64(1) // a numeric fault wins over the default mismatch
	expect(tt, run(&e, nodes, vp), .Nonfinite, 1, .Gap, "leaf gap inf")
	copy(nodes, good)
	nodes[0].wrap = true // row root wraps along X: allowed for X primary only
	testing.expect_value(tt, run(&e, nodes, vp).code, Code.None)
	expect(tt, run(&e, nodes, vp, 1, .Y), .Incompatible_Option, 0, .Wrap, "wrap perpendicular")
	copy(nodes, good)
	nodes[0].kind = .Column
	nodes[2].parent = 0
	nodes[0].x.intrinsic = 3 // intrinsic on a container
	expect(tt, run(&e, nodes, vp), .Incompatible_Option, 0, .Intrinsic, "container intrinsic")
}

@(test)
precision_and_numeric_range :: proc(tt: ^testing.T) {
	e := env_make(4)
	defer env_free(&e)
	nodes := []Node{root_node(.Row), leaf_node(0, 1, 1)}
	// 2x: 8,388,608 points is exactly 2^24 pixels; one pixel more fails with Precision_Range
	testing.expect_value(tt, run(&e, nodes, vp_of(8388608, 1), 2).code, Code.None)
	before := e.backing[0]
	d := run(&e, nodes, vp_of(8388608.5, 1), 2)
	testing.expect_value(tt, d.code, Code.Precision_Range)
	testing.expect_value(tt, d.index, 0)
	testing.expect_value(tt, d.field, Field.Snapped_End)
	testing.expect_value(tt, d.axis, Diag_Axis.X)
	testing.expect_value(tt, e.backing[0], before)
	testing.expect_value(tt, e.pub.used, 2)
	d = run(&e, nodes, vp_of(10000000, 720), 2)
	testing.expect_value(tt, d.code, Code.Precision_Range)
	testing.expect_value(tt, run(&e, nodes, vp_of(10000000, 720), 1).code, Code.None)
	d = run(&e, nodes, vp_of(1, 10000000), 2)
	testing.expect_value(tt, d.axis, Diag_Axis.Y)
	// a precision fault at the origin side
	d = run(&e, nodes, Viewport{-8388609, 0, 1, 1}, 2)
	testing.expect_value(tt, d.code, Code.Precision_Range)
	testing.expect_value(tt, d.field, Field.Snapped_Start)
	// sums beyond 2^32 ticks fail at the measuring node before clamping, even with a small max
	big := []Node{root_node(.Row), box_node(.Row, 0), leaf_node(1, 9000000, 1), leaf_node(1, 9000000, 1)}
	big[1].x.has_max = true
	big[1].x.max = 100
	e2 := env_make(len(big))
	defer env_free(&e2)
	d = run(&e2, big, vp_of(10, 10))
	testing.expect_value(tt, d.code, Code.Numeric_Range)
	testing.expect_value(tt, d.index, 1)
	testing.expect_value(tt, d.field, Field.Preferred)
	// the same wrapping row with an explicit width succeeds: line maxima still computed
	big[1].x.has_max = false
	big[1].x.max = 0
	big[1].x.mode = .Explicit
	big[1].x.explicit_size = 10000000
	big[1].wrap = true
	testing.expect_value(tt, run(&e2, big, vp_of(10, 10)).code, Code.None)
	r := view(e2.pub)
	testing.expect_value(tt, r[2].line, 0)
	testing.expect_value(tt, r[3].line, 1)
	testing.expect_value(tt, r[1].logical.width, pt(10000000))
	testing.expect_value(tt, r[3].logical.top, pt(1))
	// transposed: a wrapping column of explicit height 1e7 with two 9e6 tall children
	tall := []Node{root_node(.Column), box_node(.Column, 0), leaf_node(1, 1, 9000000), leaf_node(1, 1, 9000000)}
	tall[1].y.mode = .Explicit
	tall[1].y.explicit_size = 10000000
	tall[1].wrap = true
	testing.expect_value(tt, run(&e2, tall, vp_of(10, 10), 1, .Y).code, Code.None)
	tall[1].y.mode = .Auto
	tall[1].y.explicit_size = 0
	d = run(&e2, tall, vp_of(10, 10), 1, .Y)
	testing.expect_value(tt, d.code, Code.Numeric_Range)
	testing.expect_value(tt, d.index, 1)
	testing.expect_value(tt, d.axis, Diag_Axis.Y)
}

@(test)
oversized_unused_cross_axis_sum_with_negative_origin :: proc(tt: ^testing.T) {
	// Five lines of 4,000,000 points: the explicit-height row skips the 20,000,000 point sum
	// (above 2^24 points) while every placed border stays inside the domain.
	nodes := make([]Node, 7)
	defer delete(nodes)
	nodes[0] = root_node(.Column)
	nodes[1] = box_node(.Row, 0)
	nodes[1].wrap = true
	nodes[1].x = {
		mode          = .Explicit,
		explicit_size = 10,
	}
	nodes[1].y = {
		mode          = .Explicit,
		explicit_size = 10,
	}
	for i in 2 ..< 7 {
		nodes[i] = leaf_node(1, 8, 4000000)
	}
	e := env_make(len(nodes))
	defer env_free(&e)
	d := run(&e, nodes, Viewport{0, -16000000, 100, 0})
	testing.expect_value(tt, d.code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[6].line, 4)
	testing.expect_value(tt, r[6].logical.top, pt(0))
	testing.expect_value(tt, r[2].logical.top, pt(-16000000))
	nodes[1].y = {}
	d = run(&e, nodes, Viewport{0, -16000000, 100, 0})
	testing.expect_value(tt, d.code, Code.Numeric_Range)
	testing.expect_value(tt, d.index, 1)
}

// A child whose start is inside the 2^32 tick domain but whose end is not fails at Logical_End.
// A box whose two snapped endpoints are both within 2^24 pixels but whose span is not fails at
// Snapped_Span. Both are hand-derived from the limits, not from production helpers.
@(test)
logical_end_and_snapped_span_diagnostics :: proc(tt: ^testing.T) {
	// The root must be auto, so an explicit-width row box holds the overflowing children; its
	// explicit size means the 17,000,000 point auto sum is not measured.
	nodes := []Node{root_node(.Row), box_node(.Row, 0), leaf_node(1, 16000000, 1), leaf_node(1, 1000000, 1)}
	nodes[1].x = {
		mode          = .Explicit,
		explicit_size = 10,
	}
	e := env_make(len(nodes))
	defer env_free(&e)
	d := run(&e, nodes, vp_of(100, 10))
	testing.expect_value(tt, d.code, Code.Numeric_Range)
	testing.expect_value(tt, d.index, 3)
	testing.expect_value(tt, d.field, Field.Logical_End)
	testing.expect_value(tt, d.axis, Diag_Axis.X)
	testing.expect_value(tt, e.pub.used, 0)
	// the last in-range end succeeds: 16,000,000 + 700,000 points < 2^24 points
	nodes[3].x.intrinsic = 700000
	testing.expect_value(tt, run(&e, nodes, vp_of(100, 10)).code, Code.None)

	solo := []Node{root_node(.Row)}
	e2 := env_make(1)
	defer env_free(&e2)
	d = run(&e2, solo, Viewport{-5000000, 0, 10000000, 1}, 2)
	testing.expect_value(tt, d.code, Code.Precision_Range)
	testing.expect_value(tt, d.index, 0)
	testing.expect_value(tt, d.field, Field.Snapped_Span)
	testing.expect_value(tt, d.axis, Diag_Axis.X)
	testing.expect_value(tt, e2.pub.used, 0)
	// the same box at 1x has endpoints and span below 2^24 pixels
	testing.expect_value(tt, run(&e2, solo, Viewport{-5000000, 0, 10000000, 1}, 1).code, Code.None)
}

@(test)
empty_container_at_domain_edge :: proc(tt: ^testing.T) {
	nodes := make([]Node, 3)
	defer delete(nodes)
	nodes[0] = root_node(.Row)
	nodes[1] = box_node(.Row, 0)
	nodes[1].insets.left = 1
	nodes[1].x = {
		mode          = .Explicit,
		explicit_size = 0,
	}
	e := env_make(len(nodes))
	defer env_free(&e)
	vp := Viewport{16777216, 0, 0, 10}
	testing.expect_value(tt, run(&e, nodes[:2], vp).code, Code.None)
	nodes[2] = leaf_node(1, 1, 1)
	d := run(&e, nodes[:3], vp)
	testing.expect_value(tt, d.code, Code.Numeric_Range)
	testing.expect_value(tt, d.index, 2)
	testing.expect_value(tt, d.field, Field.Logical_Start)
	testing.expect_value(tt, d.axis, Diag_Axis.X)
}

@(test)
builder_rules :: proc(tt: ^testing.T) {
	store: [4]Node
	b := builder_make(store[:])
	i, d := builder_append(&b, root_node(.Row))
	testing.expect_value(tt, i, 0)
	testing.expect_value(tt, d.code, Code.None)
	_, d = builder_append(&b, leaf_node(-1, 1, 1))
	testing.expect_value(tt, d.code, Code.Invalid_Parent)
	testing.expect_value(tt, d.index, 1)
	testing.expect_value(tt, b.used, 1) // failure consumed no slot
	i, d = builder_append(&b, leaf_node(0, 1, 1))
	testing.expect_value(tt, i, 1)
	_, d = builder_append(&b, leaf_node(1, 1, 1))
	testing.expect_value(tt, d.code, Code.Leaf_Parent)
	// A structurally valid node with a bad numeric field appends, then update rejects it.
	bad := leaf_node(0, 1, 1)
	bad.x.min = -1
	_, d = builder_append(&b, bad)
	testing.expect_value(tt, d.code, Code.None)
	e := env_make(4)
	defer env_free(&e)
	nodes := builder_finish(b)
	testing.expect_value(tt, len(nodes), 3)
	testing.expect_value(tt, run(&e, nodes, vp_of(5, 5)).code, Code.Negative_Extent)
	_, d = builder_append(&b, leaf_node(0, 1, 1))
	testing.expect_value(tt, d.code, Code.None)
	_, d = builder_append(&b, leaf_node(0, 1, 1))
	testing.expect_value(tt, d.code, Code.Builder_Capacity)
	testing.expect_value(tt, d.required, 5)
	testing.expect_value(tt, d.available, 4)
	builder_reset(&b)
	testing.expect_value(tt, len(builder_finish(b)), 0)
	_, d = builder_append(&b, leaf_node(-1, 1, 1))
	testing.expect_value(tt, d.code, Code.Invalid_Root)
	_, d = builder_append(&b, Node{})
	testing.expect_value(tt, d.code, Code.Invalid_Root) // zero Node: parent 0 and kind Leaf
}

@(test)
builder_limit_before_capacity :: proc(tt: ^testing.T) {
	store := make([]Node, Node_Limit)
	defer delete(store)
	b := builder_make(store)
	b.used = Node_Limit // simultaneous exhaustion of the limit and the backing
	_, d := builder_append(&b, leaf_node(0, 1, 1))
	testing.expect_value(tt, d.code, Code.Node_Limit)
	testing.expect_value(tt, d.required, Node_Limit + 1)
	testing.expect_value(tt, d.available, Node_Limit)
	// with excess storage the limit still wins
	big := make([]Node, Node_Limit + 5)
	defer delete(big)
	b2 := builder_make(big)
	b2.used = Node_Limit
	_, d = builder_append(&b2, leaf_node(0, 1, 1))
	testing.expect_value(tt, d.code, Code.Node_Limit)
}

@(test)
limits_deep_chain_and_broad_line :: proc(tt: ^testing.T) {
	n := Node_Limit
	nodes := make([]Node, n + 1)
	defer delete(nodes)
	e := env_make(n + 1)
	defer env_free(&e)
	// deep chain of containers ending in a leaf: no recursion
	nodes[0] = root_node(.Column)
	for i in 1 ..< n - 1 {
		nodes[i] = box_node(.Column if i % 2 == 0 else .Row, i - 1)
	}
	nodes[n - 1] = leaf_node(n - 2, 3, 2)
	testing.expect_value(tt, run(&e, nodes[:n], vp_of(10, 10)).code, Code.None)
	testing.expect_value(tt, view(e.pub)[n - 1].logical.width, pt(3))
	// one over the limit
	nodes[n] = leaf_node(n - 2, 1, 1)
	d := run(&e, nodes[:n + 1], vp_of(10, 10))
	testing.expect_value(tt, d.code, Code.Node_Limit)
	testing.expect_value(tt, d.required, n + 1)
	testing.expect_value(tt, d.available, Node_Limit)
	// broad wrapping line at the limit
	nodes[0] = root_node(.Row)
	nodes[0].wrap = true
	for i in 1 ..< n {
		nodes[i] = leaf_node(0, 1, 1)
	}
	testing.expect_value(tt, run(&e, nodes[:n], vp_of(1000, 10)).code, Code.None)
	r := view(e.pub)
	testing.expect_value(tt, r[n - 1].line, (n - 2) / 1000)
	testing.expect_value(tt, r[0].measured[0], pt(i64(n - 1)))
}

@(test)
failed_updates_preserve_publication :: proc(tt: ^testing.T) {
	e := env_make(4)
	defer env_free(&e)
	good := []Node{root_node(.Row), leaf_node(0, 1, 1), leaf_node(0, 2, 2)}
	testing.expect_value(tt, run(&e, good, vp_of(10, 10)).code, Code.None)
	snapshot := e.backing
	saved := make([]Result, len(snapshot))
	defer delete(saved)
	copy(saved, snapshot)
	used := e.pub.used
	late := []Node{root_node(.Row), leaf_node(0, 1, 1), leaf_node(0, 2, 2), leaf_node(0, 3, 3)}
	late[3].x.intrinsic = 8388608 // pushes the third child's end beyond 2^24 pixels at 2x
	bads := [?]struct {
		nodes: []Node,
		vp:    Viewport,
		sc:    int,
	} {
		{good, Viewport{0, 0, -1, 1}, 1}, // invalid geometry
		{good, vp_of(10, 10), 3}, // scale
		{late, vp_of(10, 10), 2}, // late precision failure after several staged candidates
		{good[:0], vp_of(10, 10), 1},
	}
	for c, i in bads {
		d := run(&e, c.nodes, c.vp, c.sc)
		testing.expectf(tt, d.code != .None, "case %d unexpectedly succeeded", i)
		testing.expect_value(tt, e.pub.used, used)
		for k in 0 ..< len(saved) {
			testing.expectf(tt, e.backing[k] == saved[k], "case %d changed result %d", i, k)
		}
	}
	// success -> failures -> smaller replacement -> regrowth
	testing.expect_value(tt, run(&e, good[:2], vp_of(10, 10)).code, Code.None)
	testing.expect_value(tt, len(view(e.pub)), 2)
	testing.expect_value(tt, run(&e, good, vp_of(10, 10)).code, Code.None)
	testing.expect_value(tt, len(view(e.pub)), 3)
}

@(test)
dirty_scratch_and_spare_capacity_do_not_change_results :: proc(tt: ^testing.T) {
	nodes := []Node{root_node(.Row), box_node(.Column, 0), leaf_node(1, 3, 3), leaf_node(1, 4, 1), leaf_node(0, 0, 2)}
	nodes[0].wrap = true
	nodes[4].grow = 2
	clean := env_make(5)
	defer env_free(&clean)
	testing.expect_value(tt, run(&clean, nodes, vp_of(30, 9)).code, Code.None)
	dirty := env_make(9)
	defer env_free(&dirty)
	for i in 0 ..< len(dirty.work) {
		dirty.work[i] = Work {
			first = 3,
			last = 7,
			next = 2,
			count = 9,
			line = 5,
			pref = {123456, -7},
			pos = {99, 98},
			size = {97, 96},
			agg = 55,
			base = 4,
			cap = 5,
			share = 6,
			weight = 7,
		}
	}
	for i in 0 ..< len(dirty.backing) {
		dirty.backing[i].line = 77
	}
	// run twice: earlier updates never influence later ones
	testing.expect_value(tt, run(&dirty, nodes[:3], vp_of(5, 5)).code, Code.None)
	testing.expect_value(tt, run(&dirty, nodes, vp_of(30, 9)).code, Code.None)
	for i in 0 ..< 5 {
		testing.expect_value(tt, view(dirty.pub)[i], view(clean.pub)[i])
	}
}

@(test)
same_input_repeats_exactly :: proc(tt: ^testing.T) {
	// A small deterministic xorshift generates trees; two environments of different spare
	// capacity must agree exactly on every field, for both scales and both primary axes.
	seed := u32(2463534242)
	next :: proc(s: ^u32) -> u32 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 17
		s^ ~= s^ << 5
		return s^
	}
	a := env_make(24)
	defer env_free(&a)
	b := env_make(40)
	defer env_free(&b)
	ok_runs := 0
	for _ in 0 ..< 200 {
		n := 2 + int(next(&seed) % 20)
		nodes := make([]Node, n)
		defer delete(nodes)
		primary := Axis(next(&seed) % 2)
		nodes[0] = root_node(.Row if next(&seed) % 2 == 0 else .Column)
		nodes[0].gap = f64(next(&seed) % 5)
		nodes[0].align = Align(next(&seed) % 4)
		for i in 1 ..< n {
			// parent: a random earlier container
			p := int(next(&seed) % u32(i))
			for nodes[p].kind == .Leaf {
				p = int(next(&seed) % u32(i))
			}
			if next(&seed) % 3 == 0 {
				nodes[i] = box_node(.Row if next(&seed) % 2 == 0 else .Column, p)
				nodes[i].gap = f64(next(&seed) % 4)
				nodes[i].align = Align(next(&seed) % 4)
			} else {
				nodes[i] = leaf_node(p, f64(next(&seed) % 40), f64(next(&seed) % 40))
				nodes[i].grow = int(next(&seed) % 3)
			}
		}
		// grow only along an Auto parent main axis: leaves are Auto, so it is always valid
		for i in 0 ..< n {
			if nodes[i].kind != .Leaf {
				main_is_primary := (nodes[i].kind == .Row) == (primary == .X)
				nodes[i].wrap = main_is_primary && next(&seed) % 2 == 0
			}
		}
		vp := vp_of(f64(next(&seed) % 120), f64(next(&seed) % 120))
		sc := 1 + int(next(&seed) % 2)
		da := run(&a, nodes, vp, sc, primary)
		db := run(&b, nodes, vp, sc, primary)
		testing.expect_value(tt, da, db)
		if da.code == .None {
			ok_runs += 1
			for i in 0 ..< n {
				testing.expect_value(tt, view(a.pub)[i], view(b.pub)[i])
				r := view(a.pub)[i]
				testing.expectf(tt, r.snapped.width >= 0 && r.snapped.height >= 0, "negative span")
			}
		}
	}
	testing.expectf(tt, ok_runs > 150, "only %d random trees were valid", ok_runs)
}
