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
}

// Converts one committed command into a fill. Deterministic and pure.
// Endpoints are clipped in f32 (lo = max(0, cmd.min, clip.min), hi = min(cmd.max,
// clip.max)) and widened individually, so the extent is f64(hi) - f64(lo).
@(private)
command_quad :: proc(c: ui.Command) -> (q: metal.Quad, ok: bool) {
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
