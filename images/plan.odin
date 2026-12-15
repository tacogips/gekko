#+build darwin
package gekko_images

// Pure validation and planning shared by validate_draws and emit_draws. Nothing here sends
// a message to an object except the texture property readers, and nothing allocates.

import "core:math"
import metal "../metal"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private)
finite :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// Range check on unsigned native dimensions before any cast to int.
@(private)
dims_ok :: proc(w, h: NS.UInteger) -> bool {
	return w >= 1 && w <= MAX_DIM && h >= 1 && h <= MAX_DIM
}

// Opaque identity guard for the painter. The pipelines and their devices are passed as raw
// identities so tests can force every combination without native objects.
@(private)
identity_guard :: proc(straight, premultiplied, straight_device, premultiplied_device: rawptr) -> Error {
	if straight == nil || premultiplied == nil || straight == premultiplied {
		return .Not_Ready
	}
	if straight_device == nil || premultiplied_device == nil {
		return .Not_Ready
	}
	if straight_device != premultiplied_device {
		return .Device_Mismatch
	}
	return .None
}

// Ordered encoder and target guard. `reference` is the straight pipeline's device.
@(private)
device_guard :: proc(check_encoder: bool, encoder, target, reference, encoder_device, target_device: rawptr) -> Error {
	if (check_encoder && encoder == nil) || target == nil {
		return .Bad_Input
	}
	if check_encoder && encoder_device != reference {
		return .Device_Mismatch
	}
	if target_device != reference {
		return .Device_Mismatch
	}
	return .None
}

// Requirements shared by both roles: 2D, single sample, not memoryless.
@(private)
texture_common :: proc(t: ^MTL.Texture) -> bool {
	return t->textureType() == ._2D && t->sampleCount() == 1 && t->storageMode() != .Memoryless
}

@(private)
target_compatible :: proc(t: ^MTL.Texture) -> (size: [2]int, ok: bool) {
	w := t->width()
	h := t->height()
	if !dims_ok(w, h) {
		return {}, false
	}
	if !texture_common(t) || t->pixelFormat() != metal.PIXEL_FORMAT || .RenderTarget not_in t->usage() {
		return {}, false
	}
	return {int(w), int(h)}, true
}

@(private)
source_compatible :: proc(t: ^MTL.Texture) -> bool {
	if !dims_ok(t->width(), t->height()) {
		return false
	}
	if !texture_common(t) || t->pixelFormat() != .RGBA8Unorm || .ShaderRead not_in t->usage() {
		return false
	}
	return !bool(t->isFramebufferOnly())
}

// Logical extent and per-axis scales from the actual attachment size.
@(private)
target_scale :: proc(logical: [2]f64, pixels: [2]int) -> (scale: [2]f64, ok: bool) {
	if !finite(logical.x) || !finite(logical.y) || !(logical.x > 0) || !(logical.y > 0) {
		return {}, false
	}
	sx := f64(pixels.x) / logical.x
	sy := f64(pixels.y) / logical.y
	if !finite(sx) || !finite(sy) || !(sx > 0) || !(sy > 0) {
		return {}, false
	}
	return {sx, sy}, true
}

// Valid clip: finite components and far edges with nonnegative extents. A zero extent is
// valid (an invisible miss), a negative one is not.
@(private)
clip_valid :: proc(c: metal.Rect) -> bool {
	if !finite(c.x) || !finite(c.y) || !finite(c.width) || !finite(c.height) {
		return false
	}
	if !finite(c.x + c.width) || !finite(c.y + c.height) {
		return false
	}
	return c.width >= 0 && c.height >= 0
}

// The flat sampling box of the whole unclipped image in target pixels, computed in f64 and
// narrowed to f32. Rejects non-finite products, products outside the f32 range, and extents
// that narrow to zero or subnormal (they divide the UV computation).
@(private)
sampling_box :: proc(b: metal.Rect, scale: [2]f64) -> (box: [4]f32, ok: bool) {
	v := [4]f64{b.x * scale.x, b.y * scale.y, b.width * scale.x, b.height * scale.y}
	limit := f64(math.F32_MAX)
	for x in v {
		if !finite(x) || x > limit || x < -limit {
			return {}, false
		}
	}
	box = {f32(v[0]), f32(v[1]), f32(v[2]), f32(v[3])}
	smallest := f32(math.F32_MIN)
	if !(box[2] >= smallest) || !(box[3] >= smallest) {
		return {}, false
	}
	return box, true
}

@(private)
Plan :: struct {
	hit:    bool,
	box:    metal.Pixel_Box, // integer coverage box, meaningful only on a hit
	sample: [4]f32, // flat sampling box, valid on every success
}

// Alpha tag, bounds, clip and sampling conversion in that order (each failure is
// Bad_Input), then visibility. A zero clip extent and every disjoint or pixel-empty
// intersection are successful misses. Delegates coverage to metal.quad_pixel_box.
@(private)
plan_draw :: proc(d: ^Draw, logical, scale: [2]f64, pixels: [2]int) -> (plan: Plan, err: Error) {
	if u8(d.alpha) > u8(Alpha.Premultiplied) {
		return {}, .Bad_Input
	}
	if !metal.rect_valid(d.bounds) {
		return {}, .Bad_Input
	}
	if !clip_valid(d.clip) {
		return {}, .Bad_Input
	}
	sample, sample_ok := sampling_box(d.bounds, scale)
	if !sample_ok {
		return {}, .Bad_Input
	}
	plan.sample = sample
	if d.clip.width == 0 || d.clip.height == 0 {
		return plan, .None
	}
	// The dummy color is opaque so only geometry decides visibility.
	q := metal.Quad {
		bounds = d.bounds,
		clip   = d.clip,
		rgba   = {0, 0, 0, 1},
	}
	box, hit := metal.quad_pixel_box(q, logical.x, logical.y, pixels.x, pixels.y)
	if hit {
		plan.hit = true
		plan.box = box
	}
	return plan, .None
}
