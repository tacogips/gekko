#+build darwin
package gekko_pixel_buffer

// Public types of the CoreVideo image importer. A host hands one finished BGRA pixel buffer to
// a per-device Pool, draws it into an existing Gekko color target and later retires the ticket.
// Playback, AVFoundation decode, YUV or HDR conversion and document policy are not here.

import "base:intrinsics"
import "core:sync"
import dec "decisions"

// A borrowed, valid CVPixelBufferRef. Gekko validates nil and the buffer's observable layout,
// never an arbitrary pointer. A forged pointer, an invalid backing store or a producer that
// writes while the buffer is imported violates the contract.
Buffer :: distinct rawptr

// Half-open target pixel coordinates, measured from the top left.
Pixel_Rect :: dec.Pixel_Rect
Orientation :: enum u8 {
	Identity, CW90, CW180, CW270,
	Mirror, Mirror_CW90, Mirror_CW180, Mirror_CW270,
}
#assert(u8(Orientation.Identity) == 0 && u8(Orientation.CW90) == 1 && u8(Orientation.CW180) == 2 && u8(Orientation.CW270) == 3)
#assert(u8(Orientation.Mirror) == 4 && u8(Orientation.Mirror_CW90) == 5 && u8(Orientation.Mirror_CW180) == 6 && u8(Orientation.Mirror_CW270) == 7)
Region :: struct {
	destination, clip: Pixel_Rect,
	orientation: Orientation,
}

Policy :: enum u8 {
	// Reject any source without an IOSurface (Not_Shareable). Never copies.
	Direct_Only,
	// A source without an IOSurface is copied once through a checked upload and reported as Copy.
	Allow_Copy,
}

Path :: enum u8 {
	None,
	// Zero-copy: the CVMetalTexture wrapper of an IOSurface-backed buffer is sampled directly.
	Direct,
	// Explicit fallback: one synchronous upload of row*height logical bytes.
	Copy,
}

// Straight alpha is multiplied by source alpha when blended. Premultiplied alpha is not.
// Gekko never premultiplies or un-premultiplies the source.
Alpha :: enum u8 {
	Straight,
	Premultiplied,
}

// Values are shared with the proved decisions and must not be reordered.
Status :: enum u8 {
	Ok            = 0,
	Owner         = 1,
	Closed        = 2,
	Busy          = 3,
	Input         = 4,
	Format        = 5,
	Dimensions    = 6,
	Layout        = 7,
	Overflow      = 8,
	Not_Shareable = 9,
	Full          = 10,
	Exhausted     = 11,
	Allocation    = 12,
	Mapping       = 13,
	Device        = 14,
	Access        = 15,
	Stale         = 16,
	Duplicate     = 17,
	Phase         = 18,
	Target        = 19,
	Encoding      = 20,
	Pending       = 21,
	GPU_Error     = 22,
}

// A value for detecting misuse. It carries no authentication.
Ticket :: struct {
	owner:      u64,
	generation: u64,
	slot:       u32,
}

Image :: struct {
	ticket: Ticket,
	size:   [2]int,
	path:   Path,
}

// A zero-initialized stable owner with opaque storage. Never copy or move a bound Pool.
Pool :: struct {
	self:   ^Pool,
	thread: int,
	busy:   bool,
	state:  rawptr,
}

// Process-wide operation counts maintained by the importer. They exist for acceptance
// evidence and are compiled out when PIXEL_BUFFER_COUNTERS is false. Updates are atomic.
Counters :: struct {
	input_retained:    u64,
	input_released:    u64,
	wrapper_made:      u64,
	wrapper_released:  u64,
	upload_made:       u64,
	upload_released:   u64,
	command_retained:  u64,
	command_released:  u64,
	cache_made:        u64,
	cache_released:    u64,
	device_retained:   u64,
	device_released:   u64,
	pipelines_made:    u64,
	pipelines_released: u64,
	state_made:        u64,
	state_released:    u64,
	flushes:           u64,
	mapping_attempts:  u64,
	mapping_rollbacks: u64,
	locks:             u64,
	unlocks:           u64,
	base_reads:        u64,
	upload_calls:      u64,
	upload_bytes:      u64,
	draw_requests:     u64,
	draw_calls:        u64,
	encoder_begins:             u64,
	encoder_ends:               u64,
	submits_observed:           u64,
	staging_alloc:              u64,
	staging_release:            u64,
	staging_reuse:              u64,
	staging_evict:              u64,
	staging_linear_uploads:     u64,
	staging_tiled_uploads:      u64,
	staging_bytes_allocated:    u64,
	staging_bytes_released:     u64,
	staging_high_water_entries: u64,
	staging_high_water_bytes:   u64,
}

COUNTERS :: #config(PIXEL_BUFFER_COUNTERS, true)

@(private)
totals: Counters

@(private)
COUNTER_FIELDS :: size_of(Counters) / size_of(u64)
#assert(size_of(Counters) == COUNTER_FIELDS * size_of(u64))

// Snapshot of the process-wide counters. Every field is read with a relaxed atomic load and
// every update is an atomic add, so independent per-device pools may run on separate threads.
// A snapshot taken while other threads are active is not a cross-field consistent cut.
counters :: proc() -> (c: Counters) {
	src := (^[COUNTER_FIELDS]u64)(&totals)
	dst := (^[COUNTER_FIELDS]u64)(&c)
	for i in 0 ..< COUNTER_FIELDS {
		dst[i] = intrinsics.atomic_load_explicit(&src[i], .Relaxed)
	}
	return
}

reset_counters :: proc() {
	dst := (^[COUNTER_FIELDS]u64)(&totals)
	for i in 0 ..< COUNTER_FIELDS {
		intrinsics.atomic_store_explicit(&dst[i], 0, .Relaxed)
	}
}

@(private)
bump :: #force_inline proc "contextless" (c: ^u64, n: u64 = 1) {
	when COUNTERS {
		intrinsics.atomic_add_explicit(c, n, .Relaxed)
	}
}

@(private)
bump_max :: #force_inline proc "contextless" (c: ^u64, v: u64) {
	when COUNTERS {
		for {
			cur := intrinsics.atomic_load_explicit(c, .Relaxed)
			if v <= cur {return}
			if _, swapped := intrinsics.atomic_compare_exchange_weak_explicit(c, cur, v, .Relaxed, .Relaxed); swapped {
				return
			}
		}
	} else {
		_ = c
		_ = v
	}
}

// Test seam: counted failures. Only in-package tests assign it.
@(private)
Fault_Plan :: struct {
	storage:         int,
	cache:           int, // cache creation error with a live out-value (released), Mapping
	cache_attrs:     int, // texture attribute dictionary allocation, Allocation
	cache_alloc:     int, // CV_RETURN_ALLOCATION_FAILED from cache creation, Allocation
	descriptor:      int, // pipeline descriptor object allocation, Allocation
	pipeline_a:      int,
	pipeline_b:      int,
	wrapper:         int,
	nil_get:         int,
	tex_device:      int, // mapped or uploaded texture reports a foreign device
	tex_surface:     int, // mapped texture reports a foreign IOSurface
	texture:         int,
	lock:            int,
	base:            int,
	unlock:          int,
	pass:            int,
	encoder:         int,
	encoder_foreign: int, // opened encoder fails the renderer ownership check, Device
	device_mixup:     bool,
	// Benchmark only: pretend the source has no IOSurface during selection.
	no_surface:       bool,
	// Optimization test seams: linear view failure, forced tiled fallback, benchmark baseline mode.
	staging_view:     int,
	force_tiled:      bool,
	no_staging_reuse: bool,
}

@(private)
faults: Fault_Plan

// Compile-time gated sub-phase timing hook for test_benchmark_optimization only.
@(private)
OPT_BENCH :: #config(PIXEL_BUFFER_OPT_BENCH, false)

@(private)
Opt_Bench_Timing :: struct {
	now_ns:    proc() -> i64,
	alloc_ns:  i64,
	upload_ns: i64,
}

@(private)
opt_bench: Opt_Bench_Timing

@(private)
opt_bench_mark :: #force_inline proc() -> i64 {
	when OPT_BENCH {
		if opt_bench.now_ns != nil {return opt_bench.now_ns()}
	}
	return 0
}

@(private)
opt_bench_record :: #force_inline proc(dst: ^i64, start: i64) {
	when OPT_BENCH {
		if opt_bench.now_ns != nil {dst^ = opt_bench.now_ns() - start}
	} else {
		_ = dst
		_ = start
	}
}

// Compile-time gated Copy acquisition stall probe for the opt-in benchmark driver only.
// Compiled out completely in default, shipping and probe-off builds.
@(private)
STALL_PROBE :: #config(PIXEL_BUFFER_STALL_PROBE, false)

when STALL_PROBE {
	Stall_Prep_Mode :: enum u8 {
		None        = 0,
		Hit         = 1,
		Alloc_Empty = 2,
		Alloc_Evict = 3,
	}

	Stall_Upload_Path :: enum u8 {
		None        = 0,
		Linear_Bulk = 1,
		Linear_Rows = 2,
		Tiled       = 3,
	}

	Stall_Probe_Record :: struct {
		present:         bool,
		unpooled:        bool,
		frame_token:     u64,
		writes:          u32,
		resource_t0:     i64,
		resource_t1:     i64,
		lock_t0:         i64,
		lock_t1:         i64,
		upload_t0:       i64,
		upload_t1:       i64,
		unlock_t0:       i64,
		unlock_t1:       i64,
		prep_mode:       Stall_Prep_Mode,
		allocated_fresh: bool,
		upload_path:     Stall_Upload_Path,
		width:           u64,
		height:          u64,
		src_pitch:       u64,
		dst_pitch:       u64,
		has_dst_pitch:   bool,
		payload_bytes:   u64,
	}

	@(private)
	Stall_Probe_State :: struct {
		now_ns:       proc() -> i64,
		armed:        bool,
		frame_token:  u64,
		upload_path:  Stall_Upload_Path,
		upload_bytes: u64,
		record:       Stall_Probe_Record,
	}

	@(private)
	stall_probe: Stall_Probe_State

	@(private)
	stall_probe_mark :: #force_inline proc() -> i64 {
		if stall_probe.armed && stall_probe.now_ns != nil {
			return stall_probe.now_ns()
		}
		return 0
	}

	stall_probe_bind_clock :: proc(now_ns: proc() -> i64) {
		stall_probe = {now_ns = now_ns}
	}

	stall_probe_unbind :: proc() {
		stall_probe = {}
	}

	stall_probe_arm :: proc(frame_token: u64) {
		stall_probe.armed = true
		stall_probe.frame_token = frame_token
		stall_probe.upload_path = .None
		stall_probe.upload_bytes = 0
		stall_probe.record = {}
	}

	stall_probe_consume :: proc() -> Stall_Probe_Record {
		rec := stall_probe.record
		stall_probe.armed = false
		stall_probe.frame_token = 0
		stall_probe.upload_path = .None
		stall_probe.upload_bytes = 0
		stall_probe.record = {}
		return rec
	}

	stall_probe_disarm :: proc() {
		stall_probe.armed = false
		stall_probe.frame_token = 0
		stall_probe.upload_path = .None
		stall_probe.upload_bytes = 0
		stall_probe.record = {}
	}
}

// Returns true when the Nth next acquisition must fail.
@(private)
should_fail :: proc "contextless" (counter: ^int) -> bool {
	if counter^ > 0 {
		counter^ -= 1
		return counter^ == 0
	}
	return false
}

@(private)
thread_id :: proc() -> int {
	return int(sync.current_thread_id())
}

@(private)
status_of :: proc "contextless" (s: dec.Status) -> Status {
	return Status(u8(s))
}

#assert(size_of(Status) == size_of(dec.Status))
#assert(u8(Status.GPU_Error) == u8(dec.Status.GPU_Error))
#assert(u8(Status.Stale) == u8(dec.Status.Stale))
#assert(u8(Status.Not_Shareable) == u8(dec.Status.Not_Shareable))
