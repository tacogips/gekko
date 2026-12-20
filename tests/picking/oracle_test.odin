package picking_test

import "core:testing"
import paths "../../paths"

// Enumerate rational interpolation points independently of the projection formula.
@(test)
interpolation_oracle :: proc(t: ^testing.T) {
 for a in 0..<25 {
  for b in 0..<25 {
   for c in 0..<25 {
    vertices := [3]paths.Point{{f64(a%5-2), f64(a/5-2)}, {f64(b%5-2), f64(b/5-2)}, {f64(c%5-2), f64(c/5-2)}}
    for q in 0..<25 {
     query := paths.Point{f64(q%5-2), f64(q/5-2)}
     best_n, best_d, best_k, best_segment := i64(-1), i64(1), i64(0), 0
     for segment in 0..<2 {
      ax, ay := i64(vertices[segment].x), i64(vertices[segment].y)
      bx, by := i64(vertices[segment+1].x), i64(vertices[segment+1].y)
      dx, dy := bx-ax, by-ay
      d := max(i64(1), dx*dx+dy*dy)
      for k in i64(0)..=d {
       rx := (d-k)*ax+k*bx-d*i64(query.x)
       ry := (d-k)*ay+k*by-d*i64(query.y)
       n, den := rx*rx+ry*ry, d*d
       if best_n < 0 || n*best_d < best_n*den {
        best_n, best_d, best_k, best_segment = n, den, k, segment
       }
      }
     }
     v0, v1 := vertices[best_segment], vertices[best_segment+1]
     dx, dy := i64(v1.x-v0.x), i64(v1.y-v0.y)
     d := max(i64(1), dx*dx+dy*dy)
     parameter := f64(best_k)/f64(d)
     result, ok := paths.nearest_on_polyline(vertices[:], query)
     valid := ok && result.segment == best_segment && abs(result.t-parameter) < 1e-14 && abs(result.point.x-(v0.x+parameter*(v1.x-v0.x))) < 1e-14 && abs(result.point.y-(v0.y+parameter*(v1.y-v0.y))) < 1e-14 && abs(result.distance_sq-f64(best_n)/f64(best_d)) < 1e-14
     if !valid {
      testing.expectf(t, false, "oracle mismatch a=%d b=%d c=%d q=%d", a,b,c,q)
      return
     }
     radii := [4]f64{0, 0.5, 1, 2}
     for radius in radii {
      expected := f64(best_n) <= radius*radius*f64(best_d)
      if paths.hit_polyline_stroke(vertices[:], query, radius) != expected {
       testing.expectf(t, false, "hit mismatch a=%d b=%d c=%d q=%d radius=%v", a,b,c,q,radius)
       return
      }
     }
    }
   }
  }
 }
}
