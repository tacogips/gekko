#+test
#+build darwin
package gekko_paths

// Dash distance is defined on the flattened logical polyline, not on the analytic arc.
// These tests measure that length error against the fine independent oracle polyline, so
// the length tolerance for dashed curves (DASH_DRIFT) is a checked bound rather than a
// guess.

import "core:math"
import "core:testing"

// Logical points. A dash cut may move by at most this distance along a curve.
DASH_DRIFT :: 0.2

@(private = "file")
polyline_length :: proc(c: ^Prep) -> f64 {
	total := 0.0
	for ct in c.contours {
		n := ct.count
		for i in 0 ..< n - 1 {
			a, b := c.verts[ct.start + i].p, c.verts[ct.start + i + 1].p
			total += hyp(b.x - a.x, b.y - a.y)
		}
		if ct.closed && n > 1 {
			a, b := c.verts[ct.start + n - 1].p, c.verts[ct.start].p
			total += hyp(b.x - a.x, b.y - a.y)
		}
	}
	return total
}

// Total length of the production polyline for `cmds`, flattened for a stroke of `radius`.
@(private = "file")
production_length :: proc(target: Target, cmds: []Command, radius: f64) -> (length: f64, e: Error) {
	c: Prep
	c.limits = DEFAULT_LIMITS
	c.dashed = true
	c.s = Scratch {
		allocator = context.temp_allocator,
		limit     = DEFAULT_LIMITS.scratch_bytes,
	}
	c.scale = {f64(target.pixels.x) / target.logical.x, f64(target.pixels.y) / target.logical.y}
	c.maxscale = max(c.scale.x, c.scale.y)
	c.height = target.pixels.y
	c.radius = radius
	c.verts = make([dynamic]Vertex, 0, 0, context.temp_allocator)
	c.contours = make([dynamic]Contour, 0, 0, context.temp_allocator)
	if err := build_contours(&c, cmds); err != .None {
		return 0, err
	}
	return polyline_length(&c), .None
}

@(private = "file")
oracle_length :: proc(cmds: []Command) -> f64 {
	total := 0.0
	for p in oracle_flatten(cmds, ORACLE_FILL_STEPS) {
		n := len(p.pts)
		for i in 0 ..< n - 1 {
			d := p.pts[i + 1] - p.pts[i]
			total += math.sqrt(d.x * d.x + d.y * d.y)
		}
		if p.closed && n > 1 {
			d := p.pts[0] - p.pts[n - 1]
			total += math.sqrt(d.x * d.x + d.y * d.y)
		}
	}
	return total
}

@(test)
flattened_length_error_stays_below_dash_drift :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cmds := []Command {
		{verb = .Move, p = {{20, 10}, {}, {}}},
		{verb = .Cubic, p = {{20, 10 + 6 * 0.5522847498307936}, {12 + 8 * 0.5522847498307936, 16}, {12, 16}}},
		{verb = .Cubic, p = {{12 - 8 * 0.5522847498307936, 16}, {4, 10 + 6 * 0.5522847498307936}, {4, 10}}},
		{verb = .Cubic, p = {{4, 10 - 6 * 0.5522847498307936}, {12 - 8 * 0.5522847498307936, 4}, {12, 4}}},
		{verb = .Cubic, p = {{12 + 8 * 0.5522847498307936, 4}, {20, 10 - 6 * 0.5522847498307936}, {20, 10}}},
		{verb = .Close},
	}
	want := oracle_length(cmds)
	testing.expectf(t, want > 43 && want < 45, "ellipse length %v", want)
	for pixels, i in ([]int{24, 48, 30, 96}) {
		target := Target {
			logical = {24, 20},
			pixels  = {pixels, pixels * 20 / 24},
		}
		for radius in ([]f64{0, 0.5, 1, 4}) {
			got, e := production_length(target, cmds, radius)
			testing.expectf(t, e == .None, "scale %d radius %v: %v", i, radius, e)
			diff := want - got
			testing.expectf(t, abs(diff) <= DASH_DRIFT * 0.5, "scale %d radius %v: production %v oracle %v", i, radius, got, want)
		}
	}
}

@(test)
tighter_radius_never_flattens_coarser :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cmds := []Command {
		{verb = .Move, p = {{2, 2}, {}, {}}},
		{verb = .Cubic, p = {{22, 2}, {2, 18}, {22, 18}}},
	}
	target := Target {
		logical = {24, 20},
		pixels  = {48, 40},
	}
	// A thicker stroke tightens the tangent criterion, so the polyline can only get longer.
	prev := 0.0
	for radius in ([]f64{0, 0.25, 1, 3}) {
		got, e := production_length(target, cmds, radius)
		testing.expect_value(t, e, Error.None)
		testing.expectf(t, got + 1e-9 >= prev, "radius %v: length %v below %v", radius, got, prev)
		prev = got
	}
	exact := oracle_length(cmds)
	testing.expectf(t, abs(prev - exact) <= DASH_DRIFT * 0.5, "thick stroke length %v vs %v", prev, exact)
}
