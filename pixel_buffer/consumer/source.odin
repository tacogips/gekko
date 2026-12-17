#+build darwin
package main

// Synthetic CoreVideo sources for the acceptance consumer. A real application obtains its
// CVPixelBufferRef from a camera, decoder or renderer; this file only fabricates deterministic
// test inputs. The importer under test never sees these declarations.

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
	CVPixelBufferGetIOSurface :: proc(buffer: rawptr) -> rawptr ---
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
FOURCC_420V :: u32(0x34323076)

// Deterministic asymmetric pixel in memory order B, G, R, A. The channels always differ.
pattern :: proc(x, y: int, seed: int, alpha: u8) -> [4]u8 {
	return {u8(x * 37 + y * 11 + seed * 5 + 3), u8(x * 13 + y * 53 + seed * 7 + 7), u8(x * 91 + y * 29 + seed * 3 + 11), alpha}
}

// CFDictionaryValueCallBacks layout: version, retain, release, copyDescription, equal.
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

// The dictionary must retain its values: CoreVideo keeps a copy of the creation attributes for the
// lifetime of the buffer, and a copy of a dictionary with NULL value callbacks would dangle once the
// caller releases the value. Keys are immortal CFString constants, so NULL key callbacks are fine.
dict_create :: proc(keys, values: ^rawptr, count: int) -> rawptr {
	callbacks := Value_Callbacks {
		retain  = rawptr(value_retain),
		release = rawptr(value_release),
	}
	return CFDictionaryCreate(nil, keys, values, count, nil, &callbacks)
}

create_with_attrs :: proc(w, h: int, format: u32) -> rawptr {
	empty := dict_create(nil, nil, 0)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	attrs := dict_create(&keys[0], &values[0], 2)
	buf: rawptr
	rc := CVPixelBufferCreate(nil, uint(w), uint(h), format, attrs, &buf)
	CFRelease(attrs)
	CFRelease(empty)
	if rc != 0 {return nil}
	return buf
}

// IOSurface-backed Metal-compatible 32BGRA buffer. The producer's single +1 is returned.
make_surface :: proc(w, h, seed: int, alpha: u8) -> rawptr {
	buf := create_with_attrs(w, h, FOURCC_BGRA)
	if buf == nil {return nil}
	CVPixelBufferLockBaseAddress(buf, 0)
	base := ([^]u8)(CVPixelBufferGetBaseAddress(buf))
	pitch := int(CVPixelBufferGetBytesPerRow(buf))
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := pattern(x, y, seed, alpha)
			copy(base[y * pitch + x * 4:][:4], px[:])
		}
		for i in w * 4 ..< pitch {base[y * pitch + i] = 0xEE}
	}
	CVPixelBufferUnlockBaseAddress(buf, 0)
	return buf
}

surface_pitch :: proc(buf: rawptr) -> int {
	return int(CVPixelBufferGetBytesPerRow(buf))
}

has_surface :: proc(buf: rawptr) -> bool {
	return CVPixelBufferGetIOSurface(buf) != nil
}

Backing :: struct {
	data:     []u8,
	released: int,
}

release_backing :: proc "c" (refcon: rawptr, base: rawptr) {
	(^Backing)(refcon).released += 1
}

// No IOSurface: caller-owned padded bytes. The release callback counts backing lifetime.
make_bytes :: proc(b: ^Backing, w, h, pitch, seed: int, alpha: u8) -> rawptr {
	b.data = make([]u8, pitch * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := pattern(x, y, seed, alpha)
			copy(b.data[y * pitch + x * 4:][:4], px[:])
		}
		for i in w * 4 ..< pitch {b.data[y * pitch + i] = 0xEE}
	}
	buf: rawptr
	rc := CVPixelBufferCreateWithBytes(nil, uint(w), uint(h), FOURCC_BGRA, raw_data(b.data), uint(pitch), rawptr(release_backing), b, nil, &buf)
	if rc != 0 {return nil}
	return buf
}

// Nonplanar 32RGBA: an IOSurface-backed buffer whose format is not BGRA.
make_other_format :: proc(w, h: int) -> rawptr {
	// Prefer an IOSurface-backed 32RGBA buffer; fall back to 32ARGB, then to plain-memory 32ARGB,
	// which CoreVideo always creates. Every candidate is nonplanar and not 32BGRA.
	for f in ([2]u32{0x52474241, 32}) {
		candidate := create_with_attrs(w, h, f)
		if candidate != nil {return candidate}
	}
	buf: rawptr
	if CVPixelBufferCreate(nil, uint(w), uint(h), 32, nil, &buf) != 0 {return nil}
	return buf
}

make_planar :: proc(w, h: int) -> rawptr {
	return create_with_attrs(w, h, FOURCC_420V)
}
