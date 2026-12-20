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
