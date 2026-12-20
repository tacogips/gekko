package gekko_paths

@(private)
Grid_Candidate :: struct { num, den: u128, n, d: i64, clamp: int }

@(private)
grid_decode :: proc(x: f64) -> (i64, bool) {
 if x < -16384 || x > 16384 || x != x {return 0, false}
 scaled := x * 16
 v := i64(scaled)
 return v, f64(v) == scaled
}

@(private)
grid_scan :: proc(vertices: []Point, query: Point) -> (best: Grid_Candidate, index: int, ok: bool) {
 if len(vertices) < 2 {return {}, 0, false}
 q, a: [2]i64
 for axis in 0..<2 {
  v, good := grid_decode(query[axis]); if !good {return {}, 0, false}; q[axis] = v
  first, valid := grid_decode(vertices[0][axis]); if !valid {return {}, 0, false}; a[axis] = first
 }
 for i in 1..<len(vertices) {
  b: [2]i64
  for axis in 0..<2 {v, good := grid_decode(vertices[i][axis]); if !good {return {}, 0, false}; b[axis] = v}
  ex, ey := b[0]-a[0], b[1]-a[1]
  wx, wy := q[0]-a[0], q[1]-a[1]
  d := ex*ex+ey*ey
  n := wx*ex+wy*ey
  c: Grid_Candidate
  c.den = 1
  if d == 0 || n <= 0 {c.num = u128(wx*wx+wy*wy)} else if n >= d {
   x, y := q[0]-b[0], q[1]-b[1]
   c.num = u128(x*x+y*y); c.clamp = 2
  } else {
   cross := ex*wy-ey*wx
   if cross < 0 {cross = -cross}
   c.num = u128(cross)*u128(cross); c.den = u128(d); c.n = n; c.d = d; c.clamp = 1
  }
  if i == 1 || c.num*best.den < best.num*c.den {best = c; index = i-1}
  a = b
 }
 return best, index, true
}

@(private)
grid_bits :: proc(x: u128) -> int {n := 0; value := x; for value != 0 {n += 1; value >>= 1}; return n}
@(private)
grid_round :: proc(p, d: u128, scale: int, negative: bool = false) -> f64 {
 if p == 0 {return 0}
 g := grid_bits(p)-grid_bits(d)
 if g >= 0 {if p < d << u128(g) {g -= 1}} else {if p << u128(-g) < d {g -= 1}}
 shift := 52-g
 u, v := p, d
 if shift >= 0 {u <<= u128(shift)} else {v <<= u128(-shift)}
 q := u/v
 r := u-q*v
 if r*2 > v || (r*2 == v && q & 1 != 0) {q += 1}
 if q == u128(1)<<53 {q >>= 1; g += 1}
 bits := (u64(g+scale+1023)<<52) | (u64(q) & 0x000f_ffff_ffff_ffff)
 if negative {bits |= u64(1)<<63}
 return transmute(f64)bits
}

// nearest_on_polyline finds the closest point on an open polyline. Equal exact
// distances select the earliest segment. Invalid inputs or a squared distance
// that rounds to infinity return false. The input is borrowed read-only for
// this call; no allocation is performed. Ordinary rounding, including underflow
// to zero, is accepted. Stroke radius comparisons use the exact distance. Inputs must contain at least two finite
// vertices and a finite query. Failure returns a zero result. The result is a copy.
// The input is borrowed read-only for this call; no allocation is performed.
nearest_on_polyline :: proc(vertices: []Point, query: Point) -> (Polyline_Nearest, bool) {
 result, ok, _ := picking_nearest_dispatch(vertices, query)
 return result, ok
}

@(private)
picking_nearest_dispatch :: proc(vertices: []Point, query: Point) -> (Polyline_Nearest, bool, bool) {
 best, index, ok := grid_scan(vertices, query)
 if !ok {result, valid := picking_wide_nearest(vertices, query); return result, valid, false}
 result: Polyline_Nearest
 result.segment = index
 result.distance_sq = grid_round(best.num, best.den, -8)
 if best.clamp == 0 {result.point = vertices[index]; return result, true, true}
 if best.clamp == 2 {result.point = vertices[index+1]; result.t = 1; return result, true, true}
 result.t = grid_round(u128(best.n), best.den, 0)
 for axis in 0..<2 {
  a, _ := grid_decode(vertices[index][axis]); b, _ := grid_decode(vertices[index+1][axis])
  value := (best.d-best.n)*a+best.n*b
  negative := value < 0
  if negative {value = -value}
  result.point[axis] = grid_round(u128(value), best.den, -4, negative)
 }
 return result, true, true
}

// hit_polyline_stroke tests the closed radius around an open polyline in
// logical screen points. The tolerance must be finite and nonnegative. Fewer
// than two vertices, nonfinite coordinates, or a winning squared distance
// that rounds to infinity return false. The input is borrowed read-only for
// this call; no allocation is performed.
hit_polyline_stroke :: proc(vertices: []Point, query: Point, tolerance: f64) -> bool {
 hit, _ := picking_hit_dispatch(vertices, query, tolerance)
 return hit
}

@(private)
picking_hit_dispatch :: proc(vertices: []Point, query: Point, tolerance: f64) -> (bool, bool) {
 radius, valid := grid_decode(tolerance)
 if !valid || tolerance < 0 {return picking_wide_hit(vertices, query, tolerance), false}
 best, _, ok := grid_scan(vertices, query)
 if !ok {return picking_wide_hit(vertices, query, tolerance), false}
 return best.num <= u128(radius)*u128(radius)*best.den, true
}
