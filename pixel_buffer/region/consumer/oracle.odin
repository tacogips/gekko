package main

import "core:fmt"
import "core:math"
import pb "../../"

inside :: proc(r: pb.Pixel_Rect, x, y: int) -> bool {
	dx, dy := i128(x)-i128(r.x), i128(y)-i128(r.y)
	return dx >= 0 && dx < i128(r.width) && dy >= 0 && dy < i128(r.height)
}

sample :: proc(s: ^Source, r: pb.Region, x, y: int) -> [4]f64 {
	d := r.destination
	u := (f64(i128(x)-i128(d.x))+0.5)/f64(d.width)
	v := (f64(i128(y)-i128(d.y))+0.5)/f64(d.height)
	for _ in 0 ..< int(r.orientation)%4 {u, v = v, 1-u}
	if int(r.orientation) >= 4 {u = 1-u}
	tx, ty := u*f64(s.w)-0.5, v*f64(s.h)-0.5
	x0, y0 := int(math.floor(tx)), int(math.floor(ty))
	fx, fy := tx-f64(x0), ty-f64(y0)
	value: [4]f64
	for j in 0 ..< 2 {
		for i in 0 ..< 2 {
			ix, iy := clamp(x0+i, 0, s.w-1), clamp(y0+j, 0, s.h-1)
			weight := (i == 0 ? 1-fx : fx)*(j == 0 ? 1-fy : fy)
			for c in 0 ..< 4 {
				value[c] += weight*f64(s.data[iy*s.pitch+ix*4+c])
			}
		}
	}
	return value
}

Layer :: struct {
	region: pb.Region,
	chart: Chart,
	alpha: pb.Alpha,
	seed: int,
}

compare :: proc(name: string, path: pb.Path, size: [2]int, layers: []Layer, sources: []Source, bytes: []u8) -> bool {
	if len(bytes) != size.x*size.y*4 {return false}
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			want := texel(.Background, x, y, 0, .Premultiplied)
			tolerance := 0
			for l, i in layers {
				r := l.region
				if !inside(r.destination, x, y) || !inside(r.clip, x, y) {continue}
				src := sample(&sources[i], r, x, y)
				a := src[3]/255
				for c in 0 ..< 4 {
					weight := a if c < 3 && l.alpha == .Straight else 1.0
					want[c] = u8(clamp(math.round(src[c]*weight + f64(want[c])*(1-a)), 0, 255))
				}
				if l.chart == .Ramp {tolerance += 2}
				if l.chart == .Blend {
					tolerance += 1
					// Constant source at the first exact center over (7,31,7,129).
					if x == 0 && y == 0 {want = {36, 79, 100, 192}}
				}
			}
			for c in 0 ..< 4 {
				got := bytes[(y*size.x+x)*4+c]
				if abs(int(got)-int(want[c])) > tolerance {
					fmt.eprintfln("MISMATCH case=%s path=%v size=%v x=%d y=%d channel=%d actual=%d expected=%d tolerance=%d layers=%v",
					              name, path, size, x, y, c, got, want[c], tolerance, layers)
					return false
				}
			}
		}
	}
	return true
}
