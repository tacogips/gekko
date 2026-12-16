package main

// Independent CPU pixel oracle for ordered multi-layer composition.
// Pure math: direct integer half-open inequalities, original destination center
// fractions, inverse rotation then reflection, f64 bilinear sampling by actual
// source pitch, and Straight/Premultiplied source-over blending in layer order.
// Zero Metal, CoreVideo, Objective-C, or foreign declarations.

import "core:fmt"
import "core:math"
import pb "../../"

Layer_Spec :: struct {
	region:     pb.Region,
	alpha:      pb.Alpha,
	path:       pb.Path,
	src_size:   [2]int,
	chart:      Chart,
	seed:       int,
	solid_bgra: [4]u8,
	exact_1to1: bool, // true when 1:1 unscaled opaque/exact pixel center copy (tolerance 0 for opaque, 1 for blend)
}

inside_rect :: proc(r: pb.Pixel_Rect, x, y: int) -> bool {
	dx := i128(x) - i128(r.x)
	dy := i128(y) - i128(r.y)
	return dx >= 0 && dx < i128(r.width) && dy >= 0 && dy < i128(r.height)
}

layer_is_visible :: proc(r: pb.Region, size: [2]int) -> bool {
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			if inside_rect(r.destination, x, y) && inside_rect(r.clip, x, y) {return true}
		}
	}
	return false
}

oracle_sample :: proc(s: ^Source, r: pb.Region, x, y: int) -> [4]f64 {
	d := r.destination
	u := (f64(i128(x) - i128(d.x)) + 0.5) / f64(d.width)
	v := (f64(i128(y) - i128(d.y)) + 0.5) / f64(d.height)
	// Inverse CW rotation (in steps of 90 deg), then reflection for codes 4..7.
	for _ in 0 ..< int(r.orientation) % 4 {
		u, v = v, 1.0 - u
	}
	if int(r.orientation) >= 4 {
		u = 1.0 - u
	}
	tx := u * f64(s.w) - 0.5
	ty := v * f64(s.h) - 0.5
	x0 := int(math.floor(tx))
	y0 := int(math.floor(ty))
	fx := tx - f64(x0)
	fy := ty - f64(y0)
	val: [4]f64
	for j in 0 ..< 2 {
		for i in 0 ..< 2 {
			ix := clamp(x0 + i, 0, s.w - 1)
			iy := clamp(y0 + j, 0, s.h - 1)
			w := (1.0 - fx if i == 0 else fx) * (1.0 - fy if j == 0 else fy)
			for c in 0 ..< 4 {
				val[c] += w * f64(s.data[iy * s.pitch + ix * 4 + c])
			}
		}
	}
	return val
}

// Compare Metal readback against independent CPU oracle starting from initial BGRA clear color.
compare_cpu_oracle :: proc(
	name: string,
	size: [2]int,
	bg_bgra: [4]u8,
	specs: []Layer_Spec,
	sources: []Source,
	bytes: []u8,
) -> bool {
	if len(bytes) != size.x * size.y * 4 {return false}
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			want := bg_bgra
			tol := 0
			for spec, i in specs {
				r := spec.region
				if !inside_rect(r.destination, x, y) || !inside_rect(r.clip, x, y) {continue}
				src := oracle_sample(&sources[i], r, x, y)
				a := src[3] / 255.0
				for c in 0 ..< 4 {
					weight := a if (c < 3 && spec.alpha == .Straight) else 1.0
					want[c] = u8(clamp(math.round(src[c] * weight + f64(want[c]) * (1.0 - a)), 0, 255))
				}
				if spec.exact_1to1 {
					// 1:1 unscaled opaque copy has 0 tolerance; 1:1 blended copy allows 1 rounding level.
					if src[3] < 254.5 && src[3] > 0.5 {
						tol += 1
					}
				} else {
					tol += 2
				}
			}
			if tol > 8 {tol = 8}
			for c in 0 ..< 4 {
				got := bytes[(y * size.x + x) * 4 + c]
				if abs(int(got) - int(want[c])) > tol {
					fmt.eprintfln(
						"MISMATCH case=%s oracle=cpu size=%v x=%d y=%d channel=%d actual=%d expected=%d tolerance=%d",
						name, size, x, y, c, got, want[c], tol,
					)
					return false
				}
			}
		}
	}
	return true
}

// Byte-exact comparison between draw_layers readback and sequential draw_region twin-target readback.
compare_sequential_exact :: proc(name: string, size: [2]int, seq_bytes, batch_bytes: []u8) -> bool {
	if len(seq_bytes) != size.x * size.y * 4 || len(batch_bytes) != len(seq_bytes) {return false}
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			base := (y * size.x + x) * 4
			for c in 0 ..< 4 {
				if batch_bytes[base + c] != seq_bytes[base + c] {
					fmt.eprintfln(
						"MISMATCH case=%s oracle=seq size=%v x=%d y=%d channel=%d actual=%d expected=%d tolerance=0",
						name, size, x, y, c, batch_bytes[base + c], seq_bytes[base + c],
					)
					return false
				}
			}
		}
	}
	return true
}
