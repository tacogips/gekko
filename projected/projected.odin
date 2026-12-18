#+build darwin
package gekko_projected

// Ordered projected textured planes and depth-tested connectors for macOS
// Metal. The caller supplies painter order, clip-space corners, UVs, opacity,
// pixel clips and borrowed textures; camera, sorting, hit testing and all
// scene policy stay with the caller. One token covers one encode on one
// borrowed gpu frame; the frame owner alone submits, presents, waits and
// reads back. See design.md for the full contract and implementation.md for
// the file map. Metal types and shaders stay inside this package.

import "core:mem"
import "core:sync"
import gpu "../gpu"
import lt "lifetime"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Error :: enum {
	None,
	Owner,
	Closed,
	Stale,
	Busy,
	Bad_Input,
	Empty,
	Capacity,
	Exhausted,
	Device,
	Unsupported,
	Alias,
	Allocation,
	Unavailable,
	Discard_Required,
	Pending,
	GPU_Error,
}

// Caller-owned handle. Zero-initialize at a stable address; never copy a live
// handle and never modify the fields. All calls serialize on the initializing
// thread inside the host autorelease pool.
Pass :: struct {
	self:  rawptr,
	thread: int,
	state: rawptr,
}

// Copyable identifier for one reservation. Never dereference its fields as
// pointers: owner and pass_id are identity values only.
Token :: struct {
	owner:   rawptr,
	pass_id: u64,
	slot:    int,
	gen:     u64,
}

// Borrowed frame supplied by the frame owner for one encode.
Frame :: struct {
	renderer: ^gpu.Renderer,
	command:  ^gpu.Command,
	target:   ^gpu.Target,
	pixels:   [2]int,
}

// One ordered textured plane. corners are homogeneous clip-space xyzw in
// TL,TR,BR,BL order; uv runs (0,0) top-left per texture top; opacity in
// [0,1]; clip is a half-open pixel box; texture is borrowed for the encode.
Plane :: struct {
	corners: [4][4]f32,
	uv:      [4][2]f32,
	opacity: f32,
	clip:    gpu.Pixel_Box,
	texture: ^gpu.Texture,
}

// One ordered premultiplied connector segment in clip space.
Segment :: struct {
	endpoints: [2][4]f32,
	rgba:      [4]f32,
	clip:      gpu.Pixel_Box,
}

// Cumulative counters plus exact submitted gauges. Cumulative u64 fields
// saturate with overflow set instead of wrapping.
Stats :: struct {
	capacity:           int,
	resident_bytes:     u64,
	depth_allocations:  u64,
	depth_reuses:       u64,
	buffer_reuses:      u64,
	uploaded_bytes:     u64,
	plane_draws:        u64,
	link_draws:         u64,
	submitted:          u64,
	submitted_current:  u64,
	submitted_peak:     u64,
	terminal_failures:  u64,
	unsafe_reuse:       u64,
	overflow:           bool,
}

@(private)
SHADER_SOURCE :: #load("shaders.metal", string)

// Instance ABI: eight float4 lanes, 128 bytes, offsets 0,16,...,112.
@(private)
Instance :: struct #align (16) {
	lanes: [8][4]f32,
}
#assert(size_of(Instance) == 128)
#assert(align_of(Instance) == 16)
#assert(offset_of(Instance, lanes) == 0)

@(private)
REC_BYTES :: 128
@(private)
MAX_CAPACITY :: 65536
@(private)
MAX_AXIS :: 8192

@(private)
Native_Slot :: struct {
	pixels:    [2]int, // reserved extent, valid while depth != nil
	depth:     ^MTL.Texture, // owned +1 cached depth target
	command:   ^gpu.Command, // pinned +1 while encoded/submitted/discard
	target:    ^gpu.Target, // pinned +1
	ref_count: int, // pinned texture refs in the per-slot array
	mapped_once: bool,
}

@(private)
State :: struct {
	allocator: mem.Allocator,
	renderer:  ^gpu.Renderer,
	device:    ^gpu.Device, // retained +1 at init
	pass_id:   u64,
	capacity:  int,
	life:      lt.State,
	slots:     [2]Native_Slot,
	refs:      [2][]^gpu.Texture,
	plane_pipe: ^MTL.RenderPipelineState,
	link_pipe:  ^MTL.RenderPipelineState,
	depth_always: ^MTL.DepthStencilState,
	depth_less:   ^MTL.DepthStencilState,
	buffers:   [2]^MTL.Buffer,
	mapped:    [2]rawptr,
	// counters
	depth_allocations, depth_reuses, buffer_reuses, uploaded_bytes: u64,
	plane_draws, link_draws, submitted:                               u64,
	submitted_current, submitted_peak, terminal_failures:             u64,
	unsafe_reuse:                                                      u64,
	overflow:                                                          bool,
}

// Test-only fault seams (in-package tests only). When set, the next encode
// on the setting thread fails at that stage exactly as a native failure
// there would. Thread-local so parallel test threads cannot steal or be
// hit by another test's armed fault.
@(private, thread_local)
fault_begin_overlay: bool
@(private, thread_local)
fault_after_open: bool
// Descriptor-stage failure seam: next encode fails where overlay_pass
// creation would fail, before any encoder opens (Unavailable, Reserved).
@(private, thread_local)
fault_overlay_pass: bool
// Mid-batch seam: when > 0, fail after that many draws have been issued
// across planes then links (Discard_Required, pins retained).
@(private, thread_local)
fault_after_draws: int
// Terminal-evidence seam: next complete() poll observes command Error.
@(private, thread_local)
fault_complete_error: bool

@(private)
thread_id :: proc() -> int {
	return int(sync.current_thread_id())
}

// Process-wide identity source: monotonic, never recycled, even after reinit
// at the same address. Issued ids are burned on rollback.
@(private)
next_pass_id: u64
@(private)
next_pass_mu: sync.Mutex

// Issue the next identity from an explicit counter. Production calls this
// under next_pass_mu on the process-global counter; tests exercise
// monotonicity and exhaustion on a local counter without mutating (or
// racing) the live global.
@(private)
issue_pass_id_from :: proc(counter: ^u64) -> (u64, Error) {
	if counter^ == max(u64) {
		return 0, .Exhausted
	}
	counter^ += 1
	return counter^, .None
}

@(private)
issue_pass_id :: proc() -> (u64, Error) {
	sync.lock(&next_pass_mu)
	defer sync.unlock(&next_pass_mu)
	return issue_pass_id_from(&next_pass_id)
}

// ---- handle and token dispatch -------------------------------------------------

// Common guard for every entry except init. Checks run before state is
// followed: nil owner, all-zero (closed), self identity, thread, nil state.
@(private)
check_handle :: proc(p: ^Pass) -> (^State, Error) {
	if p == nil {
		return nil, .Owner
	}
	if p.self == nil && p.thread == 0 && p.state == nil {
		return nil, .Closed
	}
	if p.self != rawptr(p) {
		return nil, .Owner
	}
	if p.thread != thread_id() {
		return nil, .Owner
	}
	if p.state == nil {
		return nil, .Closed
	}
	return (^State)(p.state), .None
}

// Token dispatch shared by encode/cancel/submitted/complete: owner, then
// pass_id, slot range and generation (stale), never indexing before the
// slot is valid. Phase acceptance is left to each operation.
@(private)
check_token :: proc(p: ^Pass, st: ^State, t: Token) -> (int, Error) {
	if t.owner != rawptr(p) {
		return 0, .Owner
	}
	if t.pass_id == 0 || t.pass_id != st.pass_id {
		return 0, .Stale
	}
	if t.slot < 0 || t.slot > 1 {
		return 0, .Stale
	}
	if t.gen == 0 {
		return 0, .Stale
	}
	if t.gen != st.life.slots[t.slot].gen {
		return 0, .Stale
	}
	return t.slot, .None
}

// Map a lifetime result code to the public error for an operation. Code 3 is
// Allocation for acquire (op 0) and Pending for cancel/submit/poll.
@(private)
map_code :: proc(code: int, op: int) -> Error {
	switch code {
	case 0:
		return .None
	case 1:
		return .Busy
	case 2:
		return .Stale
	case 3:
		return .Allocation if op == 0 else .Pending
	case 4:
		return .Discard_Required
	case 5:
		return .GPU_Error
	case 6:
		return .Exhausted
	case 7:
		return .Closed
	}
	return .Busy
}

// Saturating cumulative counter update with sticky overflow.
@(private)
sat_add :: proc(st: ^State, counter: ^u64, delta: u64) {
	if max(u64) - counter^ < delta {
		counter^ = max(u64)
		st.overflow = true
		return
	}
	counter^ += delta
}

// ---- Lean-corresponding checked decisions --------------------------------------

// Production form of Lean `bytes`: total mapped bytes, or 0 when rejected.
// Signed 64-bit guards run before any sum, so huge inputs cannot wrap.
@(private)
checked_bytes :: proc(p, c, cap: i64) -> i64 {
	if p < 0 || c < 0 || cap <= 0 || cap > MAX_CAPACITY {
		return 0
	}
	if p > cap || c > cap - p {
		return 0
	}
	total := p + c
	if total <= 0 {
		return 0
	}
	return REC_BYTES * total
}

// Production form of Lean `axis`: clamped half-open length along one axis.
@(private)
checked_axis :: proc(a, b, size: i64) -> i64 {
	lo := max(a, 0)
	hi := min(b, size)
	if hi <= lo {
		return 0
	}
	return hi - lo
}

// Clamp a pixel clip against the reserved extent in signed 64-bit. Returns
// the clamped box and false when either axis is empty.
@(private)
clamp_box :: proc(box: gpu.Pixel_Box, pixels: [2]int) -> (gpu.Pixel_Box, bool) {
	w := checked_axis(i64(box.left), i64(box.right), i64(pixels.x))
	h := checked_axis(i64(box.top), i64(box.bottom), i64(pixels.y))
	if w <= 0 || h <= 0 {
		return {}, false
	}
	left := max(i64(box.left), 0)
	top := max(i64(box.top), 0)
	return gpu.Pixel_Box{left = int(left), top = int(top), right = int(left + w), bottom = int(top + h)}, true
}

// f32 classification before arithmetic: reject NaN, infinities and
// subnormals; accept signed zero.
@(private)
float_ok :: proc(v: f32) -> bool {
	bits := transmute(u32)v
	exp := (bits >> 23) & 0xff
	if exp == 0xff {
		return false
	}
	if exp == 0 && (bits & 0x7fffff) != 0 {
		return false
	}
	return true
}

@(private)
corner_ok :: proc(v: [4]f32) -> bool {
	for c in v {
		if !float_ok(c) {
			return false
		}
	}
	if v[0] < -65536 || v[0] > 65536 || v[1] < -65536 || v[1] > 65536 || v[2] < -65536 || v[2] > 65536 {
		return false
	}
	return v[3] >= 1.0 / 256.0 && v[3] <= 256
}

// Pixel clip edges must be reversed-free and inside the i32 domain before
// any subtraction.
@(private)
clip_ok :: proc(b: gpu.Pixel_Box) -> bool {
	lo := i64(min(i32))
	hi := i64(max(i32))
	for e in ([4]int{b.left, b.top, b.right, b.bottom}) {
		if i64(e) < lo || i64(e) > hi {
			return false
		}
	}
	return b.right >= b.left && b.bottom >= b.top
}

@(private)
plane_ok :: proc(pl: Plane) -> bool {
	for corner in pl.corners {
		if !corner_ok(corner) {
			return false
		}
	}
	for uv in pl.uv {
		for c in uv {
			if !float_ok(c) || c < 0 || c > 1 {
				return false
			}
		}
	}
	if !float_ok(pl.opacity) || pl.opacity < 0 || pl.opacity > 1 {
		return false
	}
	return clip_ok(pl.clip)
}

@(private)
segment_ok :: proc(sg: Segment) -> bool {
	for e in sg.endpoints {
		if !corner_ok(e) {
			return false
		}
	}
	for c in sg.rgba {
		if !float_ok(c) {
			return false
		}
	}
	a := sg.rgba[3]
	if a < 0 || a > 1 {
		return false
	}
	return sg.rgba[0] >= 0 && sg.rgba[0] <= a && sg.rgba[1] >= 0 && sg.rgba[1] <= a && sg.rgba[2] >= 0 && sg.rgba[2] <= a && clip_ok(sg.clip)
}

// ---- native construction ---------------------------------------------------------

@(private)
make_depth_state :: proc(device: ^gpu.Device, compare: MTL.CompareFunction, write: bool) -> ^MTL.DepthStencilState {
	desc := MTL.DepthStencilDescriptor.alloc()
	if desc == nil {
		return nil
	}
	desc = desc->init()
	if desc == nil {
		return nil
	}
	defer desc->release()
	desc->setDepthCompareFunction(compare)
	desc->setDepthWriteEnabled(write)
	// Depth clip mode is a per-encoder setting (see encode, which calls
	// setDepthClipMode(.Clip)); the descriptor carries none.
	return device->newDepthStencilStateWithDescriptor(desc)
}

@(private)
build_pipeline :: proc(device: ^gpu.Device, is_plane: bool, lib: ^MTL.Library) -> ^MTL.RenderPipelineState {
	if lib == nil {
		return nil
	}
	// NS.AT requires a constant string, so the literal names are selected
	// here rather than passed in as variables.
	vfn: ^MTL.Function
	ffn: ^MTL.Function
	if is_plane {
		vfn = lib->newFunctionWithName(NS.AT("projected_plane_vertex"))
	} else {
		vfn = lib->newFunctionWithName(NS.AT("projected_link_vertex"))
	}
	if vfn == nil {
		return nil
	}
	defer vfn->release()
	if is_plane {
		ffn = lib->newFunctionWithName(NS.AT("projected_plane_fragment"))
	} else {
		ffn = lib->newFunctionWithName(NS.AT("projected_link_fragment"))
	}
	if ffn == nil {
		return nil
	}
	defer ffn->release()
	desc := MTL.RenderPipelineDescriptor.alloc()
	if desc == nil {
		return nil
	}
	desc = desc->init()
	if desc == nil {
		return nil
	}
	defer desc->release()
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	desc->setDepthAttachmentPixelFormat(.Depth32Float)
	att := desc->colorAttachments()->object(0)
	if att == nil {
		return nil
	}
	att->setPixelFormat(.BGRA8Unorm)
	att->setBlendingEnabled(true)
	att->setRgbBlendOperation(.Add)
	att->setAlphaBlendOperation(.Add)
	att->setSourceRGBBlendFactor(.One)
	att->setSourceAlphaBlendFactor(.One)
	att->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	att->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	pipe_err: ^NS.Error
	return device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
}

@(private)
make_buffer :: proc(device: ^gpu.Device, bytes: int) -> (^MTL.Buffer, rawptr) {
	buf := device->newBufferWithLength(NS.UInteger(bytes), MTL.ResourceOptions{})
	if buf == nil {
		return nil, nil
	}
	if int(buf->length()) < bytes || buf->contents() == nil {
		buf->release()
		return nil, nil
	}
	return buf, buf->contents()
}

// Release everything init acquired after the state block, in reverse order.
// Used for init rollback; destroy mirrors it for the published state.
@(private)
release_native :: proc(st: ^State) {
	for i in 0 ..< 2 {
		if st.buffers[i] != nil {
			st.buffers[i]->release()
			st.buffers[i] = nil
		}
	}
	if st.depth_less != nil {
		st.depth_less->release()
		st.depth_less = nil
	}
	if st.depth_always != nil {
		st.depth_always->release()
		st.depth_always = nil
	}
	if st.link_pipe != nil {
		st.link_pipe->release()
		st.link_pipe = nil
	}
	if st.plane_pipe != nil {
		st.plane_pipe->release()
		st.plane_pipe = nil
	}
}

// ---- init and destroy ------------------------------------------------------------

// Initialize a zero Pass. The caller allocator must support free and survive
// destroy. On failure the handle stays zero and retryable; the issued
// pass_id is burned. Keep the renderer alive and unmoved until destroy.
init :: proc(p: ^Pass, r: ^gpu.Renderer, capacity: int, allocator: mem.Allocator) -> Error {
	if p == nil {
		return .Owner
	}
	if !(p.self == nil && p.thread == 0 && p.state == nil) {
		if p.self != rawptr(p) {
			return .Owner
		}
		if p.thread != thread_id() {
			return .Owner
		}
		if p.state == nil {
			return .Closed
		}
		return .Busy
	}
	if r == nil || allocator.procedure == nil {
		return .Bad_Input
	}
	if !gpu.ready(r) || gpu.borrow_device(r) == nil {
		return .Device
	}
	device := gpu.borrow_device(r)
	if capacity < 1 || capacity > MAX_CAPACITY {
		return .Capacity
	}
	want_bytes := u64(capacity) * REC_BYTES
	if want_bytes > u64(device->maxBufferLength()) {
		return .Capacity
	}
	pass_id, ierr := issue_pass_id()
	if ierr != .None {
		return ierr
	}
	NS.scoped_autoreleasepool()
	raw, aerr := mem.alloc(size_of(State), align_of(State), allocator)
	if aerr != nil || raw == nil {
		return .Allocation
	}
	mem.zero(raw, size_of(State))
	st := (^State)(raw)
	st.allocator = allocator
	st.renderer = r
	st.pass_id = pass_id
	st.capacity = capacity
	st.life = lt.fresh(max(u64))
	rollback := proc(st: ^State, allocator: mem.Allocator) {
		release_native(st)
		for i in 0 ..< 2 {
			if st.refs[i] != nil {
				delete(st.refs[i], allocator)
				st.refs[i] = nil
			}
		}
		if st.device != nil {
			dev := st.device
			gpu.release_device(&dev)
		}
		mem.free(rawptr(st), allocator)
	}
	for i in 0 ..< 2 {
		refs, rerr := make([]^gpu.Texture, capacity, allocator)
		if rerr != nil {
			rollback(st, allocator)
			return .Allocation
		}
		st.refs[i] = refs
	}
	st.device = gpu.retain_device(device)
	src_obj := NS.String.alloc()
	if src_obj != nil {
		src_obj = src_obj->initWithOdinString(SHADER_SOURCE)
	}
	if src_obj == nil {
		rollback(st, allocator)
		return .Unavailable
	}
	defer src_obj->release()
	// Compile the shader library once; both pipelines build from it.
	lib, _ := st.device->newLibraryWithSource(src_obj, nil)
	if lib == nil {
		rollback(st, allocator)
		return .Unavailable
	}
	defer lib->release()
	st.plane_pipe = build_pipeline(st.device, true, lib)
	if st.plane_pipe == nil {
		rollback(st, allocator)
		return .Unavailable
	}
	st.link_pipe = build_pipeline(st.device, false, lib)
	if st.link_pipe == nil {
		rollback(st, allocator)
		return .Unavailable
	}
	st.depth_always = make_depth_state(st.device, .Always, true)
	st.depth_less = make_depth_state(st.device, .LessEqual, false)
	if st.depth_always == nil || st.depth_less == nil {
		rollback(st, allocator)
		return .Unavailable
	}
	for i in 0 ..< 2 {
		buf, mapped := make_buffer(st.device, int(want_bytes))
		if buf == nil {
			rollback(st, allocator)
			return .Allocation
		}
		st.buffers[i] = buf
		st.mapped[i] = mapped
	}
	p.self = rawptr(p)
	p.thread = thread_id()
	p.state = rawptr(st)
	return .None
}

// Destroy an initialized Pass whose slots are both idle. Busy leaves
// everything intact. On success the handle is zero and may be re-inited.
destroy :: proc(p: ^Pass) -> Error {
	st, err := check_handle(p)
	if err != .None {
		return err
	}
	if st.life.slots[0].ph != 0 || st.life.slots[1].ph != 0 {
		return .Busy
	}
	NS.scoped_autoreleasepool()
	for i in 0 ..< 2 {
		if st.slots[i].depth != nil {
			gpu.release_texture(&st.slots[i].depth)
		}
	}
	release_native(st)
	allocator := st.allocator
	for i in 0 ..< 2 {
		if st.refs[i] != nil {
			delete(st.refs[i], allocator)
		}
	}
	if st.device != nil {
		dev := st.device
		gpu.release_device(&dev)
	}
	mem.free(rawptr(st), allocator)
	p^ = {}
	return .None
}

// Opaque extent code handed to the lifetime reducer for one reservation.
@(private)
extent_code :: proc(pixels: [2]int) -> int {
	return pixels.x * 16384 + pixels.y
}

@(private)
make_depth :: proc(device: ^gpu.Device, pixels: [2]int) -> ^MTL.Texture {
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.Depth32Float, NS.UInteger(pixels.x), NS.UInteger(pixels.y), false)
	if desc == nil {
		return nil
	}
	desc->setUsage({.RenderTarget})
	desc->setStorageMode(.Private)
	tex := device->newTextureWithDescriptor(desc)
	if tex == nil {
		return nil
	}
	if tex->pixelFormat() != .Depth32Float || tex->textureType() != ._2D || tex->sampleCount() != 1 ||
	   int(tex->width()) != pixels.x || int(tex->height()) != pixels.y {
		gpu.release_texture(&tex)
		return nil
	}
	return tex
}

// Reserve a slot for one future encode at an exact pixel extent. On success
// the returned token is Reserved and the generation has advanced exactly
// once. Failures return a zero token and leave the slot unchanged.
acquire :: proc(p: ^Pass, slot: int, pixels: [2]int) -> (Token, Error) {
	st, err := check_handle(p)
	if err != .None {
		return {}, err
	}
	if slot < 0 || slot > 1 || pixels.x < 1 || pixels.x > MAX_AXIS || pixels.y < 1 || pixels.y > MAX_AXIS {
		return {}, .Bad_Input
	}
	ns := &st.slots[slot]
	ls := &st.life.slots[slot]
	if ls.ph != 0 {
		return {}, .Busy
	}
	if ls.gen == max(u64) {
		return {}, .Exhausted
	}
	if !gpu.ready(st.renderer) || gpu.borrow_device(st.renderer) != st.device {
		return {}, .Device
	}
	reuse := ns.depth != nil && ns.pixels == pixels
	if !reuse {
		fresh_depth := make_depth(st.device, pixels)
		if fresh_depth == nil {
			ev := lt.Event{op = 0, i = slot, token = 0, size = extent_code(pixels), obs = 0}
			code := lt.apply(&st.life, ev)
			return {}, map_code(code, 0)
		}
		if ns.depth != nil {
			gpu.release_texture(&ns.depth)
		}
		ns.depth = fresh_depth
		ns.pixels = pixels
	}
	ev := lt.Event{op = 0, i = slot, token = 0, size = extent_code(pixels), obs = 1}
	code := lt.apply(&st.life, ev)
	if code != 0 {
		return {}, map_code(code, 0)
	}
	if reuse {
		sat_add(st, &st.depth_reuses, 1)
	} else {
		sat_add(st, &st.depth_allocations, 1)
	}
	return Token{owner = rawptr(p), pass_id = st.pass_id, slot = slot, gen = ls.gen}, .None
}

// Snapshot counters. Needs only the common handle check.
stats :: proc(p: ^Pass) -> (Stats, Error) {
	st, err := check_handle(p)
	if err != .None {
		return {}, err
	}
	return Stats {
			capacity          = st.capacity,
			resident_bytes    = 2 * u64(st.capacity) * REC_BYTES,
			depth_allocations = st.depth_allocations,
			depth_reuses      = st.depth_reuses,
			buffer_reuses     = st.buffer_reuses,
			uploaded_bytes    = st.uploaded_bytes,
			plane_draws       = st.plane_draws,
			link_draws        = st.link_draws,
			submitted         = st.submitted,
			submitted_current = st.submitted_current,
			submitted_peak    = st.submitted_peak,
			terminal_failures = st.terminal_failures,
			unsafe_reuse      = st.unsafe_reuse,
			overflow          = st.overflow,
		},
		.None
}

// Release one slot's pinned command, target and texture references exactly
// once per recorded reference. Only called on successful cancel or terminal
// retirement.
@(private)
unpin :: proc(st: ^State, slot: int) {
	ns := &st.slots[slot]
	for i in 0 ..< ns.ref_count {
		tex := st.refs[slot][i]
		if tex != nil {
			tex->release()
		}
	}
	ns.ref_count = 0
	if ns.target != nil {
		ns.target->release()
		ns.target = nil
	}
	if ns.command != nil {
		ns.command->release()
		ns.command = nil
	}
}

// Abandon a reservation. Reserved always cancels; encoded or discarded work
// requires the pinned command still NotEnqueued, otherwise Pending with the
// slot unchanged.
cancel :: proc(p: ^Pass, t: Token) -> Error {
	st, err := check_handle(p)
	if err != .None {
		return err
	}
	slot, terr := check_token(p, st, t)
	if terr != .None {
		return terr
	}
	ph := st.life.slots[slot].ph
	if ph != 1 && ph != 2 && ph != 4 {
		return .Busy
	}
	obs := 1
	if ph != 1 {
		cmd := st.slots[slot].command
		if cmd == nil || cmd->status() != .NotEnqueued {
			obs = 0
		}
	}
	ev := lt.Event{op = 2, i = slot, token = t.gen, size = 0, obs = obs}
	code := lt.apply(&st.life, ev)
	if code == 0 {
		unpin(st, slot)
	}
	return map_code(code, 2)
}

// Register host submission for encoded work. Accepts Committed, Scheduled,
// Completed and Error command evidence, including completion racing the
// registration. Earlier evidence is Pending and stays pinned.
submitted :: proc(p: ^Pass, t: Token) -> Error {
	st, err := check_handle(p)
	if err != .None {
		return err
	}
	slot, terr := check_token(p, st, t)
	if terr != .None {
		return terr
	}
	if st.life.slots[slot].ph != 2 {
		return .Busy
	}
	cmd := st.slots[slot].command
	obs := 0
	if cmd != nil {
		#partial switch cmd->status() {
		case .Committed, .Scheduled, .Completed, .Error:
			obs = 1
		}
	}
	ev := lt.Event{op = 3, i = slot, token = t.gen, size = 0, obs = obs}
	code := lt.apply(&st.life, ev)
	if code == 0 {
		sat_add(st, &st.submitted, 1)
		st.submitted_current += 1
		if st.submitted_current > st.submitted_peak {
			st.submitted_peak = st.submitted_current
		}
	}
	return map_code(code, 3)
}

// Poll the retained command for terminal evidence. Completed retires the
// slot with None; Error retires only this slot with GPU_Error counted once.
complete :: proc(p: ^Pass, t: Token) -> Error {
	st, err := check_handle(p)
	if err != .None {
		return err
	}
	slot, terr := check_token(p, st, t)
	if terr != .None {
		return terr
	}
	if st.life.slots[slot].ph != 3 {
		return .Busy
	}
	cmd := st.slots[slot].command
	obs := 0
	if fault_complete_error {
		fault_complete_error = false
		obs = 2
	} else if cmd != nil {
		#partial switch cmd->status() {
		case .Completed:
			obs = 1
		case .Error:
			obs = 2
		}
	}
	ev := lt.Event{op = 4, i = slot, token = t.gen, size = 0, obs = obs}
	code := lt.apply(&st.life, ev)
	if code == 0 || code == 5 {
		unpin(st, slot)
		st.submitted_current -= 1
		if code == 5 {
			sat_add(st, &st.terminal_failures, 1)
		}
	}
	return map_code(code, 4)
}
