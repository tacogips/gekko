#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Expectations derived without the production conversion code: an integer-only round-to-nearest-
// even conversion to f32, compiled WITHOUT optimization in every build, drives a scalar NDC
// reference. Record bits are compared exactly, including pixel extents above 2^53 where a
// conversion through f64 double-rounds, edges next to f32 rounding midpoints and exhaustive small
// boxes. The shader's record layout is read from the shader source itself.

import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:testing"
import m "../metal"

// Exact value of the non-negative integer `v` rounded to the nearest f32 (ties to even), built
// from bits with integer operations only. No float conversion instruction is involved.
@(optimization_mode = "none")
ref_int_to_f32 :: #force_no_inline proc(v: u64) -> f32 {
	if v == 0 {
		return 0
	}
	msb := 63 - int(intrinsics.count_leading_zeros(v))
	mant: u64
	shift := 0 // value = mant * 2^shift with mant in [2^23, 2^24)
	if msb <= 23 {
		mant = v << uint(23 - msb)
		shift = msb - 23
	} else {
		s := uint(msb - 23)
		mant = v >> s
		rem := v & ((u64(1) << s) - 1)
		half := u64(1) << (s - 1)
		if rem > half || (rem == half && mant & 1 == 1) {
			mant += 1
		}
		shift = msb - 23
		if mant == (u64(1) << 24) {
			mant >>= 1
			shift += 1
		}
	}
	exp := u32(shift + 23 + 127)
	bits := (exp << 23) | u32(mant & 0x7FFFFF)
	return transmute(f32)bits
}

@(optimization_mode = "none")
ref_ndc_x :: #force_no_inline proc(p, n: int) -> f32 {
	pf := ref_int_to_f32(u64(p))
	nf := ref_int_to_f32(u64(n))
	two_p := 2 * pf
	q := two_p / nf
	return q - 1
}

@(optimization_mode = "none")
ref_ndc_y :: #force_no_inline proc(p, n: int) -> f32 {
	pf := ref_int_to_f32(u64(p))
	nf := ref_int_to_f32(u64(n))
	two_p := 2 * pf
	q := two_p / nf
	return 1 - q
}

bits4 :: proc(v: [4]f32) -> [4]u32 {
	return {transmute(u32)v[0], transmute(u32)v[1], transmute(u32)v[2], transmute(u32)v[3]}
}

expect_record_bits :: proc(t: ^testing.T, name: string, box: [4]int, px: [2]int, rgba: [4]f32) {
	rec, ok := prepare({box[0], box[1], box[2], box[3]}, px, rgba)
	if !testing.expectf(t, ok, "%s: a valid box was rejected: %v in %v", name, box, px) {
		return
	}
	want := [4]f32{ref_ndc_x(box[0], px.x), ref_ndc_y(box[1], px.y), ref_ndc_x(box[2], px.x), ref_ndc_y(box[3], px.y)}
	testing.expectf(t, bits4(rec.rect) == bits4(want), "%s: rect bits %v want %v (%v in %v)", name, bits4(rec.rect), bits4(want), box, px)
	testing.expectf(t, bits4(rec.color) == bits4(rgba), "%s: color bits %v want %v", name, bits4(rec.color), bits4(rgba))
}

@(test)
independent_reference_converter_is_exact :: proc(t: ^testing.T) {
	// Powers, neighbors and the f32 spacing boundaries, checked against exact integer facts.
	testing.expect_value(t, transmute(u32)ref_int_to_f32(0), u32(0))
	testing.expect_value(t, transmute(u32)ref_int_to_f32(1), u32(0x3F800000))
	testing.expect_value(t, transmute(u32)ref_int_to_f32(3), u32(0x40400000))
	testing.expect_value(t, transmute(u32)ref_int_to_f32(1 << 24), u32(0x4B800000))
	testing.expect_value(t, transmute(u32)ref_int_to_f32((1 << 24) + 1), u32(0x4B800000)) // tie to even
	testing.expect_value(t, transmute(u32)ref_int_to_f32((1 << 24) + 3), u32(0x4B800002)) // tie to even upward
	testing.expect_value(t, transmute(u32)ref_int_to_f32((1 << 24) + 2), u32(0x4B800001))
	testing.expect_value(t, transmute(u32)ref_int_to_f32((1 << 25) - 1), u32(0x4C000000)) // carries into the exponent
	// The double-rounding discriminator: 2^53 + 2^29 + 1 is above the f32 midpoint, so a single
	// rounding goes up while f64 then f32 ties down.
	v := u64(1 << 53) + (1 << 29) + 1
	testing.expect_value(t, transmute(u32)ref_int_to_f32(v), transmute(u32)ref_int_to_f32(u64(1 << 53)) + 1)
	// Every integer below 2^12 converts exactly like the machine conversion.
	for i in u64(0) ..< 4096 {
		testing.expectf(t, ref_int_to_f32(i) == f32(i), "small integer %d", i)
	}
}

@(test)
independent_wide_extents_bit_exact :: proc(t: ^testing.T) {
	discr := (1 << 53) + (1 << 29) + 1
	sizes := [?]int {
		1, 7, 640, 16384, 1 << 24, (1 << 24) + 1, (1 << 24) + 3, (1 << 25) - 1, (1 << 53) - 1, 1 << 53,
		(1 << 53) + 1, (1 << 53) + 2, (1 << 53) + 3, discr, discr + 8, (1 << 60) + (1 << 36) + 1,
		(1 << 62) + 12345, max(int),
	}
	colors := [?][4]f32{{0, 0, 0, 1}, {0.25, 0.5, 0.75, 1}, {1, 1, 1, 1e-20}}
	for w in sizes {
		for h in sizes {
			// Edges at the extremes and next to rounding midpoints of the extent itself.
			xs := [?]int{0, 1, w / 3, w / 2, w - 1, w}
			ys := [?]int{0, 1, h / 3, h / 2, h - 1, h}
			for i in 0 ..< len(xs) {
				for j in i + 1 ..< len(xs) {
					if xs[i] < xs[j] {
						expect_record_bits(t, "wide x", {xs[i], 0, xs[j], 1}, {w, h}, colors[(i + j) % 3])
					}
				}
			}
			for i in 0 ..< len(ys) {
				for j in i + 1 ..< len(ys) {
					if ys[i] < ys[j] {
						expect_record_bits(t, "wide y", {0, ys[i], 1, ys[j]}, {w, h}, colors[(i + j) % 3])
					}
				}
			}
		}
	}
	// The discriminating edge itself.
	expect_record_bits(t, "discriminator", {0, 0, discr, 1}, {discr + 8, 1}, {1, 0, 0, 1})
	expect_record_bits(t, "discriminator y", {0, 1, 1, discr}, {1, discr + 8}, {1, 0, 0, 1})
}

@(test)
independent_small_boxes_exhaustive :: proc(t: ^testing.T) {
	count := 0
	for w in 1 ..= 6 {
		for h in 1 ..= 6 {
			for l in 0 ..< w {
				for r in l + 1 ..= w {
					for tp in 0 ..< h {
						for b in tp + 1 ..= h {
							expect_record_bits(t, "small", {l, tp, r, b}, {w, h}, {0.5, 0.25, 0.125, 0.5})
							count += 1
						}
					}
				}
			}
		}
	}
	// (1 + 3 + 6 + 10 + 15 + 21)^2 boxes: every ordered edge pair on both axes.
	testing.expect_value(t, count, 56 * 56)
}

@(test)
independent_color_bits_and_signed_zero :: proc(t: ^testing.T) {
	neg_zero := transmute(f32)u32(0x80000000)
	rec, ok := prepare({0, 0, 4, 4}, {4, 4}, {neg_zero, neg_zero, 1, 1})
	testing.expect(t, ok, "negative zero RGB is valid")
	testing.expect_value(t, transmute(u32)rec.color[0], u32(0x80000000))
	testing.expect_value(t, transmute(u32)rec.color[1], u32(0x80000000))
	testing.expect_value(t, transmute(u32)rec.color[2], u32(0x3F800000))
	testing.expect_value(t, transmute(u32)rec.color[3], u32(0x3F800000))
	// Straight color: nothing is premultiplied or converted.
	rec, ok = prepare({0, 0, 4, 4}, {4, 4}, {0.3, 0.6, 0.9, 0.5})
	testing.expect(t, ok, "translucent color")
	testing.expect_value(t, rec.color, [4]f32{0.3, 0.6, 0.9, 0.5})
}

@(test)
independent_record_layout_matches_the_shader :: proc(t: ^testing.T) {
	data, err := os.read_entire_file("metal/shaders.metal", context.allocator)
	if !testing.expectf(t, err == nil && len(data) > 0, "cannot read metal/shaders.metal from the repository root: %v", err) {
		return
	}
	defer delete(data)
	src := string(data)
	testing.expect(t, strings.contains(src, "struct QuadConstants {"), "QuadConstants struct")
	rect_at := strings.index(src, "float4 rect;")
	color_at := strings.index(src, "float4 color;")
	testing.expect(t, rect_at >= 0 && color_at > rect_at, "rect precedes color, both float4")
	testing.expect(t, strings.contains(src, "constant QuadConstants *records [[buffer(0)]]"), "records bound at buffer 0")
	testing.expect(t, strings.contains(src, "records[iid]"), "instance index with base instance zero")
	testing.expect(t, !strings.contains(src, "base_instance"), "the shader must not depend on a base instance")
	testing.expect_value(t, size_of(Record), size_of(m.Quad_Constants))
	testing.expect_value(t, offset_of(Record, rect), offset_of(m.Quad_Constants, rect))
	testing.expect_value(t, offset_of(Record, color), offset_of(m.Quad_Constants, color))
	// A span offset is a multiple of 256 bytes for every aligned first record.
	for first := 0; first < 4096; first += RUN_ALIGNMENT {
		testing.expect_value(t, (STRIDE * first) % 256, 0)
	}
}
