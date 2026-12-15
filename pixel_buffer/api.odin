#+build darwin
package gekko_pixel_buffer

// Public types of the CoreVideo image importer. A host hands one finished BGRA pixel buffer to
// a per-device Pool, draws it into an existing Gekko color target and later retires the ticket.
// Playback, AVFoundation decode, YUV or HDR conversion and document policy are not here.

import "core:sync"
import dec "decisions"

// A borrowed, valid CVPixelBufferRef. Gekko validates nil and the buffer's observable layout,
// never an arbitrary pointer. A forged pointer, an invalid backing store or a producer that
// writes while the buffer is imported violates the contract.
Buffer :: distinct rawptr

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
// evidence and are compiled out when PIXEL_BUFFER_COUNTERS is false. Not thread safe.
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
	encoder_begins:    u64,
	encoder_ends:      u64,
	submits_observed:  u64,
}

COUNTERS :: #config(PIXEL_BUFFER_COUNTERS, true)

@(private)
totals: Counters

// Snapshot of the process-wide counters.
counters :: proc() -> Counters {
	return totals
}

reset_counters :: proc() {
	totals = {}
}

@(private)
bump :: #force_inline proc "contextless" (c: ^u64, n: u64 = 1) {
	when COUNTERS {
		c^ += n
	}
}

// Test seam: counted failures. Only in-package tests assign it.
@(private)
Fault_Plan :: struct {
	storage:         int,
	cache:           int,
	pipeline_a:      int,
	pipeline_b:      int,
	wrapper:         int,
	nil_get:         int,
	texture:         int,
	lock:            int,
	base:            int,
	unlock:          int,
	pass:            int,
	encoder:         int,
	device_mixup:    bool,
	// Benchmark only: pretend the source has no IOSurface during selection.
	no_surface:      bool,
}

@(private)
faults: Fault_Plan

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
