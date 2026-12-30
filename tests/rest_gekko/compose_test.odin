#+build darwin
#+test
package rest_gekko_tests

import "core:testing"
import gpu "../../gpu"
import gt "../../gputest"
import frame "../../gputest/frame"
import shapes "../../shapes"
import txt "../../text"

@(test)
rounded_between_quads_and_text :: proc(t: ^testing.T) {
	f: gt.Fixture
	if !testing.expect_value(t,gt.init(&f),gt.Status.Ok) {return}
	defer testing.expect_value(t,gt.destroy(&f),gt.Status.Ok)
	renderer := gt.renderer(&f) // lifetime: f owns the renderer until all painters retire.
	rounded: shapes.Painter
	if !testing.expect(t,shapes.init(&rounded,renderer)) {return}
	defer shapes.destroy(&rounded)
	text: txt.Painter
	if !testing.expect_value(t,txt.painter_init(&text,renderer),txt.Error.None) {return}
	defer txt.painter_destroy(&text)
	line: txt.Line
	if !testing.expect_value(t,txt.line_init(&line,"H","Helvetica",22,weight=.Bold),txt.Error.None) {return}
	defer txt.line_destroy(&line)
	bitmap: txt.Bitmap
	if !testing.expect_value(t,txt.rasterize(&bitmap,&line,{1,1,1,1},{1,1}),txt.Error.None) {return}
	defer txt.bitmap_destroy(&bitmap)
	sprite: txt.Sprite
	if !testing.expect_value(t,txt.upload(&sprite,&text,&bitmap),txt.Error.None) {return}
	defer txt.sprite_destroy(&sprite)

	size :: [2]int{64,48}
	logical :: [2]f64{64,48}
	full :: gpu.Rect{0,0,64,48}
	draws := [1]txt.Draw{{sprite = &sprite, baseline = {18,33}, clip = full}}
	records: [3]shapes.Inst
	n, ok := shapes.panel_records({rect = {8,8,48,32}, radius = 12, fill = {1,0,0,1}},full,1,size,&records)
	if !testing.expect(t,ok && n == 1) {return}
	_, upload_error := shapes.upload(&rounded,records[:n])
	if !testing.expect_value(t,upload_error,shapes.Upload_Error.None) {return}

	dst: frame.Frame
	if !testing.expect_value(t,frame.begin(&dst,&f,size),gt.Status.Ok) {return}
	defer frame.release(&dst)
	if !testing.expect_value(t,txt.validate_draws(&text,dst.target,logical,draws[:]),txt.Error.None) {return}
	{
		enc := gpu.begin_clear(renderer,dst.cmd,dst.pass,size,{0,0,0,1})
		if !testing.expect(t,enc != nil) {return}
		defer gpu.end_overlay(enc)
		row := [1]gpu.Quad{{bounds = full, clip = full, rgba = {0,0,1,1}}}
		gpu.emit_quads(renderer,enc,logical,size,row[:],nil)
		gpu.restore_full(enc,size)
		if !testing.expect(t,shapes.emit(&rounded,enc,size,0,n)) {return}
		above := [1]gpu.Quad{{bounds = {39,16,8,8}, clip = full, rgba = {0,1,0,1}}}
		gpu.emit_quads(renderer,enc,logical,size,above[:],nil)
		if !testing.expect_value(t,txt.emit_draws(&text,enc,dst.target,logical,draws[:]),txt.Error.None) {return}
	}
	if !testing.expect_value(t,frame.finish(&dst,capture = true),gt.Status.Ok) {return}
	pixels, status := frame.take_rgba(&dst.work)
	if !testing.expect_value(t,status,gt.Status.Ok) {return}
	defer delete(pixels)
	if !testing.expect_value(t,len(pixels),size.x*size.y*4) {return}

	pixel :: proc(bytes: []u8, x,y: int) -> [4]u8 {
		at := (y*64+x)*4
		return {bytes[at],bytes[at+1],bytes[at+2],bytes[at+3]}
	}
	testing.expect_value(t,pixel(pixels,8,8),[4]u8{0,0,255,255})
	testing.expect_value(t,pixel(pixels,34,26),[4]u8{255,0,0,255})
	testing.expect_value(t,pixel(pixels,42,19),[4]u8{0,255,0,255})
	glyph := false
	for y in 16..<34 {
		for x in 18..<34 {
			glyph = glyph || pixel(pixels,x,y) == [4]u8{255,255,255,255}
		}
	}
	testing.expect(t,glyph,"white text must cover the rounded card inside the same pass")
}
