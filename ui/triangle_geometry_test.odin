#+test
package ui

import "core:testing"

@(test)
test_triangle_orientation_permutations :: proc(t: ^testing.T) {
	a := Point{0, 0}
	b := Point{16, 0}
	c := Point{0, 16}
	testing.expect_value(t, triangle_orientation(a, b, c), 1)
	testing.expect_value(t, triangle_orientation(b, c, a), 1)
	testing.expect_value(t, triangle_orientation(c, a, b), 1)
	testing.expect_value(t, triangle_orientation(a, c, b), -1)
	testing.expect_value(t, triangle_orientation(c, b, a), -1)
	testing.expect_value(t, triangle_orientation(b, a, c), -1)
	testing.expect_value(t, triangle_orientation(a, a, c), 0)
	testing.expect_value(t, triangle_orientation(Point{0, 0}, Point{1, 1}, Point{2, 2}), 0)
	// A small nonzero determinant must survive cancellation with large products.
	testing.expect_value(t, triangle_orientation(Point{0, 0}, Point{16777216, 16777215}, Point{16777215, 16777214}), -1)
	// The enormous cancelling terms must not erase a much smaller determinant.
	testing.expect_value(t, triangle_orientation(Point{1.2676506002282294e30, 1.2676506002282294e30}, Point{0, 0}, Point{7.888609052210118e-31, 0}), 1)
	testing.expect_value(t, triangle_orientation(Point{1.2676506002282294e30, 1.2676506002282294e30}, Point{0, 0}, Point{7.888609052210118e-31, 7.888609052210118e-31}), 0)
}

@(test)
test_triangle_orientation_subnormal_and_translated :: proc(t: ^testing.T) {
	// These f32 coordinates have a determinant smaller than any nonzero f32.
	tiny := f32(1.401298464324817e-45)
	a := Point{0, 0}
	b := Point{tiny, 0}
	c := Point{0, tiny}
	testing.expect_value(t, triangle_orientation(a, b, c), 1)
	testing.expect_value(t, triangle_orientation(a, c, b), -1)
	// A translation must not change the sign, even when the determinant is
	// much smaller than the individual shoelace products.
	testing.expect_value(t, triangle_orientation(Point{16777216, 16777216}, Point{16777218, 16777216}, Point{16777216, 16777218}), 1)
}

@(test)
test_triangle_commit_clip_pick_and_failure :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	testing.expect_value(t, begin_frame(&w, Rect{0, 0, 10, 10}), Frame_Error.None)
	testing.expect_value(t, add_target(&w, ID(1), Rect{0, 0, 10, 10}, .Ordinary, false, Color{1, 1, 1, 1}), Frame_Error.None)
	testing.expect_value(t, push_clip(&w, Rect{1, 1, 3, 3}), Frame_Error.None)
	testing.expect_value(t, add_triangle(&w, Point{4, 1}, Point{1, 4}, Point{1, 1}, Color{1, 0, 0, 1}), Frame_Error.None)
	testing.expect_value(t, pop_clip(&w), Frame_Error.None)
	_, e := commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.None)
	cmds := window_commands(&w)
	testing.expect_value(t, len(cmds), 2)
	testing.expect_value(t, cmds[1].shape, Decoration_Shape.Triangle)
	testing.expect_value(t, cmds[1].vertices, [3]Point{{1, 1}, {4, 1}, {1, 4}})
	testing.expect_value(t, cmds[1].clip.b, Bounds{1, 1, 4, 4})
	testing.expect_value(t, window_pick(&w, Point{2, 2}).id, ID(1))
	testing.expect_value(t, begin_frame(&w, Rect{0, 0, 10, 10}), Frame_Error.None)
	testing.expect_value(t, add_triangle(&w, Point{t_nan(), 0}, Point{1, 0}, Point{0, 1}, Color{}), Frame_Error.Invalid_Rect)
	_, e = commit_frame(&w)
	testing.expect_value(t, e, Frame_Error.Invalid_Rect)
	testing.expect_value(t, len(window_commands(&w)), 2)
}

@(test)
test_triangle_degenerate_emits_no_commands :: proc(t: ^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	testing.expect_value(t, begin_frame(&w, Rect{0, 0, 20, 20}), Frame_Error.None)
	testing.expect_value(t, add_triangle(&w, Point{1, 1}, Point{1, 1}, Point{5, 5}, Color{1, 0, 0, 1}), Frame_Error.None)
	testing.expect_value(t, add_triangle(&w, Point{1, 1}, Point{3, 3}, Point{5, 5}, Color{1, 0, 0, 1}), Frame_Error.None)
	testing.expect_value(t, add_triangle(&w, Point{1, 1}, Point{5, 1}, Point{1, 5}, Color{1, 0, 0, 1}), Frame_Error.None)
	_, err := commit_frame(&w)
	testing.expect_value(t, err, Frame_Error.None)
	testing.expect_value(t, len(window_commands(&w)), 1)
}
