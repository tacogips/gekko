#+build darwin
// Upload of a decoded image to a texture for the images painter. Kept apart so that
// image_codec itself never imports gpu or metal.
package gekko_image_texture

import codec ".."
import "../../gpu"
import "../../images"

// Creates a +1 texture; release it with gpu.release_texture. Pass `alpha` to
// images.Draw. BGRA images are Unsupported because images.upload_rgba8 creates
// RGBA8Unorm textures.
upload :: proc(device: ^gpu.Device, image: codec.Image) -> (texture: ^gpu.Texture, alpha: images.Alpha, err: images.Error) {
	if image.data == nil {
		return nil, {}, .Bad_Input
	}
	if image.layout.channels != .RGBA {
		return nil, {}, .Unsupported
	}
	alpha = image.layout.alpha == .Premultiplied ? .Premultiplied : .Straight
	texture, err = images.upload_rgba8(device, int(image.width), int(image.height), image.stride, image.data)
	if err != .None {
		return nil, {}, err
	}
	return texture, alpha, .None
}
