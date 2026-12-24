package gekko_image_container

// Converts one tight row of premultiplied 8-bit pixels (alpha in the fourth byte) to
// straight alpha in place. Channel order does not matter. Alpha 0 yields 0, 0, 0, 0.
unpremultiply_row :: proc "contextless" (row: []u8) {
	for i := 0; i + 4 <= len(row); i += 4 {
		a := u32(row[i + 3])
		if a == 255 {
			continue
		}
		if a == 0 {
			row[i], row[i + 1], row[i + 2] = 0, 0, 0
			continue
		}
		for c in 0 ..< 3 {
			row[i + c] = u8(min(255, (255 * u32(row[i + c]) + a / 2) / a))
		}
	}
}
