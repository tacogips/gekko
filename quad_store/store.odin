#+build darwin
package gekko_quad_store

// Persistent ordered rectangle instance store for the existing Gekko quad pipeline.
//
// The application owns projection, clipping, span order, text, cache keys and submission. This
// package owns exactly one thing: a shared Metal buffer of 32-byte quad records, uploaded as one
// contiguous replacement and drawn as validated instance ranges into a borrowed encoder. Client
// code imports `gpu` and this package only; it never names Metal types, resource options,
// selectors or shader constants.
//
// Lifetime. A Store borrows its renderer (and through it the device and quad pipeline) and owns
// one buffer. The host keeps the renderer alive and stable until `destroy`. One owner serializes
// every call on a Store. From the first successful `encode` until every command that references the
// buffer is abandoned unsubmitted or has reached a terminal GPU state, the owner must not call
// `upload` or `destroy` (quiescence is the owner's precondition: an encoder cannot report future
// submission). `validate_range` and `encode` never mutate the Store.
//
// Failure. A failed or empty `upload` leaves zero drawable records, and the old allocation stays
// for retry. A non-None Error never changes what is bound, drawn or owned beyond that. All Errors
// are plain values; nothing is allocated for a message.
// design.md, "Boundary and proposed API", is the contract these procedures implement.

import "core:mem"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import gpu "../gpu"
import m "../metal"

// Counters for the owner: native allocations and uploads performed by one successful `upload`.
Delta :: struct {
	buffer_creations, buffer_uploads, uploaded_bytes: u64,
}

// Exactly the shader's QuadConstants: left, top, right, bottom in NDC and straight RGBA.
Record :: struct #align (16) {
	rect, color: [4]f32,
}
#assert(size_of(Record) == STRIDE)
#assert(align_of(Record) == 16)
#assert(offset_of(Record, rect) == 0)
#assert(offset_of(Record, color) == 16)
#assert(size_of(Record) == size_of(m.Quad_Constants))
#assert(align_of(Record) == align_of(m.Quad_Constants))
#assert(offset_of(Record, color) == offset_of(m.Quad_Constants, color))
#assert(size_of(int) == 8 && size_of(uint) == 8 && size_of(NS.UInteger) == 8)

// Zero-initialize stable storage, never copy a live Store and use only the operations of this
// package. The fields are implementation-owned.
Store :: struct {
	renderer:    ^gpu.Renderer,
	device:      ^gpu.Device,
	pipeline:    ^MTL.RenderPipelineState,
	buffer:      ^MTL.Buffer,
	mapped:      rawptr,
	capacity:    int, // bytes
	live:        int, // initialized records of the latest successful replacement
	initialized: bool,
}

// ---- preparation ------------------------------------------------------------------------------------

@(private)
MAX_EXACT_F64_INT :: 1 << 53

// Prepare one record from an already clipped and snapped pixel box on a target of exactly
// `pixels`. Rejects an empty, reversed or out-of-range box, an invalid color or zero alpha with a
// zero Record and false. Color bits are copied unchanged, including signed zero.
prepare :: proc(box: gpu.Pixel_Box, pixels: [2]int, rgba: [4]f32) -> (Record, bool) {
	if !box_ok(box.left, box.top, box.right, box.bottom, pixels.x, pixels.y) ||
	   !gpu.color_valid(rgba) || !(rgba[3] > 0) {
		return {}, false
	}
	if pixels.x > MAX_EXACT_F64_INT || pixels.y > MAX_EXACT_F64_INT {
		return prepare_wide(box, pixels, rgba), true
	}
	rec := Record {
		rect = {
			gpu.ndc_x(box.left, pixels.x),
			gpu.ndc_y(box.top, pixels.y),
			gpu.ndc_x(box.right, pixels.x),
			gpu.ndc_y(box.bottom, pixels.y),
		},
		color = rgba,
	}
	return rec, true
}

// Kept out of line with optimization disabled so LLVM cannot inline or vectorize the int64 to f32
// conversions through f64, which would double-round integers above 2^53 (see metal/pack.odin).
@(private = "file", cold, optimization_mode = "none")
prepare_wide :: #force_no_inline proc(box: gpu.Pixel_Box, pixels: [2]int, rgba: [4]f32) -> Record {
	return Record {
		rect = {
			gpu.ndc_x(box.left, pixels.x),
			gpu.ndc_y(box.top, pixels.y),
			gpu.ndc_x(box.right, pixels.x),
			gpu.ndc_y(box.bottom, pixels.y),
		},
		color = rgba,
	}
}

// ---- guards -----------------------------------------------------------------------------------------

// Storage: nil and uninitialized storage never follow pointers.
@(private)
storage_check :: proc(s: ^Store) -> Error {
	if s == nil {return .Invalid_Store}
	if s.initialized {return .None}
	if s^ == (Store{}) {return .Not_Ready}
	return .Invalid_Store
}

// Owner: readiness, device, pipeline identity (pointer comparisons before any message), then the
// device buffer limit clamped in unsigned arithmetic.
@(private)
owner_check :: proc(s: ^Store) -> (limit: int, e: Error) {
	if !gpu.ready(s.renderer) {return 0, .Not_Ready}
	if s.renderer.device != s.device {return 0, .Wrong_Device}
	if s.renderer.pipeline != s.pipeline {return 0, .Wrong_Pipeline}
	if s.pipeline->device() != s.device {return 0, .Wrong_Device}
	return hook_limit(clamp_limit(uint(s.device->maxBufferLength()))), .None
}

// Existing allocation. A nil buffer with zero capacity and no mapping is the normal empty state.
@(private)
alloc_check :: proc(s: ^Store, limit: int) -> Error {
	if s.buffer == nil {
		if s.capacity != 0 || s.mapped != nil {return .Mapping}
		return .None
	}
	if s.buffer->device() != s.device || hook_fault(.Reuse_Foreign) {return .Wrong_Device}
	if s.buffer->storageMode() != .Shared || hook_fault(.Reuse_Mode) {return .Mapping}
	if s.capacity < 0 {return .Overflow}
	if s.capacity > limit {return .Device_Limit}
	if s.capacity == 0 || uint(s.buffer->length()) < uint(s.capacity) || s.mapped == nil {return .Mapping}
	return .None
}

@(private)
guards :: proc(s: ^Store) -> (limit: int, e: Error) {
	if e = storage_check(s); e != .None {return 0, e}
	return guards_after_storage(s)
}

@(private)
guards_after_storage :: proc(s: ^Store) -> (limit: int, e: Error) {
	if limit, e = owner_check(s); e != .None {return 0, e}
	if e = alloc_check(s, limit); e != .None {return 0, e}
	return limit, .None
}

// ---- lifecycle --------------------------------------------------------------------------------------

// Borrow the renderer's device and quad pipeline. No buffer is allocated here. A failure leaves
// the storage untouched.
init :: proc(s: ^Store, r: ^gpu.Renderer) -> Error {
	if s == nil {return .Invalid_Store}
	if s.initialized {return .Already_Initialized}
	if s^ != (Store{}) {return .Invalid_Store}
	if !gpu.ready(r) {return .Not_Ready}
	{
		NS.scoped_autoreleasepool()
		if r.pipeline->device() != r.device {return .Wrong_Device}
	}
	s^ = Store {
		renderer    = r,
		device      = r.device,
		pipeline    = r.pipeline,
		initialized = true,
	}
	return .None
}

// Idempotent. Releases the owned buffer once and zeroes the storage; never touches the renderer.
// The owner has proved every referencing command retired first.
destroy :: proc(s: ^Store) {
	if s == nil {return}
	if s.initialized && s.buffer != nil {
		NS.scoped_autoreleasepool()
		s.buffer->release()
		hook_put()
		trace(.Release, rawptr(s.buffer))
	}
	s^ = {}
}

// ---- upload -----------------------------------------------------------------------------------------

// Replace the whole contents with `records` (padding included) as one contiguous copy. On success
// exactly `len(records)` records are drawable. On any error the Delta is zero, live is zero and the
// previous allocation stays for retry. An empty slice succeeds after the guards, keeps the
// capacity and invalidates the prefix. Requires quiescence (see the package comment).
upload :: proc(s: ^Store, records: []Record) -> (d: Delta, e: Error) {
	if e = storage_check(s); e != .None {return {}, e}
	s.live = 0
	limit: int
	if limit, e = guards_after_storage(s); e != .None {return {}, e}
	n := len(records)
	plan := upload_plan(s.capacity, limit, n)
	if plan.e != .None {return {}, plan.e}
	if n == 0 {return {}, .None}
	data := raw_data(records)
	if data == nil {return {}, .Invalid_Data}
	if !plan.grow {
		mem.copy(s.mapped, rawptr(data), plan.bytes)
		hook_copy()
		trace(.Copy, nil, plan.bytes)
		s.live = n
		return {0, 1, u64(plan.bytes)}, .None
	}
	NS.scoped_autoreleasepool()
	next, mapped, err := acquire(s.device, plan.want)
	if err != .None {return {}, err}
	mem.copy(mapped, rawptr(data), plan.bytes)
	hook_copy()
	trace(.Copy, nil, plan.bytes)
	old := s.buffer
	s.buffer, s.mapped, s.capacity, s.live = next, mapped, plan.want, n
	if old != nil {
		old->release()
		hook_put()
		trace(.Release, rawptr(old))
	}
	return {1, 1, u64(plan.bytes)}, .None
}

// Create one Shared candidate of `want` bytes. Every rejected non-nil candidate is released once.
@(private)
acquire :: proc(device: ^gpu.Device, want: int) -> (b: ^MTL.Buffer, mapped: rawptr, e: Error) {
	b = device->newBufferWithLength(NS.UInteger(want), MTL.ResourceOptions{})
	if b != nil {hook_got()}
	trace(.Create, rawptr(b), want)
	if hook_fault(.Nil_Buffer) {
		reject(b)
		return nil, nil, .Allocation
	}
	if b == nil {return nil, nil, .Allocation}
	if b->device() != device || hook_fault(.Cand_Foreign) {
		reject(b)
		return nil, nil, .Wrong_Device
	}
	if b->storageMode() != .Shared || hook_fault(.Cand_Mode) {
		reject(b)
		return nil, nil, .Mapping
	}
	if uint(b->length()) < uint(want) || hook_fault(.Cand_Short) {
		reject(b)
		return nil, nil, .Allocation
	}
	mapped = b->contents()
	if mapped == nil || hook_fault(.Cand_Nil_Contents) {
		reject(b)
		return nil, nil, .Mapping
	}
	return b, mapped, .None
}

@(private)
reject :: proc(b: ^MTL.Buffer) {
	if b != nil {
		b->release()
		hook_put()
		trace(.Release, rawptr(b))
	}
}

// ---- reads ------------------------------------------------------------------------------------------

// The shared range plan of both read operations. Returns the byte offset of the span.
@(private)
range_check :: proc(s: ^Store, limit, first, count: int) -> (offset: int, e: Error) {
	offset, _, e = range_plan(s.capacity, limit, s.live, first, count, s.buffer != nil && s.mapped != nil)
	return
}

// Check storage, owner, allocation and the range. Needs no encoder and mutates nothing.
validate_range :: proc(s: ^Store, first, count: int) -> Error {
	limit, e := guards(s)
	if e != .None {return e}
	_, e = range_check(s, limit, first, count)
	return e
}

// Draw `count` records from record index `first` as one instanced triangle strip. The encoder is
// borrowed for this call only: the store binds its pipeline and the shared buffer at the span's
// byte offset in vertex slot zero, issues one four-vertex draw with base instance zero and leaves
// all bindings dirty. Any error happens before the first setter. No vertex bytes, viewport or
// scissor are set. Neither the host nor the store retires a reader here.
encode :: proc(s: ^Store, enc: ^gpu.Encoder, first, count: int) -> Error {
	limit, e := guards(s)
	if e != .None {return e}
	if enc == nil {return .Invalid_Encoder}
	if hook_encoder_device(enc->device()) != rawptr(s.device) {return .Wrong_Device}
	offset: int
	if offset, e = range_check(s, limit, first, count); e != .None {return e}
	enc->setRenderPipelineState(s.pipeline)
	trace(.Bind_Pipeline, rawptr(s.pipeline))
	enc->setVertexBuffer(s.buffer, NS.UInteger(offset), 0)
	trace(.Bind_Buffer, rawptr(s.buffer), offset, 0)
	enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))
	trace(.Draw, nil, int(MTL.PrimitiveType.TriangleStrip), 0, 4, count, 0)
	return .None
}
