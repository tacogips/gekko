#+build darwin
// Package image_codec is bounded image probe, decode and encode over ImageIO and
// CoreGraphics. Every decision that can be taken from the bytes alone is taken by
// image_codec/container before any native call. Calls share no mutable state and may
// run on any thread. See docs/migration/gekko-image-codec.md.
package gekko_image_codec

import "base:runtime"
import "container"

Format   :: container.Format
Formats  :: container.Formats
Error    :: container.Error
Limits   :: container.Limits
Channels :: container.Channels
Alpha    :: container.Alpha
Layout   :: container.Layout
Fit      :: container.Fit
Exact    :: container.Exact
Size     :: container.Size
Cancel   :: container.Cancel
Options  :: container.Options
Info     :: container.Info

KNOWN_FORMATS :: container.KNOWN_FORMATS

MAX_ENCODED :: container.MAX_ENCODED
MAX_AXIS    :: container.MAX_AXIS
MAX_PIXELS  :: container.MAX_PIXELS
MAX_OUTPUT  :: container.MAX_OUTPUT

// An owned decoded picture: 8-bit sRGB, top row first. Release it with `destroy`.
Image :: struct {
	data:          []u8,
	width, height: u32,
	stride:        int, // always 4 * width
	layout:        Layout,
	info:          Info,
	allocator:     runtime.Allocator,
}

// Borrowed pixels to encode.
View :: struct {
	data:          []u8,
	width, height: u32,
	stride:        int, // >= 4 * width; the last row needs no padding
	layout:        Layout,
}

Encode_Options :: struct {
	format:    Format, // PNG or JPEG
	quality:   f32, // JPEG only: 0 < quality <= 1
	max_bytes: int, // required: 1 ..= MAX_ENCODED
	cancel:    Cancel,
}

// Releases an image. Nil, zero and repeated calls are harmless.
destroy :: proc(image: ^Image) {
	if image == nil {
		return
	}
	if image.data != nil {
		delete(image.data, image.allocator)
	}
	image^ = {}
}
