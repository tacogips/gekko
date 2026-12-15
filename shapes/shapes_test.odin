#+test
#+build darwin
package gekko_shapes

import "core:testing"
import m "../metal"
import gpu "../gpu"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

@(test)
initialized_span_and_readback :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: gpu.Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	p: Painter
	if !testing.expect(t, init(&p, &r)) {return}
	defer destroy(&p)
	testing.expect(t, !init(&p, &r))

	records: [44]Inst
	records[1] = Inst{
		box = {0, 0, 3, 1}, clip = {1, 0, 2, 1}, color = {1, 0, 0, 1},
		b = {0, 0, 3, 1}, meta = {u32(Shape.Fill), 0, 0, 0},
	}
	for n, i in ([4]int{1, 44, 0, 2}) {
		grew, err := upload(&p, records[:n])
		testing.expect_value(t, err, Upload_Error.None)
		testing.expect_value(t, grew, i < 2)
		testing.expect_value(t, p.count, n)
	}
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, 3, 1, false)
	desc->setStorageMode(.Shared)
	desc->setUsage({.RenderTarget})
	target := r.device->newTextureWithDescriptor(desc)
	if !testing.expect(t, target != nil) {return}
	defer gpu.release_texture(&target)
	cmd := r.queue->commandBuffer()
	pass := gpu.overlay_pass(target)
	testing.expect(t, gpu.begin_clear(&r, cmd, pass, {4, 1}, {}) == nil)
	enc := gpu.begin_clear(&r, cmd, pass, {3, 1}, {0, 0, 1, 1})
	if !testing.expect(t, enc != nil) {return}
	gpu.restore_full(enc, {3, 1})
	for span in ([6][2]int{{-1, 1}, {2, 1}, {0, 0}, {0, -1}, {1, max(int)}, {max(int), 1}}) {
		testing.expect(t, !emit(&p, enc, {3, 1}, span.x, span.y))
	}
	testing.expect(t, emit(&p, enc, {3, 1}, 1, 1))
	gpu.end_overlay(enc)
	cmd->commit()
	cmd->waitUntilCompleted()
	testing.expect(t, gpu.completed(cmd))
	pixels: [3][4]u8
	target->getBytes_bytesPerRow_fromRegion_mipmapLevel(&pixels, 12, {origin = {}, size = {3, 1, 1}}, 0)
	testing.expect_value(t, pixels, [3][4]u8{{255, 0, 0, 255}, {0, 0, 255, 255}, {255, 0, 0, 255}})
}
