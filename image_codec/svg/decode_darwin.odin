#+build darwin
package gekko_image_svg

import "base:intrinsics"
import "core:c"
import "core:math"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import codec ".."
import "../container"
import "markup"

foreign import appkit "system:AppKit.framework"

@(private, default_calling_convention = "c")
foreign appkit {
	NSApplicationMain :: proc(argc: i32, argv: [^]cstring) -> i32 ---
}

@(private)
Id :: ^NS.Object

@(private)
class_id :: proc(name: cstring) -> Id {
	return Id(ObjC.objc_lookUpClass(name))
}

@(private)
release_object :: proc(object: Id) {
	intrinsics.objc_send(nil, object, "release")
}

@(private)
svg_available :: proc() -> bool {
	// A linked, public AppKit symbol keeps the framework in a command-line consumer.
	if NSApplicationMain == nil {return false}
	types := intrinsics.objc_send(Id, class_id("NSImage"), "imageTypes")
	uti := NS.String.alloc()->initWithOdinString("public.svg-image")
	if uti == nil {return false}
	defer uti->release()
	return intrinsics.objc_send(bool, types, "containsObject:", uti)
}

// Reports whether AppKit advertises SVG support. Does not construct an application.
available :: proc() -> bool {
	NS.scoped_autoreleasepool()
	return svg_available()
}

@(private)
cancelled :: proc(cancel: codec.Cancel) -> bool {
	return cancel.poll != nil && cancel.poll(cancel.ctx)
}

// Rasterizes a self-contained drawing. The caller owns the result and releases it
// with codec.destroy. The encoded bytes are borrowed only for this call.
decode :: proc(encoded: []u8, options: Options, allocator := context.allocator) -> (image: codec.Image, err: codec.Error) {
	if cancelled(options.cancel) {return {}, .Cancelled}
	limits := container.limits_resolve(options.limits) or_return
	box := options.box
	if box.x == 0 || box.y == 0 || max(box.x, box.y) > codec.MAX_AXIS ||
	   options.layout.channels > .BGRA || options.layout.alpha >= .Opaque {
		return {}, .Invalid_Argument
	}
	if len(encoded) > limits.encoded {return {}, .Too_Large}
	prepared, _, prepare_err := markup.prepare(encoded, allocator)
	if prepare_err != .None {return {}, prepare_err}
	defer markup.prepared_destroy(&prepared)
	for picture in prepared.pictures {
		raster, raster_err := codec.decode(picture.bytes, {
			formats = {picture.format}, size = codec.Fit{1, 1}, trailing = .Reject,
			animation = .Reject, cancel = options.cancel,
		}, allocator)
		if raster_err != .None {return {}, raster_err}
		orientation := raster.info.orientation
		codec.destroy(&raster)
		if orientation != 1 {return {}, .Unsupported}
	}
	if cancelled(options.cancel) {return {}, .Cancelled}

	NS.scoped_autoreleasepool()
	if !svg_available() {return {}, .Unsupported}
	data_alloc := intrinsics.objc_send(Id, class_id("NSData"), "alloc")
	if data_alloc == nil {return {}, .Native}
	// NSData copies the caller's encoded bytes. This call owns the data and image.
	datum := intrinsics.objc_send(Id, data_alloc, "initWithBytes:length:", raw_data(prepared.bytes), NS.UInteger(len(prepared.bytes)))
	if datum == nil {return {}, .Native}
	defer release_object(datum)
	image_alloc := intrinsics.objc_send(Id, class_id("NSImage"), "alloc")
	if image_alloc == nil {return {}, .Native}
	native := intrinsics.objc_send(Id, image_alloc, "initWithData:", datum)
	if native == nil {return {}, .Malformed}
	defer release_object(native)
	reps := intrinsics.objc_send(Id, native, "representations")
	// lifetime: native owns reps and its first image representation until release.
	rep := intrinsics.objc_send(Id, reps, "firstObject")
	if rep == nil {return {}, .Malformed}
	size := intrinsics.objc_send(CG.Size, rep, "size")
	if !(size.width >= 0.001 && size.height >= 0.001 && size.width <= 1e6 && size.height <= 1e6) {
		return {}, .Unsupported
	}
	scale := min(f64(box.x)/f64(size.width), f64(box.y)/f64(size.height))
	w := u32(clamp(math.round(f64(size.width)*scale), 1, f64(box.x)))
	h := u32(clamp(math.round(f64(size.height)*scale), 1, f64(box.y)))
	bytes := 4 * u64(w) * u64(h)
	if !container.pixels_ok(w, h, limits.axis, limits.pixels) || bytes > u64(limits.output) {
		return {}, .Too_Large
	}
	if cancelled(options.cancel) {return {}, .Cancelled}

	pixels, alloc_err := make([]u8, int(bytes), allocator)
	if alloc_err != nil {return {}, .Out_Of_Memory}
	published := false
	defer if !published {delete(pixels, allocator)}
	draw(rep, pixels, w, h, options.layout.channels) or_return
	if cancelled(options.cancel) {return {}, .Cancelled}
	if options.layout.alpha == .Straight {container.unpremultiply_row(pixels)}
	published = true
	return {
		data = pixels, width = w, height = h, stride = 4*int(w), layout = options.layout,
		info = {width = w, height = h, displayed = {w, h}, orientation = 1, frames = 1},
		allocator = allocator,
	}, .None
}

@(private)
draw :: proc(rep: Id, pixels: []u8, w, h: u32, channels: codec.Channels) -> codec.Error {
	space := CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	if space == nil {return .Native}
	defer CF.Release(rawptr(space))
	info: u32 = 1 | 4 << 12 if channels == .RGBA else 2 | 2 << 12
	// lifetime: decode owns pixels for the entire bitmap context and draw.
	ctx := CG.BitmapContextCreate(raw_data(pixels), c.size_t(w), c.size_t(h), 8, 4*c.size_t(w), space, CG.BitmapInfo(info))
	if ctx == nil {return .Native}
	defer CG.ContextRelease(ctx)

	// The nested pool releases the autoreleased graphics context before the buffer
	// can be moved or freed. Current context is thread-local in AppKit.
	NS.scoped_autoreleasepool()
	cls := class_id("NSGraphicsContext")
	graphics := intrinsics.objc_send(Id, cls, "graphicsContextWithCGContext:flipped:", ctx, bool(false))
	if graphics == nil {return .Native}
	intrinsics.objc_send(nil, cls, "saveGraphicsState")
	defer intrinsics.objc_send(nil, cls, "restoreGraphicsState")
	intrinsics.objc_send(nil, cls, "setCurrentContext:", graphics)
	if !intrinsics.objc_send(bool, rep, "drawInRect:", CG.Rect{{0, 0}, {f64(w), f64(h)}}) {
		return .Malformed
	}
	CG.ContextFlush(ctx)
	return .None
}
