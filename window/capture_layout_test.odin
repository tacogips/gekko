#+test
package window

import "core:testing"

@(test)
capture_layout_bounds :: proc(t: ^testing.T) {
	row, pitch, packed, padded, ok := capture_layout(321, 3, 4608)
	testing.expect(t, ok && row == 1284 && pitch == 1536 && packed == 3852 && padded == 4608)
	_, _, _, _, ok = capture_layout(321, 3, 4096)
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(0, 1, max(int))
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(max(int), max(int), max(int))
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(1, max(int), max(int))
	testing.expect(t, !ok)
}

@(test)
capture_layout_exact_limits :: proc(t: ^testing.T) {
	// A 64-pixel row occupies exactly one Metal alignment unit.
	row, pitch, packed, padded, ok := capture_layout(64, 2, 512)
	testing.expect(t, ok && row == 256 && pitch == 256 && packed == 512 && padded == 512)
	_, _, _, _, ok = capture_layout(64, 2, 511)
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(1, 1, 0)
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(-1, 1, 256)
	testing.expect(t, !ok)
	_, _, _, _, ok = capture_layout(1, -1, 256)
	testing.expect(t, !ok)
}

@(test)
capture_layout_staging_limit :: proc(t: ^testing.T) {
	limit := 256 * 1024 * 1024
	row, pitch, packed, padded, ok := capture_layout(64, limit / 256, limit)
	testing.expect(t, ok && row == 256 && pitch == 256 && packed == limit && padded == limit)
	_, _, _, _, ok = capture_layout(64, limit / 256 + 1, max(int))
	testing.expect(t, !ok)
	// Padding alone can put an otherwise valid packed image over the limit.
	_, _, _, _, ok = capture_layout(65, limit / 512 + 1, max(int))
	testing.expect(t, !ok)
}
