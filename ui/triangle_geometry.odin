package ui

// Exact orientation of finite f32 vertices. Products of two f32 values are
// exact in f64. Grow a nonoverlapping expansion with error-free TwoSum so
// cancellation cannot change the sign, even across disparate magnitudes.
triangle_orientation :: proc "contextless" (a, b, c: Point) -> int {
	terms := [6]f64{
		f64(a.x)*f64(b.y), f64(b.x)*f64(c.y), f64(c.x)*f64(a.y),
		-f64(a.y)*f64(b.x), -f64(b.y)*f64(c.x), -f64(c.y)*f64(a.x),
	}
	expansion: [6]f64
	count := 0
	for term in terms {
		q := term
		next: [6]f64
		n := 0
		for i in 0 ..< count {
			x := q + expansion[i]
			bv := x - q
			err := (q - (x - bv)) + (expansion[i] - bv)
			if err != 0 {
				next[n] = err
				n += 1
			}
			q = x
		}
		next[n] = q
		n += 1
		expansion = next
		count = n
	}
	for i := count - 1; i >= 0; i -= 1 {
		if expansion[i] > 0 {return 1}
		if expansion[i] < 0 {return -1}
	}
	return 0
}
