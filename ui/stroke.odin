package ui

import "core:math"

// A noninteractive segment in logical points. Sample on the dominant axis
// at the supplied backing scale. Adjacent collinear segments own disjoint
// half-open samples even if their shared endpoint lies between pixels.
add_segment :: proc(w: ^Window, from, to: Point, width, scale: f32, color: Color) -> Frame_Error {
	if e := builder_ready(w); e != .None {return e}
	if !point_finite(from) || !point_finite(to) || !(width > 0 && width <= 16384 && scale > 0 && scale <= 16) {
		return invalidate(w,.Invalid_Rect)
	}
	s := staging(w)
	c := s.clips[len(s.clips)-1]
	if c.empty || from == to {return .None}
	a,b := [2]f64{f64(from.x),f64(from.y)},[2]f64{f64(to.x),f64(to.y)}
	lo,hi := f64(c.b.x0),f64(c.b.x1)
	vertical := abs(b.y-a.y) > abs(b.x-a.x)
	if vertical {
		a,b = a.yx,b.yx
		lo,hi = f64(c.b.y0),f64(c.b.y1)
	}
	if a.x > b.x {a,b = b,a}
	sc := f64(scale)
	start := math.ceil(max(lo,a.x)*sc-0.5)
	end := math.ceil(min(hi,b.x)*sc-0.5)
	if start >= end {return .None}
	if end-start > 65536 {return invalidate(w,.Invalid_Rect)}
	m := (b.y-a.y)/(b.x-a.x)
	half := f64(width)*sc*math.sqrt(1+m*m)*0.5
	for i in 0..<int(end-start) {
		x := start+f64(i)
		y := a.y*sc+(x+0.5-a.x*sc)*m
		l,r := y-half,y+half
		first,last := math.floor(l),math.ceil(r)-1
		for j in 0..<3 {
			base,n,alpha := first,1.0,min(r,first+1)-l
			if j == 1 {base,n,alpha = first+1,last-first-1,1}
			if j == 2 {
				if last == first {continue}
				base,alpha = last,r-last
			}
			if n <= 0 || alpha <= 0 {continue}
			tint := color
			tint.a *= f32(alpha)
			rect := Rect{f32(x/sc),f32(base/sc),f32(1/sc),f32(n/sc)}
			if vertical {rect = {rect.top,rect.left,rect.height,rect.width}}
			if e := add_decoration(w,rect,.Ordinary,tint); e != .None {return e}
		}
	}
	return .None
}
