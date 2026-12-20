#+build darwin
package main

import "core:fmt"
import "core:os"
import ui "../../ui"
import paint "../../scene_paint"

// Independent pixel-center reference for a clipped, folded arrangement.
fold_cross :: proc(a, b: ui.Point, x, y: f64) -> f64 {
 return (f64(b[0])-f64(a[0]))*(y-f64(a[1])) - (f64(b[1])-f64(a[1]))*(x-f64(a[0]))
}
fold_triangle :: proc(a, b, c: ui.Point, x, y: f64) -> bool {
 d0 := fold_cross(a, b, x, y)
 d1 := fold_cross(b, c, x, y)
 d2 := fold_cross(c, a, x, y)
 return (d0 >= 0 && d1 >= 0 && d2 >= 0) || (d0 <= 0 && d1 <= 0 && d2 <= 0)
}
fold_blend :: proc(dst: ^[4]f64, color: [4]f64) {
 for i in 0..<3 { dst[i] = color[i]*color[3] + dst[i]*(1-color[3]) }
 dst[3] = color[3] + dst[3]*(1-color[3])
}
fold_add_rect :: proc(w: ^ui.Window, bounds: ui.Rect, color: ui.Color) -> ui.Frame_Error {
 return ui.add_decoration(w, bounds, .Ordinary, color)
}
folded_check :: proc(w: ^ui.Window, p: ^paint.Painter) {
 a := ui.Point{4.13, 5.17}; b := ui.Point{25.13, 7.17}; c := ui.Point{7.13, 25.17}
 d := ui.Point{26.19, 25.21}; e := ui.Point{9.19, 23.21}; f := ui.Point{24.19, 4.21}
 if ui.begin_frame(w, {0, 0, 32, 32}) != .None {os.exit(1)}
 if ui.push_clip(w, {2, 2, 28, 28}) != .None {os.exit(1)}
 if ui.push_clip(w, {4, 4, 24, 24}) != .None {os.exit(1)}
 if fold_add_rect(w, {5.13, 8.17, 16, 12}, {1, 0, 0, 0.5}) != .None {os.exit(1)}
 if ui.add_triangle(w, a, b, c, {0, 1, 0, 0.5}) != .None {os.exit(1)}
 if fold_add_rect(w, {12.13, 12.17, 14, 10}, {0, 0, 1, 0.5}) != .None {os.exit(1)}
 if ui.add_triangle(w, d, e, f, {1, 1, 0, 0.5}) != .None {os.exit(1)}
 if ui.pop_clip(w) != .None || ui.pop_clip(w) != .None {os.exit(1)}
 if _, err := ui.commit_frame(w); err != .None {os.exit(1)}
 scales := [3]f64{1, 1.5, 2}
 for scale, index in scales {
  pixels, err := paint.capture(p, {scene = w, generation = u64(index+40), width = 32, height = 32, scale = scale, clear = {0, 0, 0, 0}})
  if err != .None {os.exit(1)}
  if pixels.width != int(32*scale) || pixels.height != int(32*scale) {os.exit(1)}
  for y in 0..<pixels.height { for x in 0..<pixels.width {
   px, py := (f64(x)+0.5)/scale, (f64(y)+0.5)/scale
   expected: [4]f64
   if px >= 4 && px < 28 && py >= 4 && py < 28 {
    if px >= 5.13 && px < 21.13 && py >= 8.17 && py < 20.17 {fold_blend(&expected, {0, 0, 1, 0.5})}
    if fold_triangle(a, b, c, px, py) {fold_blend(&expected, {0, 1, 0, 0.5})}
    if px >= 12.13 && px < 26.13 && py >= 12.17 && py < 22.17 {fold_blend(&expected, {1, 0, 0, 0.5})}
    if fold_triangle(d, e, f, px, py) {fold_blend(&expected, {0, 1, 1, 0.5})}
   }
   for channel in 0..<4 {
    actual := int(pixels.data[y*pixels.stride+x*4+channel])
    want := int(expected[channel]*255+0.5)
    tolerance := 2
    if expected[3] == 0 {tolerance = 0}
    if actual < want-tolerance || actual > want+tolerance {
     fmt.eprintln("folded pixel mismatch", scale, x, y, channel, actual, want)
     os.exit(1)
    }
   }
  }}
  paint.release(&pixels)
 }
}

// Labels are submitted after scene primitives. Compare their color coverage to
// the same text rendered alone, including where the final shape was clipped.
add_label :: proc() -> paint.Label {
 return paint.Label{text = "MMMM", size_pt = 16, tint = {1, 1, 1, 1}, baseline = {2, 20}, clip = {0, 0, 32, 32}}
}
label_order_check :: proc(w: ^ui.Window, p: ^paint.Painter) {
 labels := [1]paint.Label{add_label()}
 if ui.begin_frame(w, {0, 0, 32, 32}) != .None {os.exit(1)}
 if _, err := ui.commit_frame(w); err != .None {os.exit(1)}
 scales := [3]f64{1, 1.5, 2}
 for scale, index in scales {
  // Capture a text-only reference before constructing the mixed scene.
  if ui.begin_frame(w, {0, 0, 32, 32}) != .None {os.exit(1)}
  if _, err := ui.commit_frame(w); err != .None {os.exit(1)}
  base, be := paint.capture(p, {scene = w, generation = u64(100+index*2), width = 32, height = 32, scale = scale, clear = {0, 0, 0, 0}, labels = labels[:]})
  if be != .None {os.exit(1)}
  if ui.begin_frame(w, {0, 0, 32, 32}) != .None {os.exit(1)}
  if ui.push_clip(w, {0, 0, 16, 32}) != .None {os.exit(1)}
  if fold_add_rect(w, {0, 0, 16, 32}, {0, 0, 0, 1}) != .None {os.exit(1)}
  if ui.add_triangle(w, {0, 0}, {32, 0}, {0, 32}, {0, 0, 0, 1}) != .None {os.exit(1)}
  if ui.pop_clip(w) != .None {os.exit(1)}
  if _, err := ui.commit_frame(w); err != .None {os.exit(1)}
  mixed, me := paint.capture(p, {scene = w, generation = u64(101+index*2), width = 32, height = 32, scale = scale, clear = {0, 0, 0, 0}, labels = labels[:]})
  if me != .None {os.exit(1)}
  overlap, outside := false, false
  for y in 0..<base.height { for x in 0..<base.width {
   bi, mi := y*base.stride+x*4, y*mixed.stride+x*4
   px, py := (f64(x)+0.5)/scale, (f64(y)+0.5)/scale
   if base.data[bi+2] > 32 {
    if px < 16 && px+py < 32 {overlap = true}
    if px >= 16 {outside = true}
   }
   for channel in 0..<3 {
    delta := int(mixed.data[mi+channel])-int(base.data[bi+channel])
    if delta < -2 || delta > 2 {fmt.eprintln("label coverage mismatch", scale, x, y, channel); os.exit(1)}
   }
  }}
  paint.release(&mixed)
  paint.release(&base)
  if !overlap || !outside {fmt.eprintln("label coverage witnesses missing", scale); os.exit(1)}
 }
}

// Exercise admission through the same capture path used by applications.
capacity_retry_check :: proc(w: ^ui.Window) {
 p: paint.Painter
 if paint.init(&p, {max_quads = 2}) != .None {os.exit(1)}
 defer paint.destroy(&p)
 for count in 2..=3 {
  if ui.begin_frame(w, {0, 0, 16, 16}) != .None {os.exit(1)}
  if fold_add_rect(w, {0, 0, 16, 16}, {1, 0, 0, 1}) != .None {os.exit(1)}
  for _ in 1..<count {
   if ui.add_triangle(w, {0, 0}, {16, 0}, {0, 16}, {0, 1, 0, 1}) != .None {os.exit(1)}
  }
  if _, e := ui.commit_frame(w); e != .None {os.exit(1)}
  pixels, e := paint.capture(&p, {scene = w, generation = u64(count), width = 16, height = 16, scale = 1})
  if count == 2 {
   if e != .None || len(pixels.data) == 0 || pixels.data[4*pixels.stride+4*4+1] < 240 {os.exit(1)}
   paint.release(&pixels)
  } else if e != .Capacity || len(pixels.data) != 0 || pixels.width != 0 || pixels.height != 0 || pixels.stride != 0 {os.exit(1)}
 }
 // A rejected frame must not poison the painter or consume its generation.
 if ui.begin_frame(w, {0, 0, 16, 16}) != .None {os.exit(1)}
 if fold_add_rect(w, {0, 0, 16, 16}, {1, 0, 0, 1}) != .None {os.exit(1)}
 if ui.add_triangle(w, {0, 0}, {16, 0}, {0, 16}, {0, 1, 0, 1}) != .None {os.exit(1)}
 if _, e := ui.commit_frame(w); e != .None {os.exit(1)}
 retry, e := paint.capture(&p, {scene = w, generation = 3, width = 16, height = 16, scale = 1})
 if e != .None || len(retry.data) == 0 || retry.data[4*retry.stride+4*4+1] < 240 {fmt.eprintln("capacity retry", e); os.exit(1)}
 paint.release(&retry)
}

projection_retry_check :: proc(w: ^ui.Window, p: ^paint.Painter) {
 cases := [3][3]ui.Point{
  {{-1152921504606846976, -1152921504606846976}, {0, 16}, {16, 0}},
  {{-170141183460469231731687303715884105728.0, -170141183460469231731687303715884105728.0}, {170141183460469231731687303715884105728.0, -170141183460469231731687303715884105728.0}, {0, 170141183460469231731687303715884105728.0}},
  {{0, 0}, {0.000000059604644775390625, 0}, {0, 16}},
 }
 orders := [6][3]int{{0,1,2}, {0,2,1}, {1,0,2}, {1,2,0}, {2,0,1}, {2,1,0}}
 generation: u64 = 200
 for vertices, ci in cases {
  size: f32 = 16
  scale: f64 = 1
  if ci == 1 {size = 1; scale = 16}
  for order in orders {
   if ui.begin_frame(w, {0, 0, size, size}) != .None {os.exit(1)}
   if ui.add_triangle(w, vertices[order[0]], vertices[order[1]], vertices[order[2]], {1, 0, 0, 1}) != .None {os.exit(1)}
   if _, e := ui.commit_frame(w); e != .None {os.exit(1)}
   pixels, e := paint.capture(p, {scene = w, generation = generation, width = f64(size), height = f64(size), scale = scale})
   if e != .Bad_Input || len(pixels.data) != 0 || pixels.width != 0 || pixels.height != 0 || pixels.stride != 0 {fmt.eprintln("invalid projection", ci, e); os.exit(1)}
   if ui.begin_frame(w, {0, 0, size, size}) != .None {os.exit(1)}
   if ui.add_triangle(w, {0, 0}, {size, 0}, {0, size}, {1, 0, 0, 1}) != .None {os.exit(1)}
   if _, ce := ui.commit_frame(w); ce != .None {os.exit(1)}
   retry, re := paint.capture(p, {scene = w, generation = generation, width = f64(size), height = f64(size), scale = scale})
   if re != .None || len(retry.data) == 0 || retry.data[2] < 240 {fmt.eprintln("projection retry", ci, re); os.exit(1)}
   paint.release(&retry)
   generation += 1
  }
 }
}

main :: proc() {
 w: ui.Window
 ui.window_init(&w)
 defer ui.window_close(&w)
 if ui.begin_frame(&w, {0, 0, 32, 32}) != .None {os.exit(1)}
 if ui.add_triangle(&w, {2, 2}, {30, 2}, {2, 30}, {1, 0, 0, 1}) != .None {os.exit(1)}
 if _, err := ui.commit_frame(&w); err != .None {os.exit(1)}
 p: paint.Painter
 if paint.init(&p, {max_quads = 16, max_labels = 1}) != .None {os.exit(1)}
 defer paint.destroy(&p)
 scales := [2]f64{1, 2}
 for scale in scales {
  pixels, err := paint.capture(&p, {scene = &w, generation = u64(scale), width = 32, height = 32, scale = scale, clear = {0, 0, 0, 1}})
  if err != .None {os.exit(1)}
  inside := int(4 * scale) * pixels.stride + int(4 * scale) * 4
  outside := int(28 * scale) * pixels.stride + int(28 * scale) * 4
  ok := pixels.width == int(32 * scale) && pixels.height == int(32 * scale) && pixels.data[inside + 2] > 240 && pixels.data[outside + 2] < 10
  paint.release(&pixels)
  if !ok {fmt.eprintln("triangle pixel mismatch"); os.exit(1)}
 }
 fmt.eprintln("triangle consumer: capacity")
 capacity_retry_check(&w)
 retry_p: paint.Painter
 if paint.init(&retry_p, {max_quads = 2}) != .None {os.exit(1)}
 fmt.eprintln("triangle consumer: projection")
 projection_retry_check(&w, &retry_p)
 paint.destroy(&retry_p)
 fmt.eprintln("triangle consumer: folded")
 folded_check(&w, &p)
 fmt.eprintln("triangle consumer: labels")
 label_order_check(&w, &p)
 fmt.eprintln("triangle consumer: shared edge")
 // Two translucent halves share a diagonal. Samples on that diagonal must
 // receive exactly one blend, including when the second winding is reversed.
 if ui.begin_frame(&w, {0, 0, 32, 32}) != .None {os.exit(1)}
 if ui.push_clip(&w, {4, 4, 20, 20}) != .None {os.exit(1)}
 if ui.add_triangle(&w, {2, 2}, {30, 2}, {2, 30}, {1, 0, 0, 0.5}) != .None {os.exit(1)}
 if ui.add_triangle(&w, {30, 30}, {30, 2}, {2, 30}, {1, 0, 0, 0.5}) != .None {os.exit(1)}
 if ui.pop_clip(&w) != .None {os.exit(1)}
 if _, err := ui.commit_frame(&w); err != .None {os.exit(1)}
 for scale in scales {
  pixels, err := paint.capture(&p, {scene = &w, generation = u64(scale) + 110, width = 32, height = 32, scale = scale, clear = {0, 0, 0, 1}})
  if err != .None {os.exit(1)}
  // Physical pixel centres on x+y=32 are exactly on the shared edge.
  x := int(16 * scale)
  y := int(16 * scale) - 1
  edge := pixels.data[y * pixels.stride + x * 4 + 2]
  clipped := pixels.data[int(2 * scale) * pixels.stride + int(2 * scale) * 4 + 2]
  ok := edge >= 120 && edge <= 135 && clipped < 10
  paint.release(&pixels)
  if !ok {fmt.eprintln("shared edge or clip pixel mismatch"); os.exit(1)}
 }
 fmt.eprintln("triangle consumer: blending")
 // Overlapping translucent fills must blend in submission order.
 if ui.begin_frame(&w, {0, 0, 32, 32}) != .None {os.exit(1)}
 if ui.add_triangle(&w, {2, 2}, {30, 2}, {2, 30}, {1, 0, 0, 0.5}) != .None {os.exit(1)}
 if ui.add_triangle(&w, {2, 30}, {30, 2}, {2, 2}, {0, 0, 1, 0.5}) != .None {os.exit(1)}
 if _, err := ui.commit_frame(&w); err != .None {os.exit(1)}
 for scale in scales {
  pixels, err := paint.capture(&p, {scene = &w, generation = u64(scale) + 120, width = 32, height = 32, scale = scale, clear = {0, 0, 0, 1}})
  if err != .None {os.exit(1)}
  sample := int(4 * scale) * pixels.stride + int(4 * scale) * 4
  blue, red := pixels.data[sample], pixels.data[sample + 2]
  ok := blue >= 120 && blue <= 135 && red >= 60 && red <= 68
  paint.release(&pixels)
  if !ok {fmt.eprintln("triangle blend order mismatch"); os.exit(1)}
 }
}
