#+build darwin
package gekko_gpu

// Borrowed frame operations. Call within the window's autorelease pool.
// Only the frame owner submits the command buffer and presents the drawable.
import m "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

Renderer :: m.Renderer
Quad :: m.Quad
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

ready :: proc(r: ^Renderer) -> bool {
	return r != nil && r.state == .Ready && r.device != nil && r.queue != nil && r.pipeline != nil
}

unified_memory :: proc(r: ^Renderer) -> bool {
	return ready(r) && bool(r.device->hasUnifiedMemory())
}

color_target :: proc(pass: ^Pass) -> ^Target {
	if pass == nil {return nil}
	return pass->colorAttachments()->object(0)->texture()
}

Pass_Error :: enum {None, Invalid_Target, Unavailable, Already_Submitted}

// Validation never opens an encoder. Zero-work callers can skip the descriptor too.
check_overlay :: proc(r: ^Renderer, cmd: ^Command, target: ^Target, size: [2]int) -> Pass_Error {
	if cmd == nil || target == nil {return .Invalid_Target}
	if !ready(r) || cmd->device() != r.device || target->device() != r.device {return .Unavailable}
	if cmd->status() != .NotEnqueued {return .Already_Submitted}
	if target->pixelFormat() != m.PIXEL_FORMAT || target->sampleCount() != 1 ||
	   target->textureType() != ._2D || .RenderTarget not_in target->usage() ||
	   size.x != int(target->width()) || size.y != int(target->height()) {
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
	color->setLoadAction(.Clear)
	color->setStoreAction(.Store)
	color->setClearColor(clear)
	return cmd->renderCommandEncoderWithDescriptor(pass)
}
