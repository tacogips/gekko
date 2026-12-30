#+build darwin
package gekko_surface

// Reusable offscreen production and 1:1 composition for macOS Metal.
//
// A Compositor owns the fullscreen-triangle pipelines. A Target is
// caller-owned storage for one shared BGRA8 texture. A Producer carries the open encoder and the
// unsubmitted command of one producer frame. The owner of a borrowed window pass uses composite
// to draw a target 1:1 into it. Nothing here retains application, page, ticket, revision, slot
// or scheduling policy, and nothing waits, blits or copies pixels while rendering.
//
// Contract (see surface/design.md):
//   * Caller storage is stable, zeroed before first use, single-owner and never copied while
//     live. Fields of Compositor, Target and Producer are internal by convention.
//   * Every entry point runs serialized on the renderer owner's thread. begin .. commit/discard
//     must stay inside one caller autorelease pool. init, ensure and both composition calls scope their own.
//   * The caller establishes terminal completion of every submitted reader and writer, and
//     excludes all live borrows, before overwrite, resize, release or destroy. Queue order and
//     aggregate counts are never used to infer reuse safety.
//   * The Producer has no lifecycle ledger of its own: empty is (cmd, enc) == (nil, nil),
//     painting is both, prepared is a command with its completion handler attached.
//   * composite_region draws into an encoder the caller opened. A source's producers must
//     all be committed or discarded before it can be drawn.

import "base:intrinsics"
import gpu "../gpu"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

COMPOSITE_SOURCE :: #load("composite.metal", string)

Clear :: [4]f64 // RGBA order, each channel in [0, 1]
Pixel :: [4]u8 // BGRA byte order, as stored in the texture

// The caller supplies a block made with NS.Block_createLocalWithParam matching
// proc "c" (rawptr, ^gpu.Command). Surface cannot validate that ABI. Surface attaches it behind a
// guard, so it runs exactly once for a submitted command (success or error) and never for a
// command that is dropped unsubmitted.
Completion :: NS.Block

Error :: enum {
	None,
	Invalid_Argument, // nil, empty, nonfinite or out-of-range input
	Invalid_Use, // wrong lifecycle state: busy, empty, destroyed or double initialization
	Unavailable, // the renderer is not ready or is no longer the one this compositor snapshotted
	Incompatible, // foreign or stale target, or a pass that cannot take the composition
	Allocation, // a native object could not be created
	Compilation, // shader library, function or pipeline creation failed
	Encoding, // encoder creation or completion attachment failed
}

Compositor :: struct {
	id:       u64, // nonzero while initialized; never reused within the process
	renderer: ^gpu.Renderer, // borrowed; must stay ready and unchanged
	device:   ^MTL.Device, // retained +1 snapshot
	queue:    ^MTL.CommandQueue, // retained +1 snapshot
	pipeline: ^MTL.RenderPipelineState, // owned +1
	region:   ^MTL.RenderPipelineState, // owned +1; nil until the first composite_region
}

Target :: struct {
	tex:      ^MTL.Texture, // owned +1
	size:     Size,
	owner:    ^Compositor,
	owner_id: u64,
	serial:   u64, // identifies the texture allocation; see source.odin
	writers:  int, // producers begun on this texture and neither committed nor discarded
}

Producer :: struct {
	cmd: ^gpu.Command, // borrowed (autoreleased); unsubmitted until commit
	enc: ^gpu.Encoder, // borrowed (autoreleased); open only while painting
	// lifetime: caller-owned storage, stable until commit or discard (see the contract above).
	target: ^Target,
	serial: u64, // the texture begun on; a target that got another one is left alone
}

// Forgets the producer and frees its target for composite_region.
@(private)
producer_clear :: proc(p: ^Producer) {
	if p.target != nil && p.target.serial == p.serial {
		p.target.writers -= 1
	}
	p^ = {}
}

// Process-wide high-water mark of reserved compositor ids. Never reset, never wrapped.
@(private)
id_high_water: u64

// Process-wide count of texture allocations. Never reset; u64 does not wrap in practice.
@(private)
serial_high_water: u64

@(private)
reserve_serial :: proc() -> u64 {
	return intrinsics.atomic_add(&serial_high_water, 1) + 1
}

@(private)
reserve_id :: proc() -> (u64, bool) {
	for {
		cur := intrinsics.atomic_load(&id_high_water)
		if cur == max(u64) {
			return 0, false
		}
		if _, swapped := intrinsics.atomic_compare_exchange_strong(&id_high_water, cur, cur + 1); swapped {
			return cur + 1, true
		}
	}
}

// Injects a failure for a +1 object created at a hook site (a no-op in production).
@(private)
hooked :: proc(site: Hook, obj: ^$T) -> ^T {
	if obj != nil && hook_fire(site) {
		(^NS.Object)(obj)->release()
		return nil
	}
	return obj
}

// ---- compositor ---------------------------------------------------------------------------------

// init compiles the embedded shader once and snapshots the renderer's device and queue.
// A failed fresh init leaves empty storage.
init :: proc(c: ^Compositor, r: ^gpu.Renderer) -> Error {
	if c == nil || r == nil {
		return .Invalid_Argument
	}
	if c^ != (Compositor{}) {
		return .Invalid_Use
	}
	if !gpu.ready(r) {
		return .Unavailable
	}
	NS.scoped_autoreleasepool()

	device, queue := r.device, r.queue
	device->retain()
	hook_count(.Retain)
	queue->retain()
	hook_count(.Retain)

	pipeline, err := build_pipeline(device, COMPOSITE_SOURCE, NS.AT("composite_vertex"), NS.AT("composite_fragment"))
	if err == .None {
		id, reserved := reserve_id()
		if reserved {
			c^ = Compositor {
				id       = id,
				renderer = r,
				device   = device,
				queue    = queue,
				pipeline = pipeline,
			}
			return .None
		}
		pipeline->release()
		hook_count(.Pipeline_Free)
		err = .Allocation
	}
	queue->release()
	hook_count(.Release)
	device->release()
	hook_count(.Release)
	return err
}

@(private)
build_pipeline :: proc(
	device: ^MTL.Device,
	source: string,
	vertex, fragment: ^NS.String,
) -> (
	pipeline: ^MTL.RenderPipelineState,
	err: Error,
) {
	src := NS.String.alloc()->initWithOdinString(source)
	if src == nil {
		return nil, .Allocation
	}
	library, _ := device->newLibraryWithSource(src, nil)
	src->release()
	library = hooked(.Library, library)
	if library == nil {
		return nil, .Compilation
	}
	vfn := library->newFunctionWithName(vertex)
	ffn := library->newFunctionWithName(fragment)
	library->release()
	vfn = hooked(.Function, vfn)
	if vfn == nil || ffn == nil {
		if vfn != nil {
			vfn->release()
		}
		if ffn != nil {
			ffn->release()
		}
		return nil, .Compilation
	}
	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	if desc == nil {
		vfn->release()
		ffn->release()
		return nil, .Allocation
	}
	desc->setVertexFunction(vfn)
	desc->setFragmentFunction(ffn)
	desc->setRasterSampleCount(1)
	att := desc->colorAttachments()->object(0)
	att->setPixelFormat(m.PIXEL_FORMAT)
	att->setBlendingEnabled(false)
	att->setWriteMask(MTL.ColorWriteMasks_All)
	pipe_err: ^NS.Error
	made := device->newRenderPipelineStateWithDescriptor_error(desc, &pipe_err)
	desc->release()
	vfn->release()
	ffn->release()
	made = hooked(.Pipeline, made)
	if made == nil {
		return nil, .Compilation
	}
	hook_count(.Pipeline_New)
	return made, .None
}

// destroy releases the pipeline and both snapshots once and zeroes the storage. It does not
// consult or destroy the renderer. A Target left allocated becomes stale and stays releasable.
destroy :: proc(c: ^Compositor) {
	if c == nil {
		return
	}
	if c.pipeline != nil {
		c.pipeline->release()
		hook_count(.Pipeline_Free)
	}
	if c.region != nil {
		c.region->release()
		hook_count(.Pipeline_Free)
	}
	if c.queue != nil {
		c.queue->release()
		hook_count(.Release)
	}
	if c.device != nil {
		c.device->release()
		hook_count(.Release)
	}
	c^ = {}
}

// compositor_state reports whether c may be used right now.
@(private)
compositor_state :: proc(c: ^Compositor) -> Error {
	if c == nil {
		return .Invalid_Argument
	}
	if c.id == 0 || c.pipeline == nil || c.device == nil || c.queue == nil || c.renderer == nil {
		return .Invalid_Use
	}
	r := c.renderer
	if !gpu.ready(r) || r.device != c.device || r.queue != c.queue {
		return .Unavailable
	}
	return .None
}

// ---- target -------------------------------------------------------------------------------------

// target_owned: an allocated target belongs to this exact compositor instance and device.
@(private)
target_owned :: proc(c: ^Compositor, t: ^Target) -> bool {
	return t.tex != nil && t.owner == c && t.owner_id == c.id && t.tex->device() == c.device
}

// ensure makes t a BGRA texture of exactly `size`. It reuses the identical texture on an exact
// match and otherwise allocates first and releases the old texture after publication, so an
// invalid request or an allocation failure preserves the previous texture and size.
ensure :: proc(c: ^Compositor, t: ^Target, size: Size) -> Error {
	if t == nil {
		return .Invalid_Argument
	}
	if err := compositor_state(c); err != .None {
		return err
	}
	allocated := t.tex != nil
	if allocated {
		if !target_owned(c, t) {
			return .Incompatible
		}
	} else if t^ != (Target{}) {
		return .Invalid_Use
	}
	switch resize_decision(allocated, t.size, size) {
	case .Reject:
		return .Invalid_Argument
	case .Reuse:
		return .None
	case .Allocate:
	}
	NS.scoped_autoreleasepool()
	tex := make_texture(c, size)
	if tex == nil {
		return .Allocation
	}
	old := t.tex
	t.tex, t.size, t.owner, t.owner_id = tex, size, c, c.id
	t.serial = reserve_serial()
	t.writers = 0
	if old != nil {
		old->release()
		hook_count(.Texture_Free)
	}
	return .None
}

@(private)
make_texture :: proc(c: ^Compositor, size: Size) -> ^MTL.Texture {
	td: ^MTL.TextureDescriptor
	if !hook_fire(.Descriptor) {
		td = MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
			m.PIXEL_FORMAT,
			NS.UInteger(size.x),
			NS.UInteger(size.y),
			false,
		)
	}
	if td == nil {
		return nil
	}
	td->setUsage({.RenderTarget, .ShaderRead})
	td->setStorageMode(.Shared)
	td->setHazardTrackingMode(.Tracked)
	tex := c.device->newTextureWithDescriptor(td)
	tex = hooked(.Texture, tex)
	if tex != nil {
		hook_count(.Texture_New)
	}
	return tex
}

// size_of_target works on live, empty and stale targets and never touches the owner.
size_of_target :: proc(t: ^Target) -> Size {
	if t == nil || t.tex == nil {
		return {}
	}
	return t.size
}

// release frees the texture (the caller has drained every borrow) and clears all fields.
// It tolerates nil and repeated calls and does not dereference the owner.
release :: proc(t: ^Target) {
	if t == nil {
		return
	}
	if t.tex != nil {
		t.tex->release()
		hook_count(.Texture_Free)
	}
	t^ = {}
}

// ---- guarded completion -------------------------------------------------------------------------

// Handlers Metal delivered for commands that were never submitted. Process-wide and written by
// Metal's thread; only tests read it.
@(private)
abandoned_handlers: u64

@(private)
disposed_total :: proc "contextless" () -> u64 {
	return intrinsics.atomic_load(&abandoned_handlers)
}

// Metal also runs completion handlers while disposing of a command that was never submitted, with
// status NotEnqueued. Only a command that reached a terminal state owes the caller a callback.
@(private)
submitted_status :: proc "contextless" (status: MTL.CommandBufferStatus) -> bool {
	return status == .Completed || status == .Error
}

// The public layout of an Objective-C block; only `invoke` is used.
@(private)
Block_Head :: struct {
	isa:        rawptr,
	flags:      i32,
	reserved:   i32,
	invoke:     proc "c" (block: rawptr, cmd: ^gpu.Command),
	descriptor: rawptr,
}

// Metal delivers a handler exactly once, on completion or on disposal, so this releases the
// reference attach_guarded took exactly once. The command is borrowed for this call only.
@(private)
guard_done :: proc "c" (user: rawptr, cmd: ^gpu.Command) {
	status := cmd->status()
	if submitted_status(status) {
		(^Block_Head)(user).invoke(user, cmd)
	}
	(^NS.Object)(user)->release()
	if !submitted_status(status) {
		intrinsics.atomic_add(&abandoned_handlers, 1) // after any write the handler made
	}
}

// Attaches `done` behind the guard. The guard keeps its own reference to the caller's block until
// Metal delivers it; the caller keeps owning its original and the captured storage.
@(private)
attach_guarded :: proc(cmd: ^gpu.Command, done: ^Completion) -> bool {
	// lifetime: `held` is a +1 copy of the caller's block, released by guard_done.
	held := intrinsics.objc_send(^Completion, done, "copy")
	if held == nil {
		return false
	}
	guard := NS.Block_createLocalWithParam(held, guard_done)
	if guard == nil {
		held->release()
		return false
	}
	defer guard->release() // the command holds its own copy
	if !gpu.on_complete(cmd, guard) {
		held->release()
		return false
	}
	return true
}

// ---- producer -----------------------------------------------------------------------------------

// begin opens a clear/store pass over the whole target on a fresh command of the compositor's
// queue and returns the borrowed encoder and texture for the painter. The painter must finish
// synchronously without ending the encoder, retaining either handle or submitting.
begin :: proc(
	c: ^Compositor,
	t: ^Target,
	clear: Clear,
	p: ^Producer,
) -> (
	encoder: ^gpu.Encoder,
	texture: ^gpu.Target,
	err: Error,
) {
	if t == nil || p == nil {
		return nil, nil, .Invalid_Argument
	}
	if p.cmd != nil || p.enc != nil {
		return nil, nil, .Invalid_Use
	}
	if state := compositor_state(c); state != .None {
		return nil, nil, state
	}
	if t.tex == nil {
		return nil, nil, .Invalid_Use
	}
	if !target_owned(c, t) {
		return nil, nil, .Incompatible
	}
	for channel in clear {
		if !(channel >= 0 && channel <= 1) {
			return nil, nil, .Invalid_Argument
		}
	}

	pass: ^gpu.Pass
	if !hook_fire(.Descriptor) {
		pass = MTL.RenderPassDescriptor.renderPassDescriptor()
	}
	if pass == nil {
		return nil, nil, .Allocation
	}
	att := pass->colorAttachments()->object(0)
	att->setTexture(t.tex)
	att->setLoadAction(.Clear)
	att->setClearColor(MTL.ClearColor{clear[0], clear[1], clear[2], clear[3]})
	att->setStoreAction(.Store)

	cmd: ^gpu.Command
	if !hook_fire(.Command) {
		cmd = c.queue->commandBuffer()
	}
	if cmd == nil {
		return nil, nil, .Allocation
	}
	if gpu.check_overlay(c.renderer, cmd, t.tex, t.size) != .None {
		return nil, nil, .Incompatible
	}
	enc: ^gpu.Encoder
	if !hook_fire(.Encoder) {
		enc = gpu.begin_overlay(cmd, pass)
	}
	if enc == nil {
		return nil, nil, .Encoding
	}
	hook_count(.Begin)
	p^ = {cmd = cmd, enc = enc, target = t, serial = t.serial}
	t.writers += 1
	return enc, t.tex, .None
}

// end_attach ends the encoder exactly once and attaches the completion block to the producer
// command BEFORE the caller's submit. It returns the same borrowed command, still unsubmitted.
// Invalid calls fail unchanged with a nil command. If attachment fails after the end, the
// command is dropped and the producer is empty again.
end_attach :: proc(p: ^Producer, done: ^Completion) -> (cmd: ^gpu.Command, err: Error) {
	if p == nil {
		return nil, .Invalid_Argument
	}
	if p.cmd == nil || p.enc == nil {
		return nil, .Invalid_Use
	}
	if done == nil {
		return nil, .Invalid_Argument
	}
	gpu.end_overlay(p.enc)
	hook_count(.End)
	p.enc = nil
	if hook_fire(.Attach) || !attach_guarded(p.cmd, done) {
		producer_clear(p)
		return nil, .Encoding
	}
	hook_count(.Attach)
	return p.cmd, .None
}

// discard ends any open encoder once and forgets the unsubmitted command, including an already
// attached handler (whose guard stays silent when Metal disposes of the command). Discarding an empty producer is harmless.
discard :: proc(p: ^Producer) {
	if p == nil {
		return
	}
	if p.enc != nil {
		gpu.end_overlay(p.enc)
		hook_count(.End)
	}
	if p.cmd != nil && p.enc == nil {
		hook_count(.Drop) // a prepared command forgotten before submission
	}
	producer_clear(p)
}

// commit issues the one native commit of a prepared producer and clears it. Call it immediately
// after the caller's successful submit: there is no status query, allocation, validation,
// installation, wait or error return here. A producer that is not prepared is left untouched.
commit :: proc(p: ^Producer) {
	if p == nil || p.cmd == nil || p.enc != nil {
		return
	}
	cmd := p.cmd
	producer_clear(p)
	cmd->commit()
	hook_count(.Commit)
}

// ---- composition --------------------------------------------------------------------------------

// composite draws the target 1:1 into the borrowed pass of the borrowed window command and
// attaches `done` to that command. It never commits, presents or retains anything of the owner.
// Every check runs before any encoder opens. The pass descriptor and its load action are kept.
composite :: proc(
	c: ^Compositor,
	t: ^Target,
	cmd: ^gpu.Command,
	pass: ^gpu.Pass,
	size: Size,
	done: ^Completion,
) -> Error {
	if t == nil || cmd == nil || pass == nil || done == nil {
		return .Invalid_Argument
	}
	if state := compositor_state(c); state != .None {
		return state
	}
	if t.tex == nil {
		return .Invalid_Use
	}
	if !target_owned(c, t) {
		return .Incompatible
	}
	if !extent_valid(size.x, size.y) {
		return .Invalid_Argument
	}
	NS.scoped_autoreleasepool()
	if verdict := check_pass(c, t, cmd, pass, size); verdict != .None {
		return verdict
	}
	enc: ^gpu.Encoder
	if !hook_fire(.Encoder) {
		enc = gpu.begin_overlay(cmd, pass)
	}
	if enc == nil {
		return .Encoding
	}
	enc->setRenderPipelineState(c.pipeline)
	enc->setFragmentTexture(t.tex, 0)
	enc->drawPrimitives(.Triangle, 0, 3)
	gpu.end_overlay(enc)
	hook_count(.Composite_End)
	if hook_fire(.Attach) || !attach_guarded(cmd, done) {
		return .Encoding
	}
	hook_count(.Composite_Attach)
	return .None
}

// check_pass validates the borrowed destination without opening an encoder.
@(private)
check_pass :: proc(c: ^Compositor, t: ^Target, cmd: ^gpu.Command, pass: ^gpu.Pass, size: Size) -> Error {
	colors := pass->colorAttachments()
	att := colors->object(0)
	dest := att->texture()
	if dest == nil {
		return .Incompatible
	}
	if !m.attachment_is_base_level(att) || att->storeAction() != .Store || att->resolveTexture() != nil {
		return .Incompatible
	}
	if !m.unused_attachments_empty(pass, colors, .Texture_Only) {
		return .Incompatible
	}
	raw_w, raw_h := dest->width(), dest->height()
	if !raw_extent_ok(raw_w, raw_h) {
		return .Incompatible
	}
	actual := Size{int(raw_w), int(raw_h)}
	if !composition_valid(t.size, size, actual) {
		return .Incompatible
	}
	if !m.render_area_matches(pass, raw_w, raw_h) {
		return .Incompatible
	}
	if cmd->commandQueue() != c.queue {
		return .Incompatible
	}
	if gpu.check_overlay(c.renderer, cmd, dest, actual) != .None {
		return .Incompatible
	}
	if aliases(dest, t.tex) {
		return .Incompatible
	}
	return .None
}

// aliases: dest is the texture, a view of it or shares its root. Framebuffer-only and
// IOSurface-backed drawables pass.
@(private)
aliases :: proc(dest, tex: ^MTL.Texture) -> bool {
	if dest == tex || dest->rootResource() == (^MTL.Resource)(tex) {
		return true
	}
	ancestor := dest->parentTexture()
	for _ in 0 ..< 64 {
		if ancestor == nil {
			break
		}
		if ancestor == tex {
			return true
		}
		ancestor = ancestor->parentTexture()
	}
	return false
}

// ---- diagnostic readback ------------------------------------------------------------------------

// probe reads one BGRA pixel of a completed, live, shared target. It is a diagnostic exception
// to the rendering path: it requires that the caller observed successful producer completion and
// that no writer is active. Invalid geometry or empty storage returns a zero pixel without any
// native read. It never synchronizes and never copies the whole texture.
probe :: proc(t: ^Target, x, y: int) -> (px: Pixel, err: Error) {
	if t == nil {
		return {}, .Invalid_Argument
	}
	if t.tex == nil {
		return {}, .Invalid_Use
	}
	c := t.owner
	if c == nil {
		return {}, .Incompatible
	}
	if state := compositor_state(c); state != .None {
		return {}, state
	}
	if !target_owned(c, t) {
		return {}, .Incompatible
	}
	if !probe_valid(t.size.x, t.size.y, x, y) {
		return {}, .Invalid_Argument
	}
	out: Pixel
	t.tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(
		&out,
		4,
		MTL.Region{origin = {NS.UInteger(x), NS.UInteger(y), 0}, size = {1, 1, 1}},
		0,
	)
	return out, .None
}
