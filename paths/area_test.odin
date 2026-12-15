#+test
#+build darwin
package gekko_paths

// Independent CPU checks of prepared fill geometry. The expected values come from
// closed-form areas, not from production helpers: the signed area of the directed edge
// list is the sum of (x0 + x1) / 2 * (y1 - y0), which ignores the horizontal edges that
// preparation drops. No Metal objects are created here.

import "core:math"
import "core:slice"
import "core:testing"

@(private = "file")
cmd_move :: proc(x, y: f64) -> Command {
	return Command{verb = .Move, p = {{x, y}, {}, {}}}
}

@(private = "file")
cmd_line :: proc(x, y: f64) -> Command {
	return Command{verb = .Line, p = {{x, y}, {}, {}}}
}

@(private = "file")
cmd_cubic :: proc(ax, ay, bx, by, x, y: f64) -> Command {
	return Command{verb = .Cubic, p = {{ax, ay}, {bx, by}, {x, y}}}
}

@(private = "file")
cmd_close :: proc() -> Command {
	return Command{verb = .Close}
}

@(private = "file")
edge_area :: proc(g: Geometry) -> f64 {
	sum := 0.0
	for e in g.edges {
		sum += (f64(e[0]) + f64(e[2])) * 0.5 * (f64(e[3]) - f64(e[1]))
	}
	return sum
}

@(private = "file")
rect_area_case :: proc(t: ^testing.T, target: Target, scale: f64, name: string) {
	cw := []Command{cmd_move(2, 3), cmd_line(10, 3), cmd_line(10, 9), cmd_line(2, 9), cmd_close()}
	ccw := []Command{cmd_move(2, 3), cmd_line(2, 9), cmd_line(10, 9), cmd_line(10, 3), cmd_close()}
	want := 8.0 * 6.0 * scale * scale

	a, ea := build_geometry(target, cw, fill_style())
	defer geometry_destroy(&a)
	b, eb := build_geometry(target, ccw, fill_style())
	defer geometry_destroy(&b)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)

	area_a := edge_area(a)
	area_b := edge_area(b)
	testing.expectf(t, math.abs(math.abs(area_a) - want) < 1e-3, "%s: cw area %v want %v", name, area_a, want)
	testing.expectf(t, math.abs(math.abs(area_b) - want) < 1e-3, "%s: ccw area %v want %v", name, area_b, want)
	testing.expectf(t, area_a * area_b < 0, "%s: reversed contour flips the sign (%v, %v)", name, area_a, area_b)
}

@(test)
rectangle_edge_area_matches_closed_form_at_scales :: proc(t: ^testing.T) {
	rect_area_case(t, Target{logical = {24, 20}, pixels = {24, 20}}, 1, "1x")
	rect_area_case(t, Target{logical = {24, 20}, pixels = {48, 40}}, 2, "2x")
	rect_area_case(t, Target{logical = {24, 20}, pixels = {30, 25}}, 1.25, "1.25x")
}

@(test)
cubic_circle_area_within_flattening_tolerance :: proc(t: ^testing.T) {
	// Four cubics with the standard 0.5522847498 handle length approximate a circle with
	// a radial error below 0.03 percent, so the area is pi r^2 to well under one percent.
	cx, cy, r := 12.0, 10.0, 7.0
	k := 0.5522847498307936 * r
	cmds := []Command {
		cmd_move(cx + r, cy),
		cmd_cubic(cx + r, cy + k, cx + k, cy + r, cx, cy + r),
		cmd_cubic(cx - k, cy + r, cx - r, cy + k, cx - r, cy),
		cmd_cubic(cx - r, cy - k, cx - k, cy - r, cx, cy - r),
		cmd_cubic(cx + k, cy - r, cx + r, cy - k, cx + r, cy),
		cmd_close(),
	}
	for scale in ([]f64{1, 2}) {
		target := Target {
			logical = {24, 20},
			pixels  = {int(24 * scale), int(20 * scale)},
		}
		g, e := build_geometry(target, cmds, fill_style(.Nonzero))
		defer geometry_destroy(&g)
		testing.expect_value(t, e, Error.None)
		want := math.PI * r * r * scale * scale
		got := math.abs(edge_area(g))
		// The flattened polygon is inscribed, so it is slightly smaller, never larger by
		// more than the tolerance band along the perimeter.
		testing.expectf(t, math.abs(got - want) / want < 0.01, "scale %v: area %v want %v", scale, got, want)
	}
}

@(test)
preparation_is_deterministic_and_rule_does_not_change_edges :: proc(t: ^testing.T) {
	cmds := []Command {
		cmd_move(2, 2),
		cmd_line(20, 4),
		cmd_line(4, 16),
		cmd_line(18, 16),
		cmd_line(3, 3),
		cmd_close(),
	}
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	a, ea := build_geometry(target, cmds, fill_style(.Even_Odd))
	defer geometry_destroy(&a)
	b, eb := build_geometry(target, cmds, fill_style(.Nonzero))
	defer geometry_destroy(&b)
	c, ec := build_geometry(target, cmds, fill_style(.Nonzero))
	defer geometry_destroy(&c)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, ec, Error.None)
	testing.expect(t, slice.equal(a.edges, b.edges), "fill rule is applied at shading time, not in edges")
	testing.expect(t, slice.equal(b.edges, c.edges), "repeat build is bit identical")
	testing.expect(t, slice.equal(b.offsets, c.offsets), "band offsets repeat")
	testing.expect(t, slice.equal(b.indices, c.indices), "band indices repeat")
	testing.expect_value(t, a.rule, Fill_Rule.Even_Odd)
	testing.expect_value(t, b.rule, Fill_Rule.Nonzero)
	testing.expect_value(t, b.box, c.box)
}

@(test)
integer_translation_shifts_edges_exactly :: proc(t: ^testing.T) {
	target := Target {
		logical = {24, 20},
		pixels  = {24, 20},
	}
	base := []Command{cmd_move(2, 3), cmd_line(10.5, 3.25), cmd_line(9, 9), cmd_close()}
	moved := []Command{cmd_move(5, 4), cmd_line(13.5, 4.25), cmd_line(12, 10), cmd_close()}
	a, ea := build_geometry(target, base, fill_style())
	defer geometry_destroy(&a)
	b, eb := build_geometry(target, moved, fill_style())
	defer geometry_destroy(&b)
	testing.expect_value(t, ea, Error.None)
	testing.expect_value(t, eb, Error.None)
	testing.expect_value(t, len(a.edges), len(b.edges))
	if len(a.edges) != len(b.edges) {return}
	for i in 0 ..< len(a.edges) {
		want := [4]f32{a.edges[i][0] + 3, a.edges[i][1] + 1, a.edges[i][2] + 3, a.edges[i][3] + 1}
		testing.expectf(t, want == b.edges[i], "edge %d: %v want %v", i, b.edges[i], want)
	}
}
