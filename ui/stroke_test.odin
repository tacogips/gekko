#+test
package ui

import "core:testing"

@(test)
segment_clips_before_sampling :: proc(t:^testing.T) {
	w: Window
	window_init(&w)
	defer window_close(&w)
	for v in ([2]bool{false,true}) {
		testing.expect_value(t,begin_frame(&w,{0,0,20,20}),Frame_Error.None)
		a,b := Point{-1000000,5},Point{1000000,5}
		if v {a,b = b.yx,a.yx}
		testing.expect_value(t,add_segment(&w,a,b,1.5,2,{1,1,1,1}),Frame_Error.None)
		_,err := commit_frame(&w)
		testing.expect_value(t,err,Frame_Error.None)
		area:f32
		for cmd in window_commands(&w) {area += cmd.rect.width*cmd.rect.height*cmd.color.a}
		testing.expect_value(t,area,f32(30))
	}
}

// Two collinear segments joined at a point between or on pixel centers. A column belongs to the
// half-open spatial interval [lo, hi) that holds its center, whichever way each segment is
// passed, so every column is painted once and in the color of its side.
@(test)
segment_joint_samples_belong_to_one_side :: proc(t: ^testing.T) {
	COLUMNS :: 5
	red := Color{1, 0, 0, 1}
	green := Color{0, 1, 0, 1}
	w: Window
	window_init(&w)
	defer window_close(&w)
	for joint in ([2]f32{2.25, 2.5}) {
		for vertical in ([2]bool{false, true}) {
			for flip in 0 ..< 4 {
				testing.expect_value(t, begin_frame(&w, {0, 0, 20, 20}), Frame_Error.None)
				ends := [2][2]Point{{{0, 5.5}, {joint, 5.5}}, {{joint, 5.5}, {COLUMNS, 5.5}}}
				for e, i in ends {
					a, b := e[0], e[1]
					if flip & (1 << uint(i)) != 0 {a, b = b, a}
					if vertical {a, b = a.yx, b.yx}
					testing.expect_value(t, add_segment(&w, a, b, 1, 1, i == 0 ? red : green), Frame_Error.None)
				}
				_, err := commit_frame(&w)
				testing.expect_value(t, err, Frame_Error.None)
				for k in 0 ..< COLUMNS {
					center := f32(k) + 0.5
					point := Point{center, 5.5}
					if vertical {point = point.yx}
					painted: [2]int
					for cmd in window_commands(&w) {
						r := cmd.rect
						if point.x >= r.left && point.x < r.left + r.width && point.y >= r.top && point.y < r.top + r.height {
							if cmd.color == red {
								painted[0] += 1
							} else if cmd.color == green {
								painted[1] += 1
							} else {
								testing.expectf(t, false, "joint %v vertical %v flip %d center %v painted in %v", joint, vertical, flip, center, cmd.color)
							}
						}
					}
					want := [2]int{1, 0} if center < joint else [2]int{0, 1}
					testing.expectf(t, painted == want, "joint %v vertical %v flip %d center %v painted %v, want %v", joint, vertical, flip, center, painted, want)
				}
			}
		}
	}
}
