package gekko_image_container

@(private)
scan_bmp :: proc "contextless" (b: []u8) -> (Scan, Error) {
	if !have(b, 0, 18) {return {}, .Truncated}
	header := le32(b, 14)
	switch header {
	case 40, 52, 56, 108, 124:
	case: return {}, .Unsupported
	}
	if !have(b, 14, int(header)) {return {}, .Truncated}
	w, h := i32(le32(b, 18)), i32(le32(b, 22))
	if w <= 0 || h == 0 || h == min(i32) || le16(b, 26) != 1 {
		return {}, .Malformed
	}
	if h < 0 {h = -h}

	depth, compression := le16(b, 28), le32(b, 30)
	switch compression {
	case 0:
		switch depth {
		case 1, 4, 8, 16, 24, 32:
		case: return {}, .Malformed
		}
	case 3:
		if depth != 16 && depth != 32 {return {}, .Malformed}
	case: return {}, .Unsupported
	}
	colors := le32(b, 46)
	if depth <= 8 {
		entries := u32(1) << depth
		if colors > entries {return {}, .Malformed}
		if colors == 0 {colors = entries}
	} else if colors > 256 {
		return {}, .Malformed
	}
	first_pixel := 14 + header + 4 * colors
	if header == 40 && compression == 3 {first_pixel += 12}
	offset := u64(le32(b, 10))
	if offset < u64(first_pixel) {return {}, .Malformed}
	size := bmp_stride(u32(w), depth) * u64(h)
	if !range_ok(u64(len(b)), offset, size) {return {}, .Truncated}
	return Scan{format = .BMP, width = u32(w), height = u32(h), end = int(offset + size)}, .None
}
