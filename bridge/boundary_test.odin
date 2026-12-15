#+test
package bridge

// Boundary and differential tests. Windowless: CPU geometry only.

import "core:testing"
import metal "../metal"
import ui "../ui"

@(private = "file")
open_window :: proc(w: ^ui.Window, vp: ui.Rect) -> bool {
	ui.window_init(w)
	return ui.begin_frame(w, vp) == .None
}

@(private = "file")
commit_ok :: proc(t: ^testing.T, w: ^ui.Window) {
	_, err := ui.commit_frame(w)
	testing.expect_value(t, err, ui.Frame_Error.None)
}

@(private = "file")
box_is :: proc(r: metal.Rect, x0, y0, x1, y1: f64) -> bool {
	return r.x == x0 && r.y == y0 && r.x + r.width == x1 && r.y + r.height == y1
}

@(test)
exact_fit_boundary_and_color_limits :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, open_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	ui.add_decoration(&w, {0, 0, 10, 10}, .Ordinary, ui.Color{0, 0, 0, 1})
	ui.add_decoration(&w, {20, 0, 10, 10}, .Ordinary, ui.Color{1, 1, 1, 1})
	ui.add_decoration(&w, {40, 0, 10, 10}, .Ordinary, ui.Color{1, 1, 1, 1e-30})
	ui.add_decoration(&w, {60, 0, 10, 10}, .Ordinary, ui.Color{1, 1, 1, 0}) // dropped
	ui.add_decoration(&w, {80, 0, 10, 10}, .Ordinary, ui.Color{1, 1, 1.0000001, 1}) // dropped
	commit_ok(t, &w)

	dst: [8]metal.Quad
	n, err := project(&w, dst[:3])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 3)
	_, err = project(&w, dst[:2])
	testing.expect_value(t, err, Project_Error.Short_Output)
	n, err = project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 3)
}

@(test)
zero_extents_and_edge_touching_collapse :: proc(t: ^testing.T) {
	w: ui.Window
	testing.expect(t, open_window(&w, {0, 0, 100, 100}))
	defer ui.window_close(&w)
	red := ui.Color{1, 0, 0, 1}
	green := ui.Color{0, 1, 0, 1}
	ui.add_decoration(&w, {10, 10, 0, 5}, .Ordinary, red) // zero width
	ui.add_decoration(&w, {10, 10, 5, 0}, .Ordinary, red) // zero height
	ui.add_decoration(&w, {100, 0, 5, 5}, .Ordinary, red) // starts on the high clip edge
	ui.add_decoration(&w, {-5, 0, 5, 5}, .Ordinary, red) // ends on the clamped low edge
	ui.add_decoration(&w, {10, 10, 5, 5}, .Ordinary, green)
	commit_ok(t, &w)
	dst: [8]metal.Quad
	n, err := project(&w, dst[:])
	testing.expect_value(t, err, Project_Error.None)
	testing.expect_value(t, n, 1)
	if n == 1 {
		testing.expect(t, box_is(dst[0].bounds, 10, 10, 15, 15))
		testing.expect(t, dst[0].rgba == green)
	}
}

// Deterministic generator.
@(private = "file")
next_u32 :: proc(s: ^u32) -> u32 {
	s^ = s^ * 1664525 + 1013904223
	return s^ >> 8
}

// Quarter-point grid in [-64, 320]. Exactly representable in f32.
@(private = "file")
grid :: proc(s: ^u32) -> f32 {
	return f32(int(next_u32(s) % 1537) - 256) * 0.25
}

// Oracle: widen the committed f32 endpoints to f64 and clip there. Widening is
// exact and monotone, so min and max commute with it.
@(private = "file")
oracle :: proc(c: ui.Command) -> (x0, y0, x1, y1: f64, ok: bool) {
	if c.clip.empty {
		return
	}
	x0 = max(0.0, f64(c.rect.left), f64(c.clip.b.x0))
	y0 = max(0.0, f64(c.rect.top), f64(c.clip.b.y0))
	x1 = min(f64(c.rect.left + c.rect.width), f64(c.clip.b.x1))
	y1 = min(f64(c.rect.top + c.rect.height), f64(c.clip.b.y1))
	ok = x1 > x0 && y1 > y0
	return
}

@(test)
differential_against_f64_oracle :: proc(t: ^testing.T) {
	seed: u32 = 12345
	for round in 0 ..< 20 {
		w: ui.Window
		testing.expect(t, open_window(&w, {0, 0, 256, 256}))
		depth := 0
		total := 0
		for _ in 0 ..< 60 {
			switch next_u32(&seed) % 4 {
			case 0:
				if depth < 6 {
					l := grid(&seed)
					tp := grid(&seed)
					ww := f32(next_u32(&seed) % 200)
					hh := f32(next_u32(&seed) % 200)
					ui.push_clip(&w, {l, tp, ww, hh})
					depth += 1
				}
			case 1:
				if depth > 0 {
					ui.pop_clip(&w)
					depth -= 1
				}
			case:
				// Unique, exactly representable color per command.
				col := ui.Color{f32(total + 1) / 128, 0, 0, 1}
				l := grid(&seed)
				tp := grid(&seed)
				ww := f32(next_u32(&seed) % 150)
				hh := f32(next_u32(&seed) % 150)
				ui.add_decoration(&w, {l, tp, ww, hh}, .Ordinary, col)
				total += 1
			}
		}
		for depth > 0 {
			ui.pop_clip(&w)
			depth -= 1
		}
		commit_ok(t, &w)

		cmds := ui.window_commands(&w)
		testing.expect_value(t, len(cmds), total)
		dst: [64]metal.Quad
		n, err := project(&w, dst[:])
		testing.expect_value(t, err, Project_Error.None)

		k := 0
		for c in cmds {
			x0, y0, x1, y1, ok := oracle(c)
			if !ok {
				continue
			}
			if k >= n {
				testing.expectf(t, false, "round %d: survivor missing from output", round)
				break
			}
			testing.expectf(t, box_is(dst[k].bounds, x0, y0, x1, y1), "round %d quad %d: %v want %v %v %v %v", round, k, dst[k].bounds, x0, y0, x1, y1)
			testing.expect(t, dst[k].rgba == c.color, "order or color mismatch")
			k += 1
		}
		testing.expect_value(t, n, k)
		ui.window_close(&w)
	}
}
