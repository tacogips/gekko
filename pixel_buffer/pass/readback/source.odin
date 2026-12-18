#+build darwin
package main

// A two-by-two opaque blue CPU image. No external file or decoder.
foreign import cv "system:CoreVideo.framework"
foreign import cf "system:CoreFoundation.framework"

@(default_calling_convention = "c")
foreign cv {
	CVPixelBufferCreate :: proc(allocator: rawptr, width, height: uint, format: u32, attributes: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferLockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferUnlockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferGetBaseAddress :: proc(buffer: rawptr) -> rawptr ---
	CVPixelBufferGetBytesPerRow :: proc(buffer: rawptr) -> uint ---
}

@(default_calling_convention = "c")
foreign cf {
	CFRelease :: proc(object: rawptr) ---
}

blue_source :: proc() -> rawptr {
	buf: rawptr
	require(CVPixelBufferCreate(nil, 2, 2, 0x42475241, nil, &buf) == 0)
	require(CVPixelBufferLockBaseAddress(buf, 0) == 0)
	base := ([^]u8)(CVPixelBufferGetBaseAddress(buf))
	stride := int(CVPixelBufferGetBytesPerRow(buf))
	require(base != nil && stride >= 8)
	for y in 0 ..< 2 {
		for x in 0 ..< 2 {
			i := y*stride + x*4
			base[i], base[i+1], base[i+2], base[i+3] = 255, 0, 0, 255
		}
	}
	require(CVPixelBufferUnlockBaseAddress(buf, 0) == 0)
	return buf
}
