#+test
package gekko_metal

// Lifecycle and rejection paths of Renderer / encode_quads. Nothing here presents or
// reads back pixels; every rejected call encodes nothing. Error strings from encode_quads
// are static; the only owned error is renderer_init's.

import "core:math"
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
