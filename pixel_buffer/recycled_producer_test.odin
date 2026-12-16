#+test
#+build darwin
package gekko_pixel_buffer

import "core:testing"
import gt "../gputest"

// Keep one encoded command unsubmitted while recycling the other slot. The
// producer writes only between leases. A cache keyed by the CV object address
// would return old pixels, and sharing a live upload would overwrite lane zero.
@(test)
test_copy_recycled_producer :: proc(t: ^testing.T) {
	W :: 13
	H :: 7
	SIZE :: [2]int{W, H}
	f: gt.Fixture
	if !testing.expect_value(t, gt.init(&f), gt.Status.Ok) {return}
	defer testing.expect_value(t, gt.destroy(&f), gt.Status.Ok)

	backing: [2]Bytes_Backing
	src: [2]rawptr
	color: [2]gt.Color
	cmd: [2]gt.Command
	defer {
		for i in 0 ..< 2 {
			testing.expect_value(t, gt.release_color(&color[i]), gt.Status.Ok)
			if src[i] != nil {CFRelease(src[i])}
			delete(backing[i].data)
		}
	}
	for i in 0 ..< 2 {
		src[i] = make_bytes_buffer(&backing[i], W, H, 80 + 16*i)
		if !testing.expect(t, src[i] != nil) {return}
		if !testing.expect_value(t, gt.make_color(&f, &color[i], SIZE, .Shared), gt.Status.Ok) {return}
	}
	r := gt.renderer(&f)
	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	defer testing.expect_value(t, destroy(&pool), Status.Ok)

	held: Ticket
	defer {
		if held != {} {
			testing.expect_value(t, gt.discard(&cmd[0]), gt.Status.Ok)
			testing.expect_value(t, cancel(&pool, held), Status.Ok)
		}
	}
	for frame in 0 ..< 9 {
		i := min(frame, 1)
		if !testing.expect_value(t, CVPixelBufferLockBaseAddress(src[i], 0), i32(0)) {return}
		stride := int(CVPixelBufferGetBytesPerRow(src[i]))
		for y in 0 ..< H {
			for x in 0 ..< W {
				offset := y*stride + 4*x
				backing[i].data[offset] = u8(19*frame + x)
				backing[i].data[offset + 1] = u8(11*frame + y)
				backing[i].data[offset + 2] = u8(255 - frame)
			}
		}
		if !testing.expect_value(t, CVPixelBufferUnlockBaseAddress(src[i], 0), i32(0)) {return}
		img, st := acquire(&pool, Buffer(src[i]), .Allow_Copy)
		if !testing.expect_value(t, st, Status.Ok) {return}
		testing.expect_value(t, img.path, Path.Copy)
		if frame == 0 {
			held = img.ticket
		} else {
			testing.expect_value(t, poll(&pool, held), Status.Pending)
			_, full := acquire(&pool, Buffer(src[i]), .Allow_Copy)
			testing.expect_value(t, full, Status.Full)
			if frame % 3 == 0 {
				if !testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok) {return}
				continue
			}
		}
		k := &cmd[i]
		if !testing.expect_value(t, gt.begin(&f, k, &color[i], SIZE), gt.Status.Ok) {return}
		_, opened := gt.open(k, .Clear, {0, 0, 0, 1})
		if !testing.expect_value(t, opened, gt.Status.Ok) {return}
		if !testing.expect_value(t, gt.end(k), gt.Status.Ok) {return}
		if !testing.expect_value(t, draw(&pool, img.ticket, r, gt.handle(k), gt.target(&color[i]), .Straight), Status.Ok) {return}
		if !testing.expect_value(t, gt.stage_bgra(k, SIZE), gt.Status.Ok) {return}
		if frame == 0 {continue}
		if !finish_recycled_frame(t, &pool, k, img.ticket, frame, SIZE) {return}
	}
	finish_recycled_frame(t, &pool, &cmd[0], held, 0, SIZE)
	held = {}
}

@(private = "file")
finish_recycled_frame :: proc(t: ^testing.T, pool: ^Pool, k: ^gt.Command, ticket: Ticket, frame: int, size: [2]int) -> bool {
	if !testing.expect_value(t, gt.commit(k), gt.Status.Ok) {return false}
	if !testing.expect_value(t, gt.wait(k), gt.Status.Ok) {return false}
	data, st := gt.take_bgra(k)
	defer delete(data)
	testing.expect_value(t, gt.close(k), gt.Status.Ok)
	testing.expect_value(t, poll(pool, ticket), Status.Ok)
	if !testing.expect(t, st == .Ok && len(data) == size.x*size.y*4) {return false}
	for y in 0 ..< size.y {
		for x in 0 ..< size.x {
			want := [4]u8{u8(19*frame + x), u8(11*frame + y), u8(255 - frame), 255}
			for value, channel in want {
				got := data[4*(y*size.x + x) + channel]
				if got != value {
					testing.expectf(t, false, "frame=%d x=%d y=%d channel=%d got=%d want=%d", frame, x, y, channel, got, value)
					return false
				}
			}
		}
	}
	return true
}
