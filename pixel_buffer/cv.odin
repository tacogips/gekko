#+build darwin
package gekko_pixel_buffer

// Private CoreVideo, IOSurface and CoreFoundation ABI. Nothing here is exported. All objects
// are plain pointers: the only typed contract with callers is the borrowed CVPixelBufferRef
// carried by `Buffer`. Odin dev-2026-12 ships no usable CoreVideo pixel buffer binding.

import NS "core:sys/darwin/Foundation"

foreign import cv_lib "system:CoreVideo.framework"
foreign import cf_lib "system:CoreFoundation.framework"
foreign import iosurface_lib "system:IOSurface.framework"

// LP64 ABI facts this file relies on.
#assert(size_of(uint) == 8)
#assert(size_of(rawptr) == 8)
#assert(size_of(NS.UInteger) == 8)

@(private)
CV_RETURN_ALLOCATION_FAILED :: i32(-6662)
@(private)
CV_LOCK_READ_ONLY :: u64(1)
// MTLPixelFormatBGRA8Unorm
@(private)
MTL_BGRA8_UNORM :: uint(80)
// MTLTextureUsageShaderRead
@(private)
MTL_USAGE_SHADER_READ :: i64(1)
// kCFNumberSInt64Type
@(private)
CF_NUMBER_SINT64 :: int(4)

@(default_calling_convention = "c", private)
foreign cv_lib {
	CVPixelBufferGetPixelFormatType :: proc(buffer: rawptr) -> u32 ---
	CVPixelBufferGetWidth :: proc(buffer: rawptr) -> uint ---
	CVPixelBufferGetHeight :: proc(buffer: rawptr) -> uint ---
	CVPixelBufferGetBytesPerRow :: proc(buffer: rawptr) -> uint ---
	CVPixelBufferGetDataSize :: proc(buffer: rawptr) -> uint ---
	CVPixelBufferIsPlanar :: proc(buffer: rawptr) -> u8 ---
	CVPixelBufferGetPlaneCount :: proc(buffer: rawptr) -> uint ---
	// C parameter order: left, right, top, bottom. Apple's header comment swaps right and top.
	CVPixelBufferGetExtendedPixels :: proc(buffer: rawptr, left, right, top, bottom: ^uint) ---
	CVPixelBufferGetIOSurface :: proc(buffer: rawptr) -> rawptr ---
	CVPixelBufferLockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferUnlockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferGetBaseAddress :: proc(buffer: rawptr) -> rawptr ---
	CVMetalTextureCacheCreate :: proc(allocator, cache_attributes, device, texture_attributes: rawptr, cache_out: ^rawptr) -> i32 ---
	CVMetalTextureCacheCreateTextureFromImage :: proc(allocator, cache, source, texture_attributes: rawptr, pixel_format: uint, width, height, plane: uint, texture_out: ^rawptr) -> i32 ---
	CVMetalTextureGetTexture :: proc(image: rawptr) -> rawptr ---
	CVMetalTextureCacheFlush :: proc(cache: rawptr, options: u64) ---
	kCVMetalTextureUsage: rawptr
}

@(default_calling_convention = "c", private)
foreign cf_lib {
	CFRetain :: proc(object: rawptr) -> rawptr ---
	CFRelease :: proc(object: rawptr) ---
	CFNumberCreate :: proc(allocator: rawptr, type: int, value: rawptr) -> rawptr ---
	CFDictionaryCreate :: proc(allocator: rawptr, keys, values: ^rawptr, count: int, key_callbacks, value_callbacks: rawptr) -> rawptr ---
	kCFTypeDictionaryKeyCallBacks: [6]uintptr
	kCFTypeDictionaryValueCallBacks: [5]uintptr
}

@(default_calling_convention = "c", private)
foreign iosurface_lib {
	IOSurfaceGetID :: proc(surface: rawptr) -> u32 ---
}

// Texture attributes dictionary {kCVMetalTextureUsage: ShaderRead}. Returns a +1 dictionary.
// Created once per pool, never per frame.
@(private)
make_texture_attributes :: proc() -> rawptr {
	usage := MTL_USAGE_SHADER_READ
	number := CFNumberCreate(nil, CF_NUMBER_SINT64, &usage)
	if number == nil {return nil}
	key := kCVMetalTextureUsage
	value := number
	dict := CFDictionaryCreate(nil, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
	// The dictionary retains the number.
	CFRelease(number)
	return dict
}

@(private)
Layout_Obs :: struct {
	fourcc:      u32,
	planar:      bool,
	planes:      u64,
	width:       u64,
	height:      u64,
	extended:    bool,
	pitch:       u64,
	data_size:   u64,
	has_surface: bool,
}

// Read-only observation of one borrowed buffer, fed to the pure layout decision.
@(private)
observe_layout :: proc(buffer: rawptr) -> (obs: Layout_Obs) {
	obs.fourcc = CVPixelBufferGetPixelFormatType(buffer)
	obs.planar = CVPixelBufferIsPlanar(buffer) != 0
	obs.planes = u64(CVPixelBufferGetPlaneCount(buffer))
	obs.width = u64(CVPixelBufferGetWidth(buffer))
	obs.height = u64(CVPixelBufferGetHeight(buffer))
	l, r, t, b: uint
	CVPixelBufferGetExtendedPixels(buffer, &l, &r, &t, &b)
	obs.extended = l != 0 || r != 0 || t != 0 || b != 0
	obs.pitch = u64(CVPixelBufferGetBytesPerRow(buffer))
	obs.data_size = u64(CVPixelBufferGetDataSize(buffer))
	obs.has_surface = CVPixelBufferGetIOSurface(buffer) != nil
	return
}
