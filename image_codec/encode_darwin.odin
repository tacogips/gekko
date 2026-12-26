#+build darwin
package gekko_image_codec

// PNG and JPEG encoding of borrowed pixels into a bounded buffer. The files carry the
// pixels and an sRGB tag; no source metadata is copied.

import "base:runtime"
import "container"
import "core:c"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"

// Returns an exact, owned copy of the encoded bytes.
encode :: proc(view: View, options: Encode_Options, allocator := context.allocator) -> ([]u8, Error) {
	// The limit is judged before cancellation here, so that it can size the buffer.
	if options.max_bytes < 1 || options.max_bytes > MAX_ENCODED {
		return nil, .Invalid_Argument
	}
	if reject := preflight(view, options); reject != .None {
		return nil, reject
	}
	buffer, buffer_err := make([]u8, options.max_bytes, allocator)
	if buffer_err != nil {
		return nil, .Out_Of_Memory
	}
	defer delete(buffer, allocator)
	n, err := encode_checked(buffer, view, options)
	if err != .None {
		return nil, err
	}
	out, out_err := make([]u8, n, allocator)
	if out_err != nil {
		return nil, .Out_Of_Memory
	}
	copy(out, buffer[:n])
	return out, .None
}

// Writes at most len(dst) and at most max_bytes bytes. On error `n` is 0 and `dst` is
// unspecified. Too_Large means the output did not fit, so a caller may retry smaller.
encode_into :: proc(dst: []u8, view: View, options: Encode_Options) -> (n: int, err: Error) {
	preflight(view, options) or_return
	return encode_checked(dst, view, options)
}

// Everything that rejects a request without work. Polls the Entry stage once.
@(private)
preflight :: proc(view: View, options: Encode_Options) -> Error {
	if cancelled(options.cancel, .Entry) {
		return .Cancelled
	}
	return check_encode(view, options)
}

// Encodes a request that passed preflight.
@(private)
encode_checked :: proc(dst: []u8, view: View, options: Encode_Options) -> (n: int, err: Error) {
	NS.scoped_autoreleasepool()
	sink := Sink{dst = dst[:min(len(dst), options.max_bytes)]}
	err = encode_native(&sink, view, options)
	if err != .None {
		if err != .Cancelled && options.cancel.poll != nil && options.cancel.poll(options.cancel.ctx) {
			err = .Cancelled
		}
		return 0, err
	}
	if cancelled(options.cancel, .Publish) {
		return 0, .Cancelled
	}
	return sink.n, .None
}

@(private)
check_encode :: proc(view: View, options: Encode_Options) -> Error {
	if options.format != .PNG && options.format != .JPEG {
		return .Invalid_Argument
	}
	if options.max_bytes < 1 || options.max_bytes > MAX_ENCODED {
		return .Invalid_Argument
	}
	if view.layout.channels > .BGRA || view.layout.alpha > .Opaque {
		return .Invalid_Argument
	}
	if options.format == .JPEG {
		// Written this way so that NaN is refused.
		if !(options.quality > 0 && options.quality <= 1) || view.layout.alpha != .Opaque {
			return .Invalid_Argument
		}
	}
	if view.width == 0 || view.height == 0 {
		return .Invalid_Argument
	}
	if view.width > MAX_AXIS || view.height > MAX_AXIS || u64(view.width) * u64(view.height) > MAX_PIXELS {
		return .Too_Large
	}
	row := 4 * int(view.width)
	if view.stride < row || !container.range_ok(u64(len(view.data)), 0, u64(row)) {
		return .Invalid_Argument
	}
	if view.height > 1 && view.stride > (len(view.data) - row) / int(view.height - 1) {
		return .Invalid_Argument
	}
	return .None
}

@(private)
Sink :: struct {
	dst:      []u8,
	n:        int,
	overflow: bool,
}

// Refuses any write past the limit, and every write after that.
@(private)
sink_put :: proc "c" (info: rawptr, buffer: rawptr, count: c.size_t) -> c.size_t {
	sink := (^Sink)(info)
	if sink.overflow || u64(count) > u64(len(sink.dst) - sink.n) {
		sink.overflow = true
		return 0
	}
	runtime.mem_copy_non_overlapping(raw_data(sink.dst[sink.n:]), buffer, int(count))
	sink.n += int(count)
	return count
}

@(private)
image_bits :: proc(layout: Layout) -> u32 {
	alpha: u32
	switch layout.alpha {
	case .Premultiplied:
		alpha = layout.channels == .RGBA ? 1 : 2
	case .Straight:
		alpha = layout.channels == .RGBA ? 3 : 4
	case .Opaque:
		alpha = layout.channels == .RGBA ? 5 : 6
	}
	return alpha | (layout.channels == .RGBA ? u32(4 << 12) : u32(2 << 12))
}

// Releases happen in reverse order through the defers, before the caller reads `sink`.
@(private)
encode_native :: proc(sink: ^Sink, view: View, options: Encode_Options) -> Error {
	quality_key: rawptr
	if options.format == .JPEG {
		keys, ok := keys_load()
		if !ok {
			return .Native
		}
		quality_key = keys[.Lossy_Quality]
	}

	space := srgb_space()
	if space == nil {
		return .Native
	}
	defer release(rawptr(space))

	provider: CG.DataProviderRef
	if !hook_fire(.Provider) {
		provider = CG.DataProviderCreateWithData(nil, raw_data(view.data), c.size_t(len(view.data)), nil)
		acquired(rawptr(provider))
	}
	if provider == nil {
		return .Native
	}
	defer release(rawptr(provider))

	image: CG.ImageRef
	if !hook_fire(.Image) {
		image = CG.ImageCreate(c.size_t(view.width), c.size_t(view.height), 8, 32, c.size_t(view.stride), space, CG.BitmapInfo(image_bits(view.layout)), provider, nil, false, .Default)
		acquired(rawptr(image))
	}
	if image == nil {
		return .Native
	}
	defer release(rawptr(image))

	callbacks := CG.DataConsumerCallbacks{putBytes = sink_put}
	consumer: CG.DataConsumerRef
	if !hook_fire(.Consumer) {
		consumer = CG.DataConsumerCreate(sink, &callbacks)
		acquired(rawptr(consumer))
	}
	if consumer == nil {
		return .Native
	}
	defer release(rawptr(consumer))

	type: CF.StringRef
	if !hook_fire(.Type_Name) {
		name: cstring = options.format == .PNG ? "public.png" : "public.jpeg"
		type = CF.StringCreateWithCString(nil, name, CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
		acquired(rawptr(type))
	}
	if type == nil {
		return .Native
	}
	defer release(rawptr(type))

	properties: CF.DictionaryRef
	quality_number: CF.NumberRef
	defer release(rawptr(quality_number))
	defer release(rawptr(properties))
	if options.format == .JPEG {
		quality := f64(options.quality)
		quality_number = make_number(.Quality_Number, .Float64Type, &quality)
		if quality_number == nil {
			return .Native
		}
		keys := [1]rawptr{quality_key}
		values := [1]rawptr{rawptr(quality_number)}
		properties = make_dictionary(.Encode_Options, keys[:], values[:])
		if properties == nil {
			return .Native
		}
	}

	destination: Destination_Ref
	if !hook_fire(.Destination) {
		destination = CGImageDestinationCreateWithDataConsumer(consumer, type, 1, nil)
		acquired(rawptr(destination))
	}
	if destination == nil {
		return .Native
	}
	defer release(rawptr(destination))

	CGImageDestinationAddImage(destination, image, properties)
	if cancelled(options.cancel, .Before_Finalize) {
		return .Cancelled
	}
	ok := false
	if !hook_fire(.Finalize) {
		ok = bool(CGImageDestinationFinalize(destination))
	}
	if sink.overflow {
		return .Too_Large
	}
	if !ok {
		return .Native
	}
	return .None
}
