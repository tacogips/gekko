#+build darwin
package main

// CoreVideo producer and validation diagnostics only. The caller submits
// through public Gekko handles and has no access to the importer's ledger.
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
	buf: rawptr,
	w, h, pitch, releases: int,
	data: []u8,
	path: pb.Path,
}

released :: proc "c" (user, base: rawptr) {
	(^Source)(user).releases += 1
}

BGRA :: u32(0x42475241)

surface :: proc(w, h: int) -> rawptr {
	// CoreVideo may copy both dictionaries. Retain both keys and values on each copy.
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

Chart :: enum { Ramp, Background, Mirror, Scissor, Blend, Opaque }

texel :: proc(chart: Chart, x, y, seed: int, alpha: pb.Alpha) -> [4]u8 {
	switch chart {
	case .Background: return {u8(7+x), u8(31+y), u8(7+(x+y)%13), 129}
	case .Mirror:
		reds := [3]u8{10, 80, 210}
		return {0, 0, reds[x], 255}
	// At (0,0), preserve background B/G so a one-pixel spill first differs in red.
	case .Scissor: return {7, 31, 200, 255}
	case .Blend:
		if alpha == .Straight {return {64, 128, 192, 128}}
		return {32, 64, 96, 128}
	case .Ramp, .Opaque:
	}
	a := 255
	if chart == .Ramp {
		levels := [5]int{255, 0, 85, 170, 128}
		a = levels[(x+3*y+seed)%5]
	}
	p := [4]u8{u8(13+31*x+5*y+seed), u8(7+48*y+3*x+seed), u8(237-23*x-13*y-seed), u8(a)}
	if alpha == .Premultiplied {
		for i in 0 ..< 3 {p[i] = u8((int(p[i])*a+127)/255)}
	}
	return p
}

// Keep the CPU oracle on a separate copy of the actual pitched source.
produce :: proc(s: ^Source, w, h, seed: int, chart: Chart, alpha: pb.Alpha, path: pb.Path) -> bool {
	s.w, s.h, s.path = w, h, path
	s.pitch = 4*w + 20
	if path == .Direct {
		s.buf = surface(w, h)
		if s.buf == nil || CVPixelBufferGetIOSurface(s.buf) == nil {return false}
		s.pitch = int(CVPixelBufferGetBytesPerRow(s.buf))
	}
	if s.pitch < w*4 {return false}
	s.data = make([]u8, s.pitch*h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			p := texel(chart, x, y, seed, alpha)
			copy(s.data[y*s.pitch+x*4:][:4], p[:])
		}
		for i in w*4 ..< s.pitch {s.data[y*s.pitch+i] = 0xed}
	}
	if path == .Direct {
		if CVPixelBufferLockBaseAddress(s.buf, 0) != 0 {return false}
		addr := ([^]u8)(CVPixelBufferGetBaseAddress(s.buf))
		if addr != nil {copy(addr[:len(s.data)], s.data)}
		return CVPixelBufferUnlockBaseAddress(s.buf, 0) == 0 && addr != nil
	}
	rc := CVPixelBufferCreateWithBytes(nil, uint(w), uint(h), BGRA, raw_data(s.data),
	                                  uint(s.pitch), rawptr(released), s, nil, &s.buf)
	return rc == 0 && s.buf != nil && CVPixelBufferGetIOSurface(s.buf) == nil
}

release :: proc(s: ^Source) -> bool {
	ok := true
	if s.buf != nil && s.path == .Direct {
		if CVPixelBufferLockBaseAddress(s.buf, 1) == 0 {
			addr := ([^]u8)(CVPixelBufferGetBaseAddress(s.buf))
			ok = addr != nil
			if ok {
				for v, i in s.data {
					if addr[i] != v {ok = false; break}
				}
			}
			ok = CVPixelBufferUnlockBaseAddress(s.buf, 1) == 0 && ok
		} else {ok = false}
	}
	if s.buf != nil {CFRelease(s.buf)}
	if s.path == .Copy {
		ok = s.releases == 1
		for y in 0 ..< s.h {
			for i in s.w*4 ..< s.pitch {
				if s.data[y*s.pitch+i] != 0xed {ok = false}
			}
		}
	}
	delete(s.data)
	return ok
}
