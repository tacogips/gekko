#+build darwin
package gekko_pixel_buffer

// Pool lifecycle, import, drawing and nonblocking retirement. Every decision comes from
// `decisions`; this file observes native facts, hands them to the reducer and executes the
// returned effects exactly once. No call waits for the GPU.

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import "../gpu"
import dec "decisions"

foreign import objc_runtime_lib "system:objc"

@(default_calling_convention = "c", private = "file")
foreign objc_runtime_lib {
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop  :: proc(pool: rawptr) ---
}

@(private)
Staging_Res :: struct {
	buffer:  ^MTL.Buffer,
	texture: ^MTL.Texture,
}

@(private)
Lease :: struct {
	input:               rawptr, // CVPixelBufferRef +1
	wrapper:             rawptr, // CVMetalTextureRef +1, Direct only
	texture:             ^MTL.Texture, // borrowed from wrapper (Direct), borrowed from staging_res (Copy), or owned +1 (no_staging_reuse)
	command:             ^gpu.Command, // +1 once drawn
	src_id:              u32,
	staging_entry_plus1: u32, // 0 = none; 1..=u32(capacity) = staging entry index (staging_entry_plus1 - 1)
	staging_buf:         ^MTL.Buffer, // borrowed alias of staging_res[entry].buffer (Linear Copy only), nil otherwise
}

@(private)
Native :: struct {
	allocator:      runtime.Allocator,
	device:         ^gpu.Device,
	cache:          rawptr,
	straight:       ^MTL.RenderPipelineState,
	premultiplied:  ^MTL.RenderPipelineState,
	unified:        bool,
	linear_align:   u64,
	max_buffer_len: u64,
	ledger:         dec.State,
	staging:        dec.Staging_State,
	staging_res:    [dec.MAX_SLOTS]Staging_Res,
	leases:         [dec.MAX_SLOTS]Lease,
}

// Process-wide epoch high-water mark. Ticket owners are drawn from it.
@(private)
last_epoch: u64

@(private)
native_of :: proc(p: ^Pool) -> ^Native {
	return (^Native)(p.state)
}

// Owner and reentry guard. A bound pool must be used at its own address on its own thread.
@(private)
enter :: proc(p: ^Pool) -> (st: Status, n: ^Native) {
	if p == nil {return .Owner, nil}
	if p.self != nil && (p.self != p || p.thread != thread_id()) {return .Owner, nil}
	if p.busy {return .Busy, nil}
	if p.self == nil || p.state == nil {return .Closed, nil}
	p.busy = true
	return .Ok, native_of(p)
}

@(private)
leave :: proc(p: ^Pool) {
	p.busy = false
}

@(private)
to_dec_ticket :: proc "contextless" (t: Ticket) -> dec.Ticket {
	return {owner = t.owner, generation = t.generation, slot = t.slot}
}

@(private)
from_dec_ticket :: proc "contextless" (t: dec.Ticket) -> Ticket {
	return {owner = t.owner, generation = t.generation, slot = t.slot}
}

// ---- init and destroy -----------------------------------------------------------------------

// Transactional: either a complete pool or a zero Pool. A failure after epoch reservation burns
// that epoch. Reentry and live pools return Busy.
init :: proc(p: ^Pool, r: ^gpu.Renderer, capacity: int, allocator := context.allocator) -> Status {
	if p == nil {return .Owner}
	if p.self != nil {
		if p.self != p || p.thread != thread_id() {return .Owner}
		return .Busy
	}
	p.self = p
	p.thread = thread_id()
	p.busy = true
	ok := false
	defer {
		if ok {
			p.busy = false
		} else {
			p^ = {}
		}
	}
	NS.scoped_autoreleasepool()

	step := dec.Step {
		op             = .Init,
		capacity_arg   = u64(capacity) if capacity > 0 else 0,
		renderer_ready = gpu.ready(r),
	}
	// Preflight against a scratch state. Rejections reserve nothing.
	scratch := dec.State {
		last_epoch = intrinsics.atomic_load(&last_epoch),
	}
	if pre := dec.apply(&scratch, step); pre.status != .Ok {return status_of(pre.status)}

	id: u64
	for {
		seen := intrinsics.atomic_load(&last_epoch)
		if seen == max(u64) {return .Exhausted}
		if _, swapped := intrinsics.atomic_compare_exchange_strong(&last_epoch, seen, seen + 1); swapped {
			id = seen + 1
			break
		}
	}

	// Prepare obligations in order: storage, device, cache, pipeline A, pipeline B.
	failed_at: u8
	n: ^Native
	if !should_fail(&faults.storage) {
		n, _ = new(Native, allocator)
	}
	if n == nil {
		failed_at = 1
	} else {
		bump(&totals.state_made)
		n.allocator = allocator
		n.device = gpu.retain_device(gpu.borrow_device(r))
		bump(&totals.device_retained)
		n.unified = bool(n.device->hasUnifiedMemory())
		n.linear_align = u64(n.device->minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm))
		n.max_buffer_len = u64(n.device->maxBufferLength())
		failed_at = prepare_cache_and_pipelines(n)
	}
	if failed_at != 0 {
		rollback_init(n, failed_at)
		fail := dec.State{last_epoch = id - 1}
		fail_step := step
		fail_step.init_fail_at = failed_at
		return status_of(dec.apply(&fail, fail_step).status)
	}
	n.ledger = {
		last_epoch = id - 1,
	}
	dec.apply(&n.ledger, step)
	dec.staging_open(&n.staging, capacity)
	p.state = n
	ok = true
	return .Ok
}

// Obligations 3, 4 and 5. Returns the 1-based obligation that failed, or 0.
@(private)
prepare_cache_and_pipelines :: proc(n: ^Native) -> u8 {
	attrs: rawptr
	if !should_fail(&faults.cache_attrs) {
		attrs = make_texture_attributes()
	}
	// Obligation code 6 reports Allocation: the dictionary or the cache object could not be made.
	if attrs == nil {return 6}
	cache: rawptr
	rc := CVMetalTextureCacheCreate(nil, nil, rawptr(n.device), attrs, &cache)
	CFRelease(attrs)
	if cache != nil {bump(&totals.cache_made)}
	if should_fail(&faults.cache_alloc) {rc = CV_RETURN_ALLOCATION_FAILED}
	if should_fail(&faults.cache) {rc = -1}
	if rc != 0 || cache == nil {
		// An error return may still carry an owned out-value: release it exactly once.
		if cache != nil {
			CFRelease(cache)
			bump(&totals.cache_released)
		}
		return 6 if rc == CV_RETURN_ALLOCATION_FAILED else 3
	}
	n.cache = cache
	straight, premultiplied, failed := make_pipelines(n.device, &faults)
	if failed != 0 {return failed}
	n.straight = straight
	n.premultiplied = premultiplied
	return 0
}

// Reverse every acquired prefix. `failed_at` is the obligation that did not complete.
@(private)
rollback_init :: proc(n: ^Native, failed_at: u8) {
	if n == nil {return}
	if n.cache != nil {
		CVMetalTextureCacheFlush(n.cache, 0)
		bump(&totals.flushes)
		CFRelease(n.cache)
		n.cache = nil
		bump(&totals.cache_released)
	}
	if n.device != nil {
		gpu.release_device(&n.device)
		bump(&totals.device_released)
	}
	allocator := n.allocator
	free(n, allocator)
	bump(&totals.state_released)
}

// Refuses while any slot is live. Returns Ok once resources are released or when empty.
destroy :: proc(p: ^Pool) -> Status {
	if p == nil {return .Owner}
	if p.self == nil {return .Ok}
	if p.self != p || p.thread != thread_id() {return .Owner}
	if p.busy {return .Busy}
	p.busy = true
	clear_all := false
	defer {
		if clear_all {
			p^ = {}
		} else {
			p.busy = false
		}
	}
	NS.scoped_autoreleasepool()
	n := native_of(p)
	res := dec.apply(&n.ledger, dec.Step{op = .Destroy})
	if res.status != .Ok {return status_of(res.status)}
	if res.fx.pool_rel > 0 {
		close_fx := dec.staging_close(&n.staging)
		release_staging_mask(n, close_fx.release_mask)
		apply_staging_counters(n, close_fx)
		CVMetalTextureCacheFlush(n.cache, 0)
		bump(&totals.flushes)
		if n.straight != nil {n.straight->release()}
		if n.premultiplied != nil {n.premultiplied->release()}
		bump(&totals.pipelines_released, 2)
		CFRelease(n.cache)
		bump(&totals.cache_released)
		gpu.release_device(&n.device)
		bump(&totals.device_released)
		allocator := n.allocator
		free(n, allocator)
		bump(&totals.state_released)
	}
	clear_all = true
	return .Ok
}

// ---- acquire --------------------------------------------------------------------------------

@(private)
check_texture :: proc(n: ^Native, tex: ^MTL.Texture, w, h: u64) -> dec.Acquire_Fail {
	if tex->device() != n.device || should_fail(&faults.tex_device) {return .Device}
	if tex->pixelFormat() != .BGRA8Unorm || tex->textureType() != ._2D {return .Layout}
	if u64(tex->width()) != w || u64(tex->height()) != h {return .Layout}
	if tex->sampleCount() != 1 || tex->arrayLength() != 1 || tex->mipmapLevelCount() != 1 {return .Layout}
	if .ShaderRead not_in tex->usage() || bool(tex->isFramebufferOnly()) {return .Layout}
	if tex->storageMode() == .Memoryless {return .Layout}
	if tex->parentTexture() != nil || tex->buffer() != nil {return .Layout}
	return .None
}

@(private)
texture_surface :: proc(tex: ^MTL.Texture) -> rawptr {
	return rawptr(tex->iosurface())
}

// Map the source's IOSurface through the cache. No lock, CPU access, staging or copy.
@(private)
import_direct :: proc(n: ^Native, input: rawptr, w, h: u64) -> (lease: Lease, fail: dec.Acquire_Fail, partial: bool) {
	wrapper: rawptr
	rc: i32
	bump(&totals.mapping_attempts)
	if should_fail(&faults.wrapper) {
		rc = CV_RETURN_ALLOCATION_FAILED
	} else {
		rc = CVMetalTextureCacheCreateTextureFromImage(nil, n.cache, input, nil, MTL_BGRA8_UNORM, uint(w), uint(h), 0, &wrapper)
	}
	if rc != 0 || wrapper == nil {
		if wrapper != nil {CFRelease(wrapper)}
		code := dec.Acquire_Fail.Mapping
		if rc == CV_RETURN_ALLOCATION_FAILED {code = .Allocation}
		return {}, code, false
	}
	bump(&totals.wrapper_made)
	partial = true
	raw := CVMetalTextureGetTexture(wrapper)
	if should_fail(&faults.nil_get) {raw = nil}
	drop := proc(wrapper: rawptr) {
		CFRelease(wrapper)
		bump(&totals.wrapper_released)
	}
	if raw == nil {
		drop(wrapper)
		return {}, .Mapping, true
	}
	tex := (^MTL.Texture)(raw)
	if f := check_texture(n, tex, w, h); f != .None {
		drop(wrapper)
		return {}, f, true
	}
	src_surf := CVPixelBufferGetIOSurface(input)
	tex_surf := texture_surface(tex)
	src_id: u32
	if src_surf != nil {src_id = IOSurfaceGetID(src_surf)}
	same := tex_surf != nil && src_surf != nil && src_id != 0 && (tex_surf == src_surf || IOSurfaceGetID(tex_surf) == src_id)
	if tex->iosurfacePlane() != 0 || !same || should_fail(&faults.tex_surface) {
		drop(wrapper)
		return {}, .Layout, true
	}
	return Lease{input = input, wrapper = wrapper, texture = tex, src_id = src_id}, .None, true
}

// ---- staging helpers ------------------------------------------------------------------------

@(private)
release_staging_res :: proc(res: ^Staging_Res) {
	if res.texture != nil {gpu.release_texture(&res.texture)}
	if res.buffer != nil {
		res.buffer->release()
		res.buffer = nil
	}
}

@(private)
release_staging_mask :: proc(n: ^Native, mask: u32) {
	if mask == 0 {return}
	for i in 0 ..< dec.MAX_SLOTS {
		if (mask & (u32(1) << u32(i))) != 0 {
			release_staging_res(&n.staging_res[i])
		}
	}
}

@(private)
apply_staging_counters :: proc "contextless" (n: ^Native, fx: dec.Staging_Effects) {
	when COUNTERS {
		if fx.allocated > 0 {bump(&totals.staging_alloc, fx.allocated)}
		if fx.released > 0 {bump(&totals.staging_release, fx.released)}
		if fx.reused > 0 {bump(&totals.staging_reuse, fx.reused)}
		if fx.evicted > 0 {bump(&totals.staging_evict, fx.evicted)}
		if fx.allocated_bytes > 0 {bump(&totals.staging_bytes_allocated, fx.allocated_bytes)}
		if fx.released_bytes > 0 {bump(&totals.staging_bytes_released, fx.released_bytes)}
		bump_max(&totals.staging_high_water_entries, n.staging.in_use_count + n.staging.idle_count)
		bump_max(&totals.staging_high_water_bytes, n.staging.live_bytes)
	} else {
		_ = n
		_ = fx
	}
}

@(private)
copy_rows :: proc(dst, src: rawptr, w, h, src_pitch, dst_pitch: u64, contiguous: bool) {
	row := 4 * w
	if contiguous {
		mem.copy(dst, src, int(row * h))
		return
	}
	dst_b := ([^]u8)(dst)
	src_b := ([^]u8)(src)
	for y in u64(0) ..< h {
		mem.copy(dst_b[y * dst_pitch:], src_b[y * src_pitch:], int(row))
	}
}

@(private)
check_copy_texture :: proc(n: ^Native, tex: ^MTL.Texture, buf: ^MTL.Buffer, plan: dec.Staging_Plan) -> dec.Acquire_Fail {
	if tex->device() != n.device || (buf != nil && buf->device() != n.device) || should_fail(&faults.tex_device) {
		return .Device
	}
	if tex->pixelFormat() != .BGRA8Unorm || tex->textureType() != ._2D {return .Layout}
	if u64(tex->width()) != plan.width || u64(tex->height()) != plan.height {return .Layout}
	if tex->sampleCount() != 1 || tex->arrayLength() != 1 || tex->mipmapLevelCount() != 1 {return .Layout}
	if .ShaderRead not_in tex->usage() || bool(tex->isFramebufferOnly()) {return .Layout}
	if tex->storageMode() == .Memoryless {return .Layout}
	if tex->parentTexture() != nil || tex->iosurface() != nil {return .Layout}
	if plan.kind == .Linear {
		if buf == nil || tex->buffer() != buf || tex->rootResource() != (^MTL.Resource)(buf) {return .Layout}
		if tex->bufferOffset() != 0 || u64(tex->bufferBytesPerRow()) != plan.dst_pitch {return .Layout}
		if tex->storageMode() != .Shared || tex->cpuCacheMode() != .WriteCombined {return .Layout}
		if buf->contents() == nil || u64(buf->length()) < plan.backing_bytes {return .Layout}
	} else {
		if buf != nil || tex->buffer() != nil {return .Layout}
	}
	return .None
}

// Benchmark-only baseline path: fresh tiled texture allocated and destroyed on every frame.
@(private = "file")
import_copy_unpooled :: proc(n: ^Native, input: rawptr, w, h, pitch: u64) -> (lease: Lease, fail: dec.Acquire_Fail, partial: bool) {
	alloc_t0 := opt_bench_mark()
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(w), NS.UInteger(h), false)
	if td == nil {return {}, .Allocation, false}
	td->setUsage({.ShaderRead})
	mode := MTL.StorageMode.Shared if n.unified else MTL.StorageMode.Managed
	td->setStorageMode(mode)
	tex: ^MTL.Texture
	if !should_fail(&faults.texture) {
		tex = n.device->newTextureWithDescriptor(td)
	}
	opt_bench_record(&opt_bench.alloc_ns, alloc_t0)
	if tex == nil {return {}, .Allocation, false}
	bump(&totals.upload_made)
	release_tex := proc(t: ^^MTL.Texture) {
		gpu.release_texture(t)
		bump(&totals.upload_released)
	}
	if f := check_texture(n, tex, w, h); f != .None {
		release_tex(&tex)
		return {}, f, true
	}
	rc := CVPixelBufferLockBaseAddress(input, CV_LOCK_READ_ONLY)
	if should_fail(&faults.lock) {
		if rc == 0 {CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)}
		rc = -1
	}
	if rc != 0 {
		release_tex(&tex)
		return {}, .Access, true
	}
	bump(&totals.locks)
	base := CVPixelBufferGetBaseAddress(input)
	if should_fail(&faults.base) {base = nil}
	if base == nil {
		CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)
		bump(&totals.unlocks)
		release_tex(&tex)
		return {}, .Access, true
	}
	bump(&totals.base_reads)
	upload_t0 := opt_bench_mark()
	region := MTL.Region {
		origin = {0, 0, 0},
		size   = {NS.UInteger(w), NS.UInteger(h), 1},
	}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, base, NS.UInteger(pitch))
	opt_bench_record(&opt_bench.upload_ns, upload_t0)
	bump(&totals.upload_calls)
	bump(&totals.upload_bytes, 4 * w * h)
	unlock_rc := CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)
	bump(&totals.unlocks)
	if should_fail(&faults.unlock) {unlock_rc = -1}
	if unlock_rc != 0 {
		release_tex(&tex)
		return {}, .Access, true
	}
	return Lease{input = input, texture = tex}, .None, true
}

// One checked synchronous upload for a source without an IOSurface, backed by the bounded
// retirement-gated staging pool (shared write-combined linear buffer + aligned texture view
// on unified memory, or tiled texture fallback).
@(private)
import_copy :: proc(n: ^Native, input: rawptr, w, h, pitch: u64, slot: u32, gen: u64) -> (lease: Lease, fail: dec.Acquire_Fail, partial: bool) {
	if faults.no_staging_reuse {
		return import_copy_unpooled(n, input, w, h, pitch)
	}
	plan := dec.plan_copy_staging(w, h, pitch, n.unified, n.linear_align, n.max_buffer_len, faults.force_tiled)
	if plan.kind == .None {return {}, .Layout, false}
	prep := dec.staging_prepare(&n.staging, plan)
	if prep.mode == .Unavailable {return {}, .Allocation, false}

	alloc_t0 := opt_bench_mark()
	if prep.mode == .Alloc_Evict {
		ev_fx := dec.staging_evict_for_miss(&n.staging, prep)
		release_staging_mask(n, ev_fx.release_mask)
		apply_staging_counters(n, ev_fx)
	}

	buf: ^MTL.Buffer
	tex: ^MTL.Texture
	allocated_fresh := false
	if prep.mode == .Hit {
		buf = n.staging_res[prep.index].buffer
		tex = n.staging_res[prep.index].texture
	} else {
		if plan.kind == .Linear {
			td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(w), NS.UInteger(h), false)
			if td != nil {
				td->setUsage({.ShaderRead})
				td->setStorageMode(.Shared)
				td->setCpuCacheMode(.WriteCombined)
				if !should_fail(&faults.texture) {
					buf = n.device->newBufferWithLength(NS.UInteger(plan.backing_bytes), {.CPUCacheModeWriteCombined})
				}
				if buf != nil && !should_fail(&faults.staging_view) {
					tex = buf->newTextureWithDescriptor(td, 0, NS.UInteger(plan.dst_pitch))
				}
			}
		} else {
			td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(w), NS.UInteger(h), false)
			if td != nil {
				td->setUsage({.ShaderRead})
				mode := MTL.StorageMode.Shared if n.unified else MTL.StorageMode.Managed
				td->setStorageMode(mode)
				if !should_fail(&faults.texture) {
					tex = n.device->newTextureWithDescriptor(td)
				}
			}
		}
		if tex == nil {
			if buf != nil {
				buf->release()
				buf = nil
			}
			_ = dec.staging_abort(&n.staging, prep, false, false, plan)
			return {}, .Allocation, false
		}
		allocated_fresh = true
	}
	opt_bench_record(&opt_bench.alloc_ns, alloc_t0)

	bump(&totals.upload_made)
	if f := check_copy_texture(n, tex, buf, plan); f != .None {
		bump(&totals.upload_released)
		if allocated_fresh {
			ab_fx := dec.staging_abort(&n.staging, prep, true, false, plan)
			tmp := Staging_Res{buffer = buf, texture = tex}
			release_staging_res(&tmp)
			apply_staging_counters(n, ab_fx)
		} else {
			ab_fx := dec.staging_abort(&n.staging, prep, false, true, plan)
			release_staging_mask(n, ab_fx.release_mask)
			apply_staging_counters(n, ab_fx)
		}
		return {}, f, true
	}

	abort_access :: proc(n: ^Native, prep: dec.Staging_Prep, plan: dec.Staging_Plan, allocated_fresh: bool, buf: ^MTL.Buffer, tex: ^MTL.Texture) {
		bump(&totals.upload_released)
		ab_fx := dec.staging_abort(&n.staging, prep, allocated_fresh, false, plan)
		if allocated_fresh {
			tmp := Staging_Res{buffer = buf, texture = tex}
			release_staging_res(&tmp)
			apply_staging_counters(n, ab_fx)
		}
	}

	rc := CVPixelBufferLockBaseAddress(input, CV_LOCK_READ_ONLY)
	if should_fail(&faults.lock) {
		if rc == 0 {CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)}
		rc = -1
	}
	if rc != 0 {
		abort_access(n, prep, plan, allocated_fresh, buf, tex)
		return {}, .Access, true
	}
	bump(&totals.locks)
	base := CVPixelBufferGetBaseAddress(input)
	if should_fail(&faults.base) {base = nil}
	if base == nil {
		CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)
		bump(&totals.unlocks)
		abort_access(n, prep, plan, allocated_fresh, buf, tex)
		return {}, .Access, true
	}
	bump(&totals.base_reads)

	upload_t0 := opt_bench_mark()
	if plan.kind == .Linear {
		copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)
	} else {
		region := MTL.Region {
			origin = {0, 0, 0},
			size   = {NS.UInteger(w), NS.UInteger(h), 1},
		}
		tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, base, NS.UInteger(pitch))
	}
	opt_bench_record(&opt_bench.upload_ns, upload_t0)
	bump(&totals.upload_calls)
	bump(&totals.upload_bytes, 4 * w * h)
	if plan.kind == .Linear {
		bump(&totals.staging_linear_uploads)
	} else {
		bump(&totals.staging_tiled_uploads)
	}

	unlock_rc := CVPixelBufferUnlockBaseAddress(input, CV_LOCK_READ_ONLY)
	bump(&totals.unlocks)
	if should_fail(&faults.unlock) {unlock_rc = -1}
	if unlock_rc != 0 {
		abort_access(n, prep, plan, allocated_fresh, buf, tex)
		return {}, .Access, true
	}

	cm_fx := dec.staging_commit(&n.staging, prep, plan, slot, gen)
	if allocated_fresh {
		n.staging_res[prep.index] = Staging_Res{buffer = buf, texture = tex}
	}
	apply_staging_counters(n, cm_fx)
	return Lease {
		input               = input,
		texture             = tex,
		staging_entry_plus1 = prep.index + 1,
		staging_buf         = buf,
	}, .None, true
}

// Lease the borrowed buffer into the lowest vacant slot. The producer may release its own
// reference immediately on return: the pool holds its own retain until the ticket is retired.
acquire :: proc(p: ^Pool, source: Buffer, policy: Policy = .Direct_Only) -> (Image, Status) {
	st, n := enter(p)
	if st != .Ok {return {}, st}
	defer leave(p)
	NS.scoped_autoreleasepool()

	step := dec.Step {
		op         = .Acquire,
		source_nil = source == nil,
	}
	plan: dec.Layout_Plan
	obs: Layout_Obs
	if source != nil {
		obs = observe_layout(rawptr(source))
		plan = dec.plan_layout({
			fourcc      = obs.fourcc,
			planar      = obs.planar,
			planes      = obs.planes,
			width       = obs.width,
			height      = obs.height,
			extended    = obs.extended,
			pitch       = obs.pitch,
			data_size   = obs.data_size,
			has_surface = obs.has_surface && !faults.no_surface,
			policy      = u8(policy),
		})
		step.layout_status = plan.status
		step.layout_path = plan.path
	}
	// Preflight on a copy: a rejection leaves the pool and all leases untouched.
	scratch := n.ledger
	pre := dec.apply(&scratch, step)
	if pre.status != .Ok {return {}, status_of(pre.status)}
	slot := int(pre.index)

	CFRetain(rawptr(source))
	bump(&totals.input_retained)
	lease: Lease
	fail: dec.Acquire_Fail
	partial: bool
	switch plan.path {
	case .Direct:
		lease, fail, partial = import_direct(n, rawptr(source), obs.width, obs.height)
	case .Copy:
		lease, fail, partial = import_copy(n, rawptr(source), obs.width, obs.height, obs.pitch, u32(pre.index), pre.ticket.generation)
	case .None:
		fail = .Layout
	}
	step.acquire_fail = fail
	step.partial_image = partial
	res := dec.apply(&n.ledger, step)
	if fail != .None {
		CFRelease(rawptr(source))
		bump(&totals.input_released)
		if res.fx.flush > 0 {
			CVMetalTextureCacheFlush(n.cache, 0)
			bump(&totals.flushes)
			bump(&totals.mapping_rollbacks)
		}
		return {}, status_of(res.status)
	}
	n.leases[slot] = lease
	return Image {
			ticket = from_dec_ticket(res.ticket),
			size   = {int(obs.width), int(obs.height)},
			path   = Path(u8(res.path)),
		}, .Ok
}

// ---- retirement -----------------------------------------------------------------------------

@(private)
observe_command :: proc(n: ^Native, t: Ticket) -> dec.Cmd_Obs {
	if u64(t.slot) >= u64(n.ledger.capacity) {return .Not_Enqueued}
	c := n.leases[t.slot].command
	if c == nil {return .Not_Enqueued}
	#partial switch c->status() {
	case .NotEnqueued:
		return .Not_Enqueued
	case .Enqueued, .Committed, .Scheduled:
		return .Submitted
	case .Completed:
		return .Completed
	case .Error:
		return .Error
	}
	return .Unknown
}

// Execute the release effects of one retired slot in the order command, image, input, flush.
@(private)
retire_slot :: proc(n: ^Native, i: int, fx: dec.Effects) {
	lease := &n.leases[i]
	if fx.cmd_rel > 0 && lease.command != nil {
		lease.command->release()
		bump(&totals.command_released)
	}
	if fx.image_rel > 0 {
		if lease.wrapper != nil {
			lease.texture = nil
			CFRelease(lease.wrapper)
			bump(&totals.wrapper_released)
		} else if lease.staging_entry_plus1 > 0 {
			ret_fx := dec.staging_retire(&n.staging, lease.staging_entry_plus1 - 1, u32(i), n.ledger.slots[i].gen)
			release_staging_mask(n, ret_fx.release_mask)
			apply_staging_counters(n, ret_fx)
			bump(&totals.upload_released)
		} else if lease.texture != nil {
			gpu.release_texture(&lease.texture)
			bump(&totals.upload_released)
		}
	}
	if fx.input_rel > 0 {
		CFRelease(lease.input)
		bump(&totals.input_released)
	}
	if fx.flush > 0 {
		CVMetalTextureCacheFlush(n.cache, 0)
		bump(&totals.flushes)
	}
	if fx.submit > 0 {bump(&totals.submits_observed)}
	lease^ = {}
}

// Release a Ready image, or a Bound one whose command is definitively discarded.
// In_Flight work or a command that is not NotEnqueued returns Phase.
cancel :: proc(p: ^Pool, t: Ticket) -> Status {
	st, n := enter(p)
	if st != .Ok {return st}
	defer leave(p)
	NS.scoped_autoreleasepool()
	step := dec.Step {
		op     = .Cancel,
		ticket = to_dec_ticket(t),
		cmd    = observe_command(n, t),
	}
	res := dec.apply(&n.ledger, step)
	if res.status == .Ok {retire_slot(n, int(t.slot), res.fx)}
	return status_of(res.status)
}

// Nonblocking status observation. Ok means the GPU finished and the lease was released;
// GPU_Error means it finished with an error and was released. Pending means call again later.
poll :: proc(p: ^Pool, t: Ticket) -> Status {
	st, n := enter(p)
	if st != .Ok {return st}
	defer leave(p)
	NS.scoped_autoreleasepool()
	step := dec.Step {
		op     = .Poll,
		ticket = to_dec_ticket(t),
		cmd    = observe_command(n, t),
	}
	res := dec.apply(&n.ledger, step)
	if res.fx.submit > 0 {bump(&totals.submits_observed)}
	if res.status == .Ok || res.status == .GPU_Error {
		fx := res.fx
		fx.submit = 0
		retire_slot(n, int(t.slot), fx)
	}
	return status_of(res.status)
}

// ---- draw -----------------------------------------------------------------------------------

@(private = "file")
Target_Alias :: struct {
	target:  ^gpu.Target,
	root:    ^MTL.Resource,
	surf:    rawptr,
	surf_id: u32,
}

@(private = "file")
make_target_alias :: proc(target: ^gpu.Target) -> Target_Alias {
	surf := texture_surface(target)
	return Target_Alias {
		target  = target,
		root    = target->rootResource(),
		surf    = surf,
		surf_id = IOSurfaceGetID(surf) if surf != nil else 0,
	}
}

@(private = "file")
lease_aliases_target :: proc(lease: ^Lease, ta: Target_Alias) -> bool {
	tex := lease.texture
	if ta.target == tex || ta.root == (^MTL.Resource)(tex) ||
	   (lease.staging_buf != nil && ta.root == (^MTL.Resource)(lease.staging_buf)) {
		return true
	}
	if ta.surf != nil {
		src_surf := texture_surface(tex)
		if src_surf != nil {
			src_id := lease.src_id
			if lease.wrapper == nil {src_id = IOSurfaceGetID(src_surf)}
			if ta.surf == src_surf || (src_id != 0 && ta.surf_id == src_id) {return true}
		}
	}
	return false
}

@(private)
source_aliases_target :: proc(lease: ^Lease, target: ^gpu.Target) -> bool {
	return lease_aliases_target(lease, make_target_alias(target))
}

@(private)
draw_preflight :: proc(n: ^Native, lease: ^Lease, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha) -> dec.Draw_Fail {
	return observe_draw(n, lease, r, cmd, target, alpha, nil)
}

@(private)
observe_draw :: proc(n: ^Native, lease: ^Lease, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha, size: ^[2]u64) -> dec.Draw_Fail {
	if u8(alpha) > u8(Alpha.Premultiplied) || r == nil || cmd == nil || target == nil {return .Input}
	if !gpu.ready(r) || faults.device_mixup || gpu.borrow_device(r) != n.device ||
	   !gpu.owns_command(r, cmd) || !gpu.owns_texture(r, target) || !gpu.owns_texture(r, lease.texture) {
		return .Device
	}
	if cmd->status() != .NotEnqueued {return .Phase}
	w, h := u64(target->width()), u64(target->height())
	if w < 1 || w > u64(dec.MAX_AXIS) || h < 1 || h > u64(dec.MAX_AXIS) {return .Target}
	if gpu.check_overlay(r, cmd, target, {int(w), int(h)}) != .None {return .Target}
	if target->arrayLength() != 1 {return .Target}
	if size != nil {size^ = {w, h}}
	if target->parentTexture() != nil || target->buffer() != nil || source_aliases_target(lease, target) {
		return .Target
	}
	return .None
}

@(private)
observe_frame :: proc(n: ^Native, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, size: ^[2]u64) -> dec.Draw_Fail {
	if size != nil {size^ = {0, 0}}
	if r == nil || cmd == nil || target == nil {return .Input}
	if !gpu.ready(r) || faults.device_mixup || gpu.borrow_device(r) != n.device {return .Device}
	w, h := u64(target->width()), u64(target->height())
	if w >= 1 && w <= u64(dec.MAX_AXIS) && h >= 1 && h <= u64(dec.MAX_AXIS) {
		if gpu.check_overlay(r, cmd, target, {int(w), int(h)}) == .None {
			if target->arrayLength() != 1 || target->parentTexture() != nil || target->buffer() != nil {
				return .Target
			}
			if size != nil {size^ = {w, h}}
			return .None
		}
	}
	// Error path: preserve exact Priority 6 > Priority 7 > Priority 8 precedence.
	if !gpu.owns_command(r, cmd) || !gpu.owns_texture(r, target) {return .Device}
	if cmd->status() != .NotEnqueued {return .Phase}
	return .Target
}

@(private = "file")
observe_layer_source_checked :: proc(lease: ^Lease, r: ^gpu.Renderer, ta: Target_Alias) -> dec.Draw_Fail {
	if lease.texture == nil || !gpu.owns_texture(r, lease.texture) ||
	   should_fail(&faults.layer_source_device) {
		return .Device
	}
	if lease_aliases_target(lease, ta) {return .Target}
	return .None
}

@(private)
observe_layer_source :: proc(n: ^Native, lease: ^Lease, r: ^gpu.Renderer, target: ^gpu.Target) -> dec.Draw_Fail {
	if gpu.borrow_device(r) != n.device {return .Device}
	return observe_layer_source_checked(lease, r, make_target_alias(target))
}

// Sample the whole source over the whole target, preserving existing target content. The
// target must already hold valid color and have no open encoder. One draw per ticket.
draw :: proc(p: ^Pool, t: Ticket, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha) -> Status {
	st, _ := draw_impl(p, t, r, cmd, target, alpha, {}, true)
	return st
}

// Mirror in source space before rotating clockwise. An empty intersection
// returns Ok, false and leaves the ticket Ready for retry or cancellation.
draw_region :: proc(p: ^Pool, t: Ticket, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha, region: Region) -> (status: Status, encoded: bool) {
	return draw_impl(p, t, r, cmd, target, alpha, region, false)
}

// Encode an ordered bounded slice of region draws (1..=pool.capacity) from one pool
// onto one borrowed NotEnqueued command and initialized color target in at most one
// overlay render pass. All-or-nothing preflight validates every layer including skipped
// layers. Returns (Ok, {}) with zero encoders opened when all layers clip empty.
draw_layers :: proc(
	p: ^Pool,
	r: ^gpu.Renderer,
	cmd: ^gpu.Command,
	target: ^gpu.Target,
	layers: []Layer,
) -> (status: Status, result: Batch_Result) {
	st, n := enter(p)
	if st != .Ok {return st, {}}
	defer leave(p)
	ap := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(ap)

	if len(layers) == 0 || len(layers) > n.ledger.capacity || len(layers) > dec.MAX_SLOTS {
		return .Input, {}
	}

	size: [2]u64
	frame_fail := observe_frame(n, r, cmd, target, &size)

	inputs: [dec.MAX_SLOTS]dec.Batch_Layer_Input = ---
	if frame_fail == .None {
		ta := make_target_alias(target)
		seen_mask: u32
		check_geo_early := faults.layer_source_device > 0
		for &layer, i in layers {
			inputs[i] = dec.Batch_Layer_Input {
				ticket      = to_dec_ticket(layer.ticket),
				alpha       = u8(layer.alpha),
				destination = layer.region.destination,
				clip        = layer.region.clip,
				orientation = u8(layer.region.orientation),
				source_fail = .None,
			}
			idx, gate := dec.ticket_gate(&n.ledger, inputs[i].ticket)
			if gate != .Ok {break}
			if n.ledger.slots[idx].phase != .Ready {break}
			bit := u32(1) << u32(idx)
			if (seen_mask & bit) != 0 {break}
			if inputs[i].alpha > u8(Alpha.Premultiplied) {break}
			inputs[i].source_fail = observe_layer_source_checked(&n.leases[idx], r, ta)
			if inputs[i].source_fail != .None {break}
			if check_geo_early && i + 1 < len(layers) {
				if dec.plan_region(size[0], size[1], inputs[i].destination, inputs[i].clip, inputs[i].orientation).status != .Ok {
					break
				}
			}
			seen_mask |= bit
		}
	}

	req_buf: [1]dec.Batch_Request = ---
	req := &req_buf[0]
	dec.prepare_batch_into(req, &n.ledger, frame_fail, size[0], size[1], inputs[:len(layers)])
	enc_fail: dec.Draw_Fail
	if req.status == .Ok && req.visible_count > 0 {
		bump(&totals.draw_requests, u64(req.visible_count))
		enc_fail = encode_batch(n, r, cmd, target, req)
	}
	res_buf: [1]dec.Batch_Result = ---
	res := &res_buf[0]
	dec.finish_batch_into(res, &n.ledger, req, enc_fail)
	if res.status != .Ok {
		return status_of(res.status), {}
	}
	result.encoded = int(res.encoded)
	if res.encoded > 0 {
		result.visible = res.visible
		for i in u32(0) ..< req.count {
			if res.visible[i] {
				cmd->retain()
				n.leases[req.slots[i]].command = cmd
			}
		}
		bump(&totals.command_retained, u64(res.encoded))
	}
	return .Ok, result
}

@(private)
draw_impl :: proc(p: ^Pool, t: Ticket, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha, region: Region, full: bool) -> (Status, bool) {
	st, n := enter(p)
	if st != .Ok {return st, false}
	defer leave(p)
	NS.scoped_autoreleasepool()
	ticket := to_dec_ticket(t)
	// Validate the ticket before using the slot even for a fully clipped draw.
	index, gate := dec.ticket_gate(&n.ledger, ticket)
	if gate != .Ok {return status_of(gate), false}
	if n.ledger.slots[index].phase != .Ready {return .Phase, false}
	lease := &n.leases[index]
	size: [2]u64
	fail := observe_draw(n, lease, r, cmd, target, alpha, &size)
	width, height := size[0], size[1]
	rects: Region
	if fail == .None {
		if !full {
			rects = region
		} else {
			all := Pixel_Rect{0, 0, i64(width), i64(height)}
			rects = {all, all, .Identity}
		}
	}
	req := dec.prepare_region(&n.ledger, ticket, fail, width, height, rects.destination, rects.clip, u8(rects.orientation))
	if req.plan.visible {
		bump(&totals.draw_requests)
		fail = encode_draw(n, lease, r, cmd, target, alpha, req.plan)
	}
	res, encoded := dec.finish_region(&n.ledger, req, fail)
	if encoded {
		cmd->retain()
		lease.command = cmd
		bump(&totals.command_retained)
	}
	return status_of(res.status), encoded
}

@(private)
Region_Uniforms :: struct {
	origin, start, denominator: [2]f32,
	axis: [2]i32,
}
#assert(size_of(Region_Uniforms) == 32)
#assert(offset_of(Region_Uniforms, origin) == 0 && offset_of(Region_Uniforms, start) == 8)
#assert(offset_of(Region_Uniforms, denominator) == 16 && offset_of(Region_Uniforms, axis) == 24)

@(private)
open_overlay_encoder :: proc(r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target) -> (enc: ^gpu.Encoder, fail: dec.Draw_Fail) {
	pass: ^gpu.Pass
	if !should_fail(&faults.pass) {pass = gpu.overlay_pass(target)}
	if pass == nil {return nil, .Encoding}
	if !should_fail(&faults.encoder) {enc = gpu.begin_overlay(cmd, pass)}
	if enc == nil {return nil, .Encoding}
	bump(&totals.encoder_begins)
	if !gpu.owns_encoder(r, enc) || should_fail(&faults.encoder_foreign) {
		gpu.end_overlay(enc)
		bump(&totals.encoder_ends)
		return nil, .Device
	}
	return enc, .None
}

@(private)
encode_layer :: #force_inline proc(
	n: ^Native,
	enc: ^gpu.Encoder,
	lease: ^Lease,
	alpha: Alpha,
	plan: dec.Region_Plan,
	last_pipeline: ^^MTL.RenderPipelineState,
) {
	pipeline := n.straight if alpha == .Straight else n.premultiplied
	enc->setScissorRect({NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width), NS.UInteger(plan.height)})
	params := Region_Uniforms {
		origin      = {f32(plan.x), f32(plan.y)},
		start       = {f32(plan.u.start), f32(plan.v.start)},
		denominator = {f32(plan.u.denominator), f32(plan.v.denominator)},
		axis        = {plan.u.axis, plan.v.axis},
	}
	if last_pipeline^ != pipeline {
		enc->setRenderPipelineState(pipeline)
		last_pipeline^ = pipeline
		bump(&totals.pipeline_binds)
	}
	enc->setFragmentTexture(lease.texture, 0)
	enc->setFragmentBytes(([^]byte)(&params)[:size_of(params)], 0)
	enc->drawPrimitives(.Triangle, 0, 3)
	bump(&totals.draw_calls)
}

@(private)
encode_draw :: proc(n: ^Native, lease: ^Lease, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, alpha: Alpha, plan: dec.Region_Plan) -> dec.Draw_Fail {
	enc, fail := open_overlay_encoder(r, cmd, target)
	if fail != .None {return fail}
	defer {
		gpu.end_overlay(enc)
		bump(&totals.encoder_ends)
	}
	last_pipeline: ^MTL.RenderPipelineState
	encode_layer(n, enc, lease, alpha, plan, &last_pipeline)
	return .None
}

@(private)
encode_batch :: proc(n: ^Native, r: ^gpu.Renderer, cmd: ^gpu.Command, target: ^gpu.Target, req: ^dec.Batch_Request) -> dec.Draw_Fail {
	enc, fail := open_overlay_encoder(r, cmd, target)
	if fail != .None {return fail}
	defer {
		gpu.end_overlay(enc)
		bump(&totals.encoder_ends)
	}
	last_pipeline: ^MTL.RenderPipelineState
	for i in u32(0) ..< req.count {
		if !req.plans[i].visible {continue}
		encode_layer(n, enc, &n.leases[req.slots[i]], Alpha(req.alphas[i]), req.plans[i], &last_pipeline)
	}
	return .None
}
