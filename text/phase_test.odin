#+build darwin
#+test
package gekko_text
import "core:testing"
import "core:math"
import "base:runtime"
Phase_Track :: struct { backing: runtime.Allocator, calls: int }
phase_track :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
 tr := (^Phase_Track)(data)
 tr.calls += 1
 return tr.backing.procedure(tr.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
phase_draw :: proc(b: ^Bitmap, l: ^Line, route: int, scale: [2]f64, phase: f64) -> Error {
 red := [4]f32{1,0,0,1}
 blue := [4]f32{0,0,1,1}
 switch route {
 case 0: return rasterize(b,l,red,scale,phase_x=phase)
 case 1: return rasterize_styled(b,l,red,{{1,3,blue}},scale,phase_x=phase)
 case 2: return rasterize_emphasized(b,l,red,{{1,3,blue,{.Bold,.Oblique}}},scale,phase_x=phase)
 case 3: return rasterize_styled(b,l,red,nil,scale,phase_x=phase)
 case 4: return rasterize_emphasized(b,l,red,nil,scale,phase_x=phase)
 case 5: return rasterize_styled(b,l,red,{{0,4,red}},scale,phase_x=phase)
 case 6: return rasterize_emphasized(b,l,red,{{0,4,red,{}}},scale,phase_x=phase)
 }
 return .Bad_Input
}
@(test)
fractional_pen :: proc(t: ^testing.T) {
 l: Line
 if !testing.expect(t, line_init(&l, "WXYZ", "Menlo", 17) == .None) {return}
 defer line_destroy(&l)
 for scale in ([3][2]f64{{1,1},{2,2},{1.25,1.5}}) {
  for route in 0..<7 {
   images: [5]Bitmap
   for phase, i in ([5]f64{-0.5,-0.25,0,0.25,0.5}) {
    if !testing.expect(t, phase_draw(&images[i], &l, route, scale, phase) == .None) {return}
   }
   defer for &b in images {bitmap_destroy(&b)}
   centers: [5]f64
   for &b, i in images {
    if !testing.expect(t, b.width > 2 && b.height > 2 && b.top == images[0].top) {return}
    total, moment: f64
    for y in 0..<b.height {
     for x in 0..<b.width {
      a := f64(b.pixels[y*b.stride+4*x+3])
      if x == 0 || y == 0 || x == b.width-1 || y == b.height-1 {testing.expect(t, a == 0)}
      total += a
      moment += a * f64(x + b.left)
     }
    }
    if !testing.expect(t,total > 0) {return}
    centers[i] = moment / total
   }
   for i in 1..<5 {
    testing.expect(t, centers[i] > centers[i-1])
    testing.expect(t, abs((centers[i]-centers[0])-f64(i)*0.25) < 0.04)
   }
   a, z := &images[0], &images[4]
   if !testing.expect(t, a.width == z.width && a.height == z.height && z.left == a.left+1) {return}
   for v, i in a.pixels {if !testing.expect(t, v == z.pixels[i]) {return}}
   default_b: Bitmap
   red := [4]f32{1,0,0,1}
   if !testing.expect(t, rasterize(&default_b,&l,red,scale) == .None) {return}
   defer bitmap_destroy(&default_b)
   explicit: Bitmap
   if !testing.expect(t, rasterize(&explicit,&l,red,scale,phase_x=-0.0) == .None) {return}
   defer bitmap_destroy(&explicit)
   testing.expect(t, default_b.width == explicit.width && default_b.height == explicit.height && default_b.left == explicit.left && default_b.top == explicit.top)
   for v, i in default_b.pixels {if !testing.expect(t,v == explicit.pixels[i]) {return}}
  }
 }
 for route in 0..<7 {
  for phase in ([5]f64{-0.501,0.501,math.inf_f64(-1),math.inf_f64(1),math.nan_f64()}) {
   b := Bitmap{width=123, height=456}
   tr := Phase_Track{backing = context.allocator}
   saved := context.allocator
   context.allocator = runtime.Allocator{phase_track, &tr}
   err := phase_draw(&b,&l,route,{1,1},phase)
   context.allocator = saved
   testing.expect(t, err == .Bad_Input && tr.calls == 0)
   testing.expect(t, b.width == 0 && b.height == 0 && len(b.pixels) == 0)
   unready: Line
   testing.expect(t, phase_draw(&b,&unready,route,{1,1},phase) == .Not_Ready)
  }
 }
}
