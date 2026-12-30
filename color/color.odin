package gekko_color

import "core:math"

// Hsla stores hue in turns and straight alpha.
Hsla :: struct {
	h, s, l, a: f32,
}

// hsla_to_rgba converts to straight RGBA in [0, 1] once at the drawing boundary.
hsla_to_rgba :: proc "contextless" (c: Hsla) -> [4]f32 {
	h := c.h
	if abs(h) <= math.F32_MAX {
		h -= f32(math.floor(f64(h)))
	} else {
		h = 0
	}
	h6 := h * 6.0
	s := unit(c.s)
	l := unit(c.l)
	chroma := (1.0 - abs(2.0 * l - 1.0)) * s
	x := chroma * (1.0 - abs(math.mod(h6, f32(2.0)) - 1.0))
	m := l - chroma * 0.5
	r, g, b: f32
	switch int(h6) {
	case 0:
		r, g, b = chroma, x, 0
	case 1:
		r, g, b = x, chroma, 0
	case 2:
		r, g, b = 0, chroma, x
	case 3:
		r, g, b = 0, x, chroma
	case 4:
		r, g, b = x, 0, chroma
	case:
		r, g, b = chroma, 0, x
	}
	return [4]f32{unit(r + m), unit(g + m), unit(b + m), unit(c.a)}
}

// unit clamps to [0, 1] and maps NaN to 0 so the result is always a valid color.
@(private)
unit :: proc "contextless" (x: f32) -> f32 {
	if !(x >= 0) {
		return 0
	}
	if x > 1 {
		return 1
	}
	return x
}
