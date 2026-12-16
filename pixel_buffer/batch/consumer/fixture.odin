package main

// CoreVideo producer fixtures and Objective-C validation class inspection.
// Isolated here so main.odin and oracle.odin contain zero Metal, CoreVideo,
// Objective-C, or foreign declarations.

import CF "core:sys/darwin/CoreFoundation"
import ObjC "core:sys/darwin/ObjectiveC"
import pb "../../"

foreign import cv "system:CoreVideo.framework"
foreign import cf "system:CoreFoundation.framework"

@(default_calling_convention = "c")
foreign cv {
	CVPixelBufferCreate :: proc(alloc: rawptr, w, h: uint, format: u32, props: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferCreateWithBytes :: proc(alloc: rawptr, w, h: uint, format: u32, base: rawptr, pitch: uint, release, refcon, props: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferLockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferUnlockBaseAddress :: proc(buffer: rawptr, flags: u64) -> i32 ---
	CVPixelBufferGetBaseAddress :: proc(buffer: rawptr) -> rawptr ---
	CVPixelBufferGetBytesPerRow :: proc(buffer: rawptr) -> uint ---
	CVPixelBufferGetIOSurface :: proc(buffer: rawptr) -> rawptr ---
	kCVPixelBufferIOSurfacePropertiesKey: rawptr
	kCVPixelBufferMetalCompatibilityKey: rawptr
}

@(default_calling_convention = "c")
foreign cf {
	CFRelease :: proc(obj: rawptr) ---
	CFDictionaryCreate :: proc(alloc: rawptr, keys, values: ^rawptr, count: int, kc, vc: rawptr) -> rawptr ---
	kCFBooleanTrue: rawptr
}

class_name :: proc(obj: rawptr) -> string {
	if obj == nil {return ""}
	return string(ObjC.class_getName(ObjC.object_getClass(ObjC.id(obj))))
}

Source :: struct {
	buf:      rawptr,
	w, h:     int,
	pitch:    int,
	releases: int,
	data:     []u8,
	path:     pb.Path,
}

source_released :: proc "c" (user, base: rawptr) {
	(^Source)(user).releases += 1
}

BGRA :: u32(0x42475241)

make_iosurface_cvbuf :: proc(w, h: int) -> rawptr {
	empty := CFDictionaryCreate(nil, nil, nil, 0, &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if empty == nil {return nil}
	defer CFRelease(empty)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	props := CFDictionaryCreate(nil, &keys[0], &values[0], 2, &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if props == nil {return nil}
	defer CFRelease(props)
	buf: rawptr
	if CVPixelBufferCreate(nil, uint(w), uint(h), BGRA, props, &buf) != 0 {return nil}
	return buf
}

Chart :: enum {
	Ramp,
	Opaque,
	Solid,
}

chart_texel :: proc(chart: Chart, x, y, seed: int, alpha: pb.Alpha, solid_bgra: [4]u8) -> [4]u8 {
	if chart == .Solid {
		return solid_bgra
	}
	a := 255
	if chart == .Ramp {
		levels := [5]int{255, 0, 85, 170, 128}
		a = levels[(x + 3 * y + seed) % 5]
	}
	p := [4]u8{
		u8((17 + 37 * x + 11 * y + 29 * seed) & 0xFF),
		u8((23 + 19 * x + 43 * y + 13 * seed) & 0xFF),
		u8((229 - 23 * x - 17 * y - 31 * seed) & 0xFF),
		u8(a),
	}
	if alpha == .Premultiplied {
		for i in 0 ..< 3 {
			p[i] = u8((int(p[i]) * a + 127) / 255)
		}
	}
	return p
}

produce_source :: proc(
	s: ^Source,
	w, h, seed: int,
	chart: Chart,
	alpha: pb.Alpha,
	path: pb.Path,
	solid_bgra: [4]u8 = {},
) -> bool {
	s^ = {}
	s.w, s.h, s.path = w, h, path
	s.pitch = 4 * w + 20 // odd padded row stride for Copy path
	if path == .Direct {
		s.buf = make_iosurface_cvbuf(w, h)
		if s.buf == nil || CVPixelBufferGetIOSurface(s.buf) == nil {return false}
		s.pitch = int(CVPixelBufferGetBytesPerRow(s.buf))
	}
	if s.pitch < w * 4 {return false}
	s.data = make([]u8, s.pitch * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			p := chart_texel(chart, x, y, seed, alpha, solid_bgra)
			copy(s.data[y * s.pitch + x * 4:][:4], p[:])
		}
		// Poison row padding to detect any out-of-row read.
		for i in w * 4 ..< s.pitch {
			s.data[y * s.pitch + i] = 0xed
		}
	}
	if path == .Direct {
		if CVPixelBufferLockBaseAddress(s.buf, 0) != 0 {return false}
		addr := ([^]u8)(CVPixelBufferGetBaseAddress(s.buf))
		if addr != nil {copy(addr[:len(s.data)], s.data)}
		return CVPixelBufferUnlockBaseAddress(s.buf, 0) == 0 && addr != nil
	}
	rc := CVPixelBufferCreateWithBytes(
		nil, uint(w), uint(h), BGRA, raw_data(s.data),
		uint(s.pitch), rawptr(source_released), s, nil, &s.buf,
	)
	return rc == 0 && s.buf != nil && CVPixelBufferGetIOSurface(s.buf) == nil
}

drop_producer_ref :: proc(s: ^Source) {
	if s.buf != nil {
		CFRelease(s.buf)
		s.buf = nil
	}
}

release_source :: proc(s: ^Source) -> bool {
	ok := true
	if s.buf != nil && s.path == .Direct {
		if CVPixelBufferLockBaseAddress(s.buf, 1) == 0 {
			addr := ([^]u8)(CVPixelBufferGetBaseAddress(s.buf))
			ok = addr != nil
			if ok {
				for v, i in s.data {
					if addr[i] != v {
						ok = false
						break
					}
				}
			}
			ok = CVPixelBufferUnlockBaseAddress(s.buf, 1) == 0 && ok
		} else {
			ok = false
		}
	}
	if s.buf != nil {
		CFRelease(s.buf)
		s.buf = nil
	}
	if s.path == .Copy {
		if s.releases != 1 {ok = false}
		for y in 0 ..< s.h {
			for i in s.w * 4 ..< s.pitch {
				if s.data[y * s.pitch + i] != 0xed {ok = false}
			}
		}
	}
	delete(s.data)
	s.data = nil
	return ok
}
