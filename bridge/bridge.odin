package bridge

// Projection from a committed ui.Window to ordered metal.Quad fills.
// See bridge/design.md. Pure CPU code: no native callbacks, no allocation, no
// input side effects. Quads hold copied numbers only.

import metal "../metal"
import ui "../ui"

Project_Error :: enum {
	None,
	Closed,
	Short_Output,
	Unsupported_Triangle,
}

// Converts one committed command into a fill. Deterministic and pure.
// Endpoints are clipped in f32 (lo = max(0, cmd.min, clip.min), hi = min(cmd.max,
// clip.max)) and widened individually, so the extent is f64(hi) - f64(lo).
@(private)
command_quad :: proc(c: ui.Command) -> (q: metal.Quad, ok: bool) {
	if c.shape == .Triangle {return {}, false}
	if c.clip.empty || !(c.clip.b.x0 < c.clip.b.x1 && c.clip.b.y0 < c.clip.b.y1) {
		return {}, false
	}
	if !metal.color_valid(c.color) || c.color[3] == 0 {
		return {}, false
	}
	b, valid := ui.rect_bounds(c.rect)
	if !valid {
		return {}, false
	}
	x0 := max(f32(0), b.x0, c.clip.b.x0)
	y0 := max(f32(0), b.y0, c.clip.b.y0)
	x1 := min(b.x1, c.clip.b.x1)
	y1 := min(b.y1, c.clip.b.y1)
	// Written so NaN fails. Infinite edges are rejected explicitly.
	if !ui.finite(x0) || !ui.finite(y0) || !ui.finite(x1) || !ui.finite(y1) {
		return {}, false
	}
	if !(x1 > x0) || !(y1 > y0) {
		return {}, false
	}
	r := metal.Rect{f64(x0), f64(y0), f64(x1) - f64(x0), f64(y1) - f64(y0)}
	if !metal.rect_valid(r) {
		return {}, false
	}
	return metal.Quad{bounds = r, clip = r, rgba = c.color}, true
}

// Writes the surviving fills of the committed scene, in command order, into dst.
// Returns the written count. On .Short_Output nothing is written and count is the
// required number of slots. dst must not alias window storage.
project :: proc(w: ^ui.Window, dst: []metal.Quad) -> (count: int, err: Project_Error) {
	if w == nil || !w.initialized {
		return 0, .Closed
	}
	commands := ui.window_commands(w)
	need := 0
	for c in commands {
		if _, ok := command_quad(c); ok {
			need += 1
		}
	}
	if len(dst) < need {
		return need, .Short_Output
	}
	n := 0
	for c in commands {
		if q, ok := command_quad(c); ok {
			dst[n] = q
			n += 1
		}
	}
	return n, .None
}

// Projects an ordered mixed stream. Both destinations remain untouched on error.
project_mixed :: proc(w: ^ui.Window, width, height: f64, pixels_w, pixels_h: int, quads: []metal.Quad, triangles: []metal.Triangle) -> (quad_count, triangle_count: int, err: Project_Error) {
	if w == nil || !w.initialized {return 0, 0, .Closed}
	if !metal.rect_valid(metal.Rect{0, 0, width, height}) || pixels_w <= 0 || pixels_h <= 0 {return 0, 0, .Unsupported_Triangle}
	commands := ui.window_commands(w)
	for pass in 0..<2 {
		q, t := 0, 0
		for c in commands {
			if c.shape != .Triangle {
				if v, ok := command_quad(c); ok {
					if pass == 1 {quads[q] = v}
					q += 1
				}
				continue
			}
			if c.clip.empty || !metal.color_valid(c.color) || c.color[3] == 0 {continue}
			b := c.triangle_bounds
			x0 := max(f64(0), f64(c.clip.b.x0))
			y0 := max(f64(0), f64(c.clip.b.y0))
			x1 := min(width, f64(c.clip.b.x1))
			y1 := min(height, f64(c.clip.b.y1))
			if !(x0 < x1 && y0 < y1) || !(f64(b.x0) < x1 && f64(b.x1) > x0 && f64(b.y0) < y1 && f64(b.y1) > y0) {continue}
			box := metal.Pixel_Box{metal.edge_to_pixel(x0, width, pixels_w), metal.edge_to_pixel(y0, height, pixels_h), metal.edge_to_pixel(x1, width, pixels_w), metal.edge_to_pixel(y1, height, pixels_h)}
			if box.left >= box.right || box.top >= box.bottom {continue}
			v: [3]ui.Point
			for i in 0..<3 {
				x := 2 * (f64(c.vertices[i].x) / width) - 1
				y := 1 - 2 * (f64(c.vertices[i].y) / height)
				if !(x >= -8 && x <= 8 && y >= -8 && y <= 8) {return 0, 0, .Unsupported_Triangle}
				v[i] = {f32(x), f32(y)}
			}
			if ui.triangle_orientation(v[0], v[1], v[2]) != -ui.triangle_orientation(c.vertices[0], c.vertices[1], c.vertices[2]) || ui.triangle_orientation(v[0], v[1], v[2]) == 0 {return 0, 0, .Unsupported_Triangle}
			if pass == 1 {triangles[t] = metal.Triangle{vertices = v, rgba = c.color, scissor = box, quad_count = q}}
			t += 1
		}
		if pass == 0 {
			quad_count, triangle_count = q, t
			if len(quads) < q || len(triangles) < t {return q, t, .Short_Output}
		}
	}
	return quad_count, triangle_count, .None
}
