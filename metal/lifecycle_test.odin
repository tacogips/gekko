#+test
package gekko_metal

// Lifecycle and rejection paths of Renderer / encode_quads. Nothing here presents or
// reads back pixels; every rejected call encodes nothing. Error strings from encode_quads
// are static; the only owned error is renderer_init's.

import "core:math"
import "core:mem"
import "core:testing"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

@(private = "file")
make_tex :: proc(r: ^Renderer, format: MTL.PixelFormat, w, h: int) -> ^MTL.Texture {
	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	return r.device->newTextureWithDescriptor(td)
}

@(test)
renderer_state_and_validation :: proc(t: ^testing.T) {
	r: Renderer
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	// Uninitialized: rejected; destroy is a no-op and repeatable.
	ok, err := encode_quads(&r, nil, nil, 8, 6, nil)
	testing.expect(t, !ok && err == "renderer not ready", "uninitialized renderer rejected")
	renderer_destroy(&r)
	renderer_destroy(nil)
	ok, err = encode_quads(nil, nil, nil, 8, 6, nil)
	testing.expect(t, !ok, "nil renderer rejected")

	init_err := renderer_init(&r)
	if !testing.expectf(t, init_err == "", "renderer_init: %s", init_err) {
		delete(init_err)
		return
	}
	defer renderer_destroy(&r)

	// Double init is an owned error and leaves the renderer usable.
	again := renderer_init(&r)
	testing.expect(t, again != "", "double init rejected")
	delete(again)
	testing.expect(t, r.state == .Ready, "state stays Ready after rejected init")

	cmd := r.queue->commandBuffer()
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	if !testing.expect(t, cmd != nil && rpd != nil, "command buffer and descriptor") {
		return
	}
	ok, err = encode_quads(&r, nil, rpd, 8, 6, nil)
	testing.expect(t, !ok, "nil command buffer rejected")
	ok, err = encode_quads(&r, cmd, nil, 8, 6, nil)
	testing.expect(t, !ok, "nil descriptor rejected")
	ok, err = encode_quads(&r, cmd, rpd, 8, 6, nil)
	testing.expect(t, !ok && err == "attachment 0 has no texture", "nil texture rejected")

	if wrong := make_tex(&r, .RGBA8Unorm, 4, 4); testing.expect(t, wrong != nil, "texture allocation") {
		defer wrong->release()
		rpd->colorAttachments()->object(0)->setTexture(wrong)
		ok, err = encode_quads(&r, cmd, rpd, 8, 6, nil)
		testing.expect(t, !ok && err == "attachment format is not BGRA8Unorm", "wrong pixel format rejected")
	}

	if good := make_tex(&r, PIXEL_FORMAT, 4, 4); testing.expect(t, good != nil, "texture allocation") {
		defer good->release()
		rpd->colorAttachments()->object(0)->setTexture(good)
		exts := [?][2]f64{{0, 6}, {8, 0}, {-1, 6}, {math.nan_f64(), 6}, {math.inf_f64(1), 6}}
		for ext in exts {
			ok, err = encode_quads(&r, cmd, rpd, ext[0], ext[1], nil)
			testing.expectf(t, !ok, "logical extent %v rejected", ext)
		}
	}
	rpd->colorAttachments()->object(0)->setTexture(nil)

	// Destroyed renderer rejects draws and returns to Empty.
	renderer_destroy(&r)
	testing.expect(t, r.state == .Empty, "state Empty after destroy")
	ok, err = encode_quads(&r, cmd, rpd, 8, 6, nil)
	testing.expect(t, !ok && err == "renderer not ready", "destroyed renderer rejected")
}

@(private = "file")
refusing_allocator :: proc() -> mem.Allocator {
	return {procedure = proc(
		data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		location := #caller_location,
	) -> ([]byte, mem.Allocator_Error) {
		return nil, .Out_Of_Memory
	}}
}

@(test)
init_failure_survives_a_refused_diagnostic :: proc(t: ^testing.T) {
	refuse := refusing_allocator()
	status, err := renderer_init_checked(nil, refuse)
	testing.expect(t, status == .Nil_Renderer && err == "", "nil renderer is a failure without text")
	testing.expect(t, renderer_init(nil, refuse) == "", "no literal for the caller to free")

	for stage in ([?]Init_Status{.Device, .Queue, .Library, .Functions, .Pipeline}) {
		r: Renderer
		trace := Init_Trace{fail = stage}
		status, err = renderer_init_traced(&r, refuse, &trace)
		testing.expectf(t, status == stage && err == "", "injected %v: got %v", stage, status)
		testing.expectf(t, r == Renderer{}, "%v leaves empty storage", stage)
		testing.expectf(t, trace.acquired == trace.released, "%v: %d taken, %d given back", stage, trace.acquired, trace.released)
		testing.expectf(t, renderer_init(&r, context.allocator) == "" && r.state == .Ready, "healthy retry after %v", stage)
		renderer_destroy(&r)

		// With a working allocator the text is owned by that allocator.
		status, err = renderer_init_traced(&r, context.allocator, &Init_Trace{fail = stage})
		testing.expect(t, status == stage && err != "")
		delete(err)
	}

	r: Renderer
	trace: Init_Trace
	status, err = renderer_init_traced(&r, refuse, &trace)
	testing.expect(t, status == .Ready && err == "" && r.state == .Ready)
	testing.expect(t, trace.acquired - trace.released == 4, "device, queue and two pipelines are held")
	defer renderer_destroy(&r)
	held := r
	status, err = renderer_init_checked(&r, refuse)
	testing.expect(t, status == .Already_Initialized && err == "", "double init is a failure without text")
	testing.expect(t, renderer_init(&r, refuse) == "")
	testing.expect(t, r == held, "the existing renderer is preserved")
}

@(test)
uncertain_drain_keeps_ownership :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	testing.expect(t, renderer_destroy_checked(nil))
	r: Renderer
	testing.expect(t, renderer_destroy_checked(&r))
	init_status, init_err := renderer_init_checked(&r)
	if !testing.expectf(t, init_status == .Ready, "renderer_init: %s", init_err) {
		delete(init_err)
		return
	}
	defer renderer_destroy(&r)
	prior := r.queue->commandBuffer()
	prior->commit()
	held := r
	held.state = .Draining

	no_fence := native_fence
	no_fence.make = proc(queue: ^MTL.CommandQueue) -> ^MTL.CommandBuffer {return nil}
	failed_fence := native_fence
	failed_fence.status = proc(cmd: ^MTL.CommandBuffer) -> MTL.CommandBufferStatus {return .Error}
	for fence in ([?]Fence{no_fence, failed_fence}) {
		testing.expect(t, !renderer_destroy_fenced(&r, fence), "uncertain drain must be reported")
		testing.expect(t, r == held, "handles stay owned and unchanged")
		status, err := renderer_init_checked(&r)
		testing.expect(t, status == .Already_Initialized)
		delete(err)
		ok, _ := encode_quads(&r, nil, nil, 8, 6, nil)
		testing.expect(t, !ok, "a retained renderer does not draw")
	}
	testing.expect(t, renderer_destroy_checked(&r), "a completed fence releases")
	testing.expect(t, r == Renderer{})
	testing.expect(t, renderer_destroy_checked(&r), "repeated destroy is harmless")
}

// What a caller of the string-only form has to establish: a non-nil Empty renderer before the
// call that is Ready after it.
@(private = "file")
legacy_init :: proc(r: ^Renderer, allocator: mem.Allocator) -> bool {
	was_empty := r != nil && r.state == .Empty
	text := renderer_init(r, allocator)
	if text != "" {
		delete(text, allocator)
	}
	return was_empty && r.state == .Ready
}

@(test)
legacy_init_needs_an_empty_to_ready_transition :: proc(t: ^testing.T) {
	refuse := refusing_allocator()
	testing.expect(t, !legacy_init(nil, refuse), "nil renderer")

	old: Renderer
	if !testing.expect(t, legacy_init(&old, refuse), "first init") {
		return
	}
	defer renderer_destroy(&old)
	held := old
	testing.expect(t, !legacy_init(&old, refuse), "an earlier Ready renderer is not this call's success")
	testing.expect(t, old == held, "the existing renderer is preserved")

	defer init_fault_arm(.Not_Run)
	init_fault_arm(.Pipeline)
	r: Renderer
	testing.expect(t, !legacy_init(&r, refuse), "injected failure after partial acquisition")
	testing.expect(t, r == Renderer{})
	acquired, released := init_fault_counts()
	testing.expect(t, acquired > 0 && acquired == released, "partial references are balanced")

	init_fault_arm(.Not_Run)
	testing.expect(t, legacy_init(&r, refuse), "healthy retry")
	renderer_destroy(&r)
}

@(test)
release_of_a_drained_renderer_needs_no_fence :: proc(t: ^testing.T) {
	renderer_release_drained(nil)
	r: Renderer
	renderer_release_drained(&r)
	status, err := renderer_init_checked(&r)
	if !testing.expectf(t, status == .Ready, "renderer_init: %s", err) {
		delete(err)
		return
	}
	defer drain_fault_arm(.None)
	drain_fault_arm(.No_Fence) // the already drained branch must not ask for one
	before := released_references()
	renderer_release_drained(&r)
	testing.expect(t, r == Renderer{})
	testing.expect_value(t, released_references(), before + 4)
	renderer_release_drained(&r)
	testing.expect_value(t, released_references(), before + 4)
	testing.expect(t, renderer_destroy_checked(&r))
}
