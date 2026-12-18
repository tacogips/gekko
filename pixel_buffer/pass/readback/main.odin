#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:mem"
import "base:runtime"
import "core:thread"
import gpu "../../../gpu"
import gt "../../../gputest"
import pb "../.."

Probe :: struct {
	r: ^gpu.Renderer,
	cell: ^pb.Pass_Cell,
	id: pb.Pass_ID,
	mode: int,
	calls: int,
	pool: pb.Pool,
	ticket: pb.Ticket,
	pool2: pb.Pool,
	ticket2: pb.Ticket,
	old_ticket: pb.Ticket,
	foreign_r: ^gpu.Renderer,
	worker_ok: bool,
	release_ok: bool,
	release_pool_ok: bool,
	released_during_destroy: bool,
	release_stage: int,
	alias_ticket: pb.Ticket,
	alias_clip_empty: bool,
	alias_ok: bool,
	completed_ok: bool,
	completed_target: ^gpu.Target,
}

worker_probe :: proc(th: ^thread.Thread) {
	p := (^Probe)(th.data)
	ok := pb.with_pass(nil, nil, nil, {}, nil, nil) == .Owner
	ok = ok && pb.paint_in_pass(p.cell, p.id, p.r, paint, p) == .Owner
	st, issued := pb.draw_region_in_pass(p.cell, p.id, p.r, &p.pool, p.ticket, .Straight, {})
	ok = ok && st == .Owner && !issued
	p.worker_ok = ok
}

release_reentry :: proc "c" (user, base: rawptr) {
	context = runtime.default_context()
	p := (^Probe)(user)
	// Stage 0: direct caller release inside the pass (tls_in_pass).
	// Stage 1: pool cancel releasing its retain (tls_in_pool).
	// Stage 2: pool destroy must refuse (Busy) while the slot is live, so
	// the callback must not fire during destroy; it fires on the cancel
	// that follows, proving the pool retain survived the destroy attempt.
	busy := pb.with_pass(nil, nil, nil, {}, nil, nil) == .Busy
	switch p.release_stage {
	case 1: p.release_pool_ok = busy
	case 2: p.released_during_destroy = true
	case: p.release_ok = busy
	}
}

saved_allocator: runtime.Allocator
reentry_probed: bool
reentry_result: pb.Status

reentry_alloc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_mem: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	if !reentry_probed {
		reentry_probed = true
		reentry_result = pb.with_pass(nil, nil, nil, {}, nil, nil)
	}
	return saved_allocator.procedure(saved_allocator.data, mode, size, alignment, old_mem, old_size, loc)
}

dummy_body :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	return .Ok
}

completed_probe :: proc(cmd: ^gpu.Command, user: rawptr) {
	p := (^Probe)(user)
	opts := pb.Pass_Options{pixels = {8, 6}, parent = {0, 0, 8, 6}, load = .Clear}
	ok := pb.with_pass(p.r, cmd, p.completed_target, opts, dummy_body, nil) == .Phase
	ok = ok && pb.paint_in_pass(p.cell, p.id, p.r, paint, p) == .Closed
	p.completed_ok = ok
}

// The pass target shares the Direct ticket's IOSurface; the draw must be
// rejected .Target whether visible or clipped away, leaving it Ready.
alias_body :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	p := (^Probe)(user)
	region := pb.Region{destination = {0, 0, 8, 6}, clip = {0, 0, 8, 6}}
	if p.alias_clip_empty {region.clip = {0, 0, 0, 6}}
	st, issued := pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.alias_ticket, .Straight, region)
	p.alias_ok = st == .Target && !issued
	return .Ok
}

paint :: proc(r: ^gpu.Renderer, enc: ^gpu.Encoder, pixels: [2]int, parent: gpu.Pixel_Box, user: rawptr) -> pb.Status {
	p := (^Probe)(user)
	require(pb.paint_in_pass(p.cell, p.id, r, nil, nil) == .Busy)
	p.calls += 1
	q := [1]gpu.Quad{{{0, 0, 8, 6}, {0, 0, 8, 6}, {0, 1, 0, 1}}}
	if p.calls == 2 {q[0].bounds.width = 2}
	gpu.emit_quads(r, enc, {8, 6}, pixels, q[:], nil)
	return .Ok
}

body :: proc(cell: ^pb.Pass_Cell, id: pb.Pass_ID, user: rawptr) -> pb.Status {
	p := (^Probe)(user)
	if p.cell != nil {
		require(p.cell == cell && id > p.id)
		require(pb.paint_in_pass(cell, p.id, p.r, paint, user) == .Stale)
	}
	p.cell, p.id = cell, id
	copy := cell^
	require(pb.paint_in_pass(&copy, id, p.r, paint, user) == .Owner)
	zero: pb.Pool
	require(pb.destroy(&zero) == .Busy)
	require(pb.init(&zero, p.r, 1) == .Busy)
	require(pb.with_pass(nil, nil, nil, {}, nil, nil) == .Busy)
	if p.mode == 2 {
		cell^ = 0
		return .Ok
	}
	if p.mode == 3 {
		require(pb.paint_in_pass(cell, id, p.r, nil, nil) == .Input)
		return .Device
	}
	if p.mode == 4 {
		require(pb.paint_in_pass(cell, id, p.r, paint, user) == .Ok)
		region := pb.Region{destination = {0, 0, 8, 6}, clip = {0, 0, 1, 1}}
		st, issued := pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.ticket, .Straight, region)
		require(st == .Ok && !issued)
		region.clip = {0, 0, 5, 6}
		st, issued = pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.ticket, .Straight, region)
		require(st == .Ok && issued)
		require(pb.cancel(&p.pool, p.ticket) == .Busy)
		require(pb.poll(&p.pool, p.ticket) == .Busy)
	}
	if p.mode == 5 {
		// Joined worker while main holds the live borrow: all Owner, scope intact.
		th := thread.create(worker_probe)
		th.data = p
		thread.start(th)
		thread.join(th)
		thread.destroy(th)
		require(p.worker_ok)
		// Legacy pool operations and a second pool are excluded during the pass.
		src := blue_source()
		_, ast := pb.acquire(&p.pool, pb.Buffer(src), .Allow_Copy)
		CFRelease(src)
		require(ast == .Busy)
		require(pb.draw(&p.pool, p.ticket, p.r, nil, nil, .Straight) == .Busy)
		lst, lissued := pb.draw_region(&p.pool, p.ticket, p.r, nil, nil, .Straight, {})
		require(lst == .Busy && !lissued)
		require(pb.destroy(&p.pool2) == .Busy)
		src2 := blue_source()
		_, ast2 := pb.acquire(&p.pool2, pb.Buffer(src2), .Allow_Copy)
		CFRelease(src2)
		require(ast2 == .Busy)
		// CoreVideo release callback reentry during the pass is Busy.
		mem := make([]u8, 8*6*4)
		buf: rawptr
		require(CVPixelBufferCreateWithBytes(nil, 8, 6, 0x42475241, rawptr(&mem[0]), 32, rawptr(release_reentry), rawptr(p), nil, &buf) == 0)
		CFRelease(buf)
		delete(mem)
		require(p.release_ok)
		// Visible draw, then early error return; sibling stays Bound.
		region := pb.Region{destination = {0, 0, 8, 6}, clip = {0, 0, 8, 6}}
		st, issued := pb.draw_region_in_pass(cell, id, p.r, &p.pool, p.ticket, .Straight, region)
		require(st == .Ok && issued)
		require(pb.cancel(&p.pool, p.ticket) == .Busy)
		return .Input
	}
	if p.mode == 6 {
		// Foreign same-device renderer is Owner for paint; live scope intact.
		require(pb.paint_in_pass(cell, id, p.foreign_r, paint, user) == .Owner)
		return pb.paint_in_pass(cell, id, p.r, paint, user)
	}
	if p.mode == 7 {
		// Visible draw on the replacement pool first (a latched gate error
		// would bar later children), then the foreign pre-replacement ticket
		// is rejected Owner before its empty clip can skip.
		region := pb.Region{destination = {0, 0, 8, 6}, clip = {0, 0, 8, 6}}
		st, issued := pb.draw_region_in_pass(cell, id, p.r, &p.pool2, p.ticket2, .Straight, region)
		require(st == .Ok && issued)
		region.clip = {0, 0, 0, 6}
		st, issued = pb.draw_region_in_pass(cell, id, p.r, &p.pool2, p.old_ticket, .Straight, region)
		require(st == .Owner && !issued)
		return .Ok
	}
	return pb.paint_in_pass(cell, id, p.r, paint, user)
}

run :: proc(f: ^gt.Fixture, p: ^Probe, mode: int) {
	p.mode, p.calls = mode, 0
	c: gt.Color
	k: gt.Command
	o := pb.Pass_Options{pixels = {8, 6}, parent = {1, 2, 6, 5}, load = .Clear, clear = {1, 0, 0, 1}}
	if mode == 1 || mode == 3 {o.parent = {}}
	require(gt.make_color(f, &c, o.pixels, .Shared) == .Ok)
	defer gt.release_color(&c)
	require(gt.begin(f, &k, &c, o.pixels) == .Ok)
	if mode == 4 || mode == 5 {
		src := blue_source()
		img, acquired := pb.acquire(&p.pool, pb.Buffer(src), .Allow_Copy)
		CFRelease(src)
		require(acquired == .Ok)
		p.ticket = img.ticket
	}
	if mode == 7 {
		src := blue_source()
		old_img, ost := pb.acquire(&p.pool2, pb.Buffer(src), .Allow_Copy)
		CFRelease(src)
		require(ost == .Ok)
		p.old_ticket = old_img.ticket
		require(pb.cancel(&p.pool2, p.old_ticket) == .Ok)
		require(pb.destroy(&p.pool2) == .Ok)
		require(pb.init(&p.pool2, p.r, 1) == .Ok)
		src2 := blue_source()
		img2, nst := pb.acquire(&p.pool2, pb.Buffer(src2), .Allow_Copy)
		CFRelease(src2)
		require(nst == .Ok)
		p.ticket2 = img2.ticket
	}
	if mode == 5 {
		saved_allocator = context.allocator
		reentry_probed = false
		pool3: pb.Pool
		custom := runtime.Allocator{procedure = reentry_alloc}
		require(pb.init(&pool3, p.r, 1, custom) == .Ok)
		require(reentry_probed && reentry_result == .Busy)
		// A vacant pool releases its native state through the same allocator.
		reentry_probed = false
		require(pb.destroy(&pool3) == .Ok)
		require(reentry_probed && reentry_result == .Busy)
		// Release callbacks inside legacy pool operations: the pool holds
		// the only remaining retain. Cancel (stage 1) releases it with
		// tls_in_pool set, so reentry observes Busy. Destroy (stage 2)
		// cannot release it: apply_destroy rejects Busy while any slot is
		// live, so destroy must refuse without firing the callback, the
		// following cancel then fires it (Busy), and destroy succeeds
		// once the slot is vacant. A destroy that force-retired the slot
		// would fire the callback during destroy and fail the Busy and
		// not-fired requires below.
		for stage in 1 ..= 2 {
			p.release_stage = stage
			mem := make([]u8, 8*6*4)
			buf: rawptr
			require(CVPixelBufferCreateWithBytes(nil, 8, 6, 0x42475241, rawptr(&mem[0]), 32, rawptr(release_reentry), rawptr(p), nil, &buf) == 0)
			// Dedicated probe pool: p.pool's only slot holds p.ticket.
			probe_pool: pb.Pool
			require(pb.init(&probe_pool, p.r, 1) == .Ok)
			img, ast := pb.acquire(&probe_pool, pb.Buffer(buf), .Allow_Copy)
			require(ast == .Ok)
			CFRelease(buf)
			if stage == 1 {
				p.release_pool_ok = false
				require(pb.cancel(&probe_pool, img.ticket) == .Ok)
				require(p.release_pool_ok)
				require(pb.destroy(&probe_pool) == .Ok)
			} else {
				p.released_during_destroy = false
				require(pb.destroy(&probe_pool) == .Busy)
				require(!p.released_during_destroy)
				p.release_pool_ok = false
				p.release_stage = 1
				require(pb.cancel(&probe_pool, img.ticket) == .Ok)
				require(p.release_pool_ok)
				p.release_stage = 2
				require(pb.destroy(&probe_pool) == .Ok)
				require(!p.released_during_destroy)
			}
			delete(mem)
		}
		p.release_stage = 0
	}
	if mode == 6 {
		require(pb.with_pass(p.foreign_r, gt.handle(&k), gt.target(&c), o, body, p) == .Device)
		for kind in 0 ..< 5 {
			bad := bad_target(p.r, kind)
			require(pb.with_pass(p.r, gt.handle(&k), bad, o, body, p) == .Target)
			gpu.release_texture(&bad)
		}
		view, view_parent := bad_target_view(p.r)
		require(view != nil && view_parent != nil)
		require(pb.with_pass(p.r, gt.handle(&k), view, o, body, p) == .Target)
		gpu.release_texture(&view)
		gpu.release_texture(&view_parent)
		buffered := bad_target(p.r, 6)
		require(buffered != nil && buffered->buffer() != nil)
		require(pb.with_pass(p.r, gt.handle(&k), buffered, o, body, p) == .Target)
		gpu.release_texture(&buffered)
		bad_opts := o
		bad_opts.pixels = {4, 6}
		require(pb.with_pass(p.r, gt.handle(&k), gt.target(&c), bad_opts, body, p) == .Target)
		// IOSurface aliasing: a RenderTarget texture on the Direct source's
		// own surface opens a pass, but drawing that ticket into it is
		// rejected .Target, visible or clipped away, and stays Ready.
		src := surface(8, 6)
		require(src != nil)
		img, ast := pb.acquire(&p.pool, pb.Buffer(src))
		require(ast == .Ok && img.path == .Direct)
		p.alias_ticket = img.ticket
		alias_tex := alias_target(p.r, CVPixelBufferGetIOSurface(src))
		CFRelease(src)
		for empty in 0 ..< 2 {
			p.alias_clip_empty = empty == 1
			p.alias_ok = false
			before_alias := pb.counters()
			require(pb.with_pass(p.r, gt.handle(&k), alias_tex, o, alias_body, p) == .Target)
			require(p.alias_ok)
			after_alias := pb.counters()
			require(after_alias.encoder_begins == before_alias.encoder_begins+1)
			require(after_alias.encoder_ends == before_alias.encoder_ends+1)
			require(after_alias.command_retained == before_alias.command_retained)
			require(after_alias.draw_calls == before_alias.draw_calls)
		}
		gpu.release_texture(&alias_tex)
		require(pb.cancel(&p.pool, p.alias_ticket) == .Ok)
	}
	start := pb.counters()
	st := pb.with_pass(p.r, gt.handle(&k), gt.target(&c), o, body, p)
	require(pb.paint_in_pass(p.cell, p.id, p.r, paint, p) == .Closed)
	end := pb.counters()
	require(end.encoder_begins == start.encoder_begins+1 && end.encoder_ends == start.encoder_ends+1)
	require(end.command_retained == start.command_retained+u64(mode == 4 || mode == 5 || mode == 7))
	require(end.draw_calls == start.draw_calls+u64(mode == 4 || mode == 5 || mode == 7))
	require(p.calls == int(mode == 0)+2*int(mode == 4)+int(mode == 6))
	if mode == 2 || mode == 3 || mode == 5 || mode == 7 {
		require(st == (mode == 2 ? pb.Status.Stale : mode == 7 ? pb.Status.Owner : pb.Status.Input))
		require(gt.discard(&k) == .Ok)
		if mode == 5 {
			require(pb.cancel(&p.pool, p.ticket) == .Ok)
			require(pb.counters().command_released == start.command_released+1)
		}
		if mode == 7 {
			require(pb.cancel(&p.pool2, p.ticket2) == .Ok)
			require(pb.counters().command_released == start.command_released+1)
			require(pb.destroy(&p.pool2) == .Ok)
		}
		return
	}
	require(st == .Ok)
	require(gt.stage_bgra(&k, o.pixels) == .Ok)
	require(gt.commit(&k) == .Ok && gt.wait(&k) == .Ok)
	if mode == 6 {
		p.completed_target = gt.target(&c)
		require(gt.with_completed_command(&k, completed_probe, p) == .Ok)
		require(p.completed_ok)
	}
	defer gt.close(&k)
	if mode == 4 {
		require(pb.poll(&p.pool, p.ticket) == .Ok)
		require(pb.counters().command_released == start.command_released+1)
	}
	data, status := gt.take_bgra(&k)
	require(status == .Ok && len(data) == 8*6*4)
	defer delete(data)
	for y in 0 ..< 6 {
		for x in 0 ..< 8 {
			i := (y*8+x)*4
			inside := (mode == 0 || mode == 4 || mode == 6) && x >= 1 && x < 6 && y >= 2 && y < 5
			blue := inside && mode == 4 && x >= 2 && x < 5
			green := inside && !blue
			require(data[i] == (blue ? 255 : 0) && data[i+3] == 255)
			require(data[i+1] == (green ? 255 : 0) && data[i+2] == (inside ? 0 : 255))
		}
	}
}

main :: proc() {
	saved := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, saved)
	context.allocator = mem.tracking_allocator(&track)
	pb.reset_counters()
	f: gt.Fixture
	init_status := gt.init(&f)
	if init_status != .Ok {fmt.eprintln("fixture initialization failed:", init_status)}
	require(init_status == .Ok)
	f2: gt.Fixture
	require(gt.init(&f2) == .Ok)
	defer gt.destroy(&f2)
	p := Probe{r = gt.renderer(&f), foreign_r = gt.renderer(&f2)}
	require(pb.init(&p.pool, p.r, 1) == .Ok)
	require(pb.init(&p.pool2, p.r, 1) == .Ok)
	for mode in ([9]int{0, 1, 2, 3, 0, 4, 5, 6, 7}) {run(&f, &p, mode)}
	require(pb.destroy(&p.pool) == .Ok)
	ok := run_matrix(&f)
	require(gt.destroy(&f) == .Ok)
	// Idle use after owner teardown: Closed without following freed owners.
	require(pb.paint_in_pass(p.cell, p.id, p.r, paint, &p) == .Closed)
	st_closed, issued_closed := pb.draw_region_in_pass(p.cell, p.id, p.r, nil, {}, .Straight, {})
	require(st_closed == .Closed && !issued_closed)
	c := pb.counters()
	require(c.input_retained == c.input_released && c.command_retained == c.command_released)
	require(c.wrapper_made == c.wrapper_released && c.upload_made == c.upload_released)
	require(c.cache_made == c.cache_released && c.device_retained == c.device_released)
	require(c.state_made == c.state_released && c.pipelines_made == c.pipelines_released)
	require(c.locks == c.unlocks && c.staging_alloc == c.staging_release)
	require(c.staging_bytes_allocated == c.staging_bytes_released)
	require(len(track.allocation_map) == 0)
	context.allocator = saved
	mem.tracking_allocator_destroy(&track)
	n := gt.native_counts(&f)
	require(n.commands_made == n.commands_released && n.textures_made == n.textures_released)
	require(n.buffers_made == n.buffers_released && n.descriptors_made == n.descriptors_freed)
	require(n.encoders_opened == n.encoders_ended && n.blits_opened == n.blits_ended)
	if !ok {os.exit(1)}
	require(n.commands_made == 265 && n.encoders_opened == 256 && n.blits_opened == 261)
	require(n.submits == 261 && n.waits == 261)
	// Each matrix case encodes a background then a shared pass. Two
	// alias probes open their own pass before rejecting the source.
	expected := 2*256 + 9 + 2
	require(c.encoder_begins == u64(expected) && c.encoder_ends == u64(expected))
	fmt.println("balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0")
	fmt.println("scoped pass: 9 scopes plus 2 alias probes, 240 pixels, paint/video/paint, 4 discarded commands")
}

require :: proc(ok: bool, loc := #caller_location) {
	if !ok {panic("readback failure", loc)}
}
