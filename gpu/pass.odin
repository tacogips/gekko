#+build darwin
package gekko_gpu

// Borrowed frame operations. Call within the window's autorelease pool.
// Only the frame owner submits the command buffer and presents the drawable.
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Renderer :: m.Renderer
renderer_init :: m.renderer_init
renderer_destroy :: m.renderer_destroy
Init_Status :: m.Init_Status
renderer_init_checked :: m.renderer_init_checked
renderer_destroy_checked :: m.renderer_destroy_checked
// Teardown fault selected by name, for tools that prove they keep a renderer they could not drain.
drain_fault_arm_named :: m.drain_fault_arm_named
Pixel_Box :: m.Pixel_Box
edge_to_pixel :: m.edge_to_pixel
ndc_x :: m.ndc_x
ndc_y :: m.ndc_y
Quad :: m.Quad
Encode_Stats :: m.Encode_Stats
Rect :: m.Rect
Command :: MTL.CommandBuffer
Target :: MTL.Texture
Pass :: MTL.RenderPassDescriptor
Encoder :: MTL.RenderCommandEncoder
Clear_Color :: MTL.ClearColor

rect_valid :: m.rect_valid
color_valid :: m.color_valid
quad_pixel_box :: m.quad_pixel_box
emit_quads :: m.emit_quads
encode_quads :: m.encode_quads

ready :: proc "contextless" (r: ^Renderer) -> bool {
	return r != nil && r.state == .Ready && r.device != nil && r.queue != nil && r.pipeline != nil
}

unified_memory :: proc(r: ^Renderer) -> bool {
	return ready(r) && bool(r.device->hasUnifiedMemory())
}

color_target :: proc(pass: ^Pass) -> ^Target {
	if pass == nil {return nil}
	return pass->colorAttachments()->object(0)->texture()
}

// Logical layout may be stale after a resize. Query the actual attachment
// before reserving a frame or calculating its scale.
target_size :: proc(target: ^Target) -> [2]int {
	if target == nil {return {}}
	return {int(target->width()), int(target->height())}
}

Pass_Error :: enum {None, Invalid_Target, Unavailable, Already_Submitted}

// Validation never opens an encoder. Zero-work callers can skip the descriptor too.
check_overlay :: proc(r: ^Renderer, cmd: ^Command, target: ^Target, size: [2]int) -> Pass_Error {
	if cmd == nil || target == nil {return .Invalid_Target}
	if !ready(r) || cmd->device() != r.device || target->device() != r.device {return .Unavailable}
	if cmd->status() != .NotEnqueued {return .Already_Submitted}
	if target->pixelFormat() != m.PIXEL_FORMAT || target->sampleCount() != 1 ||
	   target->textureType() != ._2D || .RenderTarget not_in target->usage() ||
	   size != target_size(target) {
		return .Invalid_Target
	}
	if target->storageMode() == .Memoryless {return .Unavailable}
	return .None
}

// After check_overlay succeeds, preserve existing content across the overlay.
overlay_pass :: proc(target: ^Target) -> ^Pass {
	if target == nil {return nil}
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	if pass == nil {return nil}
	color := pass->colorAttachments()->object(0)
	color->setTexture(target)
	color->setLoadAction(.Load)
	color->setStoreAction(.Store)
	return pass
}

// Call only after all painter preflights. End exactly once even on partial failure.
begin_overlay :: proc(cmd: ^Command, pass: ^Pass) -> ^Encoder {
	target := color_target(pass)
	if cmd == nil || target == nil {return nil}
	w, h := target->width(), target->height()
	enc := cmd->renderCommandEncoderWithDescriptor(pass)
	if enc == nil {return nil}
	enc->setViewport({0, 0, f64(w), f64(h), 0, 1})
	enc->setScissorRect({0, 0, w, h})
	return enc
}

end_overlay :: proc(enc: ^Encoder) {
	enc->endEncoding()
}

// The command copies the block. Its captured storage must outlive completion.
on_complete :: proc(cmd: ^Command, block: ^NS.Block) -> bool {
	if cmd == nil || block == nil {return false}
	cmd->addCompletedHandler(auto_cast block)
	return true
}

completed :: proc(cmd: ^Command) -> bool {
	return cmd != nil && cmd->status() == .Completed
}

// Restore the full target when switching between independent painters.
restore_full :: proc(enc: ^Encoder, pixels: [2]int) {
	enc->setViewport({0, 0, f64(pixels.x), f64(pixels.y), 0, 1})
	enc->setScissorRect({0, 0, NS.UInteger(pixels.x), NS.UInteger(pixels.y)})
}

// Open a clear/store pass only after validating the actual attachment.
// The caller owns the descriptor and ends a successful pass with end_overlay.
begin_clear :: proc(r: ^Renderer, cmd: ^Command, pass: ^Pass, size: [2]int, clear: Clear_Color) -> ^Encoder {
	if check_overlay(r, cmd, color_target(pass), size) != .None {return nil}
	color := pass->colorAttachments()->object(0)
	old_load, old_store, old_clear := color->loadAction(), color->storeAction(), color->clearColor()
	color->setLoadAction(.Clear)
	color->setStoreAction(.Store)
	color->setClearColor(clear)
	enc := cmd->renderCommandEncoderWithDescriptor(pass)
	if enc == nil {
		color->setLoadAction(old_load)
		color->setStoreAction(old_store)
		color->setClearColor(old_clear)
	}
	return enc
}

// Open a preserving overlay on the caller's validated attachment. Restore the
// borrowed pass before returning, even when no encoder can be acquired.
begin_preserving :: proc(cmd: ^Command, pass: ^Pass, target: ^Target) -> ^Encoder {
	if cmd == nil || target == nil || color_target(pass) != target {return nil}
	color := pass->colorAttachments()->object(0)
	load, store := color->loadAction(), color->storeAction()
	color->setLoadAction(.Load)
	color->setStoreAction(.Store)
	defer color->setLoadAction(load)
	defer color->setStoreAction(store)
	return begin_overlay(cmd, pass)
}

// Only for teardown after the owner has stopped submitting work. A failed
// fence does not authorize freeing resources used by earlier submissions.
drain :: proc(r: ^Renderer) -> bool {
	if !ready(r) {return false}
	NS.scoped_autoreleasepool()
	fence := r.queue->commandBuffer()
	if fence == nil {return false}
	fence->commit()
	fence->waitUntilCompleted()
	return completed(fence)
}

// Set a nonempty half-open pixel clip on an active encoder. The caller
// supplies the attachment extent. Invalid boxes leave the previous clip intact.
set_clip :: proc(enc: ^Encoder, pixels: [2]int, box: Pixel_Box) -> bool {
	if enc == nil || box.left < 0 || box.top < 0 ||
	   box.right <= box.left || box.bottom <= box.top ||
	   box.right > pixels.x || box.bottom > pixels.y {
		return false
	}
	enc->setScissorRect({
		NS.UInteger(box.left), NS.UInteger(box.top),
		NS.UInteger(box.right - box.left), NS.UInteger(box.bottom - box.top),
	})
	return true
}

// Restore clipping on a borrowed encoder without changing the host viewport.
// The caller has already checked the attachment extent.
reset_clip :: proc(enc: ^Encoder, pixels: [2]int) {
	enc->setScissorRect({0, 0, NS.UInteger(pixels.x), NS.UInteger(pixels.y)})
}
