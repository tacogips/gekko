#+build darwin
package gputest

// Renderer ownership, offscreen color targets and diagnostic passes.

import "core:fmt"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import "../gpu"
import lc "lifecycle"

// Inject private faults before a call. Used only by in-package tests.
@(private)
inject :: proc(f: ^Fixture, plan: Fault_Plan) {
	if f != nil {f.fault = plan}
}

native_counts :: proc(f: ^Fixture) -> Native_Counts {
	return f.native if f != nil else {}
}

// A teardown whose drain could not be established keeps the fixture live with a renderer that
// lends nothing and creates nothing until a later destroy succeeds.
@(private)
draining :: proc(f: ^Fixture) -> bool {
	return f.renderer.state == .Draining
}

// Takes ownership of one stable renderer. Check status as well as readiness: a nonready
// renderer is rolled back and reported as .Unavailable.
init :: proc(f: ^Fixture) -> Status {
	if f == nil {return .Owner}
	if f.rec.next_gen == 0 {f.rec.next_gen = 1}
	inp := lc.Input {
		op                = .Init,
		identity_mismatch = owner_bad(f.self, f, f.thread),
	}
	recs := lc.Records{f = &f.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}

	allocator := internal_allocator()
	status, err := gpu.renderer_init_checked(&f.renderer, allocator)
	if status != .Ready {
		// Keep the lifecycle result stable, but surface the failing Metal stage
		// before releasing the renderer-owned error text.
		fmt.eprintln("gputest.init:", err if err != "" else "renderer initialization failed")
		if err != "" {delete(err, allocator)}
		inp.outcome = .Unavailable
	} else if !gpu.ready(&f.renderer) {
		fmt.eprintln("gputest.init: renderer returned success without becoming ready")
		// On an uncertain drain the renderer stays in `f`, which then refuses another init.
		_ = gpu.renderer_destroy_checked(&f.renderer)
		inp.outcome = .Unavailable
	}
	st, _ := lc.transition(recs, inp)
	if st == .Ok {
		f.self = f
		f.thread = thread_id()
	}
	return st
}

// Idempotent on an empty owner. Refuses while colors, diagnostics or commands are live.
// Run only after every user of the renderer, including external painters and caches, retired.
// Returns .Pending when the GPU drain could not be established: the fixture stays live with the
// same generation and renderer, and the call can be repeated.
destroy :: proc(f: ^Fixture) -> Status {
	if f == nil || f.self == nil {return .Ok}
	inp := lc.Input {
		op                = .Destroy,
		expected_gen      = f.rec.gen,
		identity_mismatch = owner_bad(f.self, f, f.thread),
	}
	recs := lc.Records{f = &f.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}
	if f.rec.live && !gpu.renderer_destroy_checked(&f.renderer) {return .Pending}
	st, _ := lc.transition(recs, inp)
	return st
}

// Borrowed stable renderer address, valid until destroy. Nil when not live.
renderer :: proc(f: ^Fixture) -> ^gpu.Renderer {
	if f == nil {return nil}
	inp := lc.Input {
		op                = .Renderer,
		expected_gen      = f.rec.gen,
		identity_mismatch = owner_bad(f.self, f, f.thread),
	}
	st, _ := lc.transition(lc.Records{f = &f.rec}, inp)
	return &f.renderer if st == .Ok && !draining(f) else nil
}

// Allocates one native 2D single-sample texture (+1). Honors the private texture fault seam.
@(private)
new_texture :: proc(f: ^Fixture, size: [2]int, format: MTL.PixelFormat, usage: MTL.TextureUsage, storage: MTL.StorageMode, msaa4 := false, array_2d := false) -> ^MTL.Texture {
	if should_fail(&f.fault.texture) {return nil}
	NS.scoped_autoreleasepool()
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(size.x), NS.UInteger(size.y), false)
	if td == nil {return nil}
	if msaa4 {
		td->setTextureType(._2DMultisample)
		td->setSampleCount(4)
	} else if array_2d {
		td->setTextureType(._2DArray)
		td->setArrayLength(2)
	}
	td->setUsage(usage)
	td->setStorageMode(storage)
	tex := f.renderer.device->newTextureWithDescriptor(td)
	if tex != nil {f.native.textures_made += 1}
	return tex
}

@(private)
drop_texture :: proc(f: ^Fixture, t: ^^MTL.Texture) {
	if t != nil && t^ != nil {
		gpu.release_texture(t)
		f.native.textures_released += 1
	}
}

// Preflight of a requested extent: axis guard before any arithmetic or native call.
@(private)
extent_outcome :: proc(size: [2]int) -> lc.Outcome {
	if !axis_ok(size.x, size.y) {return .Bad_Input}
	switch plan_readback(size.x, size.y).decision {
	case .Ok:
		return .Success
	case .Invalid:
		return .Bad_Input
	case .Add, .Height:
		return .Overflow
	}
	return .Bad_Input
}

// A single-level BGRA8Unorm 2D single-sample render target. Storage is explicit: .Shared is
// CPU visible, .Private is device only. `sampled` also allows shader reads.
make_color :: proc(f: ^Fixture, c: ^Color, size: [2]int, storage: Storage, sampled := false) -> Status {
	if f == nil || c == nil {return .Owner}
	inp := lc.Input {
		op                  = .Make_Color,
		storage             = storage,
		expected_gen        = c.rec.gen,
		expected_parent_gen = f.rec.gen,
		identity_mismatch   = owner_bad(f.self, f, f.thread) || owner_bad(c.self, c, c.thread),
		outcome             = extent_outcome(size),
	}
	recs := lc.Records{f = &f.rec, c = &c.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}
	if draining(f) {return .Pending}

	var_usage := MTL.TextureUsage{.RenderTarget}
	if sampled {var_usage += {.ShaderRead}}
	mode := MTL.StorageMode.Shared if storage == .Shared else MTL.StorageMode.Private
	tex := new_texture(f, size, PIXEL, var_usage, mode)
	if tex == nil {inp.outcome = .Unavailable}
	st, _ := lc.transition(recs, inp)
	if st != .Ok {
		drop_texture(f, &tex)
		return st
	}
	c.self = c
	c.thread = thread_id()
	c.fixture = f
	c.texture = tex
	c.size = size
	c.sampled = sampled
	return .Ok
}

// Lends the target without transferring its +1. Nil unless the color is live.
target :: proc(c: ^Color) -> ^gpu.Target {
	// A released color no longer owns a texture and its fixture link may be gone: never follow it.
	if c == nil || c.self == nil || !c.rec.live || c.fixture == nil {return nil}
	inp := lc.Input {
		op                  = .Target,
		expected_gen        = c.rec.gen,
		expected_parent_gen = c.rec.fixture_gen,
		identity_mismatch   = owner_bad(c.self, c, c.thread),
	}
	st, _ := lc.transition(lc.Records{f = &c.fixture.rec, c = &c.rec}, inp)
	return c.texture if st == .Ok else nil
}

// Releases the texture once. Refused while a command pins the color. Empty release is a no-op.
release_color :: proc(c: ^Color) -> Status {
	if c == nil || c.self == nil {return .Ok}
	// Release clears the parent generation. A repeated release only checks
	// the handle's own identity, even if its former fixture is gone.
	if !c.rec.live {
		if owner_bad(c.self, c, c.thread) {return .Owner}
		return .Ok
	}
	inp := lc.Input {
		op                  = .Release_Color,
		expected_gen        = c.rec.gen,
		expected_parent_gen = c.rec.fixture_gen,
		identity_mismatch   = owner_bad(c.self, c, c.thread),
	}
	recs := lc.Records{f = &c.fixture.rec, c = &c.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}
	was_live := c.rec.live
	st, _ := lc.transition(recs, inp)
	if st == .Ok && was_live {
		drop_texture(c.fixture, &c.texture)
		c.size = {}
	}
	return st
}

// ---- diagnostic passes -----------------------------------------------------------------

// A stable child that owns a retained descriptor and, except for .Missing, a texture.
make_diagnostic_pass :: proc(f: ^Fixture, d: ^Diagnostic_Pass, size: [2]int, kind: Diagnostic_Kind) -> Status {
	if f == nil || d == nil {return .Owner}
	inp := lc.Input {
		op                  = .Make_Diag,
		expected_gen        = d.rec.gen,
		expected_parent_gen = f.rec.gen,
		identity_mismatch   = owner_bad(f.self, f, f.thread) || owner_bad(d.self, d, d.thread),
	}
	switch kind {
	case .Missing:
	case .RGBA, .Sample_Only, .Array_2D, .BGRA, .MSAA4, .Resolve, .Color1, .Level, .Slice, .Depth_Plane, .Width, .Height, .Array_Length, .Depth, .Stencil, .Matching_Size, .Memoryless:
		if !axis_ok(size.x, size.y) {inp.outcome = .Bad_Input}
	case:
		inp.outcome = .Bad_Input
	}
	inp.has_target = kind != .Missing
	recs := lc.Records{f = &f.rec, d = &d.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}
	if draining(f) {return .Pending}

	f.diag_stage = .None
	f.diag_capability = 0
	tex: ^MTL.Texture
	desc: ^MTL.RenderPassDescriptor

	// Verified device capability, only after eligibility and argument checks. A refusal consumes
	// no fault counter, acquires nothing and is applied through Make_Diag with zero effects.
	if kind == .MSAA4 || kind == .Memoryless {
		if f.renderer.device == nil {
			inp.outcome = .Unavailable
			f.diag_stage = .Device
		} else {
			supported: bool
			if kind == .MSAA4 {
				supported = bool(f.renderer.device->supportsTextureSampleCount(4))
			} else {
				supported = bool(f.renderer.device->supportsFamily(.Apple1))
			}
			if f.fault.capability {supported = false}
			f.diag_capability = 2 if supported else 1
			if !supported {
				inp.outcome = .Unsupported
				f.diag_stage = .Capability
			}
		}
	}

	// Acquisition. Each failure maps to .Unavailable and the rollback below releases what exists.
	if inp.outcome == .Success {
		switch {
		case should_fail(&f.fault.descriptor):
			inp.outcome = .Unavailable
			f.diag_stage = .Early_Descriptor
		case:
			switch kind {
			case .Missing:
			case .Array_2D:
				tex = new_texture(f, size, PIXEL, {.RenderTarget}, .Private, array_2d = true)
			case .RGBA:
				tex = new_texture(f, size, .RGBA8Unorm, {.RenderTarget}, .Private)
			case .Sample_Only:
				tex = new_texture(f, size, PIXEL, {.ShaderRead}, .Private)
			case .Memoryless:
				tex = new_texture(f, size, PIXEL, {.RenderTarget}, .Memoryless)
			case .BGRA, .MSAA4, .Resolve, .Color1, .Level, .Slice, .Depth_Plane, .Width, .Height, .Array_Length, .Depth, .Stencil, .Matching_Size:
				tex = new_texture(f, size, PIXEL, {.RenderTarget}, .Private, kind == .MSAA4)
			}
			if kind != .Missing && tex == nil {
				inp.outcome = .Unavailable
				f.diag_stage = .Texture
			}
			if inp.outcome == .Success && should_fail(&f.fault.late_descriptor) {
				inp.outcome = .Unavailable
				f.diag_stage = .Late_Descriptor
			}
			if inp.outcome == .Success {
				NS.scoped_autoreleasepool()
				desc = MTL.RenderPassDescriptor.renderPassDescriptor()
				if desc == nil {
					inp.outcome = .Unavailable
					f.diag_stage = .Pass_Descriptor
				} else {
					desc->retain()
					f.native.descriptors_made += 1
					if tex != nil {
						att := desc->colorAttachments()->object(0)
						if att == nil {
							inp.outcome = .Unavailable
							f.diag_stage = .Attachment
						} else {
							att->setTexture(tex)
							if kind == .Memoryless {
								att->setLoadAction(.DontCare)
								att->setStoreAction(.DontCare)
							} else {
								att->setLoadAction(.Load)
								att->setStoreAction(.Store)
							}
							// Validation only. Never open an encoder on these descriptors.
							switch kind {
							case .Resolve: att->setResolveTexture(tex)
							case .Color1: desc->colorAttachments()->object(1)->setTexture(tex)
							case .Level: att->setLevel(1)
							case .Slice: att->setSlice(1)
							case .Depth_Plane: att->setDepthPlane(1)
							case .Width: desc->setRenderTargetWidth(NS.UInteger(size.x + 1))
							case .Height: desc->setRenderTargetHeight(NS.UInteger(size.y + 1))
							case .Array_Length: desc->setRenderTargetArrayLength(2)
							case .Depth: desc->depthAttachment()->setTexture(tex)
							case .Stencil: desc->stencilAttachment()->setTexture(tex)
							case .Matching_Size:
								desc->setRenderTargetWidth(NS.UInteger(size.x))
								desc->setRenderTargetHeight(NS.UInteger(size.y))
							case .Missing, .BGRA, .RGBA, .Sample_Only, .Array_2D, .MSAA4, .Memoryless:
							}
						}
					}
					if inp.outcome == .Success && should_fail(&f.fault.post_retain) {
						inp.outcome = .Unavailable
						f.diag_stage = .Post_Retain
					}
				}
			}
		}
	}
	st, _ := lc.transition(recs, inp)
	if st != .Ok {
		if desc != nil {
			desc->release()
			f.native.descriptors_freed += 1
		}
		drop_texture(f, &tex)
		return st
	}
	d.self = d
	d.thread = thread_id()
	d.fixture = f
	d.desc = desc
	d.texture = tex
	d.kind = kind
	d.size = size
	return .Ok
}

// Lends the diagnostic's owned texture without transferring its +1, independent of any command
// phase. Nil for a nil, unbound, copied, released or wrong-thread diagnostic or fixture, a
// stale generation, or a .Missing diagnostic. Valid only while the diagnostic stays live and
// unchanged: never cache it across release or reuse. Reads only: no dispatch, no retain.
diagnostic_target :: proc(d: ^Diagnostic_Pass) -> ^gpu.Target {
	if d == nil || d.self == nil || !d.rec.live || d.fixture == nil {return nil}
	f := d.fixture
	// Local address and thread checks come before any live link is followed.
	if owner_bad(d.self, d, d.thread) || f.self == nil || owner_bad(f.self, f, f.thread) {return nil}
	// The model's target presence must agree with the actual texture.
	if d.rec.has_target != (d.texture != nil) {return nil}
	inp := lc.Input {
		op                  = .Diag_Target,
		expected_gen        = d.rec.gen,
		expected_parent_gen = d.rec.fixture_gen,
	}
	st, _ := lc.transition(lc.Records{f = &f.rec, d = &d.rec}, inp)
	return d.texture if st == .Ok else nil
}

// Releases the descriptor then the texture once. Empty release succeeds.
release_diagnostic_pass :: proc(d: ^Diagnostic_Pass) -> Status {
	if d == nil || d.self == nil {return .Ok}
	// Release clears the parent generation. A repeated release only checks
	// the handle's own identity, even if its former fixture is gone.
	if !d.rec.live {
		if owner_bad(d.self, d, d.thread) {return .Owner}
		return .Ok
	}
	inp := lc.Input {
		op                  = .Release_Diag,
		expected_gen        = d.rec.gen,
		expected_parent_gen = d.rec.fixture_gen,
		identity_mismatch   = owner_bad(d.self, d, d.thread),
	}
	recs := lc.Records{f = &d.fixture.rec, d = &d.rec}
	if st := dry_run(recs, inp); st != .Ok {return st}
	was_live := d.rec.live
	st, _ := lc.transition(recs, inp)
	if st == .Ok && was_live {
		if d.desc != nil {
			d.desc->release()
			d.desc = nil
			d.fixture.native.descriptors_freed += 1
		}
		drop_texture(d.fixture, &d.texture)
	}
	return st
}
