#+build darwin
package gekko_atlas

// Pure checked decisions. atlas/Atlas.lean proves each one and atlas_test.odin compares these
// exact procedures with the Lean evaluation of the same manifest rows (ATLAS_ORACLE). The public
// operations call them directly, so no decision has a second copy.
//
// Domain. Texture and target extents are within 1 ..= MAX_DIM (16384) wherever a helper takes
// them; the public operations establish that before calling. Within that domain no product of
// caller values is formed before the guards that bound it (width before row, remaining before
// the quotient), so nothing here can wrap a 64-bit int.

#assert(size_of(int) == 8)
#assert(size_of(uintptr) == 8)

// API ceiling for one texture or target edge. It covers the frozen 8192 page edge.
MAX_DIM :: 16384

// Largest accepted byte pitch: MAX_DIM texels of 4 bytes.
MAX_PITCH :: 4 * MAX_DIM

// Records per vertex-bytes upload. 85 * 48 = 4080 < 4096 < 86 * 48.
@(private)
ATLAS_BATCH_CAP :: 85

Error :: enum {
	None,
	Bad_Input, // nil, malformed, out of range or aliasing input
	Not_Ready, // empty owner, absent resource or a renderer that is no longer ready
	Already_Live, // double init or create into a live owner
	Overflow, // an address, offset or shader difference would wrap
	Foreign, // a resource from another device than the retained one
	Unsupported, // a value above an API ceiling or a failed property verification
	Metal, // a native object could not be created
}

// region_ok: a w x h region at (x, y) lies inside a dw x dh surface. Subtraction form: each
// bound is checked against an already bounded difference, never a sum.
@(private)
region_ok :: proc(x, y, w, h, dw, dh: int) -> bool {
	return w > 0 && w <= dw && x >= 0 && x <= dw - w && h > 0 && h <= dh && y >= 0 && y <= dh - h
}

// upload_check decides one checked replacement and returns the exact number of source bytes
// read, (h - 1) * stride + 4 * w. Guards run in this order (mirrored by Atlas.lean uploadCode):
//   missing bytes or negative length, invalid region ...... Bad_Input
//   offset outside 0 ..= length, stride below row or not a multiple of four ... Bad_Input
//   stride above MAX_PITCH ................................ Unsupported
//   remaining below one row or failed quotient ............ Bad_Input
//   exclusive end address above the address space ......... Overflow
// `base` is the numeric address of the slice. It is never dereferenced here.
@(private)
upload_check :: proc(dw, dh, x, y, w, h, offset, stride, length: int, have: bool, base: uintptr) -> (span: int, err: Error) {
	if !have || length < 0 {
		return 0, .Bad_Input
	}
	if !region_ok(x, y, w, h, dw, dh) {
		return 0, .Bad_Input
	}
	if offset < 0 || offset > length {
		return 0, .Bad_Input
	}
	row := 4 * w
	if stride < row || stride % 4 != 0 {
		return 0, .Bad_Input
	}
	if stride > MAX_PITCH {
		return 0, .Unsupported
	}
	remaining := length - offset
	if remaining < row || h - 1 > (remaining - row) / stride {
		return 0, .Bad_Input
	}
	span = (h - 1) * stride + row
	// offset + span <= length, so the left side cannot wrap. Equality is accepted.
	if uintptr(offset) + uintptr(span) > max(uintptr) - base {
		return 0, .Overflow
	}
	return span, .None
}

// origin_ok: one axis of the signed shader arithmetic. The upper edge origin + size and the
// largest local coordinate (pixels - 1) - origin both fit in i32. Everything else follows from
// a positive size and nonnegative target coordinates.
@(private)
origin_ok :: proc(origin, size, pixels: int) -> bool {
	return origin + size <= int(max(i32)) && (pixels - 1) - origin <= int(max(i32))
}

// draw_geometry decides one prepared record against its source extent (sw x sh) and the target
// extent (tw x th). Order (mirrored by Atlas.lean drawCode): source region, scissor, then origin
// arithmetic; both axes at each stage. Neither the sprite nor the scissor has to contain the other.
@(private)
draw_geometry :: proc(sw, sh: int, d: Draw, tw, th: int) -> Error {
	if !region_ok(int(d.atlas.x), int(d.atlas.y), int(d.size.x), int(d.size.y), sw, sh) {
		return .Bad_Input
	}
	l, t, r, b := int(d.scissor[0]), int(d.scissor[1]), int(d.scissor[2]), int(d.scissor[3])
	if !(l >= 0 && l < r && r <= tw && t >= 0 && t < b && b <= th) {
		return .Bad_Input
	}
	if !origin_ok(int(d.origin.x), int(d.size.x), tw) || !origin_ok(int(d.origin.y), int(d.size.y), th) {
		return .Overflow
	}
	return .None
}

// batch_flush: the next record starts a new upload when a batch is open and either the page
// changes or the batch is full. Scissor changes never flush.
@(private)
batch_flush :: #force_inline proc(n: int, cur, next: u32) -> bool {
	return n > 0 && (next != cur || n == ATLAS_BATCH_CAP)
}

// Facts observed on a freshly allocated texture, as plain integers so the decision is pure.
@(private)
Facts :: struct {
	device_same:  bool,
	type_2d:      bool,
	format_ok:    bool,
	w, h:         uint,
	depth:        uint,
	levels:       uint,
	samples:      uint,
	array_length: uint,
	shader_read:  bool,
	unified:      bool,
	storage:      int, // 0 Shared, 1 Managed, 2 anything else
	fb_only:      bool,
}

// facts_ok: every verified property equals the request. Storage is Shared exactly on unified
// memory and Managed otherwise (mirrored by Atlas.lean verifyCode).
@(private)
facts_ok :: proc(f: Facts, want_w, want_h: int) -> bool {
	want_storage := 0 if f.unified else 1
	return f.device_same && f.type_2d && f.format_ok && f.w == uint(want_w) && f.h == uint(want_h) &&
		f.depth == 1 && f.levels == 1 && f.samples == 1 && f.array_length == 1 && f.shader_read &&
		f.storage == want_storage && !f.fb_only
}

// target_native_ok: raw unsigned attachment extents inside 1 ..= MAX_DIM and not memoryless,
// checked before any narrowing to int.
@(private)
target_native_ok :: proc(w, h: uint, memoryless: bool) -> bool {
	return w >= 1 && w <= MAX_DIM && h >= 1 && h <= MAX_DIM && !memoryless
}
