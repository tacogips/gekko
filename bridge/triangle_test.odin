#+test
package bridge

import "core:testing"
import metal "../metal"
import ui "../ui"

@(test)
mixed_triangle_projection :: proc(t: ^testing.T) {
 w: ui.Window
 ui.window_init(&w, context.allocator)
 testing.expect_value(t, ui.begin_frame(&w, {0, 0, 32, 32}), ui.Frame_Error.None)
 defer ui.window_close(&w)
 ui.add_decoration(&w, {0, 0, 5, 5}, .Ordinary, RED)
 ui.push_clip(&w, {2, 3, 10, 12})
 ui.add_triangle(&w, {0, 0}, {20, 0}, {0, 20}, GREEN)
 ui.pop_clip(&w)
 _, commit_err := ui.commit_frame(&w)
 testing.expect_value(t, commit_err, ui.Frame_Error.None)
 qs: [1]metal.Quad
 ts: [1]metal.Triangle
 q, n, e := project_mixed(&w, 32, 32, 32, 32, qs[:], ts[:])
 testing.expect_value(t, e, Project_Error.None)
 testing.expect_value(t, q, 1)
 testing.expect_value(t, n, 1)
 testing.expect_value(t, ts[0].quad_count, 1)
 testing.expect_value(t, ts[0].scissor, metal.Pixel_Box{2, 3, 12, 15})
 testing.expect_value(t, ui.triangle_orientation(ts[0].vertices[0], ts[0].vertices[1], ts[0].vertices[2]), -1)
 old := ts[0]
 _, _, e = project_mixed(&w, 32, 32, 32, 32, qs[:], ts[:0])
 testing.expect_value(t, e, Project_Error.Short_Output)
 testing.expect_value(t, ts[0], old)
 _, _, e = project_mixed(&w, 4, 32, 32, 32, qs[:], ts[:])
 testing.expect_value(t, e, Project_Error.Unsupported_Triangle)
 testing.expect_value(t, ts[0], old)
 q, e = project(&w, qs[:])
 testing.expect_value(t, e, Project_Error.None)
 testing.expect_value(t, q, 1)
}

@(test)
triangle_mixed_short_output_preserves_both_destinations :: proc(t: ^testing.T) {
 w: ui.Window
 ui.window_init(&w, context.allocator)
 defer ui.window_close(&w)
 testing.expect_value(t, ui.begin_frame(&w, {0, 0, 32, 32}), ui.Frame_Error.None)
 testing.expect_value(t, ui.add_decoration(&w, {0, 0, 5, 5}, .Ordinary, RED), ui.Frame_Error.None)
 testing.expect_value(t, ui.add_triangle(&w, {0, 0}, {20, 0}, {0, 20}, GREEN), ui.Frame_Error.None)
 _, err := ui.commit_frame(&w)
 testing.expect_value(t, err, ui.Frame_Error.None)
 qs: [1]metal.Quad
 ts: [1]metal.Triangle
 q, n, e := project_mixed(&w, 32, 32, 32, 32, qs[:], ts[:])
 testing.expect_value(t, e, Project_Error.None)
 testing.expect_value(t, q, 1)
 testing.expect_value(t, n, 1)
 old_q, old_t := qs[0], ts[0]
 q, n, e = project_mixed(&w, 32, 32, 32, 32, qs[:0], ts[:])
 testing.expect_value(t, e, Project_Error.Short_Output)
 testing.expect_value(t, q, 1)
 testing.expect_value(t, n, 1)
 testing.expect_value(t, qs[0], old_q)
 testing.expect_value(t, ts[0], old_t)
 q, n, e = project_mixed(&w, 32, 32, 32, 32, qs[:], ts[:0])
 testing.expect_value(t, e, Project_Error.Short_Output)
 testing.expect_value(t, q, 1)
 testing.expect_value(t, n, 1)
 testing.expect_value(t, qs[0], old_q)
 testing.expect_value(t, ts[0], old_t)
}

// The model's relative gaps [0, 2, 0, 1] correspond to these
// cumulative rectangle positions in the public projection.
@(test)
mixed_schedule_positions :: proc(t: ^testing.T) {
 w: ui.Window
 ui.window_init(&w, context.allocator)
 defer ui.window_close(&w)
 testing.expect_value(t, ui.begin_frame(&w, {0, 0, 32, 32}), ui.Frame_Error.None)
 testing.expect_value(t, ui.add_triangle(&w, {0, 0}, {5, 0}, {0, 5}, GREEN), ui.Frame_Error.None)
 for i in 0..<2 {
  testing.expect_value(t, ui.add_decoration(&w, {f32(i), 0, 5, 5}, .Ordinary, RED), ui.Frame_Error.None)
 }
 for i in 0..<2 {
  testing.expect_value(t, ui.add_triangle(&w, {f32(i), 0}, {5, 0}, {0, 5}, GREEN), ui.Frame_Error.None)
 }
 testing.expect_value(t, ui.add_decoration(&w, {0, 0, 5, 5}, .Ordinary, RED), ui.Frame_Error.None)
 testing.expect_value(t, ui.add_triangle(&w, {0, 0}, {5, 0}, {0, 5}, GREEN), ui.Frame_Error.None)
 _, ce := ui.commit_frame(&w)
 testing.expect_value(t, ce, ui.Frame_Error.None)
 qs: [3]metal.Quad
 ts: [4]metal.Triangle
 q, n, e := project_mixed(&w, 32, 32, 32, 32, qs[:], ts[:])
 testing.expect_value(t, e, Project_Error.None)
 testing.expect_value(t, q, 3)
 testing.expect_value(t, n, 4)
 expected := [4]int{0, 2, 2, 3}
 for i in 0..<4 { testing.expect_value(t, ts[i].quad_count, expected[i]) }
}
