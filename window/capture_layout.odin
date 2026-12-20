package window

// capture_layout calculates the packed and Metal-aligned staging sizes without
// overflowing, before a native buffer is allocated. The staging allocation is
// limited to 256 MiB; the device may impose a smaller limit.
@(private)
capture_layout :: proc(width, height, device_limit: int) -> (row, pitch, packed, padded: int, ok: bool) {
	limit := 256 * 1024 * 1024
	if width <= 0 || height <= 0 || device_limit <= 0 || width > limit / 4 {
		return
	}
	row = width * 4
	if row > limit - 255 {
		return 0, 0, 0, 0, false
	}
	pitch = ((row + 255) / 256) * 256
	if height > limit / pitch || height > limit / row {
		return 0, 0, 0, 0, false
	}
	packed = row * height
	padded = pitch * height
	if padded > device_limit {
		return 0, 0, 0, 0, false
	}
	return row, pitch, packed, padded, true
}
