#+build darwin
package gekko_images

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

// Private per-call failure injection record for the creation procedures. Production passes
// nil. A test passes a stack-local record: `fail_step` selects the 1-based acquisition that
// is forced to nil before it happens, `step` counts attempted acquisitions, `acquired`
// counts +1 references really obtained and `released` counts +1 references given back.
// References transferred to the caller on success are acquired but not released, so a
// failed call has acquired == released and a successful painter_create has acquired 7 and
// released 5. The pointer is never retained and no global state exists.
@(private)
Hook :: struct {
	fail_step: int,
	step:      int,
	acquired:  int,
	released:  int,
}

// True when the acquisition may proceed. Counts the attempt.
@(private)
hook_try :: proc(h: ^Hook) -> bool {
	if h == nil {return true}
	h.step += 1
	return h.step != h.fail_step
}

@(private)
hook_got :: proc(h: ^Hook) {
	if h != nil {h.acquired += 1}
}

@(private)
hook_put :: proc(h: ^Hook) {
	if h != nil {h.released += 1}
}

// Pure decision for one upload layout. Dimensions and length are signed so that synthetic
// lengths and negative inputs can be exercised without forging a giant slice. Guards run in
// this exact order (mirrored by Decisions.lean `uploadErr`):
//   non-positive width or height, negative length          -> Bad_Input
//   either dimension above MAX_DIM                          -> Unsupported
//   stride below one row or not divisible by four           -> Bad_Input
//   stride above MAX_PITCH                                  -> Unsupported
//   missing bytes, length below one row, failed quotient    -> Bad_Input
// The quotient `height - 1 <= (length - row) / stride` is evaluated only after every shape
// guard, so no product of caller values is ever formed. Returns the exact number of bytes
// the upload may read, (height - 1) * stride + row.
@(private)
upload_layout :: proc(width, height, stride, length: int, have_bytes: bool) -> (required: int, err: Error) {
	if width <= 0 || height <= 0 || length < 0 {
		return 0, .Bad_Input
	}
	if width > MAX_DIM || height > MAX_DIM {
		return 0, .Unsupported
	}
	row := 4 * width
	if stride < row || stride % 4 != 0 {
		return 0, .Bad_Input
	}
	if stride > MAX_PITCH {
		return 0, .Unsupported
	}
	if !have_bytes || length < row {
		return 0, .Bad_Input
	}
	if height - 1 > (length - row) / stride {
		return 0, .Bad_Input
	}
	return (height - 1) * stride + row, .None
}

// Uploads `pixels` once into a new RGBA8Unorm ShaderRead texture and returns the creator's
// +1 reference (release it exactly once with texture->release() after every borrow has
// retired). `stride` is the byte distance between rows; only the bytes of complete rows
// are read: the final row needs no padding and trailing bytes are ignored. The caller may
// overwrite or free `pixels` as soon as this returns. On any error nothing is returned and
// nothing was acquired. Safe on a worker thread without an outer autorelease pool.
upload_rgba8 :: proc(device: ^MTL.Device, width, height, stride: int, pixels: []u8) -> (^MTL.Texture, Error) {
	return upload_impl(device, width, height, stride, len(pixels), raw_data(pixels), nil)
}

@(private)
upload_impl :: proc(
	device: ^MTL.Device,
	width, height, stride, length: int,
	data: [^]u8,
	hook: ^Hook,
) -> (
	tex: ^MTL.Texture,
	err: Error,
) {
	if device == nil {
		return nil, .Bad_Input
	}
	_, layout_err := upload_layout(width, height, stride, length, data != nil)
	if layout_err != .None {
		return nil, layout_err
	}
	NS.scoped_autoreleasepool()

	// +0 convenience descriptor: drained with the pool, never released by hand.
	td: ^MTL.TextureDescriptor
	if hook_try(hook) {
		td = MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(
			.RGBA8Unorm,
			NS.UInteger(width),
			NS.UInteger(height),
			false,
		)
	}
	if td == nil {
		return nil, .Metal
	}
	td->setUsage({.ShaderRead})
	mode := MTL.StorageMode.Managed
	if bool(device->hasUnifiedMemory()) {
		mode = .Shared
	}
	td->setStorageMode(mode)

	created: ^MTL.Texture
	if hook_try(hook) {
		created = device->newTextureWithDescriptor(td)
	}
	if created == nil {
		return nil, .Metal
	}
	hook_got(hook)
	region := MTL.Region {
		origin = {0, 0, 0},
		size   = {NS.UInteger(width), NS.UInteger(height), 1},
	}
	created->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, data, NS.UInteger(stride))
	return created, .None
}
