#+build darwin
package gekko_gpu

import m "../metal"
import MTL "vendor:darwin/Metal"

Device :: MTL.Device
Texture :: MTL.Texture

// Borrow the renderer's device for resource creation. A headless owner has
// no renderer. Independent caches retain their own reference until shutdown.
borrow_device :: proc(r: ^Renderer) -> ^Device {
	return r.device if r != nil else nil
}

retain_device :: proc(d: ^Device) -> ^Device {
	if d != nil {d->retain()}
	return d
}

release_device :: proc(d: ^^Device) {
	if d != nil && d^ != nil {
		d^->release()
		d^ = nil
	}
}

// Release only an owned texture after the last GPU borrow retires.
release_texture :: proc(t: ^^Texture) {
	if t != nil && t^ != nil {
		t^->release()
		t^ = nil
	}
}

owns_texture :: proc(r: ^Renderer, t: ^Texture) -> bool {
	return r != nil && t != nil && r.device == t->device()
}

owns_command :: proc(r: ^Renderer, cmd: ^Command) -> bool {
	return r != nil && cmd != nil && r.device == cmd->device()
}

// Preflight an encoder already opened by the host. The caller is responsible
// for supplying its actual attachment since Metal cannot query that binding.
encoder_extent :: proc(r: ^Renderer, enc: ^Encoder, target: ^Target) -> ([2]int, bool) {
	if enc == nil || !owns_texture(r, target) || enc->device() != r.device ||
	   target->pixelFormat() != m.PIXEL_FORMAT || target->sampleCount() != 1 ||
	   target->textureType() != ._2D || .RenderTarget not_in target->usage() {
		return {}, false
	}
	w, h := target->width(), target->height()
	if w == 0 || h == 0 || uint(w) > uint(max(int)) || uint(h) > uint(max(int)) {return {}, false}
	return {int(w), int(h)}, true
}

owns_encoder :: proc(r: ^Renderer, enc: ^Encoder) -> bool {
	return r != nil && enc != nil && r.device != nil && enc->device() == r.device
}
