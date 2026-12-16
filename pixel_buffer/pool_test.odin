#+test
#+build darwin
package gekko_pixel_buffer

// In-package native tests: lifecycle, counter balance and injected faults on a real device.
// Pixel-exact acceptance through the public API is in pixel_buffer/consumer.

import "core:fmt"
import "core:mem"
import "core:testing"
import ObjC "core:sys/darwin/ObjectiveC"
import "core:thread"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import "../gpu"
import gt "../gputest"
import dec "decisions"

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

// Per-lease obligations only. Valid while the pool is alive: cache, device, pipelines and
// state are pool-lifetime resources and balance only after destroy.
@(private = "file")
leases_balanced :: proc(t: ^testing.T, c: Counters) {
	testing.expect_value(t, c.input_retained, c.input_released)
	testing.expect_value(t, c.wrapper_made, c.wrapper_released)
	testing.expect_value(t, c.upload_made, c.upload_released)
	testing.expect_value(t, c.command_retained, c.command_released)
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
		{"cache_attrs", {cache_attrs = 1}, .Allocation},
		{"cache_alloc", {cache_alloc = 1}, .Allocation},
		// A cache error that still carries a live out-value: released, counted, Mapping.
		{"cache", {cache = 1}, .Mapping},
		{"descriptor", {descriptor = 1}, .Allocation},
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

	other_owner := img.ticket
	other_owner.owner += 1
	testing.expect_value(t, cancel(&pool, other_owner), Status.Owner)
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
	}{
		{{wrapper = 1}, .Allocation},
		{{nil_get = 1}, .Mapping},
		{{tex_device = 1}, .Device},
		{{tex_surface = 1}, .Layout},
	}
	for c in direct_cases {
		faults = c.plan
		_, st := acquire(&pool, Buffer(direct))
		testing.expect_value(t, st, c.status)
		faults = {}
		leases_balanced(t, counters())
	}
	copy_cases := [?]struct {
		plan:   Fault_Plan,
		status: Status,
	}{
		{{texture = 1}, .Allocation},
		{{tex_device = 1}, .Device},
		{{lock = 1}, .Access},
		{{base = 1}, .Access},
		{{unlock = 1}, .Access},
	}
	for c in copy_cases {
		faults = c.plan
		_, st := acquire(&pool, Buffer(copy_src), .Allow_Copy)
		testing.expect_value(t, st, c.status)
		faults = {}
		leases_balanced(t, counters())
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

// ---- identity, ownership, threads and reentry ------------------------------------------------

@(test)
test_direct_lease_identity :: proc(t: ^testing.T) {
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
	if !testing.expect_value(t, st, Status.Ok) {return}
	lease := native_of(&pool).leases[img.ticket.slot]
	tex := lease.texture
	// The bound texture is exactly the Get result of the retained wrapper.
	testing.expect(t, lease.wrapper != nil)
	testing.expect(t, tex == (^MTL.Texture)(CVMetalTextureGetTexture(lease.wrapper)))
	// Source and texture share one nonzero IOSurface identity on plane zero and the exact device.
	src_id := IOSurfaceGetID(CVPixelBufferGetIOSurface(src))
	testing.expect(t, src_id != 0)
	testing.expect_value(t, IOSurfaceGetID(texture_surface(tex)), src_id)
	testing.expect_value(t, lease.src_id, src_id)
	testing.expect_value(t, tex->iosurfacePlane(), NS.UInteger(0))
	testing.expect(t, tex->device() == gpu.borrow_device(r))
	testing.expect(t, lease.input == src)
	CFRelease(src)
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
	testing.expect_value(t, counters().locks, u64(0))
	testing.expect_value(t, counters().upload_calls, u64(0))
}

@(test)
test_owner_ids_and_wrong_pool :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool, other: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	if !testing.expect_value(t, init(&other, r, 1), Status.Ok) {return}
	first := native_of(&pool).ledger.active_owner
	second := native_of(&other).ledger.active_owner
	testing.expect(t, first != 0 && second != 0 && first != second)

	src := make_surface_buffer(4, 4)
	img, _ := acquire(&pool, Buffer(src))
	CFRelease(src)
	testing.expect_value(t, img.ticket.owner, first)
	// A live second pool on the same device rejects the ticket as a wrong owner, touching nothing.
	testing.expect_value(t, poll(&other, img.ticket), Status.Owner)
	testing.expect_value(t, cancel(&other, img.ticket), Status.Owner)
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)

	// A fresh init at the same address receives a different owner id and rejects the old ticket.
	testing.expect_value(t, init(&pool, r, 1), Status.Ok)
	third := native_of(&pool).ledger.active_owner
	testing.expect(t, third != first && third != second)
	testing.expect_value(t, poll(&pool, img.ticket), Status.Owner)
	testing.expect_value(t, destroy(&other), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(private = "file")
Thread_Probe :: struct {
	pool:   ^Pool,
	src:    Buffer,
	ticket: Ticket,
	r:      ^gpu.Renderer,
	got:    [6]Status,
}

@(private = "file")
thread_body :: proc(th: ^thread.Thread) {
	p := (^Thread_Probe)(th.data)
	_, p.got[0] = acquire(p.pool, p.src)
	p.got[1] = poll(p.pool, p.ticket)
	p.got[2] = cancel(p.pool, p.ticket)
	p.got[3] = draw(p.pool, p.ticket, p.r, nil, nil, .Straight)
	p.got[4] = init(p.pool, p.r, 1)
	p.got[5] = destroy(p.pool)
}

@(test)
test_wrong_thread_rejected :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	src := make_surface_buffer(4, 4)
	img, _ := acquire(&pool, Buffer(src))
	probe := Thread_Probe {
		pool   = &pool,
		src    = Buffer(src),
		ticket = img.ticket,
		r      = r,
	}
	th := thread.create(thread_body)
	if !testing.expect(t, th != nil) {return}
	th.data = &probe
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	for s, i in probe.got {
		testing.expectf(t, s == .Owner, "call %d from a spawned thread returned %v, want Owner", i, s)
	}
	// The owner thread is unaffected: the lease is intact and retires normally.
	CFRelease(src)
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_nested_busy_inside_cv_release_callback :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	backing: Bytes_Backing
	released := 0
	backing.released = &released
	backing.pool = &pool
	src := make_bytes_buffer(&backing, 4, 4, 16)
	if !testing.expect(t, src != nil) {return}
	img, st := acquire(&pool, Buffer(src), .Allow_Copy)
	testing.expect_value(t, st, Status.Ok)
	// The producer drops its reference: the pool's retain keeps the backing alive.
	CFRelease(src)
	testing.expect_value(t, released, 0)
	testing.expect_value(t, backing.calls, 0)
	// The last CV release runs inside cancel, while the pool is guarded. Two nested calls
	// from the real callback must both see Busy and must not disturb the retirement.
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, released, 1)
	testing.expect_value(t, backing.calls, 1)
	testing.expect_value(t, backing.nested[0], Status.Busy)
	testing.expect_value(t, backing.nested[1], Status.Busy)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	delete(backing.data)
	balanced(t, counters())
}

@(test)
test_non_bgra_formats_rejected :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	// Nonplanar but not BGRA: 32RGBA, 32ARGB, 24RGB, 8-bit luma, 64RGBAHalf. The OS refuses
	// to create some of these on a given host, so require at least two to exist.
	created := 0
	for format in ([?]u32{0x52474241, 0x20, 0x18, 0x4C303038, 0x52476841}) {
		buf := make_format_buffer(4, 4, format)
		if buf == nil {continue}
		created += 1
		_, st := acquire(&pool, Buffer(buf), .Allow_Copy)
		testing.expectf(t, st == .Format, "format %#x returned %v, want Format", format, st)
		CFRelease(buf)
	}
	testing.expectf(t, created >= 2, "only %d non-BGRA synthetic formats could be created, need 2", created)
	testing.expect_value(t, counters().input_retained, u64(0))
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_init_allocator_failure_and_ledger :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	failing := mem.Allocator {
		procedure = proc(
			allocator_data: rawptr,
			mode: mem.Allocator_Mode,
			size, alignment: int,
			old_memory: rawptr,
			old_size: int,
			location := #caller_location,
		) -> (
			[]byte,
			mem.Allocator_Error,
		) {
			return nil, .Out_Of_Memory
		},
	}
	before := last_epoch
	testing.expect_value(t, init(&pool, r, 2, failing), Status.Allocation)
	testing.expect_value(t, pool, Pool{})
	testing.expect_value(t, last_epoch, before + 1)
	balanced(t, counters())

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	testing.expect_value(t, init(&pool, r, 2, mem.tracking_allocator(&track)), Status.Ok)
	testing.expect_value(t, len(track.allocation_map), 1)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	balanced(t, counters())
}

// ---- draw rejections --------------------------------------------------------------------------

@(private = "file")
expect_preflight :: proc(t: ^testing.T, name: string, n: ^Native, lease: ^Lease, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, want: dec.Draw_Fail) {
	got := draw_preflight(n, lease, r, cmd, target, .Straight)
	testing.expectf(t, got == want, "%s: preflight returned %v, want %v", name, got, want)
}

@(test)
test_target_aliasing_rules :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	n := native_of(&pool)
	cache := make_usage_cache(rawptr(n.device))
	if !testing.expect(t, cache != nil) {return}
	buf_y := make_surface_buffer(4, 4)
	buf_z := make_surface_buffer(4, 4)
	wrap_y, tex_y := map_target(cache, buf_y, 4, 4)
	wrap_y2, tex_y2 := map_target(cache, buf_y, 4, 4)
	wrap_z, tex_z := map_target(cache, buf_z, 4, 4)
	defer {
		if wrap_y != nil {CFRelease(wrap_y)}
		if wrap_y2 != nil {CFRelease(wrap_y2)}
		if wrap_z != nil {CFRelease(wrap_z)}
		CVMetalTextureCacheFlush(cache, 0)
		CFRelease(cache)
		CFRelease(buf_y)
		CFRelease(buf_z)
	}
	if !testing.expect(t, tex_y != nil && tex_y2 != nil && tex_z != nil) {return}
	testing.expect(t, IOSurfaceGetID(texture_surface(tex_y)) != 0)
	testing.expect(t, IOSurfaceGetID(texture_surface(tex_z)) != IOSurfaceGetID(texture_surface(tex_y)))

	if !testing.expect(t, rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	plain := gt.target(&rig.c)
	// The synthetic source is a real render-capable texture on surface Y, so every rule below is
	// reached after check_overlay accepts the target.
	lease := Lease {
		input   = buf_y,
		texture = tex_y,
	}
	// Positive controls first: a plain target and a drawable on a distinct surface are eligible.
	expect_preflight(t, "plain target", n, &lease, r, cmd, plain, .None)
	expect_preflight(t, "distinct IOSurface drawable", n, &lease, r, cmd, (^gpu.Target)(tex_z), .None)
	// Aliases.
	expect_preflight(t, "target is source", n, &lease, r, cmd, (^gpu.Target)(tex_y), .Target)
	expect_preflight(t, "same IOSurface other mapping", n, &lease, r, cmd, (^gpu.Target)(tex_y2), .Target)
	view := tex_y->newTextureViewWithPixelFormat(.BGRA8Unorm)
	if testing.expect(t, view != nil) {
		testing.expect(t, view->parentTexture() != nil)
		expect_preflight(t, "texture view of source", n, &lease, r, cmd, (^gpu.Target)(view), .Target)
		view->release()
	}
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 64, 4, false)
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Shared)
	backing := n.device->newBufferWithLength(NS.UInteger(256 * 4), {})
	if testing.expect(t, backing != nil) {
		bt := backing->newTextureWithDescriptor(td, 0, 256)
		if testing.expect(t, bt != nil) {
			testing.expect(t, bt->buffer() != nil)
			expect_preflight(t, "buffer-backed texture", n, &lease, r, cmd, (^gpu.Target)(bt), .Target)
			bt->release()
		}
		backing->release()
	}
	// A source whose saved id is zero cannot alias another surface by id alone.
	zero := Lease {
		input   = buf_y,
		wrapper = rawptr(uintptr(1)),
		texture = tex_y,
		src_id  = 0,
	}
	expect_preflight(t, "zero saved id, distinct surface", n, &zero, r, cmd, (^gpu.Target)(tex_z), .None)
	// A renderer or device mismatch is Device. The mix-up seam stands in for a foreign device
	// because a single-GPU host cannot create a second one.
	faults.device_mixup = true
	expect_preflight(t, "device mix-up", n, &lease, r, cmd, plain, .Device)
	faults = {}
	expect_preflight(t, "nil target", n, &lease, r, cmd, nil, .Input)

	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(test)
test_draw_rejections_preserve_target_and_slot :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	src := make_surface_buffer(4, 4)
	img, _ := acquire(&pool, Buffer(src))
	CFRelease(src)
	if !testing.expect(t, rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)

	// Ready slot with an invalid alpha enumerator: Input, slot stays Ready.
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, Alpha(5)), Status.Input)
	testing.expect_value(t, poll(&pool, img.ticket), Status.Phase)
	// Aliased target: the slot's own texture.
	own := (^gpu.Target)(native_of(&pool).leases[img.ticket.slot].texture)
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, own, .Straight), Status.Target)
	testing.expect_value(t, counters().command_retained, u64(0))
	testing.expect_value(t, counters().encoder_begins, u64(0))

	// The target still holds exactly the clear color after the rejections.
	testing.expect_value(t, gt.stage_bgra(&rig.k, rig.size), gt.Status.Ok)
	testing.expect_value(t, gt.commit(&rig.k), gt.Status.Ok)
	// A command that has been submitted is a Phase error for draw, and the slot stays Ready.
	testing.expect_value(t, draw(&pool, img.ticket, r, cmd, target, .Straight), Status.Phase)
	testing.expect_value(t, gt.wait(&rig.k), gt.Status.Ok)
	bytes, st := gt.take_bgra(&rig.k)
	testing.expect_value(t, st, gt.Status.Ok)
	testing.expect_value(t, len(bytes), 4 * 4 * 4)
	want := [4]u8{191, 128, 64, 255} // B, G, R, A of clear color (0.25, 0.5, 0.75, 1)
	for i in 0 ..< len(bytes) / 4 {
		for c in 0 ..< 4 {
			d := int(bytes[i * 4 + c]) - int(want[c])
			if d < -1 || d > 1 {
				testing.expectf(t, false, "pixel %d channel %d is %d, want %d", i, c, bytes[i * 4 + c], want[c])
				break
			}
		}
	}
	delete(bytes)
	gt.close(&rig.k)
	rig.live = false
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

@(private = "file")
class_name :: proc(obj: rawptr) -> string {
	if obj == nil {return "<nil>"}
	return string(ObjC.class_getName(ObjC.object_getClass(ObjC.id(obj))))
}

// Prints the Objective-C classes of the live device and command buffer. check.py requires an
// MTLDebug* class here when it runs the suite with MTL_DEBUG_LAYER=1, and rejects the run if
// validation diagnostics appear anywhere in the log.
@(test)
test_metal_validation_classes :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	if !testing.expect(t, rig_frame(&rig)) {return}
	device := class_name(rawptr(gpu.borrow_device(r)))
	command := class_name(rawptr(gt.handle(&rig.k)))
	testing.expect(t, len(device) > 0 && len(command) > 0)
	fmt.printfln("VALIDATION device_class=%s command_class=%s", device, command)
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
}

@(test)
test_encoder_device_mismatch_ends_once :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {4, 4})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}
	src := make_surface_buffer(4, 4)
	img, _ := acquire(&pool, Buffer(src))
	CFRelease(src)
	if !testing.expect(t, rig_frame(&rig)) {return}
	before := counters()
	faults.encoder_foreign = 1
	testing.expect_value(t, draw(&pool, img.ticket, r, gt.handle(&rig.k), gt.target(&rig.c), .Straight), Status.Device)
	faults = {}
	after := counters()
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(1))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(1))
	testing.expect_value(t, after.command_retained, before.command_retained)
	// The slot is still Ready. The host discards the partially encoded frame.
	testing.expect_value(t, poll(&pool, img.ticket), Status.Phase)
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}

// The oracle maps each source texel forward, independently of the shader's
// inverse lookup. The negative origin cuts off one column. The inner clip
// removes another column and the top and bottom rows.
@(test)
test_region_real_orientations_and_retry :: proc(t: ^testing.T) {
	rig: Rig
	if !testing.expect(t, rig_setup(&rig, {9, 9})) {return}
	defer rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 1), Status.Ok) {return}

	for fallback in ([2]bool{false, true}) {
		for code in 0 ..< 8 {
			backing: Bytes_Backing
			releases := 0
			backing.released = &releases
			src: rawptr
			if fallback {
				src = make_bytes_buffer(&backing, 7, 5, 48)
			} else {
				src = make_surface_buffer(7, 5)
			}
			if !testing.expect(t, src != nil) {return}
			img, st := acquire(&pool, Buffer(src), .Allow_Copy)
			CFRelease(src)
			if !testing.expect_value(t, st, Status.Ok) {return}
			testing.expect_value(t, img.path, Path.Copy if fallback else Path.Direct)
			if !testing.expect(t, rig_frame(&rig)) {return}
			cmd, target := gt.handle(&rig.k), gt.target(&rig.c)
			w, h := 7, 5
			if code % 2 == 1 {w, h = h, w}
			reg := Region{{-1, 1, i64(w), i64(h)}, {1, 2, 0, i64(h-2)}, Orientation(code)}
			before := counters()
			encoded: bool
			st, encoded = draw_region(&pool, img.ticket, r, cmd, target, .Straight, reg)
			testing.expect(t, st == .Ok && !encoded)
			bad := reg
			bad.destination.x = max(i64)
			st, encoded = draw_region(&pool, img.ticket, r, cmd, target, .Straight, bad)
			testing.expect(t, st == .Overflow && !encoded)
			st, encoded = draw_region(&pool, img.ticket, r, cmd, nil, .Straight, reg)
			testing.expect(t, st == .Input && !encoded)
			testing.expect(t, counters() == before)
			reg.clip.width = i64(w)
			st, encoded = draw_region(&pool, img.ticket, r, cmd, target, .Straight, reg)
			if !testing.expect(t, st == .Ok && encoded) {return}
			st, encoded = draw_region(&pool, img.ticket, r, cmd, target, .Straight, reg)
			testing.expect(t, st == .Phase && !encoded)
			after := counters()
			testing.expect(t, after.draw_requests == before.draw_requests + 1 && after.draw_calls == before.draw_calls + 1)
			testing.expect(t, after.encoder_begins == before.encoder_begins + 1 && after.encoder_ends == before.encoder_ends + 1)
			testing.expect(t, after.command_retained == before.command_retained + 1)
			if !testing.expect_value(t, gt.stage_bgra(&rig.k, rig.size), gt.Status.Ok) {return}
			if !testing.expect(t, gt.commit(&rig.k) == .Ok && gt.wait(&rig.k) == .Ok) {return}
			got, read := gt.take_bgra(&rig.k)
			defer delete(got)
			if !testing.expect(t, read == .Ok && len(got) == 9*9*4) {return}
			testing.expect_value(t, gt.close(&rig.k), gt.Status.Ok)
			rig.live = false
			testing.expect_value(t, poll(&pool, img.ticket), Status.Ok)
			if fallback {
				testing.expect_value(t, releases, int(1))
				delete(backing.data)
			}

			want: [9*9][4]u8
			for &px in want {px = {191, 128, 64, 255}}
			for sy in 0 ..< 5 {
				for sx in 0 ..< 7 {
					x, y := sx, sy
					if code >= 4 {x = 6-x}
					bh := 5
					for _ in 0 ..< code%4 {
						x, y = bh-1-y, x
						bh = 12-bh
					}
					x -= 1
					y += 1
					if x >= 1 && y >= 2 && y < h {
						want[y*9+x] = pattern(sx, sy, 7, 5, 255)
					}
				}
			}
			for px, i in want {
				for channel in 0 ..< 4 {
					if !testing.expect_value(t, got[4*i+channel], px[channel]) {
						fmt.eprintfln("region code=%d copy=%v pixel=%d,%d channel=%d", code, fallback, i%9, i/9, channel)
						return
					}
				}
			}
		}
	}
	testing.expect_value(t, destroy(&pool), Status.Ok)
	balanced(t, counters())
}
