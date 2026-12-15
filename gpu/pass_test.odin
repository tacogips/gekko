#+test
#+build darwin
package gekko_gpu

import "core:testing"
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(test)
overlay_preserves_background :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	r: Renderer
	if reason := m.renderer_init(&r); reason != "" {
		defer delete(reason)
		testing.expectf(t, false, "renderer: %s", reason)
		return
	}
	defer m.renderer_destroy(&r)
	d := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(m.PIXEL_FORMAT, 3, 1, false)
	d->setStorageMode(.Shared)
	d->setUsage({.RenderTarget})
	target := r.device->newTextureWithDescriptor(d)
	if !testing.expect(t, target != nil) {return}
	defer release_texture(&target)
	device := retain_device(borrow_device(&r))
	testing.expect(t, device == r.device)
	release_device(&device)
	release_device(&device)
	testing.expect(t, device == nil && borrow_device(nil) == nil)
	testing.expect(t, owns_texture(&r, target) && !owns_texture(nil, target))
	cmd := r.queue->commandBuffer()
	testing.expect(t, owns_command(&r, cmd) && !owns_command(&r, nil))
	testing.expect_value(t, check_overlay(&r, cmd, target, {2, 1}), Pass_Error.Invalid_Target)
	testing.expect_value(t, check_overlay(nil, cmd, target, {3, 1}), Pass_Error.Unavailable)
	testing.expect(t, !on_complete(cmd, nil))
	testing.expect(t, !completed(nil))
	testing.expect(t, begin_overlay(cmd, nil) == nil)
	ok, _ := encode_quads(&r, cmd, overlay_pass(target), 3, 1, nil, {0, 0, 1, 1})
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, check_overlay(&r, cmd, target, {3, 1}), Pass_Error.None)
	pass := overlay_pass(target)
	testing.expect(t, color_target(pass) == target)
	testing.expect(t, target_size(target) == [2]int{3, 1} && target_size(nil) == [2]int{})
	testing.expect(t, begin_clear(&r, cmd, pass, {2, 1}, {1, 0, 1, 1}) == nil)
	testing.expect(t, pass->colorAttachments()->object(0)->loadAction() == .Load)
	testing.expect(t, !drain(nil) && !drain(&Renderer{}))
	color := pass->colorAttachments()->object(0)
	color->setLoadAction(.Clear)
	color->setStoreAction(.DontCare)
	testing.expect(t, begin_preserving(cmd, pass, nil) == nil)
	enc := begin_preserving(cmd, pass, target)
	testing.expect(t, color->loadAction() == .Clear && color->storeAction() == .DontCare)
	if !testing.expect(t, enc != nil) {return}
	testing.expect(t, set_clip(enc, {3, 1}, {0, 0, 1, 1}))
	reset_clip(enc, {3, 1})
	// The right pixel can turn green only if reset_clip removed the first
	// clip. The left must retain the blue background from the original pass.
	right := [1]Quad{{bounds = {2, 0, 1, 1}, clip = {0, 0, 3, 1}, rgba = {0, 1, 0, 1}}}
	emit_quads(&r, enc, {3, 1}, {3, 1}, right[:], nil)
	size, valid := encoder_extent(&r, enc, target)
	testing.expect(t, valid && size == [2]int{3, 1})
	_, missing := encoder_extent(&r, enc, nil)
	testing.expect(t, !missing)
	quads := [1]Quad{{bounds = {0, 0, 3, 1}, clip = {0, 0, 3, 1}, rgba = {1, 0, 0, 1}}}
	testing.expect(t, !set_clip(nil, size, {0, 0, 3, 1}))
	testing.expect(t, set_clip(enc, size, {1, 0, 2, 1}))
	for box in ([?]Pixel_Box{
		{0, 0, 0, 1}, {1, 0, 0, 1}, {0, 0, 3, 0}, {-1, 0, 3, 1},
		{0, -1, 3, 1}, {0, 0, 4, 1}, {0, 0, 3, 2}, {min(int), 0, max(int), 1},
	}) {
		testing.expect(t, !set_clip(enc, size, box))
	}
	stats: Encode_Stats
	emit_quads(&r, enc, {3, 1}, {3, 1}, quads[:], &stats)
	testing.expect_value(t, stats.draws, 1)
	end_overlay(enc)
	cmd->commit()
	testing.expect(t, drain(&r))
	testing.expect(t, completed(cmd))
	testing.expect_value(t, check_overlay(&r, cmd, target, {3, 1}), Pass_Error.Already_Submitted)
	pixels: [3][4]u8
	target->getBytes_bytesPerRow_fromRegion_mipmapLevel(&pixels, 12, {origin = {}, size = {3, 1, 1}}, 0)
	testing.expect_value(t, pixels, [3][4]u8{{255, 0, 0, 255}, {0, 0, 255, 255}, {0, 255, 0, 255}})
}
