// Anchored popup placement. Points, top-left origin, y down.
package gekko_popup

import "core:math"

Rect :: struct {x, y, w, h: f64} // top-left origin, y down
Side :: enum u8 {Below, Above, Right, Left}
Align :: enum u8 {Start, Center, End} // along the anchor edge
Flip :: enum u8 {
	To_Fit, // use the opposite side only if it fits, else clamp on the preferred side
	Always, // use the opposite side whenever the preferred one does not fit, then clamp
	Never,
}
Fit :: enum u8 {Preferred, Flipped, Clamped}

Placement :: struct {
	side:     Side,
	align:    Align,
	flip:     Flip,
	gap:      f64, // points between anchor and popup
	inset:    f64, // points kept free on every side of the safe area
	min_room: [2]f64, // refuse when the inset safe area is smaller
	scale:    f64, // 0: exact points. Otherwise device pixels per point, 0.25 ..= 16
}
Placed :: struct {rect: Rect, side: Side, fit: Fit}

@(private)
LIMIT :: f64(1 << 30)
// Absorbs products such as 20.000000000000004.
@(private)
EPS :: 1e-6

// Accepting form: NaN fails.
@(private)
in_limit :: proc "contextless" (v: f64) -> bool {return v >= -LIMIT && v <= LIMIT}
@(private)
dn :: proc "contextless" (v, scale: f64) -> f64 {return v if scale == 0 else math.floor(v * scale + EPS)}
@(private)
up :: proc "contextless" (v, scale: f64) -> f64 {return v if scale == 0 else math.ceil(v * scale - EPS)}
@(private)
into :: proc "contextless" (at, lo, hi, size: f64) -> f64 {return max(lo, min(at, hi - size))}
@(private)
fits :: proc "contextless" (at, lo, hi, size: f64) -> bool {return lo <= at && at + size <= hi}

@(private)
main_axis :: proc "contextless" (a0, a1, lo, hi, size, gap: f64, after: bool, flip: Flip) -> (at: f64, used_after: bool, fit: Fit) {
	before, behind := a0 - gap - size, a1 + gap
	want, other := (behind if after else before), (before if after else behind)
	if fits(want, lo, hi, size) {return want, after, .Preferred}
	if flip != .Never && fits(other, lo, hi, size) {return other, !after, .Flipped}
	if flip == .Always {return into(other, lo, hi, size), !after, .Clamped}
	return into(want, lo, hi, size), after, .Clamped
}

@(private)
cross_axis :: proc "contextless" (a0, a1, lo, hi, size: f64, align: Align, snap: bool) -> f64 {
	at := a0
	switch align {
	case .Start:
	case .Center:
		at = (a0 + a1 - size) / 2
		if snap {at = math.floor(at)}
	case .End:
		at = a1 - size
	}
	return into(at, lo, hi, size)
}

// place returns ok = false, with a zero result, for nonfinite or out-of-range
// input, a nonpositive want, or a safe area smaller than min_room.
place :: proc "contextless" (anchor: Rect, want: [2]f64, safe: Rect, p: Placement) -> (out: Placed, ok: bool) {
	s := p.scale
	if !(s == 0 || (s >= 0.25 && s <= 16)) {return}
	k := 1 if s == 0 else s
	inputs := [14]f64 {
		anchor.x, anchor.y, anchor.w, anchor.h, want.x, want.y, safe.x, safe.y, safe.w, safe.h,
		p.gap, p.inset, p.min_room.x, p.min_room.y,
	}
	for v in inputs {
		if !in_limit(v * k) {return}
	}
	if !(anchor.w >= 0 && anchor.h >= 0 && want.x > 0 && want.y > 0 && safe.w >= 0 && safe.h >= 0) {return}
	if !(p.gap >= 0 && p.inset >= 0 && p.min_room.x >= 0 && p.min_room.y >= 0) {return}
	lo := [2]f64{up(safe.x + p.inset, s), up(safe.y + p.inset, s)}
	hi := [2]f64{dn(safe.x + safe.w - p.inset, s), dn(safe.y + safe.h - p.inset, s)}
	room := [2]f64{hi.x - lo.x, hi.y - lo.y}
	if !(room.x > 0 && room.y > 0 && room.x >= p.min_room.x * k && room.y >= p.min_room.y * k) {return}
	size := [2]f64{min(up(want.x, s), room.x), min(up(want.y, s), room.y)}
	a0 := [2]f64{dn(anchor.x, s), dn(anchor.y, s)}
	a1 := [2]f64{up(anchor.x + anchor.w, s), up(anchor.y + anchor.h, s)}
	gap := up(p.gap, s)
	m := 1 if p.side == .Below || p.side == .Above else 0 // main axis
	c := 1 - m
	after := p.side == .Below || p.side == .Right
	at: [2]f64
	used: bool
	at[m], used, out.fit = main_axis(a0[m], a1[m], lo[m], hi[m], size[m], gap, after, p.flip)
	at[c] = cross_axis(a0[c], a1[c], lo[c], hi[c], size[c], p.align, s != 0)
	if m == 1 {
		out.side = .Below if used else .Above
	} else {
		out.side = .Right if used else .Left
	}
	out.rect = {at.x / k, at.y / k, size.x / k, size.y / k}
	return out, true
}

// contains is half-open and false for NaN.
contains :: proc "contextless" (r: Rect, x, y: f64) -> bool {
	return x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h
}
