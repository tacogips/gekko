#+build darwin
package main

// Synthetic CoreVideo fixtures and Objective-C validation diagnostics for the optimization
// external acceptance consumer. Caller draw code in main.odin imports neither Metal nor CoreVideo.

import ObjC "core:sys/darwin/ObjectiveC"

foreign import cv_lib "system:CoreVideo.framework"
foreign import cf_lib "system:CoreFoundation.framework"

@(default_calling_convention = "c")
foreign cv_lib {
	CVPixelBufferCreate :: proc(allocator: rawptr, width, height: uint, format: u32, attributes: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferCreateWithBytes :: proc(allocator: rawptr, width, height: uint, format: u32, base: rawptr, pitch: uint, release: rawptr, refcon: rawptr, attributes: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferLockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferUnlockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferGetBaseAddress :: proc(buffer: rawptr) -> rawptr ---
	CVPixelBufferGetBytesPerRow :: proc(buffer: rawptr) -> uint ---
	kCVPixelBufferIOSurfacePropertiesKey: rawptr
	kCVPixelBufferMetalCompatibilityKey: rawptr
}

@(default_calling_convention = "c")
foreign cf_lib {
	CFRetain :: proc(object: rawptr) -> rawptr ---
	CFRelease :: proc(object: rawptr) ---
	CFDictionaryCreate :: proc(allocator: rawptr, keys, values: ^rawptr, count: int, key_callbacks, value_callbacks: rawptr) -> rawptr ---
	kCFBooleanTrue: rawptr
}

FOURCC_BGRA :: u32(0x42475241)

class_name :: proc(obj: rawptr) -> string {
	if obj == nil {return "<nil>"}
	return string(ObjC.class_getName(ObjC.object_getClass(ObjC.id(obj))))
}

release_cv :: proc(obj: rawptr) {
	if obj != nil {CFRelease(obj)}
}

// Asymmetric deterministic BGRA pixel; distinct seeds produce disjoint values at (0, 0) and across rows.
pattern :: proc(x, y, seed: int, alpha: u8) -> [4]u8 {
	return {
		u8(x * 37 + y * 11 + seed * 23 + 3),
		u8(x * 13 + y * 53 + seed * 41 + 7),
		u8(x * 91 + y * 29 + seed * 59 + 11),
		alpha,
	}
}

Value_Callbacks :: struct {
	version:  int,
	retain:   rawptr,
	release:  rawptr,
	describe: rawptr,
	equal:    rawptr,
}

value_retain :: proc "c" (allocator: rawptr, value: rawptr) -> rawptr {
	return CFRetain(value)
}

value_release :: proc "c" (allocator: rawptr, value: rawptr) {
	CFRelease(value)
}

dict_create :: proc(keys, values: ^rawptr, count: int) -> rawptr {
	callbacks := Value_Callbacks {
		retain  = rawptr(value_retain),
		release = rawptr(value_release),
	}
	return CFDictionaryCreate(nil, keys, values, count, nil, &callbacks)
}

make_surface :: proc(w, h, seed: int, alpha: u8) -> rawptr {
	empty := dict_create(nil, nil, 0)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	attrs := dict_create(&keys[0], &values[0], 2)
	buf: rawptr
	rc := CVPixelBufferCreate(nil, uint(w), uint(h), FOURCC_BGRA, attrs, &buf)
	CFRelease(attrs)
	CFRelease(empty)
	if rc != 0 || buf == nil {return nil}
	CVPixelBufferLockBaseAddress(buf, 0)
	base := ([^]u8)(CVPixelBufferGetBaseAddress(buf))
	pitch := int(CVPixelBufferGetBytesPerRow(buf))
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := pattern(x, y, seed, alpha)
			copy(base[y * pitch + x * 4:][:4], px[:])
		}
		for i in w * 4 ..< pitch {base[y * pitch + i] = 0xAA}
	}
	CVPixelBufferUnlockBaseAddress(buf, 0)
	return buf
}

Backing :: struct {
	data:     []u8,
	released: int,
}

release_backing :: proc "c" (refcon: rawptr, base: rawptr) {
	(^Backing)(refcon).released += 1
}

refill_bytes_exact :: proc(b: ^Backing, w, h, pitch, seed: int, alpha: u8) {
	row := w * 4
	for y in 0 ..< h {
		off := y * pitch
		for x in 0 ..< w {
			px := pattern(x, y, seed, alpha)
			copy(b.data[off + x * 4:][:4], px[:])
		}
		if y + 1 < h {
			for i in row ..< pitch {b.data[off + i] = 0xAA}
		}
	}
}

// Non-IOSurface CVPixelBuffer backed by an exact-span allocation: (h - 1) * pitch + 4 * w bytes,
// with zero trailing bytes past the final row and 0xAA poison in every non-final row's padding.
make_bytes_exact :: proc(b: ^Backing, w, h, pitch, seed: int, alpha: u8) -> rawptr {
	span := (h - 1) * pitch + w * 4
	b.data = make([]u8, span)
	b.released = 0
	refill_bytes_exact(b, w, h, pitch, seed, alpha)
	buf: rawptr
	rc := CVPixelBufferCreateWithBytes(
		nil, uint(w), uint(h), FOURCC_BGRA,
		raw_data(b.data), uint(pitch),
		rawptr(release_backing), b, nil, &buf,
	)
	if rc != 0 {return nil}
	return buf
}
