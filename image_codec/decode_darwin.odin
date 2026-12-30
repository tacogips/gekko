#+build darwin
package gekko_image_codec

// probe and decode. The order of checks is the table in the design document.

import "base:runtime"
import "container"
import "core:c"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"

// Type, size, orientation and frame count, without decoding any pixel. Applies every
// check `decode` applies before decoding, ignoring size, layout, limits.output and
// verify.
probe :: proc(encoded: []u8, options: Options = {}) -> (info: Info, err: Error) {
	if cancelled(options.cancel, .Entry) {
		return {}, .Cancelled
	}
	limits := check_options(options) or_return
	scan := check_bytes(encoded, options, limits) or_return

	NS.scoped_autoreleasepool()
	s: Session
	defer session_close(&s)
	err = session_open(&s, encoded, scan, options)
	if err != .None {
		return {}, err
	}
	return s.info, .None
}

// Decodes frame 0 into one owned sRGB buffer. `encoded` is borrowed for the call. On
// any error the result is zero and nothing is owned.
decode :: proc(encoded: []u8, options: Options = {}, allocator := context.allocator) -> (image: Image, err: Error) {
	if cancelled(options.cancel, .Entry) {
		return {}, .Cancelled
	}
	limits := check_options(options) or_return
	if !size_valid(options.size) || options.layout.channels > .BGRA || options.layout.alpha >= .Opaque {
		return {}, .Invalid_Argument
	}
	scan := check_bytes(encoded, options, limits) or_return
	if options.verify == .Stream && scan.format == .PNG {
		container.png_stream_check(encoded[:scan.end], allocator) or_return
	}

	NS.scoped_autoreleasepool()
	s: Session
	defer session_close(&s)
	err = session_open(&s, encoded, scan, options)
	if err != .None {
		return {}, err
	}
	image, err = decode_frame(&s, options, limits, allocator)
	if err != .None {
		destroy(&image)
		if err != .Cancelled && options.cancel.poll != nil && options.cancel.poll(options.cancel.ctx) {
			err = .Cancelled
		}
	}
	return
}

@(private)
size_valid :: proc(size: Size) -> bool {
	switch s in size {
	case Fit:
		return s.width > 0 && s.height > 0
	case Exact:
		return s.width > 0 && s.height > 0
	}
	return true
}

// Steps 2: options common to probe and decode.
@(private)
check_options :: proc(options: Options) -> (Limits, Error) {
	if options.animation > .Reject || options.orientation > .Given || options.trailing > .Reject || options.verify > .Stream {
		return {}, .Invalid_Argument
	}
	if options.orientation == .Given {
		if options.given_orientation < 1 || options.given_orientation > 8 {
			return {}, .Invalid_Argument
		}
	} else if options.given_orientation != 0 {
		return {}, .Invalid_Argument
	}
	return container.limits_resolve(options.limits)
}

// Steps 3 to 6: everything decided from the bytes, before any native object.
@(private)
check_bytes :: proc(encoded: []u8, options: Options, limits: Limits) -> (scan: container.Scan, err: Error) {
	if len(encoded) > limits.encoded {
		return {}, .Too_Large
	}
	scan = container.scan(encoded) or_return
	allowed := options.formats == {} ? container.ALL_FORMATS : options.formats
	if scan.format not_in allowed {
		return {}, .Unsupported
	}
	if options.trailing == .Reject && scan.end < len(encoded) {
		return {}, .Malformed
	}
	if !container.pixels_ok(scan.width, scan.height, limits.axis, limits.pixels) {
		return {}, .Too_Large
	}
	if scan.coded > 4 * limits.pixels {
		return {}, .Too_Large
	}
	return scan, .None
}

@(private)
Session :: struct {
	keys:    Keys,
	data:    CF.DataRef,
	options: CF.DictionaryRef,
	source:  Source_Ref,
	props:   CF.DictionaryRef,
	info:    Info,
}

// Releases in reverse order of acquisition.
@(private)
session_close :: proc(s: ^Session) {
	release(rawptr(s.props))
	release(rawptr(s.source))
	release(rawptr(s.options))
	release(rawptr(s.data))
	s^ = {}
}

// Steps 8 to 11. A cancellation seen while reporting a failure replaces it.
@(private)
session_open :: proc(s: ^Session, encoded: []u8, scan: container.Scan, options: Options) -> Error {
	err := session_read(s, encoded, scan, options)
	if err != .None {
		if options.cancel.poll != nil && options.cancel.poll(options.cancel.ctx) {
			return .Cancelled
		}
		return err
	}
	if cancelled(options.cancel, .After_Source) {
		return .Cancelled
	}
	return .None
}

@(private)
session_read :: proc(s: ^Session, encoded: []u8, scan: container.Scan, options: Options) -> Error {
	keys, keys_ok := keys_load()
	if !keys_ok {
		return .Native
	}
	s.keys = keys

	if !hook_fire(.Data) {
		// Borrowed: kAllocatorNull never frees the caller's bytes.
		s.data = CF.DataCreateWithBytesNoCopy(nil, raw_data(encoded), CF.Index(len(encoded)), CF.kAllocatorNull)
		acquired(rawptr(s.data))
	}
	if s.data == nil {
		return .Native
	}
	option_keys := [1]rawptr{keys[.Should_Cache]}
	option_values := [1]rawptr{boolean(false)}
	s.options = make_dictionary(.Source_Options, option_keys[:], option_values[:])
	if s.options == nil {
		return .Native
	}
	if !hook_fire(.Source) {
		s.source = CGImageSourceCreateWithData(s.data, s.options)
		acquired(rawptr(s.source))
	}
	if s.source == nil {
		return .Malformed
	}
	if !type_matches(CGImageSourceGetType(s.source), scan.format) {
		return .Malformed
	}

	frames := int(CGImageSourceGetCount(s.source))
	if frames <= 0 {
		return .Malformed
	}
	if frames > 1 && options.animation == .Reject {
		return .Unsupported
	}

	if !hook_fire(.Properties) {
		s.props = CGImageSourceCopyPropertiesAtIndex(s.source, 0, s.options)
		acquired(rawptr(s.props))
	}
	if s.props == nil {
		return .Malformed
	}
	w, w_present, w_ok := integer_property(s.props, keys[.Pixel_Width])
	h, h_present, h_ok := integer_property(s.props, keys[.Pixel_Height])
	if !w_present || !h_present || !w_ok || !h_ok || w != i64(scan.width) || h != i64(scan.height) {
		return .Malformed
	}
	orientation, o_present, o_ok := integer_property(s.props, keys[.Orientation])
	if !o_present {
		orientation = 1
	} else if !o_ok || orientation < 1 || orientation > 8 {
		return .Malformed
	}

	s.info = Info {
		format      = scan.format,
		width       = scan.width,
		height      = scan.height,
		displayed   = {scan.width, scan.height},
		orientation = u8(orientation),
		frames      = frames,
		orientation_present = o_present,
	}
	if applied_orientation(options, u8(orientation)) >= 5 {
		s.info.displayed = {scan.height, scan.width}
	}
	return .None
}

// The orientation applied to the stored pixels, given the file's.
@(private)
applied_orientation :: proc(options: Options, file: u8) -> u8 {
	switch options.orientation {
	case .Apply:
		return file
	case .Given:
		return options.given_orientation
	case .Ignore:
	}
	return 1
}

@(private)
integer_property :: proc(props: CF.DictionaryRef, key: rawptr) -> (value: i64, present, ok: bool) {
	ref := CF.DictionaryGetValue(props, key)
	if ref == nil {
		return 0, false, false
	}
	number := CF.NumberRef(ref)
	if CF.GetTypeID(CF.TypeRef(ref)) != CF.NumberGetTypeID() || bool(CF.NumberIsFloatType(number)) {
		return 0, true, false
	}
	if !bool(CF.NumberGetValue(number, .SInt64Type, &value)) {
		return 0, true, false
	}
	return value, true, true
}

@(private)
type_name :: proc(format: container.Format) -> string {
	switch format {
	case .PNG:
		return "public.png"
	case .JPEG:
		return "public.jpeg"
	case .WebP:
		return "org.webmproject.webp"
	case .GIF:
		return "com.compuserve.gif"
	case .TIFF:
		return "public.tiff"
	case .BMP:
		return "com.microsoft.bmp"
	case .AVIF:
		return "public.avif"
	case .Unknown:
	}
	return ""
}

@(private)
type_matches :: proc(type: CF.StringRef, format: container.Format) -> bool {
	if type == nil {
		return false
	}
	buffer: [64]u8
	if !bool(CF.StringGetCString(type, cstring(&buffer[0]), len(buffer), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))) {
		return false
	}
	return string(cstring(&buffer[0])) == type_name(format)
}

// Drawing transform from the stored picture, w by h, to the displayed one.
@(private)
orientation_transform :: proc(orientation: u8, w, h: f64) -> CG.AffineTransform {
	switch orientation {
	case 2:
		return {-1, 0, 0, 1, w, 0}
	case 3:
		return {-1, 0, 0, -1, w, h}
	case 4:
		return {1, 0, 0, -1, 0, h}
	case 5:
		return {0, -1, -1, 0, h, w}
	case 6:
		return {0, -1, 1, 0, 0, w}
	case 7:
		return {0, 1, 1, 0, 0, 0}
	case 8:
		return {0, 1, -1, 0, h, 0}
	}
	return {1, 0, 0, 1, 0, 0}
}

// Steps 12 to 16.
@(private)
decode_frame :: proc(s: ^Session, options: Options, limits: Limits, allocator: runtime.Allocator) -> (image: Image, err: Error) {
	sw, sh := s.info.width, s.info.height
	orientation := applied_orientation(options, s.info.orientation)

	dw, dh := container.output_size(sw, sh, orientation, options.size)
	if dw == 0 || dh == 0 || dw > limits.axis || dh > limits.axis {
		return {}, .Too_Large
	}
	bytes := 4 * u64(dw) * u64(dh)
	if bytes > u64(limits.output) {
		return {}, .Too_Large
	}

	// The output axes in stored orientation.
	tw, th := dw, dh
	if orientation >= 5 {
		tw, th = dh, dw
	}

	decode_options, edge_number := frame_options(s, sw, sh, tw, th) or_return
	defer release(rawptr(edge_number))
	defer release(rawptr(decode_options))
	edge := container.thumbnail_edge(sw, sh, tw, th)
	full := edge == max(sw, sh)

	frame: CG.ImageRef
	if !hook_fire(.Frame) {
		if full {
			frame = CGImageSourceCreateImageAtIndex(s.source, 0, decode_options)
		} else {
			frame = CGImageSourceCreateThumbnailAtIndex(s.source, 0, decode_options)
		}
		acquired(rawptr(frame))
	}
	if frame == nil {
		return {}, .Malformed
	}
	defer release(rawptr(frame)) // frame

	fw, fh := u64(CG.ImageGetWidth(frame)), u64(CG.ImageGetHeight(frame))
	hook_frame(u32(fw), u32(fh))
	if CGImageSourceGetStatus(s.source) != 0 || CGImageSourceGetStatusAtIndex(s.source, 0) != 0 {
		return {}, .Malformed
	}
	if full {
		if fw != u64(sw) || fh != u64(sh) {
			return {}, .Malformed
		}
	} else if fw < u64(min(tw, sw)) || fh < u64(min(th, sh)) || fw > u64(min(sw, edge)) || fh > u64(min(sh, edge)) {
		return {}, .Malformed
	}

	if cancelled(options.cancel, .After_Decode) {
		return {}, .Cancelled
	}
	data, alloc_err := make([]u8, int(bytes), allocator)
	if alloc_err != nil {
		return {}, .Out_Of_Memory
	}
	image = Image {
		data      = data,
		width     = dw,
		height    = dh,
		stride    = 4 * int(dw),
		layout    = options.layout,
		info      = s.info,
		allocator = allocator,
	}
	hook_prefill(data)
	avif := s.info.format == .AVIF
	unwritten := [4]u8{255, 255, 255, 0}
	if avif {
		for at := 0; at < len(data); at += 4 {
			copy(data[at:at+4], unwritten[:])
		}
	}
	// From here the caller releases `image` on error.
	draw_frame(&image, frame, orientation, tw, th, fw == u64(tw) && fh == u64(th)) or_return

	if avif {
		for at := 0; at < len(data); at += 4 {
			if string(data[at:at+4]) == string(unwritten[:]) {
				return image, .Malformed
			}
		}
	}

	if cancelled(options.cancel, .After_Draw) {
		return image, .Cancelled
	}
	if options.layout.alpha == .Straight {
		for y in 0 ..< int(dh) {
			if y % 64 == 0 && cancelled(options.cancel, .Row) {
				return image, .Cancelled
			}
			container.unpremultiply_row(data[y * image.stride:][:image.stride])
		}
	}
	if cancelled(options.cancel, .Publish) {
		return image, .Cancelled
	}
	return image, .None
}

// The request dictionary: full decode, or a thumbnail with the smallest sufficient
// edge. ImageIO never transforms; orientation is applied by the drawing transform.
@(private)
frame_options :: proc(s: ^Session, sw, sh, tw, th: u32) -> (options: CF.DictionaryRef, number: CF.NumberRef, err: Error) {
	edge := container.thumbnail_edge(sw, sh, tw, th)
	hook_edge(edge)
	if edge == max(sw, sh) {
		keys := [2]rawptr{s.keys[.Should_Cache_Immediately], s.keys[.Should_Allow_Float]}
		values := [2]rawptr{boolean(true), boolean(false)}
		options = make_dictionary(.Decode_Options, keys[:], values[:])
	} else {
		max_size := i64(edge)
		number = make_number(.Edge_Number, .SInt64Type, &max_size)
		if number == nil {
			return nil, nil, .Native
		}
		keys := [4]rawptr {
			s.keys[.Thumbnail_Always],
			s.keys[.Thumbnail_Transform],
			s.keys[.Should_Cache_Immediately],
			s.keys[.Thumbnail_Max_Size],
		}
		values := [4]rawptr{boolean(true), boolean(false), boolean(true), rawptr(number)}
		options = make_dictionary(.Decode_Options, keys[:], values[:])
	}
	if options == nil {
		release(rawptr(number))
		return nil, nil, .Native
	}
	return options, number, .None
}

@(private)
draw_frame :: proc(image: ^Image, frame: CG.ImageRef, orientation: u8, tw, th: u32, exact: bool) -> Error {
	space := srgb_space()
	if space == nil {
		return .Native
	}
	defer release(rawptr(space))

	// RGBA: premultiplied last, 32-bit big. BGRA: premultiplied first, 32-bit little.
	info: u32 = 1 | 4 << 12 if image.layout.channels == .RGBA else 2 | 2 << 12
	ctx: CG.ContextRef
	if !hook_fire(.Context) {
		ctx = CG.BitmapContextCreate(raw_data(image.data), c.size_t(image.width), c.size_t(image.height), 8, c.size_t(image.stride), space, CG.BitmapInfo(info))
		acquired(rawptr(ctx))
	}
	if ctx == nil {
		return .Native
	}
	// Released before the pixels are converted, moved or freed.
	defer release(rawptr(ctx))
	CG.ContextSetBlendMode(ctx, CG.BlendMode.Copy)
	CG.ContextSetInterpolationQuality(ctx, exact ? CG.InterpolationQuality.None : CG.InterpolationQuality.High)
	CG.ContextConcatCTM(ctx, orientation_transform(orientation, f64(tw), f64(th)))
	CG.ContextDrawImage(ctx, CG.Rect{{0, 0}, {f64(tw), f64(th)}}, frame)
	return .None
}
