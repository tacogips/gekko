#+test
#+build darwin
package gekko_paths

// CPU tests of command semantics, flattening, stroke construction, dashing, band
// indexing, limits and allocator failure. No Metal objects are created here.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
mv :: proc(x, y: f64) -> Command {
	return Command{verb = .Move, p = {{x, y}, {}, {}}}
}

@(private = "file")
ln :: proc(x, y: f64) -> Command {
	return Command{verb = .Line, p = {{x, y}, {}, {}}}
}

@(private = "file")
qd :: proc(cx, cy, x, y: f64) -> Command {
	return Command{verb = .Quadratic, p = {{cx, cy}, {x, y}, {}}}
}

@(private = "file")
cb :: proc(ax, ay, bx, by, x, y: f64) -> Command {
	return Command{verb = .Cubic, p = {{ax, ay}, {bx, by}, {x, y}}}
}

@(private = "file")
cl :: proc() -> Command {
	return Command{verb = .Close}
}

@(private = "file")
T24x20 :: Target {
	logical = {24, 20},
	pixels  = {24, 20},
}

@(private = "file")
rect_cmds :: proc(x0, y0, x1, y1: f64) -> []Command {
	return slice.clone([]Command{mv(x0, y0), ln(x1, y0), ln(x1, y1), ln(x0, y1), cl()}, context.temp_allocator)
}

@(private = "file")
check_bands :: proc(t: ^testing.T, g: Geometry, name: string) {
	if len(g.edges) == 0 {return}
	testing.expectf(t, verify_bands(g.offsets, g.indices, len(g.edges)), "%s: band invariants", name)
	testing.expectf(t, len(g.offsets) == g.band_count + 1, "%s: offsets length", name)
	for e in g.edges {
		for v in e {
			testing.expectf(t, !math.is_nan(v) && !math.is_inf(v), "%s: nonfinite edge", name)
		}
		testing.expectf(t, e[1] != e[3], "%s: horizontal edge stored", name)
	}
}

@(test)
empty_and_move_only :: proc(t: ^testing.T) {
	g, e := build_geometry(T24x20, nil, fill_style())
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 0)
	geometry_destroy(&g)

	g, e = build_geometry(T24x20, {mv(3, 3), mv(5, 5)}, fill_style())
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 0)
	geometry_destroy(&g)

	g, e = build_geometry(T24x20, {mv(3, 3), mv(5, 5)}, stroke_style(2))
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 0)
	geometry_destroy(&g)
}

@(test)
implicit_closure_and_repeated_close :: proc(t: ^testing.T) {
	// A filled rectangle has exactly its two vertical edges (horizontals are removed).
	a, ea := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9)}, fill_style())
	defer geometry_destroy(&a)
	b, eb := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl()}, fill_style())
	defer geometry_destroy(&b)
	c, ec := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl(), cl(), cl()}, fill_style())
	defer geometry_destroy(&c)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, ec, Error.None)
	testing.expect_value(t, len(a.edges), 2)
	testing.expect(t, slice.equal(a.edges, b.edges), "close adds the return edge once")
	testing.expect(t, slice.equal(b.edges, c.edges), "repeated Close is inert")
	testing.expect_value(t, a.box, [4]int{2, 3, 10, 9})
	check_bands(t, a, "rect")
}

@(test)
explicit_return_edge_equals_close_for_fill :: proc(t: ^testing.T) {
	a, _ := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), ln(2, 3), cl()}, fill_style())
	defer geometry_destroy(&a)
	b, _ := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl()}, fill_style())
	defer geometry_destroy(&b)
	testing.expect(t, slice.equal(a.edges, b.edges), "duplicate end point is dropped")
}

@(test)
segment_after_close_starts_new_contour :: proc(t: ^testing.T) {
	g, e := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), cl(), ln(2, 9), ln(2, 15)}, stroke_style(2))
	defer geometry_destroy(&g)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, len(g.edges) > 0, "second contour is stroked")
	// The new contour starts at (2, 3): its vertical piece reaches y = 15 + 0 (butt).
	testing.expect_value(t, g.box[3], 15)
	check_bands(t, g, "after-close")
}

@(test)
invalid_command_sequences_are_rejected :: proc(t: ^testing.T) {
	_, e1 := build_geometry(T24x20, {cl()}, fill_style())
	testing.expect_value(t, e1, Error.Bad_Input) // Close before Move
	_, e2 := build_geometry(T24x20, {ln(1, 1)}, fill_style())
	testing.expect_value(t, e2, Error.Bad_Input) // segment without current point
	_, e3 := build_geometry(T24x20, {mv(1, 1), Command{verb = Verb(77)}}, fill_style())
	testing.expect_value(t, e3, Error.Bad_Input) // unknown verb
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	_, e4 := build_geometry(T24x20, {mv(1, 1), ln(nan, 2)}, fill_style())
	testing.expect_value(t, e4, Error.Bad_Input)
	_, e5 := build_geometry(T24x20, {mv(1, 1), qd(inf, 2, 3, 3)}, fill_style())
	testing.expect_value(t, e5, Error.Bad_Input)
	// Invisible geometry is validated too: a far-away invalid point after a valid shape.
	_, e6 := build_geometry(T24x20, {mv(1, 1), ln(5, 5), ln(5, 1), cl(), mv(500, 500), ln(nan, 0)}, fill_style())
	testing.expect_value(t, e6, Error.Bad_Input)
	_, e7 := build_geometry(T24x20, {mv(1e9, 0), ln(1, 1)}, fill_style())
	testing.expect_value(t, e7, Error.Limit) // scaled coordinate beyond 65,536
}

@(test)
invalid_styles_and_targets_are_rejected :: proc(t: ^testing.T) {
	cmds := []Command{mv(1, 1), ln(9, 1)}
	nan := math.nan_f64()
	_, e := build_geometry(T24x20, cmds, nil)
	testing.expect_value(t, e, Error.Bad_Input)
	_, e = build_geometry(T24x20, cmds, stroke_style(-1))
	testing.expect_value(t, e, Error.Bad_Input)
	_, e = build_geometry(T24x20, cmds, stroke_style(nan))
	testing.expect_value(t, e, Error.Bad_Input)
	s := stroke_style(2)
	s.miter_limit = 0.5
	_, e = build_geometry(T24x20, cmds, s)
	testing.expect_value(t, e, Error.Bad_Input)
	s = stroke_style(2)
	s.dash = []f64{2, 0}
	_, e = build_geometry(T24x20, cmds, s)
	testing.expect_value(t, e, Error.Bad_Input)
	s.dash = []f64{2, nan}
	_, e = build_geometry(T24x20, cmds, s)
	testing.expect_value(t, e, Error.Bad_Input)
	s = stroke_style(2)
	s.phase = math.inf_f64(1)
	_, e = build_geometry(T24x20, cmds, s)
	testing.expect_value(t, e, Error.Bad_Input)
	s = stroke_style(2)
	s.cap = Cap_Style(9)
	_, e = build_geometry(T24x20, cmds, s)
	testing.expect_value(t, e, Error.Bad_Input)

	_, e = build_geometry(Target{logical = {0, 20}, pixels = {24, 20}}, cmds, fill_style())
	testing.expect_value(t, e, Error.Unsupported_Target)
	_, e = build_geometry(Target{logical = {24, 20}, pixels = {0, 20}}, cmds, fill_style())
	testing.expect_value(t, e, Error.Unsupported_Target)
	_, e = build_geometry(Target{logical = {24, 20}, pixels = {16385, 20}}, cmds, fill_style())
	testing.expect_value(t, e, Error.Unsupported_Target)
	_, e = build_geometry(Target{logical = {nan, 20}, pixels = {24, 20}}, cmds, fill_style())
	testing.expect_value(t, e, Error.Unsupported_Target)
}

@(test)
zero_width_and_collapsed_contours_paint_nothing :: proc(t: ^testing.T) {
	g, e := build_geometry(T24x20, {mv(2, 3), ln(10, 3)}, stroke_style(0))
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 0)
	geometry_destroy(&g)

	round := stroke_style(4)
	round.cap = .Round
	round.join = .Round
	g, e = build_geometry(T24x20, {mv(5, 5), ln(5, 5), ln(5, 5), cl()}, round)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 0)
	geometry_destroy(&g)
}

@(test)
duplicate_points_are_discarded :: proc(t: ^testing.T) {
	a, _ := build_geometry(T24x20, {mv(2, 3), ln(2, 3), ln(10, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl()}, fill_style())
	defer geometry_destroy(&a)
	b, _ := build_geometry(T24x20, {mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl()}, fill_style())
	defer geometry_destroy(&b)
	testing.expect(t, slice.equal(a.edges, b.edges), "duplicates change nothing")
}

@(test)
quadratic_and_cubic_extrema_and_endpoints :: proc(t: ^testing.T) {
	// Quadratic apex is exactly at t = 1/2: y = 10, a leaf boundary of the first split.
	q, e := build_geometry(T24x20, {mv(0, 0), qd(10, 20, 20, 0), cl()}, fill_style())
	defer geometry_destroy(&q)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, q.box, [4]int{0, 0, 20, 10})
	check_bands(t, q, "quad")
	// Exact end points: the first edge starts at the move target, the chain ends at (20, 0).
	testing.expect_value(t, q.edges[0][0], f32(0))
	testing.expect_value(t, q.edges[0][1], f32(0))

	// Cubic: y(1/2) = (0 + 3 * 10 + 3 * 10 + 0) / 8 = 7.5 and x spans 0..10.
	c, e2 := build_geometry(T24x20, {mv(0, 0), cb(0, 10, 10, 10, 10, 0), cl()}, fill_style())
	defer geometry_destroy(&c)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, c.box, [4]int{0, 0, 10, 8})
	check_bands(t, c, "cubic")
	testing.expect(t, len(c.edges) > 4, "curve is subdivided")
}

@(test)
cusp_and_collinear_reversal_are_finite :: proc(t: ^testing.T) {
	// Collinear reversal: every control lies on y = 0, yet the polygon is not flat.
	s := stroke_style(2)
	s.join = .Miter
	g, e := build_geometry(T24x20, {mv(4, 10), cb(20, 10, 0, 10, 14, 10)}, s)
	defer geometry_destroy(&g)
	testing.expect_value(t, e, Error.None)
	check_bands(t, g, "reversal")
	// Cusp: a loop-forming cubic with a stationary point.
	s.join = .Round
	g2, e2 := build_geometry(T24x20, {mv(4, 4), cb(20, 16, 4, 16, 20, 4)}, s)
	defer geometry_destroy(&g2)
	testing.expect_value(t, e2, Error.None)
	check_bands(t, g2, "cusp")
	// A true cusp: derivative vanishes at t = 1/2 for these controls.
	g3, e3 := build_geometry(T24x20, {mv(4, 4), cb(16, 16, 8, 16, 20, 4)}, s)
	defer geometry_destroy(&g3)
	testing.expect_value(t, e3, Error.None)
	check_bands(t, g3, "cusp2")
}

@(test)
stroke_boxes_for_caps :: proc(t: ^testing.T) {
	s := stroke_style(2)
	g, _ := build_geometry(T24x20, {mv(2, 5), ln(10, 5)}, s)
	testing.expect_value(t, g.box, [4]int{2, 4, 10, 6})
	testing.expect_value(t, len(g.edges), 2)
	geometry_destroy(&g)

	s.cap = .Square
	g, _ = build_geometry(T24x20, {mv(2, 5), ln(10, 5)}, s)
	testing.expect_value(t, g.box, [4]int{1, 4, 11, 6})
	geometry_destroy(&g)

	s.cap = .Round
	g, _ = build_geometry(T24x20, {mv(2, 5), ln(10, 5)}, s)
	testing.expect_value(t, g.box[0], 1)
	testing.expect_value(t, g.box[2], 11)
	check_bands(t, g, "round-cap")
	geometry_destroy(&g)
}

@(test)
miter_limit_switches_between_miter_and_bevel :: proc(t: ^testing.T) {
	// Right angle: miter ratio sqrt(2) ~ 1.414. Width 2, corner at (10, 10).
	cmds := []Command{mv(2, 10), ln(10, 10), ln(10, 18)}
	s := stroke_style(2)
	s.miter_limit = 1.5
	miter, _ := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&miter)
	s.miter_limit = 1.3
	bevel, _ := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&bevel)
	// The miter tip reaches (11, 9); the bevel does not.
	testing.expect_value(t, miter.box[2], 11)
	testing.expect_value(t, miter.box[1], 9)
	testing.expect_value(t, bevel.box[1], 9) // bevel reaches y = 9 along the segment offsets
	testing.expect(t, len(miter.edges) != len(bevel.edges) || !slice.equal(miter.edges, bevel.edges), "different joins")
}

@(test)
dash_run_counts_and_phase :: proc(t: ^testing.T) {
	line := []Command{mv(0, 5), ln(20, 5)}
	s := stroke_style(2)
	s.dash = []f64{4, 4}
	g, e := build_geometry(T24x20, line, s)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 6) // runs [0,4] [8,12] [16,20]: two verticals each
	testing.expect_value(t, g.box, [4]int{0, 4, 20, 6})
	geometry_destroy(&g)

	s.phase = 4
	g, _ = build_geometry(T24x20, line, s)
	testing.expect_value(t, len(g.edges), 4) // off [0,4], on [4,8], on [12,16]
	geometry_destroy(&g)

	s.phase = -4 // equivalent modulo the cycle
	g, _ = build_geometry(T24x20, line, s)
	testing.expect_value(t, len(g.edges), 4)
	geometry_destroy(&g)

	s.phase = 8 * 5 + 4 // multiple cycles
	g, _ = build_geometry(T24x20, line, s)
	testing.expect_value(t, len(g.edges), 4)
	geometry_destroy(&g)

	s.phase = 0
	s.dash = []f64{3} // odd count repeats twice: 3 on, 3 off
	g, _ = build_geometry(T24x20, line, s)
	testing.expect_value(t, len(g.edges), 8) // [0,3] [6,9] [12,15] [18,20]
	geometry_destroy(&g)
}

@(test)
dash_closed_seam_merges_and_full_loop_has_no_caps :: proc(t: ^testing.T) {
	s := stroke_style(2)
	cmds := rect_cmds(4, 4, 14, 12)
	// Perimeter 36. Dash [100, 1]: one run covering the whole loop -> a closed stroke.
	s.dash = []f64{100, 1}
	full, e := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&full)
	testing.expect_value(t, e, Error.None)
	plain, _ := build_geometry(T24x20, cmds, stroke_style(2))
	defer geometry_destroy(&plain)
	testing.expect_value(t, len(full.edges), len(plain.edges))
	testing.expect_value(t, full.box, plain.box)

	// Dash [20, 4]: the first run starts at the seam and the last ends on it; they merge.
	s.dash = []f64{20, 4}
	merged, e2 := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&merged)
	testing.expect_value(t, e2, Error.None)
	check_bands(t, merged, "merged")
}

@(test)
dash_stall_and_transition_limit :: proc(t: ^testing.T) {
	s := stroke_style(2)
	s.dash = []f64{1e-9}
	_, e := build_geometry(T24x20, {mv(0, 5), ln(20, 5)}, s)
	testing.expect_value(t, e, Error.Limit)

	lim := DEFAULT_LIMITS
	lim.dash_transitions = 3
	s.dash = []f64{4, 4}
	_, e = build_geometry(T24x20, {mv(0, 5), ln(20, 5)}, s, lim)
	testing.expect_value(t, e, Error.Limit) // 4 transitions needed
	lim.dash_transitions = 5
	g, e2 := build_geometry(T24x20, {mv(0, 5), ln(20, 5)}, s, lim)
	testing.expect_value(t, e2, Error.None)
	geometry_destroy(&g)
}

@(test)
limits_at_and_over :: proc(t: ^testing.T) {
	cmds := rect_cmds(2, 2, 10, 10) // 5 commands
	lim := DEFAULT_LIMITS
	lim.commands = 5
	g, e := build_geometry(T24x20, cmds, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	geometry_destroy(&g)
	lim.commands = 4
	_, e = build_geometry(T24x20, cmds, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)

	lim = DEFAULT_LIMITS
	lim.dash_entries = 2
	s := stroke_style(2)
	s.dash = []f64{2, 2}
	g, e = build_geometry(T24x20, cmds, s, lim)
	testing.expect_value(t, e, Error.None)
	geometry_destroy(&g)
	lim.dash_entries = 1
	_, e = build_geometry(T24x20, cmds, s, lim)
	testing.expect_value(t, e, Error.Limit)

	// A fill rectangle generates 4 directed edges before horizontal removal.
	lim = DEFAULT_LIMITS
	lim.edges = 4
	g, e = build_geometry(T24x20, cmds, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, g.stats.generated, 4)
	geometry_destroy(&g)
	lim.edges = 3
	_, e = build_geometry(T24x20, cmds, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)

	// Curve depth and node budgets.
	curve := []Command{mv(0, 0), cb(0, 20, 24, 20, 24, 0), cl()}
	lim = DEFAULT_LIMITS
	lim.curve_depth = 1
	_, e = build_geometry(T24x20, curve, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)
	lim = DEFAULT_LIMITS
	full, e2 := build_geometry(T24x20, curve, fill_style(), lim)
	testing.expect_value(t, e2, Error.None)
	nodes := full.stats.nodes
	geometry_destroy(&full)
	lim.curve_nodes = nodes
	g, e = build_geometry(T24x20, curve, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	geometry_destroy(&g)
	lim.curve_nodes = nodes - 1
	_, e = build_geometry(T24x20, curve, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)

	// Band reference budgets: a rectangle spanning all three bands has 2 edges * 3 bands.
	tall := rect_cmds(2, 0, 10, 20)
	lim = DEFAULT_LIMITS
	lim.band_refs = 6
	g, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, g.stats.refs, 6)
	testing.expect_value(t, g.band_count, 3) // partial last band
	check_bands(t, g, "tall")
	geometry_destroy(&g)
	lim.band_refs = 5
	_, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)
	lim = DEFAULT_LIMITS
	lim.band_refs_each = 2
	g, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	geometry_destroy(&g)
	lim.band_refs_each = 1
	_, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)

	// Buffer payload: 2 edges * 16 + 4 offsets * 4 + 6 indices * 4 = 72 bytes.
	lim = DEFAULT_LIMITS
	lim.buffer_bytes = 72
	g, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, g.stats.bytes, 72)
	geometry_destroy(&g)
	lim.buffer_bytes = 71
	_, e = build_geometry(T24x20, tall, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)

	// Scratch budget.
	lim = DEFAULT_LIMITS
	lim.scratch_bytes = 64
	_, e = build_geometry(T24x20, cmds, fill_style(), lim)
	testing.expect_value(t, e, Error.Limit)
}

@(test)
bands_partial_last_and_row_mapping :: proc(t: ^testing.T) {
	testing.expect_value(t, band_count_for(20), 3)
	testing.expect_value(t, band_count_for(16), 2)
	testing.expect_value(t, band_count_for(1), 1)
	testing.expect_value(t, band_of_row(19, 20), 2)
	testing.expect_value(t, band_of_row(20, 20), -1)
	testing.expect_value(t, band_of_row(-1, 20), -1)
	for h in 1 ..= 40 {
		for row in 0 ..< h {
			b := band_of_row(row, h)
			testing.expectf(t, b >= 0 && b < band_count_for(h), "row %d of %d", row, h)
		}
	}
	// An edge ending exactly on a band boundary does not enter the next band.
	b0, b1, ok := edge_band_range({1, 0, 1, 8}, 20)
	testing.expect(t, ok, "visible")
	testing.expect_value(t, b0, 0)
	testing.expect_value(t, b1, 0)
	b0, b1, ok = edge_band_range({1, 7.5, 1, 8.5}, 20)
	testing.expect_value(t, b0, 0)
	testing.expect_value(t, b1, 1)
	_, _, ok = edge_band_range({1, 21, 1, 30}, 20)
	testing.expect(t, !ok, "below the target is culled")
	_, _, ok = edge_band_range({1, -5, 1, 0}, 20)
	testing.expect(t, !ok, "above the target is culled")
}

@(test)
edges_beyond_the_right_clip_are_kept :: proc(t: ^testing.T) {
	// The right edge lies far outside the target but decides winding of visible samples.
	g, e := build_geometry(T24x20, rect_cmds(-10, -10, 500, 500), fill_style())
	defer geometry_destroy(&g)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, len(g.edges), 2)
	testing.expect_value(t, g.box, [4]int{0, 0, 24, 20})
	check_bands(t, g, "enclosing")
	// Entirely left of the target: nothing visible.
	l, e2 := build_geometry(T24x20, rect_cmds(-30, 2, -5, 9), fill_style())
	defer geometry_destroy(&l)
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, len(l.edges), 0)
}

@(test)
fractional_and_unequal_scales :: proc(t: ^testing.T) {
	target := Target {
		logical = {24, 20},
		pixels  = {31, 26},
	}
	g, e := build_geometry(target, rect_cmds(2, 2, 10, 10), fill_style())
	defer geometry_destroy(&g)
	testing.expect_value(t, e, Error.None)
	sx, sy := 31.0 / 24.0, 26.0 / 20.0
	testing.expect_value(t, g.box[0], int(math.floor(2 * sx)))
	testing.expect_value(t, g.box[1], int(math.floor(2 * sy)))
	testing.expect_value(t, g.box[2], int(math.ceil(10 * sx)))
	testing.expect_value(t, g.box[3], int(math.ceil(10 * sy)))
	check_bands(t, g, "unequal")
}

// ---------------------------------------------------------------------------------
// Allocator failure and leaks
// ---------------------------------------------------------------------------------

@(private)
Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
	failed:    int,
}

@(private)
fail_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	f := (^Fail_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			f.failed += 1
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocator_failure_unwinds_without_leaks :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	s := stroke_style(2)
	s.cap = .Round
	s.join = .Round
	s.dash = []f64{3, 2}
	cmds := []Command{mv(2, 2), cb(20, 2, 20, 16, 4, 16), ln(4, 4), cl()}
	succeeded := false
	for n in 0 ..< 400 {
		fa := Fail_Alloc {
			backing   = mem.tracking_allocator(&track),
			remaining = n,
		}
		alloc := runtime.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		g, e := build_geometry(T24x20, cmds, s, DEFAULT_LIMITS, alloc)
		if e == .None {
			geometry_destroy(&g, alloc)
			succeeded = true
		} else {
			testing.expectf(t, e == .Allocation, "n=%d: error %v", n, e)
			testing.expectf(t, g.edges == nil && g.offsets == nil && g.indices == nil, "n=%d: partial result", n)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d allocations leaked", n, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "n=%d: %d bad frees", n, len(track.bad_free_array))
		if succeeded {break}
	}
	testing.expect(t, succeeded, "eventually succeeds with enough allocations")
}

// Records the size of every live block and counts frees that disagree with it or name an
// unknown block.
@(private = "file")
Sized :: struct {
	backing: runtime.Allocator,
	ptr:     [128]rawptr,
	size:    [128]int,
	live:    int,
	bad:     int,
	calls:   int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sized)(data)
	s.calls += 1
	if old != nil && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) {
		found := false
		for p, i in s.ptr {
			if p == old {
				found = true
				if old_size != s.size[i] {s.bad += 1}
				s.ptr[i] = nil
				s.live -= 1
				break
			}
		}
		if !found {s.bad += 1}
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil && len(out) > 0 {
		for p, i in s.ptr {
			if p == nil {
				s.ptr[i], s.size[i] = raw_data(out), size
				s.live += 1
				break
			}
		}
	}
	return out, err
}

// A short edge list keeps a larger capacity: every block must still be returned with its
// own size to its own allocator, whatever the context allocator is at destruction and whatever
// allocator a caller passes (the argument is compatibility-only).
@(test)
short_edge_list_is_released_whole :: proc(t: ^testing.T) {
	// `same` destroys under the building allocator, so only a wrong size can be noticed.
	for corners in 2 ..= 14 {for same in ([?]bool{true, false}) {
		sized := Sized{backing = context.allocator}
		alloc := runtime.Allocator{sized_proc, &sized} // lifetime: sized outlives the geometry
		cmds: [dynamic; 16]Command
		append(&cmds, mv(2, 2))
		for i in 0 ..< corners {append(&cmds, ln(f64(4 + i), f64(4 + (i % 2) * 9)))}
		g, e := build_geometry(T24x20, cmds[:], fill_style(), DEFAULT_LIMITS, alloc)
		testing.expect_value(t, e, Error.None)
		testing.expectf(t, len(g.edges) > 0 && len(g.edges) < 16, "%d edges", len(g.edges))
		other := Sized{backing = context.allocator}
		{
			elsewhere := runtime.Allocator{sized_proc, &other}
			context.allocator = alloc if same else elsewhere
			switch corners % 3 {
			case 0: geometry_destroy(&g)
			case 1: geometry_destroy(&g, elsewhere)
			case:   geometry_destroy(&g, allocator = elsewhere)
			}
			geometry_destroy(&g, elsewhere)
		}
		testing.expect_value(t, other.calls, 0)
		testing.expectf(t, sized.bad == 0, "%d corners: %d wrong frees", corners, sized.bad)
		testing.expectf(t, sized.live == 0, "%d corners: %d blocks leaked", corners, sized.live)
	}}
}

@(test)
every_error_path_frees_everything :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	lim := DEFAULT_LIMITS
	lim.band_refs = 3
	curve := []Command{mv(0, 0), cb(0, 20, 24, 20, 24, 0), cl()}
	_, e := build_geometry(T24x20, curve, fill_style(), lim, alloc)
	testing.expect_value(t, e, Error.Limit)
	testing.expect_value(t, len(track.allocation_map), 0)

	lim = DEFAULT_LIMITS
	lim.band_refs_each = 1
	_, e = build_geometry(T24x20, curve, fill_style(), lim, alloc)
	testing.expect_value(t, e, Error.Limit)
	testing.expect_value(t, len(track.allocation_map), 0)

	lim = DEFAULT_LIMITS
	lim.buffer_bytes = 8
	_, e = build_geometry(T24x20, curve, fill_style(), lim, alloc)
	testing.expect_value(t, e, Error.Limit)
	testing.expect_value(t, len(track.allocation_map), 0)

	g, e2 := build_geometry(T24x20, curve, fill_style(), DEFAULT_LIMITS, alloc)
	testing.expect_value(t, e2, Error.None)
	testing.expect(t, len(track.allocation_map) > 0, "result is owned by the caller")
	geometry_destroy(&g, alloc)
	testing.expect_value(t, len(track.allocation_map), 0)
	// Destroy is idempotent.
	geometry_destroy(&g, alloc)
	geometry_destroy(nil)
}

@(test)
inputs_may_be_mutated_after_build :: proc(t: ^testing.T) {
	cmds := []Command{mv(2, 3), ln(10, 3), ln(10, 9), ln(2, 9), cl()}
	dash := []f64{3, 2}
	s := stroke_style(2)
	s.dash = dash
	g, _ := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&g)
	snapshot := slice.clone(g.edges, context.temp_allocator)
	for &c in cmds {c = Command{verb = .Close}}
	dash[0] = 100
	testing.expect(t, slice.equal(g.edges, snapshot), "prepared edges are independent of the inputs")
}

// Extreme stroke width under extreme anisotropic scale must fail fast with .Limit, never
// wrap the edge budget or run to scratch exhaustion. The timeout is a hang guard.
@(test)
extreme_round_width_is_limited_without_overflow :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 20 * time.Second)
	target := Target {
		logical = {1e6, 0.016384},
		pixels  = {1, 16384},
	}
	for cap_style in ([]Cap_Style{.Round, .Butt}) {
		for join_style in ([]Join_Style{.Round, .Miter}) {
			s := stroke_style(2e9)
			s.cap = cap_style
			s.join = join_style
			g, e := build_geometry(target, {mv(0, 0), ln(0, 0.01)}, s)
			if cap_style == .Round {
				testing.expect_value(t, e, Error.Limit)
			}
			if e == .None {geometry_destroy(&g)}
		}
	}
	// A tight edge budget stops a legal round cap immediately.
	lim := DEFAULT_LIMITS
	lim.edges = 8
	s := stroke_style(20)
	s.cap = .Round
	_, e := build_geometry(T24x20, {mv(2, 10), ln(20, 10)}, s, lim)
	testing.expect_value(t, e, Error.Limit)
}

// charge rejects negative and overflowing requests without mutating the counter.
@(test)
charge_is_overflow_safe :: proc(t: ^testing.T) {
	c := Prep{}
	c.limits = DEFAULT_LIMITS
	c.radius = 1e30
	c.maxscale = 1
	c.limits.edges = max(int)
	_, err := arc_steps(&c, math.PI)
	testing.expect_value(t, err, Error.Limit)
	c.limits = DEFAULT_LIMITS
	c.generated = 5
	testing.expect_value(t, charge(&c, max(int)), Error.Limit)
	testing.expect_value(t, charge(&c, max(int) - 1), Error.Limit)
	testing.expect_value(t, charge(&c, -1), Error.Limit)
	testing.expect_value(t, c.generated, 5)
	testing.expect_value(t, charge(&c, c.limits.edges - 5), Error.None)
	testing.expect_value(t, charge(&c, 1), Error.Limit)
}

// An ON dash that ends exactly on the closing seam closes a full loop (no caps) or merges
// with the first run across the seam (join, no caps at the seam).
@(test)
dash_on_run_ending_exactly_at_seam :: proc(t: ^testing.T) {
	cmds := rect_cmds(2, 2, 7, 5) // 5 x 3, perimeter 16
	s := stroke_style(2)
	s.cap = .Square
	plain, _ := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&plain)

	s.dash = []f64{16, 4}
	full, e := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&full)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, full.stats.generated, plain.stats.generated) // 4 rects + 4 joins, no caps

	s.dash = []f64{6, 4} // ON [0,6] OFF [6,10] ON [10,16] touching the seam
	m, e2 := build_geometry(T24x20, cmds, s)
	defer geometry_destroy(&m)
	testing.expect_value(t, e2, Error.None)
	// 4 rects + 3 joins + 2 square caps at the free ends.
	testing.expect_value(t, m.stats.generated, 16 + 12 + 8)
	check_bands(t, m, "seam merge")
}

@(test)
nonfinite_and_smooth_corner_regressions :: proc(t: ^testing.T) {
	_, e := build_geometry(T24x20, {mv(0, 0), ln(math.nan_f64(), 1)}, stroke_style(1))
	testing.expect_value(t, e, Error.Bad_Input)
	_, e = build_geometry(T24x20, {mv(0, 0), cb(1, math.inf_f64(1), 2, 2, 3, 3)}, fill_style())
	testing.expect_value(t, e, Error.Bad_Input)

	// A sharp endpoint absorbed into the previous smooth vertex clears the smooth flag.
	c := Prep{}
	c.scale = {1, 1}
	c.s.limit = 1 << 20
	defer {
		scratch_free(&c.s, &c.verts)
		scratch_free(&c.s, &c.contours)
	}
	testing.expect_value(t, begin_contour(&c, {0, 0}), Error.None)
	testing.expect_value(t, add_vertex(&c, {5, 0}, true), Error.None)
	testing.expect(t, c.verts[1].smooth, "interior vertex is smooth")
	testing.expect_value(t, add_vertex(&c, {5 + 1e-7, 0}, false), Error.None)
	testing.expect(t, !c.verts[1].smooth, "real corner clears smooth flag")
}
