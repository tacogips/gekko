#+build darwin
package gekko_pixel_buffer

// In-package native tests: lifecycle, counter balance and injected faults on a real device.
// Pixel-exact acceptance through the public API is in pixel_buffer/consumer.

import "core:testing"
import "../gpu"
import gt "../gputest"

@(private = "file")
Rig :: struct {
	f:    gt.Fixture,
	c:    gt.Color,
	k:    gt.Command,
	size: [2]int,
	live: bool,
}

@(private = "file")
rig_setup :: proc(r: ^Rig, size: [2]int) -> bool {
	if gt.init(&r.f) != .Ok {return false}
	if gt.make_color(&r.f, &r.c, size, .Shared) != .Ok {
		gt.destroy(&r.f)
		return false
	}
	r.size = size
	return true
}

// Begin a command and clear the target. No encoder stays open.
@(private = "file")
rig_frame :: proc(r: ^Rig) -> bool {
	if gt.begin(&r.f, &r.k, &r.c, r.size) != .Ok {return false}
	r.live = true
	if _, st := gt.open(&r.k, .Clear, gpu.Clear_Color{0.25, 0.5, 0.75, 1}); st != .Ok {return false}
	return gt.end(&r.k) == .Ok
}

@(private = "file")
rig_submit :: proc(r: ^Rig) -> bool {
	if gt.commit(&r.k) != .Ok {return false}
	if gt.wait(&r.k) != .Ok {return false}
	ok := gt.close(&r.k) == .Ok
	r.live = false
	return ok
}

@(private = "file")
rig_teardown :: proc(r: ^Rig) {
	if r.live {gt.discard(&r.k)}
	gt.release_color(&r.c)
	gt.destroy(&r.f)
}

@(private = "file")
balanced :: proc(t: ^testing.T, c: Counters) {
	testing.expect_value(t, c.input_retained, c.input_released)
	testing.expect_value(t, c.wrapper_made, c.wrapper_released)
	testing.expect_value(t, c.upload_made, c.upload_released)
	testing.expect_value(t, c.command_retained, c.command_released)
	testing.expect_value(t, c.cache_made, c.cache_released)
	testing.expect_value(t, c.device_retained, c.device_released)
	testing.expect_value(t, c.pipelines_made, c.pipelines_released)
	testing.expect_value(t, c.state_made, c.state_released)
	testing.expect_value(t, c.locks, c.unlocks)
	testing.expect_value(t, c.encoder_begins, c.encoder_ends)
}

@(test)
test_init_destroy_and_fault_prefixes :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {8, 8})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	testing.expect_value(t, init(&pool, r, 0), Status.Input)
	testing.expect_value(t, init(&pool, r, 17), Status.Input)
	testing.expect_value(t, init(&pool, nil, 2), Status.Input)
	testing.expect_value(t, pool, Pool{})

	cases := [?]struct {
		name:   string,
		plan:   Fault_Plan,
		status: Status,
	}{
		{"storage", {storage = 1}, .Allocation},
		{"cache", {cache = 1}, .Mapping},
		{"pipeline_a", {pipeline_a = 1}, .Encoding},
		{"pipeline_b", {pipeline_b = 1}, .Encoding},
	}
	for c in cases {
		faults = c.plan
		epoch_before := last_epoch
		testing.expect_value(t, init(&pool, r, 2), c.status)
		testing.expectf(t, pool == Pool{}, "%s: pool is not zero after failed init", c.name)
		testing.expect_value(t, last_epoch, epoch_before + 1)
		faults = {}
		balanced(t, counters())
	}

	testing.expect_value(t, init(&pool, r, 2), Status.Ok)
	testing.expect_value(t, init(&pool, r, 2), Status.Busy)
	copied := pool
	testing.expect_value(t, destroy(&copied), Status.Owner)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
	// A fresh init at the same address receives a different owner id.
	testing.expect_value(t, init(&pool, r, 1), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_direct_import_draw_retire :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {5, 3})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	src := make_surface_buffer(5, 3)
	if !testing.expect(t, src != nil) {return}
	img, st := acquire(&pool, Buffer(src))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, img.path, Path.Direct)
	// The producer drops its reference immediately: the pool keeps the buffer alive.
	CFRelease(src)

	c := counters()
	testing.expect_value(t, c.locks, u64(0))
	testing.expect_value(t, c.base_reads, u64(0))
	testing.expect_value(t, c.upload_calls, u64(0))
	testing.expect_value(t, c.upload_bytes, u64(0))
	testing.expect_value(t, c.mapping_attempts, u64(1))

	// Polling before submission or drawing is a Phase error and changes nothing.
	testing.expect_value(t, poll(&pool, img.ticket), Status.Phase)
	if !testing.expect(t, rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Ok)
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Phase)
	// Not yet submitted: poll stays Pending and cancel is refused after submission only.
	testing.expect_value(t, poll(&pool, img.ticket), Status.Pending)
	testing.expect(t, rig_submit(&rig))
	// Completed on the device: first poll retires everything through the Bound shortcut.
	testing.expect_value(t, poll(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, poll(&pool, img.ticket), Status.Duplicate)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
	testing.expect_value(t, counters().locks, u64(0))
}

@(test)
test_unsubmitted_frame_and_cancel :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	src := make_surface_buffer(4, 4)
	img, _ := acquire(&pool, Buffer(src))
	CFRelease(src)
	// Ready cancel.
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Duplicate)

	src2 := make_surface_buffer(4, 4)
	img2, _ := acquire(&pool, Buffer(src2))
	CFRelease(src2)
	testing.expect_value(t, img2.ticket.slot, u32(0))
	testing.expect_value(t, img2.ticket.generation, u64(2))
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Stale)
	testing.expect(t, rig_frame(&rig))
	cmd := gt.handle(&rig.k)
	testing.expect_value(t, draw(&pool, img2.ticket, r, cmd, gt.target(&rig.c), .Premultiplied), Status.Ok)
	// Destroy refuses while the slot is live.
	testing.expect_value(t, destroy(&pool), Status.Busy)
	// Discard the unsubmitted frame definitively, then cancel the Bound slot.
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, cancel(&pool, img2.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_copy_policy_and_padding :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {5, 3})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	backing: Bytes_Backing
	released := 0
	backing.released = &released
	src := make_bytes_buffer(&backing, 5, 3, 32)
	if !testing.expect(t, src != nil) {return}
	_, st := acquire(&pool, Buffer(src))
	testing.expect_value(t, st, Status.Not_Shareable)
	testing.expect_value(t, counters().input_retained, u64(0))
	img, st2 := acquire(&pool, Buffer(src), .Allow_Copy)
	testing.expect_value(t, st2, Status.Ok)
	testing.expect_value(t, img.path, Path.Copy)
	c := counters()
	testing.expect_value(t, c.locks, u64(1))
	testing.expect_value(t, c.unlocks, u64(1))
	testing.expect_value(t, c.upload_calls, u64(1))
	// Logical bytes are row * height, not the padded span.
	testing.expect_value(t, c.upload_bytes, u64(5 * 4 * 3))
	CFRelease(src)
	testing.expect_value(t, released, 0)
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, released, 1)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	delete(backing.data)
	balanced(t, counters())
}

@(test)
test_rejections_preserve_state :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	_, st := acquire(&pool, nil)
	testing.expect_value(t, st, Status.Input)
	planar := make_planar_buffer(8, 8)
	if testing.expect(t, planar != nil) {
		_, st = acquire(&pool, Buffer(planar))
		testing.expect_value(t, st, Status.Format)
		CFRelease(planar)
	}
	src := make_surface_buffer(4, 4)
	_, st = acquire(&pool, Buffer(src), Policy(7))
	testing.expect_value(t, st, Status.Input)
	img, _ := acquire(&pool, Buffer(src))
	_, st = acquire(&pool, Buffer(src))
	testing.expect_value(t, st, Status.Full)
	CFRelease(src)
	testing.expect_value(t, counters().input_retained, u64(1))

	foreign := img.ticket
	foreign.owner += 1
	testing.expect_value(t, cancel(&pool, foreign), Status.Owner)
	stale := img.ticket
	stale.generation += 1
	testing.expect_value(t, poll(&pool, stale), Status.Stale)
	outside := img.ticket
	outside.slot = 9
	testing.expect_value(t, poll(&pool, outside), Status.Stale)

	// Draw preflight failures leave the slot Ready.
	testing.expect(t, rig_frame(&rig))
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, Alpha(9)), Status.Input)
	testing.expect_value(t, draw(&pool, img.ticket, r, nil, target, .Straight), Status.Input)
	faults.device_mixup = true
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Device)
	faults = {}
	faults.encoder = 1
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Encoding)
	faults = {}
	faults.pass = 1
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Encoding)
	faults = {}
	testing.expect_value(t, counters().command_retained, u64(0))
	testing.expect_value(t, counters().encoder_begins, counters().encoder_ends)
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Ok)
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_acquire_faults_roll_back :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	direct := make_surface_buffer(4, 4)
	backing: Bytes_Backing
	copy_src := make_bytes_buffer(&backing, 4, 4, 16)

	direct_cases := [?]struct {
		plan:   Fault_Plan,
		status: Status,
	}{{{wrapper = 1}, .Allocation}, {{nil_get = 1}, .Mapping}}
	for c in direct_cases {
		faults = c.plan
		_, st := acquire(&pool, Buffer(direct))
		testing.expect_value(t, st, c.status)
		faults = {}
		balanced(t, counters())
	}
	copy_cases := [?]struct {
		plan:   Fault_Plan,
		status: Status,
	}{{{texture = 1}, .Allocation}, {{lock = 1}, .Access}, {{base = 1}, .Access}, {{unlock = 1}, .Access}}
	for c in copy_cases {
		faults = c.plan
		_, st := acquire(&pool, Buffer(copy_src), .Allow_Copy)
		testing.expect_value(t, st, c.status)
		faults = {}
		balanced(t, counters())
	}
	// A failed acquisition consumes no generation: the retry gets generation one.
	img, st := acquire(&pool, Buffer(direct))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, img.ticket.generation, u64(1))
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	CFRelease(direct)
	CFRelease(copy_src)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	delete(backing.data)
	balanced(t, counters())
	testing.expect(t, counters().flushes > 0)
}
