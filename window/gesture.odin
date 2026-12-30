package window

Pinch_Phase :: enum u8 {None, Began, Changed, Ended, Cancelled}

// A pinch at a top-left logical point. Multiply zoom by 1+change after
// clamping or rejecting change <= -1. None means the device gave no phase.
Pinch :: struct {
	phase:     Pinch_Phase,
	x, y:      f64,
	change:    f64,
	modifiers: Modifiers,
	flags:     u64,
}

@(private)
pinch_phase :: proc(bits: u64) -> (Pinch_Phase, bool) {
	if bits & 16 != 0 {return .Cancelled, true}
	if bits & 8 != 0 {return .Ended, true}
	if bits & 1 != 0 {return .Began, true}
	if bits & 4 != 0 {return .Changed, true}
	return .None, bits & (2 | 32) == 0
}

@(private)
window_deliver_pinch :: proc(w: ^Window, event: Pinch) -> bool {
	if w == nil || w.hooks.pinch == nil ||
	   !finite(event.x) || !finite(event.y) || !finite(event.change) ||
	   !dispatch_begin(w) {
		return false
	}
	defer dispatch_end(w)
	if !replace_pinch_allowed(w, event.phase) do return false
	context = w.ctx
	w.hooks.pinch(w, w.user, event)
	return true
}
