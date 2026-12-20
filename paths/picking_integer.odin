package gekko_paths

// Fixed storage for exact binary64 values expressed in units of 2^-1074.
// The remaining picking arithmetic is deliberately kept private to this package.
@(private = "file")
Picking_Integer :: struct {
 limbs: [400]u32,
 lo, hi: int, // active half-open limb range; zero has lo == hi
 negative: bool,
}

@(private = "file")
picking_decode :: proc(value: f64) -> (out: Picking_Integer, ok: bool) {
 bits := transmute(u64)value
 exponent := int((bits >> 52) & 0x7ff)
 if exponent == 0x7ff {return {}, false}
 significand := bits & 0x000f_ffff_ffff_ffff
 shift := 0
 if exponent != 0 {
  significand |= u64(1) << 52
  shift = exponent - 1
 }
 if significand == 0 {return {}, true}
 out.negative = bits >> 63 != 0
 // Insert individual bits to avoid overflowing the source word on shifts.
 for bit in 0..<53 {
  if significand & (u64(1) << u64(bit)) != 0 {
   pos := shift + bit
   out.limbs[pos / 32] |= u32(1) << u32(pos % 32)
  }
 }
 out.lo = shift / 32
 for out.limbs[out.lo] == 0 {out.lo += 1}
 out.hi = (shift + 52) / 32 + 1
 for out.limbs[out.hi - 1] == 0 {out.hi -= 1}
 return out, true
}

// Magnitude operations use active bounds; all unused limbs remain zero.
@(private = "file")
picking_compare_magnitude :: proc(a, b: ^Picking_Integer) -> int {
 if a.hi != b.hi {if a.hi < b.hi {return -1}; return 1}
 for i := a.hi - 1; i >= 0; i -= 1 {
  if a.limbs[i] != b.limbs[i] {if a.limbs[i] < b.limbs[i] {return -1}; return 1}
 }
 return 0
}

@(private = "file")
picking_trim :: proc(a: ^Picking_Integer) {
 for a.hi > 0 && a.limbs[a.hi-1] == 0 {a.hi -= 1}
 if a.hi == 0 {a.lo = 0; a.negative = false; return}
 a.lo = 0
 for a.limbs[a.lo] == 0 {a.lo += 1}
}

// Returns false only if the fixed workspace capacity is exceeded.
@(private = "file")
picking_add :: proc(a, b: ^Picking_Integer) -> (out: Picking_Integer, ok: bool) {
 if a.negative == b.negative {
  carry: u64
  end := max(a.hi, b.hi)
  for i in 0..<end {
   sum := u64(a.limbs[i]) + u64(b.limbs[i]) + carry
   out.limbs[i] = u32(sum & 0xffff_ffff)
   carry = sum >> 32
  }
  out.hi = end
  if carry != 0 {
   if end == len(out.limbs) {return {}, false}
   out.limbs[end] = u32(carry)
   out.hi += 1
  }
  out.negative = a.negative
 } else {
  high, low := a, b
  if picking_compare_magnitude(a, b) < 0 {high, low = b, a}
  borrow: u64
  for i in 0..<high.hi {
   x := u64(high.limbs[i])
   y := u64(low.limbs[i]) + borrow
   if x < y {out.limbs[i] = u32((u64(1)<<32) + x - y); borrow = 1} else {out.limbs[i] = u32(x-y); borrow = 0}
  }
  out.hi = high.hi
  out.negative = high.negative
 }
 picking_trim(&out)
 return out, true
}

@(private = "file")
picking_multiply :: proc(a, b: ^Picking_Integer) -> (out: Picking_Integer, ok: bool) {
 if a.hi == 0 || b.hi == 0 {return {}, true}
 if a.hi + b.hi > len(out.limbs) {return {}, false}
 for i in a.lo..<a.hi {
  carry: u64
  for j in b.lo..<b.hi {
   k := i+j
   value := u64(a.limbs[i])*u64(b.limbs[j]) + u64(out.limbs[k]) + carry
   out.limbs[k] = u32(value & 0xffff_ffff)
   carry = value >> 32
  }
  out.limbs[i+b.hi] = u32(carry)
 }
 out.hi = a.hi+b.hi
 out.negative = a.negative != b.negative
 picking_trim(&out)
 return out, true
}

// Exact signed subtraction and dot product used by the candidate scan.
@(private = "file")
picking_subtract :: proc(a, b: ^Picking_Integer) -> (Picking_Integer, bool) {
 neg := b^
 if neg.hi != 0 {neg.negative = !neg.negative}
 return picking_add(a, &neg)
}

@(private = "file")
picking_dot :: proc(ax, ay, bx, by: ^Picking_Integer) -> (Picking_Integer, bool) {
 x, x_ok := picking_multiply(ax, bx)
 y, y_ok := picking_multiply(ay, by)
 if !x_ok || !y_ok {return {}, false}
 return picking_add(&x, &y)
}

// Positive denominators permit comparison without rounding either score.
@(private = "file")
picking_score_less :: proc(an, ad, bn, bd: ^Picking_Integer) -> (bool, bool) {
 left, left_ok := picking_multiply(an, bd)
 right, right_ok := picking_multiply(bn, ad)
 if !left_ok || !right_ok {return false, false}
 return picking_compare_magnitude(&left, &right) < 0, true
}

// An exact score is numerator/denominator in squared 2^-1074 units.
@(private = "file")
Picking_Candidate :: struct {
 numerator, denominator, projection: Picking_Integer,
 clamp: int, // 0 = first endpoint, 1 = interior, 2 = second endpoint
}

// Construct a candidate without floating point subtraction or rounding.
@(private = "file")
picking_candidate :: proc(a, b, q: ^[2]Picking_Integer) -> (out: Picking_Candidate, ok: bool) {
 ex, ex_ok := picking_subtract(&b[0], &a[0])
 ey, ey_ok := picking_subtract(&b[1], &a[1])
 wx, wx_ok := picking_subtract(&q[0], &a[0])
 wy, wy_ok := picking_subtract(&q[1], &a[1])
 if !ex_ok || !ey_ok || !wx_ok || !wy_ok {return {}, false}
 d, d_ok := picking_dot(&ex, &ey, &ex, &ey)
 n, n_ok := picking_dot(&wx, &wy, &ex, &ey)
 if !d_ok || !n_ok {return {}, false}
 out.denominator.limbs[0] = 1
 out.denominator.hi = 1
 if d.hi == 0 || n.negative || n.hi == 0 {
  out.numerator, ok = picking_dot(&wx, &wy, &wx, &wy)
  return out, ok
 }
 if picking_compare_magnitude(&n, &d) >= 0 {
  bx, bx_ok := picking_subtract(&q[0], &b[0])
  by, by_ok := picking_subtract(&q[1], &b[1])
  if !bx_ok || !by_ok {return {}, false}
  out.clamp = 2
  out.numerator, ok = picking_dot(&bx, &by, &bx, &by)
  return out, ok
 }
 p, p_ok := picking_multiply(&ex, &wy)
 r, r_ok := picking_multiply(&ey, &wx)
 if !p_ok || !r_ok {return {}, false}
 cross, cross_ok := picking_subtract(&p, &r)
 if !cross_ok {return {}, false}
 out.numerator, ok = picking_multiply(&cross, &cross)
 out.denominator = d
 out.projection = n
 out.clamp = 1
 return out, ok
}

// Scan every vertex, including those after a zero-distance winner. Equal
// exact scores retain the earlier segment in the input slice.
@(private = "file")
picking_scan :: proc(vertices: []Point, query: Point) -> (best: Picking_Candidate, index: int, ok: bool) {
 if len(vertices) < 2 {return {}, 0, false}
 q: [2]Picking_Integer
 previous: [2]Picking_Integer
 for axis in 0..<2 {
  value, valid := picking_decode(query[axis])
  if !valid {return {}, 0, false}
  q[axis] = value
  first, first_valid := picking_decode(vertices[0][axis])
  if !first_valid {return {}, 0, false}
  previous[axis] = first
 }
 for i in 1..<len(vertices) {
  current: [2]Picking_Integer
  for axis in 0..<2 {
   value, valid := picking_decode(vertices[i][axis])
   if !valid {return {}, 0, false}
   current[axis] = value
  }
  candidate, valid := picking_candidate(&previous, &current, &q)
  if !valid {return {}, 0, false}
  if i == 1 {
   best = candidate
  } else {
   less, compared := picking_score_less(&candidate.numerator, &candidate.denominator, &best.numerator, &best.denominator)
   if !compared {return {}, 0, false}
   if less {best = candidate; index = i - 1}
  }
  previous = current
 }
 return best, index, true
}

// Shift an exact magnitude left without allocating. Overflow is reported rather
// than silently truncating the high limbs. Sign is preserved.
@(private = "file")
picking_shift_left :: proc(a: ^Picking_Integer, bits: int) -> (out: Picking_Integer, ok: bool) {
 if bits < 0 {return {}, false}
 if a.hi == 0 {return {}, true}
 words := bits / 32
 remainder := bits % 32
 if words >= len(out.limbs) || a.hi + words > len(out.limbs) {return {}, false}
 for i in a.lo..<a.hi {
  k := i + words
  out.limbs[k] |= a.limbs[i] << u32(remainder)
  if remainder != 0 {
   high := a.limbs[i] >> u32(32 - remainder)
   if high != 0 {
    if k + 1 >= len(out.limbs) {return {}, false}
    out.limbs[k + 1] |= high
   }
  }
 }
 out.hi = min(len(out.limbs), a.hi + words + 1)
 out.negative = a.negative
 picking_trim(&out)
 return out, true
}

// Number of significant bits in a nonnegative magnitude, or zero for zero.
@(private = "file")
picking_bit_length :: proc(a: ^Picking_Integer) -> int {
 if a.hi == 0 {return 0}
 word := a.limbs[a.hi - 1]
 bits := (a.hi - 1) * 32
 for word != 0 {
  bits += 1
  word >>= 1
 }
 return bits
}

// Round a signed exact rational multiplied by 2^scale to binary64.
@(private = "file")
picking_round :: proc(numerator, denominator: ^Picking_Integer, scale: int) -> (f64, bool) {
 if denominator.hi == 0 || denominator.negative {return 0, false}
 if numerator.hi == 0 {return 0, true}
 exponent := picking_bit_length(numerator) - picking_bit_length(denominator)
 if exponent >= 0 {
  aligned, ok := picking_shift_left(denominator, exponent)
  if !ok {return 0, false}
  if picking_compare_magnitude(numerator, &aligned) < 0 {exponent -= 1}
 } else {
  aligned, ok := picking_shift_left(numerator, -exponent)
  if !ok {return 0, false}
  if picking_compare_magnitude(&aligned, denominator) < 0 {exponent -= 1}
 }
 exponent += scale
 if exponent > 1023 {return 0, false}
 quantum := max(exponent - 52, -1074)
 shift := scale - quantum
 dividend := numerator^
 dividend.negative = false
 divisor := denominator^
 if shift >= 0 {
  shifted, ok := picking_shift_left(&dividend, shift)
  if !ok {return 0, false}
  dividend = shifted
 } else {
  shifted, ok := picking_shift_left(&divisor, -shift)
  if !ok {return 0, false}
  divisor = shifted
 }
 quotient: u64
 for bit := 52; bit >= 0; bit -= 1 {
  shifted, ok := picking_shift_left(&divisor, bit)
  if !ok {return 0, false}
  if picking_compare_magnitude(&dividend, &shifted) >= 0 {
   remainder, valid := picking_subtract(&dividend, &shifted)
   if !valid {return 0, false}
   dividend = remainder
   quotient |= u64(1) << u64(bit)
  }
 }
 twice, ok := picking_shift_left(&dividend, 1)
 if !ok {return 0, false}
 cmp := picking_compare_magnitude(&twice, &divisor)
 if cmp > 0 || (cmp == 0 && quotient & 1 != 0) {quotient += 1}
 sign := u64(0)
 if numerator.negative {sign = u64(1) << 63}
 if quotient == 0 {return transmute(f64)sign, true}
 if quotient == u64(1)<<53 {quotient >>= 1; quantum += 1}
 if quantum == -1074 && quotient < u64(1)<<52 {return transmute(f64)(sign | quotient), true}
 encoded_exponent := quantum + 52 + 1023
 if encoded_exponent >= 2047 {return 0, false}
 bits := sign | (u64(encoded_exponent) << 52) | (quotient & 0x000f_ffff_ffff_ffff)
 return transmute(f64)bits, true
}

// Polyline_Nearest describes the nearest point in logical screen coordinates.
// segment is the zero-based index of the first endpoint; t is the parameter
// from 0 to 1. A duplicate-vertex segment uses t=0. distance_sq is in
// points squared. Computed numeric fields are rounded independently to binary64, ties to even.
Polyline_Nearest :: struct {
 point: Point,
 segment: int,
 t: f64,
 distance_sq: f64,
}

// nearest_on_polyline finds the closest point on an open polyline. Equal exact
// distances select the earliest segment. Invalid inputs or a squared distance
// that rounds to infinity return false. The input is borrowed read-only for
// this call; no allocation is performed. Ordinary rounding, including underflow
// to zero, is accepted. Stroke radius comparisons use the exact distance. Inputs must contain at least two finite
// vertices and a finite query. Failure returns a zero result. The result is a copy.
// The input is borrowed read-only for this call; no allocation is performed.
nearest_on_polyline :: proc(vertices: []Point, query: Point) -> (Polyline_Nearest, bool) {
 best, index, valid := picking_scan(vertices, query)
 if !valid {return {}, false}
 result: Polyline_Nearest
 result.segment = index
 result.distance_sq, valid = picking_round(&best.numerator, &best.denominator, -2148)
 if !valid {return {}, false}
 if best.clamp == 0 {result.point = vertices[index]; return result, true}
 if best.clamp == 2 {result.point = vertices[index+1]; result.t = 1; return result, true}
 result.t, valid = picking_round(&best.projection, &best.denominator, 0)
 if !valid {return {}, false}
 weight, weight_ok := picking_subtract(&best.denominator, &best.projection)
 if !weight_ok {return {}, false}
 for axis in 0..<2 {
  a, a_ok := picking_decode(vertices[index][axis])
  b, b_ok := picking_decode(vertices[index+1][axis])
  left, left_ok := picking_multiply(&weight, &a)
  right, right_ok := picking_multiply(&best.projection, &b)
  sum, sum_ok := picking_add(&left, &right)
  if !a_ok || !b_ok || !left_ok || !right_ok || !sum_ok {return {}, false}
  result.point[axis], valid = picking_round(&sum, &best.denominator, -1074)
  if !valid {return {}, false}
 }
 return result, true
}

// hit_polyline_stroke tests the closed radius around an open polyline in
// logical screen points. The tolerance must be finite and nonnegative. Fewer
// than two vertices, nonfinite coordinates, or a winning squared distance
// that rounds to infinity return false. The input is borrowed read-only for
// this call; no allocation is performed.
hit_polyline_stroke :: proc(vertices: []Point, query: Point, tolerance: f64) -> bool {
 radius, valid := picking_decode(tolerance)
 if !valid || radius.negative {return false}
 best, _, scan_ok := picking_scan(vertices, query)
 if !scan_ok {return false}
 _, score_ok := picking_round(&best.numerator, &best.denominator, -2148)
 if !score_ok {return false}
 square, square_ok := picking_multiply(&radius, &radius)
 limit, limit_ok := picking_multiply(&square, &best.denominator)
 if !square_ok || !limit_ok {return false}
 return picking_compare_magnitude(&best.numerator, &limit) <= 0
}
