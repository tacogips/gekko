#+test
#+build darwin
package gekko_pixel_buffer

// Same-package internal tests for draw_layers: private fault seams, source-target
// aliasing (including Linear Copy staging_buf), fault non-consumption, pool/owner/reentry
// guards, zero transient Odin allocations, and balanced counters.

import "base:runtime"
import "core:mem"
import ObjC "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import "core:testing"
import "core:thread"
import MTL "vendor:darwin/Metal"
import "../gpu"
import gt "../gputest"
import dec "decisions"

// Shared package-private helper for runtime Metal validation class inspection
// (used by both batch_test.odin and test_benchmark_batch in benchmark_test.odin
// so benchmark_test.odin needs no ObjC import that would be unused under -vet when
// PIXEL_BUFFER_BATCH_BENCH=false).
@(private)
batch_objc_class_name :: proc(obj: rawptr) -> string {
	if obj == nil {return "<nil>"}
	return string(ObjC.class_getName(ObjC.object_getClass(ObjC.id(obj))))
}

// Runs `fn` inside a fresh Objective-C autorelease pool so benchmark rounds and pool
// teardown drain Metal/CoreVideo autoreleased temporaries before sampling gt.memory().
@(private)
batch_with_autorelease :: proc(fn: proc(rawptr), user: rawptr) {
	NS.scoped_autoreleasepool()
	if fn != nil {fn(user)}
}

@(private = "file")
Batch_Rig :: struct {
	f:    gt.Fixture,
	c:    gt.Color,
	k:    gt.Command,
	size: [2]int,
	live: bool,
}

@(private = "file")
batch_rig_setup :: proc(r: ^Batch_Rig, size: [2]int) -> bool {
	if gt.init(&r.f) != .Ok {return false}
	if gt.make_color(&r.f, &r.c, size, .Shared) != .Ok {
		gt.destroy(&r.f)
		return false
	}
	r.size = size
	return true
}

@(private = "file")
batch_rig_frame :: proc(r: ^Batch_Rig) -> bool {
	if gt.begin(&r.f, &r.k, &r.c, r.size) != .Ok {return false}
	r.live = true
	if _, st := gt.open(&r.k, .Clear, gpu.Clear_Color{0.2, 0.4, 0.6, 1}); st != .Ok {return false}
	return gt.end(&r.k) == .Ok
}

@(private = "file")
batch_rig_submit :: proc(r: ^Batch_Rig) -> bool {
	if gt.commit(&r.k) != .Ok {return false}
	if gt.wait(&r.k) != .Ok {return false}
	ok := gt.close(&r.k) == .Ok
	r.live = false
	return ok
}

@(private = "file")
batch_rig_teardown :: proc(r: ^Batch_Rig) {
	if r.live {gt.discard(&r.k)}
	gt.release_color(&r.c)
	gt.destroy(&r.f)
}

@(private = "file")
batch_balanced :: proc(t: ^testing.T, c: Counters) {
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
	testing.expect_value(t, c.staging_alloc, c.staging_release)
	testing.expect_value(t, c.staging_bytes_allocated, c.staging_bytes_released)
}

@(private = "file")
full_region :: proc(size: [2]int, orient: Orientation = .Identity) -> Region {
	r := Pixel_Rect{0, 0, i64(size.x), i64(size.y)}
	return Region{destination = r, clip = r, orientation = orient}
}

@(private = "file")
empty_region :: proc(size: [2]int, orient: Orientation = .Identity) -> Region {
	return Region{
		destination = Pixel_Rect{0, 0, i64(size.x), i64(size.y)},
		clip        = Pixel_Rect{i64(size.x), 0, 2, 2},
		orientation = orient,
	}
}

@(private = "file")
Reentry_Ctx :: struct {
	data:   []u8,
	pool:   ^Pool,
	r:      ^gpu.Renderer,
	cmd:    ^gpu.Command,
	target: ^gpu.Target,
	layer:  Layer,
	status: Status,
	result: Batch_Result,
	calls:  int,
}

@(private = "file")
reentry_release_cb :: proc "c" (refcon, base: rawptr) {
	ctx := (^Reentry_Ctx)(refcon)
	context = runtime.default_context()
	ls := [1]Layer{ctx.layer}
	ctx.status, ctx.result = draw_layers(ctx.pool, ctx.r, ctx.cmd, ctx.target, ls[:])
	ctx.calls += 1
}

@(private = "file")
Thread_Call :: struct {
	pool:   ^Pool,
	r:      ^gpu.Renderer,
	cmd:    ^gpu.Command,
	target: ^gpu.Target,
	layer:  Layer,
	status: Status,
	result: Batch_Result,
}

@(test)
test_batch_pool_owner_thread_closed_and_reentry :: proc(t: ^testing.T) {
	rig: Batch_Rig
	if !testing.expect(t, batch_rig_setup(&rig, {8, 8})) {return}
	defer batch_rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)

	// Nil pool -> .Owner; zero/closed pool -> .Closed.
	dummy := [1]Layer{{ticket = {1, 1, 0}, alpha = .Straight, region = full_region(rig.size)}}
	st, res := draw_layers(nil, r, cmd, target, dummy[:])
	testing.expect(t, st == .Owner && res == Batch_Result{})

	pool: Pool
	st, res = draw_layers(&pool, r, cmd, target, dummy[:])
	testing.expect(t, st == .Closed && res == Batch_Result{})

	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	src := make_surface_buffer(8, 8)
	if !testing.expect(t, src != nil) {return}
	img, ast := acquire(&pool, Buffer(src))
	CFRelease(src)
	testing.expect_value(t, ast, Status.Ok)
	valid := [1]Layer{{ticket = img.ticket, alpha = .Straight, region = full_region(rig.size)}}

	// Copied/moved pool -> .Owner.
	copied := pool
	st, res = draw_layers(&copied, r, cmd, target, valid[:])
	testing.expect(t, st == .Owner && res == Batch_Result{})

	// Wrong thread -> .Owner.
	tc := Thread_Call{pool = &pool, r = r, cmd = cmd, target = target, layer = valid[0]}
	th := thread.create_and_start_with_poly_data(&tc, proc(c: ^Thread_Call) {
		ls := [1]Layer{c.layer}
		c.status, c.result = draw_layers(c.pool, c.r, c.cmd, c.target, ls[:])
	})
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, tc.status == .Owner && tc.result == Batch_Result{})

	// Reentry inside CV release callback during cancel -> .Busy.
	pitch := 8 * 4
	rctx := Reentry_Ctx {
		data   = make([]u8, pitch * 8),
		pool   = &pool,
		r      = r,
		cmd    = cmd,
		target = target,
		layer  = valid[0],
	}
	defer delete(rctx.data)
	cb_buf: rawptr
	rc := CVPixelBufferCreateWithBytes(nil, 8, 8, FOURCC_BGRA, raw_data(rctx.data), uint(pitch),
		rawptr(reentry_release_cb), &rctx, nil, &cb_buf)
	if !testing.expect(t, rc == 0 && cb_buf != nil) {return}
	cb_img, cb_st := acquire(&pool, Buffer(cb_buf), .Allow_Copy)
	CFRelease(cb_buf)
	testing.expect_value(t, cb_st, Status.Ok)
	// Cancelling cb_img drops the pool's last CVPixelBuffer reference inside enter(&pool),
	// invoking reentry_release_cb which calls draw_layers(&pool, ...) and must see .Busy.
	testing.expect_value(t, cancel(&pool, cb_img.ticket), Status.Ok)
	testing.expect_value(t, rctx.calls, 1)
	testing.expect(t, rctx.status == .Busy && rctx.result == Batch_Result{})

	// Clean up.
	testing.expect_value(t, cancel(&pool, img.ticket), Status.Ok)
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, destroy(&pool), Status.Ok)
	batch_balanced(t, counters())
}

@(test)
test_batch_frame_guards_and_alias_precedence :: proc(t: ^testing.T) {
	rig: Batch_Rig
	if !testing.expect(t, batch_rig_setup(&rig, {8, 8})) {return}
	defer batch_rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 2), Status.Ok) {return}
	src0 := make_surface_buffer(8, 8)
	src1 := make_surface_buffer(8, 8)
	img0, st0 := acquire(&pool, Buffer(src0))
	img1, st1 := acquire(&pool, Buffer(src1))
	CFRelease(src0)
	CFRelease(src1)
	testing.expect(t, st0 == .Ok && st1 == .Ok)

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)
	l0 := Layer{ticket = img0.ticket, alpha = .Straight, region = full_region(rig.size)}
	l1 := Layer{ticket = img1.ticket, alpha = .Premultiplied, region = full_region(rig.size)}

	// Priority 4: count 0 and count > capacity -> .Input (even with nil handles or device_mixup).
	faults.device_mixup = true
	st, res := draw_layers(&pool, nil, nil, nil, nil)
	testing.expect(t, st == .Input && res == Batch_Result{})
	three := [3]Layer{l0, l1, l0}
	st, res = draw_layers(&pool, nil, nil, nil, three[:])
	testing.expect(t, st == .Input && res == Batch_Result{})
	faults.device_mixup = false

	// Priority 5: nil r / cmd / target -> .Input.
	one := [1]Layer{l0}
	st, res = draw_layers(&pool, nil, cmd, target, one[:])
	testing.expect(t, st == .Input && res == Batch_Result{})
	st, res = draw_layers(&pool, r, nil, target, one[:])
	testing.expect(t, st == .Input && res == Batch_Result{})
	st, res = draw_layers(&pool, r, cmd, nil, one[:])
	testing.expect(t, st == .Input && res == Batch_Result{})

	// Priority 6: unready renderer and faults.device_mixup -> .Device.
	unready: gpu.Renderer
	st, res = draw_layers(&pool, &unready, cmd, target, one[:])
	testing.expect(t, st == .Device && res == Batch_Result{})
	faults.device_mixup = true
	st, res = draw_layers(&pool, r, cmd, target, one[:])
	testing.expect(t, st == .Device && res == Batch_Result{})
	faults.device_mixup = false

	// Priority 8: target texture view (parentTexture != nil), wrong pixel format, and buffer-backed target -> .Target.
	n := native_of(&pool)
	testing.expect_value(t, observe_frame(n, r, cmd, target, nil), dec.Draw_Fail.None)
	view := target->newTextureViewWithPixelFormat(.BGRA8Unorm)
	defer if view != nil {view->release()}
	if testing.expect(t, view != nil) {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(view), one[:])
		testing.expect(t, st == .Target && res == Batch_Result{})
	}
	rgba_td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 8, 8, false)
	rgba_td->setUsage({.RenderTarget, .ShaderRead})
	rgba_td->setStorageMode(.Shared)
	rgba_tex := n.device->newTextureWithDescriptor(rgba_td)
	defer if rgba_tex != nil {rgba_tex->release()}
	if testing.expect(t, rgba_tex != nil) {
		// Exercises observe_frame fast-path fallback when gpu.check_overlay != .None.
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(rgba_tex), one[:])
		testing.expect(t, st == .Target && res == Batch_Result{})
		testing.expect_value(t, observe_frame(n, r, cmd, (^gpu.Target)(rgba_tex), nil), dec.Draw_Fail.Target)
	}
	arr_td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 8, 8, false)
	arr_td->setTextureType(._2DArray)
	arr_td->setArrayLength(2)
	arr_td->setUsage({.RenderTarget, .ShaderRead})
	arr_td->setStorageMode(.Shared)
	arr_tex := n.device->newTextureWithDescriptor(arr_td)
	defer if arr_tex != nil {arr_tex->release()}
	if testing.expect(t, arr_tex != nil) {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(arr_tex), one[:])
		testing.expect(t, st == .Target && res == Batch_Result{})
		testing.expect_value(t, observe_frame(n, r, cmd, (^gpu.Target)(arr_tex), nil), dec.Draw_Fail.Target)
	}
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 64, 4, false)
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Shared)
	backing := n.device->newBufferWithLength(NS.UInteger(256 * 4), {})
	if testing.expect(t, backing != nil) {
		bt := backing->newTextureWithDescriptor(td, 0, 256)
		if testing.expect(t, bt != nil) {
			st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(bt), one[:])
			testing.expect(t, st == .Target && res == Batch_Result{})
			bt->release()
		}
		backing->release()
	}

	// Priority 7: submitted/completed command -> .Phase (before gt.close releases cmd),
	// strictly beating Priority 8 invalid target view / wrong pixel format, while Priority 6 beats Priority 7.
	testing.expect_value(t, gt.commit(&rig.k), gt.Status.Ok)
	st, res = draw_layers(&pool, r, cmd, target, one[:])
	testing.expect(t, st == .Phase && res == Batch_Result{})
	if view != nil {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(view), one[:])
		testing.expect(t, st == .Phase && res == Batch_Result{})
	}
	if rgba_tex != nil {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(rgba_tex), one[:])
		testing.expect(t, st == .Phase && res == Batch_Result{})
	}
	if arr_tex != nil {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(arr_tex), one[:])
		testing.expect(t, st == .Phase && res == Batch_Result{})
	}
	faults.device_mixup = true
	st, res = draw_layers(&pool, r, cmd, target, one[:])
	testing.expect(t, st == .Device && res == Batch_Result{})
	faults.device_mixup = false
	testing.expect_value(t, gt.wait(&rig.k), gt.Status.Ok)
	st, res = draw_layers(&pool, r, cmd, target, one[:])
	testing.expect(t, st == .Phase && res == Batch_Result{})
	if rgba_tex != nil {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(rgba_tex), one[:])
		testing.expect(t, st == .Phase && res == Batch_Result{})
	}
	if arr_tex != nil {
		st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(arr_tex), one[:])
		testing.expect(t, st == .Phase && res == Batch_Result{})
	}
	testing.expect_value(t, gt.close(&rig.k), gt.Status.Ok)
	rig.live = false

	// Zero encoders opened across all rejections; tickets still Ready.
	testing.expect_value(t, counters().encoder_begins, u64(0))
	testing.expect_value(t, counters().draw_calls, u64(0))
	testing.expect_value(t, counters().command_retained, u64(0))
	testing.expect_value(t, cancel(&pool, img0.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, img1.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	batch_balanced(t, counters())
}

@(test)
test_batch_source_faults_aliases_and_non_consumption :: proc(t: ^testing.T) {
	rig: Batch_Rig
	if !testing.expect(t, batch_rig_setup(&rig, {8, 8})) {return}
	defer batch_rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 4), Status.Ok) {return}
	n := native_of(&pool)

	src0 := make_surface_buffer(8, 8)
	src1 := make_surface_buffer(8, 8)
	var_b: Bytes_Backing
	copy_buf := make_bytes_buffer(&var_b, 8, 8, 8 * 4 + 16)
	defer delete(var_b.data)
	img0, st0 := acquire(&pool, Buffer(src0))
	img1, st1 := acquire(&pool, Buffer(src1))
	img2, st2 := acquire(&pool, Buffer(copy_buf), .Allow_Copy)
	CFRelease(copy_buf)
	testing.expect(t, st0 == .Ok && st1 == .Ok && st2 == .Ok)
	testing.expect_value(t, img2.path, Path.Copy)

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)
	vis0 := Layer{ticket = img0.ticket, alpha = .Straight, region = full_region(rig.size)}
	vis1 := Layer{ticket = img1.ticket, alpha = .Straight, region = full_region(rig.size)}
	vis2 := Layer{ticket = img2.ticket, alpha = .Premultiplied, region = full_region(rig.size)}

	// 1. faults.layer_source_device = 2 -> layer 1 fails with .Device, 0 encoders, ledger unchanged.
	faults.layer_source_device = 2
	pair := [2]Layer{vis0, vis1}
	st, res := draw_layers(&pool, r, cmd, target, pair[:])
	testing.expect(t, st == .Device && res == Batch_Result{})
	testing.expect_value(t, faults.layer_source_device, 0)
	testing.expect_value(t, counters().encoder_begins, u64(0))
	testing.expect_value(t, poll(&pool, img0.ticket), Status.Phase)
	testing.expect_value(t, poll(&pool, img1.ticket), Status.Phase)

	// 2. Source-target alias: Direct IOSurface ID match on first, later, and clipped-empty layer.
	cache := make_usage_cache(rawptr(n.device))
	if !testing.expect(t, cache != nil) {return}
	wrap1, alias_tex1 := map_target(cache, src1, 8, 8)
	defer {
		if wrap1 != nil {CFRelease(wrap1)}
		CVMetalTextureCacheFlush(cache, 0)
		CFRelease(cache)
		CFRelease(src0)
		CFRelease(src1)
	}
	if !testing.expect(t, alias_tex1 != nil) {return}

	// Alias on first layer
	alias_first := [1]Layer{vis1}
	st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(alias_tex1), alias_first[:])
	testing.expect(t, st == .Target && res == Batch_Result{})
	// Alias on later layer (layer 0 clean, layer 1 aliases target)
	st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(alias_tex1), pair[:])
	testing.expect(t, st == .Target && res == Batch_Result{})
	// Alias on clipped-empty layer still rejected with .Target!
	hid_alias := [2]Layer{vis0, {ticket = img1.ticket, alpha = .Straight, region = empty_region(rig.size)}}
	st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(alias_tex1), hid_alias[:])
	testing.expect(t, st == .Target && res == Batch_Result{})
	// Identical texture pointer alias on layer 0
	own0 := (^gpu.Target)(n.leases[img0.ticket.slot].texture)
	testing.expect(t, source_aliases_target(&n.leases[img0.ticket.slot], own0))
	testing.expect_value(t, observe_layer_source(n, &n.leases[img0.ticket.slot], r, own0), dec.Draw_Fail.Target)

	// 3. Linear Copy staging_buf rootResource alias (on unified memory).
	copy_lease := &n.leases[img2.ticket.slot]
	if copy_lease.staging_buf != nil {
		td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 8, 8, false)
		td->setUsage({.RenderTarget, .ShaderRead})
		td->setStorageMode(.Shared)
		td->setCpuCacheMode(.WriteCombined)
		align := max(n.linear_align, u64(32))
		pitch := ((u64(8 * 4) + align - 1) / align) * align
		if u64(copy_lease.staging_buf->length()) >= pitch * 8 {
			alias_view := copy_lease.staging_buf->newTextureWithDescriptor(td, 0, NS.UInteger(pitch))
			if testing.expect(t, alias_view != nil) {
				testing.expect(t, source_aliases_target(copy_lease, (^gpu.Target)(alias_view)))
				testing.expect_value(t, observe_layer_source(n, copy_lease, r, (^gpu.Target)(alias_view)), dec.Draw_Fail.Target)
				// Through draw_layers as well (buffer-backed target is also rejected as .Target).
				st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(alias_view), []Layer{vis0, vis2})
				testing.expect(t, st == .Target && res == Batch_Result{})
				alias_view->release()
			}
		}
	}

	// 4. Fault non-consumption: arm faults.layer_source_device = 1 and confirm it stays 1
	//    across count, frame, 9a-9f (ticket/phase/dup/alpha), and 9i-9k (orient/dims/overflow) failures.
	// Prepare a Bound slot (img2) and a Vacant slot with matching gen for 9c/9d checks.
	src3 := make_surface_buffer(8, 8)
	img3, st3 := acquire(&pool, Buffer(src3))
	CFRelease(src3)
	testing.expect_value(t, st3, Status.Ok)
	testing.expect_value(t, cancel(&pool, img3.ticket), Status.Ok) // img3 is now Vacant with gen == 1

	st_b, res_b := draw_layers(&pool, r, cmd, target, []Layer{vis2})
	testing.expect(t, st_b == .Ok && res_b.encoded == 1)

	check_unconsumed :: proc(t: ^testing.T, label: string, pool: ^Pool, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, layers: []Layer, want: Status) {
		faults.layer_source_device = 1
		got, out := draw_layers(pool, r, cmd, target, layers)
		testing.expectf(t, got == want && out == Batch_Result{}, "%s: got (%v, %v), want (%v, {})", label, got, out, want)
		testing.expectf(t, faults.layer_source_device == 1, "%s: faults.layer_source_device was consumed (%d)", label, faults.layer_source_device)
		faults.layer_source_device = 0
	}

	// Priority 4: count 0 and count > capacity
	check_unconsumed(t, "count=0", &pool, r, cmd, target, nil, .Input)
	five := [5]Layer{vis0, vis1, vis0, vis1, vis0}
	check_unconsumed(t, "count>cap", &pool, r, cmd, target, five[:], .Input)

	// Priority 5-8: frame failures
	check_unconsumed(t, "nil target", &pool, r, cmd, nil, []Layer{vis0}, .Input)
	faults.device_mixup = true
	check_unconsumed(t, "device_mixup", &pool, r, cmd, target, []Layer{vis0}, .Device)
	faults.device_mixup = false
	bad_view := target->newTextureViewWithPixelFormat(.BGRA8Unorm)
	if testing.expect(t, bad_view != nil) {
		check_unconsumed(t, "bad target view", &pool, r, cmd, (^gpu.Target)(bad_view), []Layer{vis0}, .Target)
		bad_view->release()
	}

	// 9a-9f on layer 0 ahead of valid layer 1
	bad_owner := Layer{ticket = {img0.ticket.owner + 1, img0.ticket.generation, img0.ticket.slot}, alpha = .Straight, region = full_region(rig.size)}
	bad_stale := Layer{ticket = {img0.ticket.owner, img0.ticket.generation + 1, img0.ticket.slot}, alpha = .Straight, region = full_region(rig.size)}
	bad_vacant := Layer{ticket = img3.ticket, alpha = .Straight, region = full_region(rig.size)}
	bad_phase := vis2 // Bound
	bad_alpha := Layer{ticket = img0.ticket, alpha = Alpha(2), region = full_region(rig.size)}
	check_unconsumed(t, "9a owner", &pool, r, cmd, target, []Layer{bad_owner, vis1}, .Owner)
	check_unconsumed(t, "9b stale", &pool, r, cmd, target, []Layer{bad_stale, vis1}, .Stale)
	check_unconsumed(t, "9c vacant dup", &pool, r, cmd, target, []Layer{bad_vacant, vis1}, .Duplicate)
	check_unconsumed(t, "9d phase", &pool, r, cmd, target, []Layer{bad_phase, vis1}, .Phase)
	check_unconsumed(t, "9f alpha", &pool, r, cmd, target, []Layer{bad_alpha, vis1}, .Input)

	// 9e duplicate on layer 1 (layer 0 consumes 1 -> arm with 2 so layer 1 must NOT consume the 2nd)
	faults.layer_source_device = 2
	st, res = draw_layers(&pool, r, cmd, target, []Layer{vis0, vis0})
	testing.expect(t, st == .Duplicate && res == Batch_Result{})
	testing.expect_value(t, faults.layer_source_device, 1) // layer 0 decremented 2->1; layer 1 broke at 9e
	faults.layer_source_device = 0

	// 9i-9k geometry failures on layer 0 ahead of valid layer 1: layer 0 consumes 1 -> arm with 2
	// so layer 0 decrements 2->1, fails geometry, breaks, and layer 1 NEVER touches faults.layer_source_device!
	bad_ori := Layer{ticket = img0.ticket, alpha = .Straight, region = Region{{0, 0, 4, 4}, {0, 0, 4, 4}, Orientation(8)}}
	bad_dim := Layer{ticket = img0.ticket, alpha = .Straight, region = Region{{0, 0, 0, 4}, {0, 0, 4, 4}, .Identity}}
	bad_ovf := Layer{ticket = img0.ticket, alpha = .Straight, region = Region{{max(i64), 0, 1, 1}, {0, 0, 4, 4}, .Identity}}
	for tc in ([?]struct {
		name: string,
		l:    Layer,
		want: Status,
	}{
		{"9i orient", bad_ori, .Input},
		{"9j dims", bad_dim, .Dimensions},
		{"9k overflow", bad_ovf, .Overflow},
	}) {
		faults.layer_source_device = 2
		got, out := draw_layers(&pool, r, cmd, target, []Layer{tc.l, vis1})
		testing.expectf(t, got == tc.want && out == Batch_Result{}, "%s: got %v want %v", tc.name, got, tc.want)
		testing.expectf(t, faults.layer_source_device == 1, "%s: later layer consumed fault (%d)", tc.name, faults.layer_source_device)
		faults.layer_source_device = 0

		// Normal fast path (faults.layer_source_device == 0, check_geo_early == false):
		// layer 0 geometry failure (9i-9k) must still beat layer 1's source alias (.Target),
		// duplicate slot (.Duplicate), and foreign owner (.Owner).
		got_alias, out_alias := draw_layers(&pool, r, cmd, (^gpu.Target)(alias_tex1), []Layer{tc.l, vis1})
		testing.expectf(t, got_alias == tc.want && out_alias == Batch_Result{}, "%s vs alias: got %v want %v", tc.name, got_alias, tc.want)
		got_dup, out_dup := draw_layers(&pool, r, cmd, target, []Layer{tc.l, vis0})
		testing.expectf(t, got_dup == tc.want && out_dup == Batch_Result{}, "%s vs dup: got %v want %v", tc.name, got_dup, tc.want)
		got_own, out_own := draw_layers(&pool, r, cmd, target, []Layer{tc.l, bad_owner})
		testing.expectf(t, got_own == tc.want && out_own == Batch_Result{}, "%s vs owner: got %v want %v", tc.name, got_own, tc.want)
	}
	// Non-IOSurface shared target exercises the ta.surf == nil fast path in lease_aliases_target;
	// distinct IOSurface target exercises ta.surf != nil && ta.surf_id != src_id.
	testing.expect(t, !source_aliases_target(&n.leases[img0.ticket.slot], target))
	testing.expect_value(t, observe_layer_source(n, &n.leases[img0.ticket.slot], r, target), dec.Draw_Fail.None)
	testing.expect(t, !source_aliases_target(&n.leases[img0.ticket.slot], (^gpu.Target)(alias_tex1)))
	testing.expect_value(t, observe_layer_source(n, &n.leases[img0.ticket.slot], r, (^gpu.Target)(alias_tex1)), dec.Draw_Fail.None)
	unready_r: gpu.Renderer
	testing.expect_value(t, observe_layer_source(n, &n.leases[img0.ticket.slot], &unready_r, target), dec.Draw_Fail.Device)

	// Priority 9g (layer_source_device) strictly beats Priority 9h (source alias) and Priority 9i-9k (geometry).
	faults.layer_source_device = 1
	st, res = draw_layers(&pool, r, cmd, (^gpu.Target)(alias_tex1), []Layer{vis1})
	testing.expect(t, st == .Device && res == Batch_Result{})
	testing.expect_value(t, faults.layer_source_device, 0)
	faults.layer_source_device = 1
	st, res = draw_layers(&pool, r, cmd, target, []Layer{bad_ori})
	testing.expect(t, st == .Device && res == Batch_Result{})
	testing.expect_value(t, faults.layer_source_device, 0)

	// Submitted command non-consumption (before gt.close releases cmd).
	testing.expect_value(t, gt.commit(&rig.k), gt.Status.Ok)
	check_unconsumed(t, "submitted cmd", &pool, r, cmd, target, []Layer{vis0}, .Phase)
	testing.expect_value(t, gt.wait(&rig.k), gt.Status.Ok)
	testing.expect_value(t, gt.close(&rig.k), gt.Status.Ok)
	rig.live = false

	testing.expect_value(t, poll(&pool, img2.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, img0.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, img1.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	batch_balanced(t, counters())
}

@(test)
test_batch_encoder_faults_and_all_hidden :: proc(t: ^testing.T) {
	rig: Batch_Rig
	if !testing.expect(t, batch_rig_setup(&rig, {8, 8})) {return}
	defer batch_rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 3), Status.Ok) {return}
	src0 := make_surface_buffer(8, 8)
	src1 := make_surface_buffer(8, 8)
	img0, _ := acquire(&pool, Buffer(src0))
	img1, _ := acquire(&pool, Buffer(src1))
	CFRelease(src0)
	CFRelease(src1)

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)
	vis_pair := [2]Layer{
		{ticket = img0.ticket, alpha = .Straight, region = full_region(rig.size)},
		{ticket = img1.ticket, alpha = .Premultiplied, region = full_region(rig.size)},
	}
	hid_pair := [2]Layer{
		{ticket = img0.ticket, alpha = .Straight, region = empty_region(rig.size)},
		{ticket = img1.ticket, alpha = .Premultiplied, region = empty_region(rig.size)},
	}

	// 1. All-hidden with armed pass/encoder/encoder_foreign -> .Ok, 0/0 encoders, all faults unconsumed.
	faults.pass = 1
	faults.encoder = 1
	faults.encoder_foreign = 1
	before := counters()
	st, res := draw_layers(&pool, r, cmd, target, hid_pair[:])
	after := counters()
	testing.expect(t, st == .Ok && res == Batch_Result{})
	testing.expect(t, faults.pass == 1 && faults.encoder == 1 && faults.encoder_foreign == 1)
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(0))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(0))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(0))
	testing.expect_value(t, after.draw_requests - before.draw_requests, u64(0))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(0))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(0))
	faults = {}

	// 2. faults.pass = 1 on multi-layer visible batch -> .Encoding, 0/0 encoders, 0 binds/draws/retains.
	faults.pass = 1
	before = counters()
	st, res = draw_layers(&pool, r, cmd, target, vis_pair[:])
	after = counters()
	testing.expect(t, st == .Encoding && res == Batch_Result{})
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(0))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(0))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(0))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(0))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(0))
	testing.expect_value(t, after.draw_requests - before.draw_requests, u64(2))

	// 3. faults.encoder = 1 on multi-layer visible batch -> .Encoding, 0/0 encoders.
	faults.encoder = 1
	before = counters()
	st, res = draw_layers(&pool, r, cmd, target, vis_pair[:])
	after = counters()
	testing.expect(t, st == .Encoding && res == Batch_Result{})
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(0))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(0))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(0))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(0))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(0))

	// 4. faults.encoder_foreign = 1 on multi-layer visible batch -> .Device, 1/1 encoders, 0 binds/draws/retains.
	faults.encoder_foreign = 1
	before = counters()
	st, res = draw_layers(&pool, r, cmd, target, vis_pair[:])
	after = counters()
	testing.expect(t, st == .Device && res == Batch_Result{})
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(1))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(1))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(0))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(0))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(0))

	// 5. Tickets remain Ready after all 3 faults; retry succeeds cleanly.
	before = counters()
	st, res = draw_layers(&pool, r, cmd, target, vis_pair[:])
	after = counters()
	testing.expect(t, st == .Ok && res.encoded == 2 && res.visible[0] && res.visible[1] && !res.visible[2])
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(1))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(1))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(2))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(2))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(2))

	testing.expect(t, batch_rig_submit(&rig))
	testing.expect_value(t, poll(&pool, img1.ticket), Status.Ok)
	testing.expect_value(t, poll(&pool, img0.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	batch_balanced(t, counters())
}

@(private = "file")
Alloc_Probe :: struct {
	backing:     mem.Allocator,
	allocations: u64,
	resizes:     u64,
	bytes:       u64,
}

@(private = "file")
probe_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	p := (^Alloc_Probe)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		p.allocations += 1
		p.bytes += u64(size)
	case .Resize, .Resize_Non_Zeroed:
		p.resizes += 1
		p.bytes += u64(size)
	}
	return p.backing.procedure(p.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
test_batch_zero_allocations_and_balanced_lifecycle :: proc(t: ^testing.T) {
	rig: Batch_Rig
	if !testing.expect(t, batch_rig_setup(&rig, {16, 16})) {return}
	defer batch_rig_teardown(&rig)
	r := gt.renderer(&rig.f)
	reset_counters()
	defer faults = {}

	pool: Pool
	if !testing.expect_value(t, init(&pool, r, 4), Status.Ok) {return}

	// Acquire 2 Direct + 2 Copy leases.
	s0 := make_surface_buffer(8, 8)
	s1 := make_surface_buffer(8, 8)
	b2, b3: Bytes_Backing
	c2 := make_bytes_buffer(&b2, 8, 8, 8 * 4 + 12)
	c3 := make_bytes_buffer(&b3, 8, 8, 8 * 4 + 20)
	defer delete(b2.data)
	defer delete(b3.data)

	i0, st0 := acquire(&pool, Buffer(s0))
	i1, st1 := acquire(&pool, Buffer(s1))
	i2, st2 := acquire(&pool, Buffer(c2), .Allow_Copy)
	i3, st3 := acquire(&pool, Buffer(c3), .Allow_Copy)
	CFRelease(s0)
	CFRelease(s1)
	CFRelease(c2)
	CFRelease(c3)
	testing.expect(t, st0 == .Ok && st1 == .Ok && st2 == .Ok && st3 == .Ok)

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd := gt.handle(&rig.k)
	target := gt.target(&rig.c)

	// Confirm MTLDebug* class helper works.
	testing.expect(t, len(batch_objc_class_name(rawptr(gpu.borrow_device(r)))) > 0)

	// Wrap context.allocator & context.temp_allocator with tracking + counting probe during draw_layers.
	track_heap, track_temp: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_heap, context.allocator)
	mem.tracking_allocator_init(&track_temp, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&track_heap)
	defer mem.tracking_allocator_destroy(&track_temp)

	p_heap := Alloc_Probe{backing = mem.tracking_allocator(&track_heap)}
	p_temp := Alloc_Probe{backing = mem.tracking_allocator(&track_temp)}

	// Mixed visible + hidden batch: [S(vis), P(hid), S(vis), S(vis)] -> 1 encoder, 1 pipeline bind, 3 draws.
	mixed := [4]Layer{
		{ticket = i0.ticket, alpha = .Straight, region = full_region(rig.size, .Identity)},
		{ticket = i1.ticket, alpha = .Premultiplied, region = empty_region(rig.size, .CW90)},
		{ticket = i2.ticket, alpha = .Straight, region = full_region(rig.size, .CW180)},
		{ticket = i3.ticket, alpha = .Straight, region = full_region(rig.size, .Mirror)},
	}
	mixed_copy := mixed
	before := counters()
	st: Status
	res: Batch_Result
	{
		context.allocator = {probe_alloc_proc, &p_heap}
		context.temp_allocator = {probe_alloc_proc, &p_temp}
		// Rejected batch (duplicate) -> zero allocations, zeroed result
		st_dup, res_dup := draw_layers(&pool, r, cmd, target, []Layer{mixed[0], mixed[0]})
		testing.expect(t, st_dup == .Duplicate && res_dup == Batch_Result{})
		// All-hidden batch -> zero allocations, full zeroed Batch_Result
		st_hid, res_hid := draw_layers(&pool, r, cmd, target, []Layer{mixed[1]})
		testing.expect(t, st_hid == .Ok && res_hid == Batch_Result{})
		// Main mixed batch -> zero allocations
		st, res = draw_layers(&pool, r, cmd, target, mixed[:])
	}
	after := counters()

	testing.expect(t, mixed == mixed_copy)
	testing.expect(t, p_heap.allocations == 0 && p_heap.resizes == 0 && p_heap.bytes == 0)
	testing.expect(t, p_temp.allocations == 0 && p_temp.resizes == 0 && p_temp.bytes == 0)
	testing.expect(t, len(track_heap.allocation_map) == 0 && len(track_heap.bad_free_array) == 0)
	testing.expect(t, len(track_temp.allocation_map) == 0 && len(track_temp.bad_free_array) == 0)

	testing.expect(t, st == .Ok && res.encoded == 3)
	testing.expect(t, res.visible == ([MAX_LAYERS]bool{0 = true, 2 = true, 3 = true}))
	testing.expect_value(t, after.encoder_begins - before.encoder_begins, u64(1))
	testing.expect_value(t, after.encoder_ends - before.encoder_ends, u64(1))
	testing.expect_value(t, after.pipeline_binds - before.pipeline_binds, u64(1))
	testing.expect_value(t, after.draw_requests - before.draw_requests, u64(3))
	testing.expect_value(t, after.draw_calls - before.draw_calls, u64(3))
	testing.expect_value(t, after.command_retained - before.command_retained, u64(3))

	// Destroy must fail with .Busy while slots are live (both Bound and hidden Ready).
	testing.expect_value(t, destroy(&pool), Status.Busy)

	// Precommit discard + reverse cancel of Bound slots.
	testing.expect_value(t, gt.discard(&rig.k), gt.Status.Ok)
	rig.live = false
	testing.expect_value(t, cancel(&pool, i3.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, i2.ticket), Status.Ok)
	testing.expect_value(t, cancel(&pool, i0.ticket), Status.Ok)
	// Hidden slot i1 is still Ready -> destroy still .Busy!
	testing.expect_value(t, destroy(&pool), Status.Busy)
	testing.expect_value(t, cancel(&pool, i1.ticket), Status.Ok)

	// Re-acquire into reused slots (advancing generation) and verify stale gen-1 ticket
	// is rejected with .Stale (zero encoders/allocations) before committing the fresh batch.
	s_reuse := make_surface_buffer(8, 8)
	if !testing.expect(t, s_reuse != nil) {return}
	i_fresh, st_fresh := acquire(&pool, Buffer(s_reuse))
	CFRelease(s_reuse)
	testing.expect(t, st_fresh == .Ok && i_fresh.ticket.slot == 0 && i_fresh.ticket.generation > i0.ticket.generation)

	if !testing.expect(t, batch_rig_frame(&rig)) {return}
	cmd2 := gt.handle(&rig.k)
	before_reuse := counters()
	{
		context.allocator = {probe_alloc_proc, &p_heap}
		context.temp_allocator = {probe_alloc_proc, &p_temp}
		stale_pair := [2]Layer{
			{ticket = i_fresh.ticket, alpha = .Straight, region = full_region(rig.size)},
			{ticket = i0.ticket, alpha = .Straight, region = full_region(rig.size)},
		}
		st_stale, res_stale := draw_layers(&pool, r, cmd2, target, stale_pair[:])
		testing.expect(t, st_stale == .Stale && res_stale == Batch_Result{})

		fresh_one := [1]Layer{{ticket = i_fresh.ticket, alpha = .Premultiplied, region = full_region(rig.size)}}
		st_ok, res_ok := draw_layers(&pool, r, cmd2, target, fresh_one[:])
		testing.expect(t, st_ok == .Ok && res_ok.encoded == 1 && res_ok.visible == ([MAX_LAYERS]bool{0 = true}))
	}
	after_reuse := counters()
	testing.expect(t, p_heap.allocations == 0 && p_heap.resizes == 0 && p_heap.bytes == 0)
	testing.expect(t, p_temp.allocations == 0 && p_temp.resizes == 0 && p_temp.bytes == 0)
	testing.expect_value(t, after_reuse.encoder_begins - before_reuse.encoder_begins, u64(1))
	testing.expect_value(t, after_reuse.encoder_ends - before_reuse.encoder_ends, u64(1))
	testing.expect_value(t, after_reuse.pipeline_binds - before_reuse.pipeline_binds, u64(1))
	testing.expect_value(t, after_reuse.draw_calls - before_reuse.draw_calls, u64(1))
	testing.expect_value(t, after_reuse.command_retained - before_reuse.command_retained, u64(1))

	testing.expect(t, batch_rig_submit(&rig))
	testing.expect_value(t, poll(&pool, i_fresh.ticket), Status.Ok)
	testing.expect_value(t, destroy(&pool), Status.Ok)
	batch_balanced(t, counters())
}
