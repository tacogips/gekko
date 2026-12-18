#+build darwin
package main

// CoreVideo producer and validation diagnostics only. The caller submits
// through public Gekko handles and has no access to the importer's ledger.
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import ObjC "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import pb "../../"
import gpu "../../../gpu"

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

produce :: proc(s: ^Source, w, h, seed: int, background: bool, alpha: pb.Alpha, path: pb.Path) -> bool {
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
			p := pattern(x, y, seed, alpha, background)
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

// Incompatible diagnostic targets for the public consumer. Native texture
// construction stays in this source fixture; the consumer only passes the
// resulting Gekko target handle to with_pass.
// kind 0 wrong format, 1 missing RenderTarget, 2 Memoryless, 3 multisample,
// 4 2D-array, 5 plain valid texture (used as a view parent),
// 6 buffer-backed texture (buffer() != nil).
bad_target :: proc(r: ^gpu.Renderer, kind: int) -> ^gpu.Target {
	format := MTL.PixelFormat.BGRA8Unorm
	usage := MTL.TextureUsage{.RenderTarget}
	storage := MTL.StorageMode.Shared
	switch kind {
	case 0: format = .RGBA8Unorm
	// Empty usage may include RenderTarget on the device.
	case 1: usage = {.ShaderRead}
	case 2: storage = .Memoryless
	}
	d := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(format, 8, 6, false)
	require(d != nil)
	switch kind {
	case 3:
		storage = .Private
		d->setTextureType(._2DMultisample)
		d->setSampleCount(4)
	case 4: d->setTextureType(._2DArray); d->setArrayLength(2)
	}
	d->setUsage(usage)
	d->setStorageMode(storage)
	if kind == 6 {
		buf := r.device->newBufferWithLength_options(NS.UInteger(8*6*4), {})
		require(buf != nil)
		tex := buf->newTextureWithDescriptor(d, 0, 32)
		buf->release()
		require(tex != nil && tex->buffer() != nil)
		return tex
	}
	tex := r.device->newTextureWithDescriptor(d)
	require(tex != nil)
	return tex
}

// A RenderTarget texture backed by the given IOSurface: the aliasing target
// for a Direct ticket acquired from a pixel buffer on the same surface.
alias_target :: proc(r: ^gpu.Renderer, surf: rawptr) -> ^gpu.Target {
	require(surf != nil)
	d := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 8, 6, false)
	require(d != nil)
	d->setUsage({.RenderTarget})
	d->setStorageMode(.Shared)
	tex := r.device->newTextureWithDescriptor_iosurface_plane(d, cast(CG.IOSurfaceRef)surf, 0)
	require(tex != nil && tex->iosurface() != nil)
	return tex
}

bad_target_view :: proc(r: ^gpu.Renderer) -> (view, parent: ^gpu.Target) {
	parent = bad_target(r, 5)
	view = parent->newTextureViewWithPixelFormat_(.BGRA8Unorm)
	require(view != nil && view->parentTexture() != nil)
	return view, parent
}

// Deliberately hostile painter state. The next painter binds only quad data.
disturb :: proc(enc: ^gpu.Encoder) {
	enc->setViewport({0, 0, 1, 1, 0, 1})
	enc->setScissorRect({0, 0, 1, 1})
}
