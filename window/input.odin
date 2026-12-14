package window

// Coordinate mapping and event conversion. Pure procedures are covered by
// Coordinates.lean (exact arithmetic) and by windowless tests (floating point).

// Local unflipped view coordinates (u, v) with bounds origin (a, b), width W and height
// H map to top-left logical points (u - a, H - (v - b)). Backing scale never enters.
// Rejects invalid extents and nonfinite operands or results.
to_top_left :: proc(u, v, a, b, W, H: f64) -> (x, y: f64, ok: bool) {
	if !finite(u) || !finite(v) || !finite(a) || !finite(b) {
		return 0, 0, false
	}
	if !finite(W) || !finite(H) || !(W > 0) || !(H > 0) {
		return 0, 0, false
	}
	x = u - a
	y = H - (v - b)
	if !finite(x) || !finite(y) {
		return 0, 0, false
	}
	return x, y, true
}

// Inverse: top-left point to local unflipped coordinates (a + x, b + (H - y)).
from_top_left :: proc(x, y, a, b, W, H: f64) -> (u, v: f64, ok: bool) {
	if !finite(x) || !finite(y) || !finite(a) || !finite(b) {
		return 0, 0, false
	}
	if !finite(W) || !finite(H) || !(W > 0) || !(H > 0) {
		return 0, 0, false
	}
	u = a + x
	v = b + (H - y)
	if !finite(u) || !finite(v) {
		return 0, 0, false
	}
	return u, v, true
}

// Half-open containment in top-left coordinates: 0 <= x < W and 0 <= y < H.
contains :: proc(x, y, W, H: f64) -> bool {
	return x >= 0 && x < W && y >= 0 && y < H
}

// NSEventModifierFlags bits: caps lock 16, shift 17, control 18, option 19, command 20,
// numeric pad 21, help 22, function 23.
modifiers_from_flags :: proc(flags: u64) -> (m: Modifiers) {
	if flags & (1 << 16) != 0 {m += {.Caps_Lock}}
	if flags & (1 << 17) != 0 {m += {.Shift}}
	if flags & (1 << 18) != 0 {m += {.Control}}
	if flags & (1 << 19) != 0 {m += {.Option}}
	if flags & (1 << 20) != 0 {m += {.Command}}
	if flags & (1 << 21) != 0 {m += {.Numeric_Pad}}
	if flags & (1 << 22) != 0 {m += {.Help}}
	if flags & (1 << 23) != 0 {m += {.Function}}
	return
}

// Narrowing after range checking (hosts that store f32).
narrow :: proc(v: f64) -> (f32, bool) {
	if !finite(v) || v > f64(max(f32)) || v < f64(min(f32)) {
		return 0, false
	}
	return f32(v), true
}

// Effective focus: window key and the view first responder. Deduplicates changes.
Focus_State :: struct {
	key:       bool,
	responder: bool,
	effective: bool,
}

// Returns whether the effective state changed, and the new value.
focus_update :: proc(f: ^Focus_State, key, responder: bool) -> (changed: bool, active: bool) {
	f.key = key
	f.responder = responder
	now := key && responder
	if now == f.effective {
		return false, now
	}
	f.effective = now
	return true, now
}
