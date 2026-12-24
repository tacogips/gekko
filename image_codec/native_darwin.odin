#+build darwin
package gekko_image_codec

// The ImageIO procedures that core:sys/darwin lacks, framework keys, and counted
// acquire and release. No framework data symbol is declared here: two declarations of
// one key fail to link at -o:speed, so keys are looked up with dlsym. This lets Gekko
// coexist with packages that still declare them.

import "core:c"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import "core:sys/posix"

foreign import imageio "system:ImageIO.framework"

@(private)
Source_Ref :: distinct rawptr
@(private)
Destination_Ref :: distinct rawptr

@(default_calling_convention = "c", private)
foreign imageio {
	CGImageSourceCreateWithData :: proc(data: CF.DataRef, options: CF.DictionaryRef) -> Source_Ref ---
	CGImageSourceGetType :: proc(source: Source_Ref) -> CF.StringRef ---
	CGImageSourceGetCount :: proc(source: Source_Ref) -> c.size_t ---
	CGImageSourceGetStatus :: proc(source: Source_Ref) -> i32 ---
	CGImageSourceGetStatusAtIndex :: proc(source: Source_Ref, index: c.size_t) -> i32 ---
	CGImageSourceCopyPropertiesAtIndex :: proc(source: Source_Ref, index: c.size_t, options: CF.DictionaryRef) -> CF.DictionaryRef ---
	CGImageSourceCreateImageAtIndex :: proc(source: Source_Ref, index: c.size_t, options: CF.DictionaryRef) -> CG.ImageRef ---
	CGImageSourceCreateThumbnailAtIndex :: proc(source: Source_Ref, index: c.size_t, options: CF.DictionaryRef) -> CG.ImageRef ---
	CGImageDestinationCreateWithDataConsumer :: proc(consumer: CG.DataConsumerRef, type: CF.StringRef, count: c.size_t, options: CF.DictionaryRef) -> Destination_Ref ---
	CGImageDestinationAddImage :: proc(destination: Destination_Ref, image: CG.ImageRef, properties: CF.DictionaryRef) ---
	CGImageDestinationFinalize :: proc(destination: Destination_Ref) -> c.bool ---
}

@(private)
Key :: enum u8 {
	Should_Cache,
	Should_Cache_Immediately,
	Should_Allow_Float,
	Thumbnail_Always,
	Thumbnail_Transform,
	Thumbnail_Max_Size,
	Pixel_Width,
	Pixel_Height,
	Orientation,
	Lossy_Quality,
}

@(private)
Keys :: [Key]rawptr

@(private)
keys_load :: proc() -> (keys: Keys, ok: bool) {
	if hook_fire(.Keys) {
		return
	}
	names := [Key]cstring {
		.Should_Cache             = "kCGImageSourceShouldCache",
		.Should_Cache_Immediately = "kCGImageSourceShouldCacheImmediately",
		.Should_Allow_Float       = "kCGImageSourceShouldAllowFloat",
		.Thumbnail_Always         = "kCGImageSourceCreateThumbnailFromImageAlways",
		.Thumbnail_Transform      = "kCGImageSourceCreateThumbnailWithTransform",
		.Thumbnail_Max_Size       = "kCGImageSourceThumbnailMaxPixelSize",
		.Pixel_Width              = "kCGImagePropertyPixelWidth",
		.Pixel_Height             = "kCGImagePropertyPixelHeight",
		.Orientation              = "kCGImagePropertyOrientation",
		.Lossy_Quality            = "kCGImageDestinationLossyCompressionQuality",
	}
	// RTLD_DEFAULT is (void *)-2.
	default_table := transmute(posix.Symbol_Table)(~uintptr(1))
	for name, key in names {
		symbol := (^rawptr)(posix.dlsym(default_table, name))
		if symbol == nil || symbol^ == nil {
			return
		}
		keys[key] = symbol^
	}
	return keys, true
}

// Records a +1 reference. Every one is released exactly once with `release`.
@(private)
acquired :: proc(object: rawptr) {
	if object != nil {
		hook_live(1)
	}
}

@(private)
release :: proc(object: rawptr) {
	if object != nil {
		CF.Release(CF.TypeRef(object))
		hook_live(-1)
	}
}

@(private)
make_dictionary :: proc(site: Site, keys: []rawptr, values: []rawptr) -> CF.DictionaryRef {
	if hook_fire(site) {
		return nil
	}
	d := CF.DictionaryCreate(nil, raw_data(keys), raw_data(values), CF.Index(len(keys)), &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	acquired(rawptr(d))
	return d
}

@(private)
make_number :: proc(site: Site, type: CF.NumberType, value: rawptr) -> CF.NumberRef {
	if hook_fire(site) {
		return nil
	}
	n := CF.NumberCreate(nil, type, value)
	acquired(rawptr(n))
	return n
}

// The one colour space of every decode and encode.
@(private)
srgb_space :: proc() -> CG.ColorSpaceRef {
	if hook_fire(.Color_Space) {
		return nil
	}
	space := CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	acquired(rawptr(space))
	return space
}

@(private)
boolean :: proc(value: bool) -> rawptr {
	return rawptr(CF.kBooleanTrue) if value else rawptr(CF.kBooleanFalse)
}

@(private)
cancelled :: proc(cancel: Cancel, stage: Stage) -> bool {
	hook_stage(stage)
	return cancel.poll != nil && cancel.poll(cancel.ctx)
}
