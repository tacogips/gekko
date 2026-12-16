#+test
#+build darwin
package gekko_pixel_buffer

// Test-only synthetic CoreVideo sources. Production code never constructs buffers.

import "base:runtime"
import MTL "vendor:darwin/Metal"

foreign import cv_test_lib "system:CoreVideo.framework"
foreign import cf_test_lib "system:CoreFoundation.framework"

@(default_calling_convention = "c", private)
foreign cv_test_lib {
	CVPixelBufferCreate :: proc(allocator: rawptr, width, height: uint, format: u32, attributes: rawptr, out: ^rawptr) -> i32 ---
	CVPixelBufferCreateWithBytes :: proc(allocator: rawptr, width, height: uint, format: u32, base: rawptr, pitch: uint, release: rawptr, refcon: rawptr, attributes: rawptr, out: ^rawptr) -> i32 ---
	kCVPixelBufferIOSurfacePropertiesKey: rawptr
	kCVPixelBufferMetalCompatibilityKey: rawptr
}

@(default_calling_convention = "c", private)
foreign cf_test_lib {
	kCFBooleanTrue: rawptr
}

@(private)
FOURCC_BGRA :: u32(0x42475241)
@(private)
FOURCC_420V :: u32(0x34323076)

// Deterministic asymmetric BGRA pixel. Blue, green and red always differ so a channel swap
// is visible. Alpha is explicit.
@(private)
pattern :: proc(x, y, w, h: int, alpha: u8) -> [4]u8 {
	return {u8(x * 37 + y * 11 + 3), u8(x * 13 + y * 53 + 7), u8(x * 91 + y * 29 + 11), alpha}
}

// Create an IOSurface-backed, Metal-compatible 32BGRA buffer filled with `pattern`.
@(private)
make_surface_buffer :: proc(w, h: int, alpha: u8 = 255) -> rawptr {
	empty := cf_dict_create(nil, nil, 0)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	attrs := cf_dict_create(&keys[0], &values[0], 2)
	buf: rawptr
	rc := CVPixelBufferCreate(nil, uint(w), uint(h), FOURCC_BGRA, attrs, &buf)
	CFRelease(attrs)
	CFRelease(empty)
	if rc != 0 || buf == nil {return nil}
	fill_buffer(buf, w, h, alpha)
	return buf
}

@(private)
fill_buffer :: proc(buf: rawptr, w, h: int, alpha: u8) {
	CVPixelBufferLockBaseAddress(buf, 0)
	base := ([^]u8)(CVPixelBufferGetBaseAddress(buf))
	pitch := int(CVPixelBufferGetBytesPerRow(buf))
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := pattern(x, y, w, h, alpha)
			copy(base[y * pitch + x * 4:][:4], px[:])
		}
		// Poison any row padding so an importer that reads it would show.
		for i in w * 4 ..< pitch {base[y * pitch + i] = 0xEE}
	}
	CVPixelBufferUnlockBaseAddress(buf, 0)
}

@(private)
Bytes_Backing :: struct {
	data:     []u8,
	released: ^int,
	// When set, the release callback calls back into this pool while the importer is still
	// inside its guarded call, twice, and records the statuses it saw.
	pool:     ^Pool,
	nested:   [2]Status,
	calls:    int,
}

@(private)
release_backing :: proc "c" (refcon: rawptr, base: rawptr) {
	b := (^Bytes_Backing)(refcon)
	if b.released != nil {b.released^ += 1}
	if b.pool != nil {
		context = runtime.default_context()
		b.nested[0] = poll(b.pool, {})
		b.nested[1] = destroy(b.pool)
		b.calls += 1
	}
}

// A planar-or-not IOSurface-backed buffer of an arbitrary pixel format.
@(private)
make_format_buffer :: proc(w, h: int, format: u32) -> rawptr {
	empty := cf_dict_create(nil, nil, 0)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	attrs := cf_dict_create(&keys[0], &values[0], 2)
	buf: rawptr
	rc := CVPixelBufferCreate(nil, uint(w), uint(h), format, attrs, &buf)
	CFRelease(attrs)
	CFRelease(empty)
	if rc == 0 {return buf}
	// A plain buffer without IOSurface or Metal attributes. The format gate runs first, so
	// this is enough to prove rejection of formats the OS will not back with a surface.
	buf = nil
	if CVPixelBufferCreate(nil, uint(w), uint(h), format, nil, &buf) == 0 && buf != nil {return buf}
	buf = nil
	// Some nonplanar formats cannot be IOSurface backed here; a bytes-backed buffer
	// still exercises the format gate, which runs before any surface decision.
	@(static) scratch: [4 * 64 * 64]u8
	if w > 64 || h > 64 {return nil}
	if CVPixelBufferCreateWithBytes(nil, uint(w), uint(h), format, &scratch[0], uint(w * 4), nil, nil, nil, &buf) != 0 {
		return nil
	}
	return buf
}

// A texture cache whose mappings also allow rendering. Used only to fabricate real render
// targets that share an IOSurface with a source buffer.
@(private)
make_usage_cache :: proc(device: rawptr) -> rawptr {
	usage := i64(5) // ShaderRead | RenderTarget
	number := CFNumberCreate(nil, CF_NUMBER_NSINTEGER, &usage)
	key := kCVMetalTextureUsage
	value := number
	attrs := cf_dict_create(&key, &value, 1)
	CFRelease(number)
	cache: rawptr
	rc := CVMetalTextureCacheCreate(nil, nil, device, attrs, &cache)
	CFRelease(attrs)
	if rc != 0 {return nil}
	return cache
}

// Maps `buf` through `cache`. Returns the +1 wrapper and the borrowed texture.
@(private)
map_target :: proc(cache: rawptr, buf: rawptr, w, h: int) -> (wrapper: rawptr, tex: ^MTL.Texture) {
	if CVMetalTextureCacheCreateTextureFromImage(nil, cache, buf, nil, MTL_BGRA8_UNORM, uint(w), uint(h), 0, &wrapper) != 0 {
		return nil, nil
	}
	return wrapper, (^MTL.Texture)(CVMetalTextureGetTexture(wrapper))
}

// A buffer over caller-owned bytes with no IOSurface. `pitch` may exceed the row.
@(private)
make_bytes_buffer :: proc(backing: ^Bytes_Backing, w, h, pitch: int, alpha: u8 = 255) -> rawptr {
	backing.data = make([]u8, pitch * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			px := pattern(x, y, w, h, alpha)
			copy(backing.data[y * pitch + x * 4:][:4], px[:])
		}
		for i in w * 4 ..< pitch {backing.data[y * pitch + i] = 0xEE}
	}
	buf: rawptr
	rc := CVPixelBufferCreateWithBytes(nil, uint(w), uint(h), FOURCC_BGRA, raw_data(backing.data), uint(pitch),
		rawptr(release_backing), backing, nil, &buf)
	if rc != 0 {return nil}
	return buf
}

@(private)
make_planar_buffer :: proc(w, h: int) -> rawptr {
	empty := cf_dict_create(nil, nil, 0)
	keys := [2]rawptr{kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey}
	values := [2]rawptr{empty, kCFBooleanTrue}
	attrs := cf_dict_create(&keys[0], &values[0], 2)
	buf: rawptr
	rc := CVPixelBufferCreate(nil, uint(w), uint(h), FOURCC_420V, attrs, &buf)
	CFRelease(attrs)
	CFRelease(empty)
	if rc != 0 {return nil}
	return buf
}
