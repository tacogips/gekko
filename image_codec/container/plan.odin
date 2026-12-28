package gekko_image_container

// Integer decisions mirrored by image_codec/Plan.lean, case by case.

// [at, at + n) lies inside len, without forming at + n.
range_ok :: proc "contextless" (length, at, n: u64) -> bool {
	return at <= length && n <= length - at
}

// Positive axes, the axis limit, then the pixel limit by division.
pixels_ok :: proc "contextless" (w, h: u32, max_axis: u32, max_pixels: u64) -> bool {
	return w > 0 && h > 0 && w <= max_axis && h <= max_axis && u64(w) <= max_pixels / u64(h)
}

// Largest proportional size inside the box, floored, never enlarged and never zero.
fit_box :: proc "contextless" (w, h, bw, bh: u32) -> (rw, rh: u32) {
	if w <= bw && h <= bh {
		return w, h
	}
	if u64(bw) * u64(h) <= u64(bh) * u64(w) {
		return bw, u32(max(1, u64(h) * u64(bw) / u64(w)))
	}
	return u32(max(1, u64(w) * u64(bh) / u64(h))), bh
}

// The smallest thumbnail edge whose proportional thumbnail of a d x e source is at
// least min(target, source) on both axes.
thumbnail_edge :: proc "contextless" (d, e, w, h: u32) -> u32 {
	longest := u64(max(d, e))
	need_w := (u64(min(w, d)) * longest + u64(d) - 1) / u64(d)
	need_h := (u64(min(h, e)) * longest + u64(e) - 1) / u64(e)
	return u32(max(1, min(longest, max(need_w, need_h))))
}

// The displayed output size for a stored size under an EXIF orientation. `orientation`
// is the one actually applied: pass 1 when orientation is ignored.
output_size :: proc "contextless" (sw, sh: u32, orientation: u8, size: Size) -> (w, h: u32) {
	dw, dh := sw, sh
	if orientation >= 5 {
		dw, dh = sh, sw
	}
	switch s in size {
	case Fit:
		return fit_box(dw, dh, s.width, s.height)
	case Exact:
		return s.width, s.height
	}
	return dw, dh
}

// BMP scanlines are padded to a multiple of four bytes.
bmp_stride :: proc "contextless" (w, bpp: u32) -> u64 {
	return (u64(w) * u64(bpp) + 31) / 32 * 4
}
