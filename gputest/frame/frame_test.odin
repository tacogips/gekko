#+test
#+build darwin
package frame

import "core:testing"
import gt ".."

@(test)
test_clear_capture_channel_order :: proc(t: ^testing.T) {
	fixture: gt.Fixture
	if !testing.expect_value(t, gt.init(&fixture), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.destroy(&fixture), gt.Status.Ok)

	SIZE :: [2]int{3, 2}
	BYTE_COUNT :: SIZE.x * SIZE.y * 4
	// Readback consumes one command, so use two identical clear-only commands.
	bgra, rgba: [BYTE_COUNT]u8
	for index in 0..<2 {
		capture: Frame
		if !testing.expect_value(t, begin(&capture, &fixture, SIZE), gt.Status.Ok) {return}
		defer release(&capture)
		testing.expect(t, capture.pass != nil && capture.cmd != nil && capture.target != nil)
		// Distinct red and blue values make channel reversal observable without a draw.
		_, opened := gt.open(&capture.work, .Clear, {1, 0, 0, 1})
		if !testing.expect_value(t, opened, gt.Status.Ok) {return}
		if !testing.expect_value(t, gt.end(&capture.work), gt.Status.Ok) {return}
		if !testing.expect_value(t, finish(&capture, capture = true), gt.Status.Ok) {return}

		bytes: []u8
		status: gt.Status
		if index == 0 {
			bytes, status = gt.take_bgra(&capture.work)
		} else {
			bytes, status = take_rgba(&capture.work)
		}
		if !testing.expect_value(t, status, gt.Status.Ok) {return}
		defer delete(bytes)
		if !testing.expect_value(t, len(bytes), BYTE_COUNT) {return}
		if index == 0 {
			copy(bgra[:], bytes)
		} else {
			copy(rgba[:], bytes)
		}
	}
	for offset := 0; offset < BYTE_COUNT; offset += 4 {
		if !testing.expect(t, bgra[offset] == 0 && bgra[offset + 2] == 255, "BGRA clear color") {return}
		if !testing.expect(t, rgba[offset + 0] == bgra[offset + 2] &&
			rgba[offset + 1] == bgra[offset + 1] && rgba[offset + 2] == bgra[offset + 0] &&
			rgba[offset + 3] == bgra[offset + 3], "RGBA channel order") {return}
	}
}

@(test)
test_release_unsubmitted :: proc(t: ^testing.T) {
	fixture: gt.Fixture
	if !testing.expect_value(t, gt.init(&fixture), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.destroy(&fixture), gt.Status.Ok)

	frame: Frame
	if !testing.expect_value(t, begin(&frame, &fixture, {3, 2}), gt.Status.Ok) {return}
	testing.expect(t, !frame.submitted)
	release(&frame)
	testing.expect(t, frame.pass == nil && frame.cmd == nil && frame.target == nil)
}

@(test)
test_begin_refused_extent :: proc(t: ^testing.T) {
	fixture: gt.Fixture
	if !testing.expect_value(t, gt.init(&fixture), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.destroy(&fixture), gt.Status.Ok)

	frame: Frame
	if !testing.expect_value(t, begin(&frame, &fixture, {0, 2}), gt.Status.Bad_Input) {return}
	testing.expect(t, frame.pass == nil && frame.cmd == nil && frame.target == nil && !frame.submitted)
	testing.expect(t, gt.handle(&frame.work) == nil && gt.target(&frame.color) == nil)
	release(&frame)
}
