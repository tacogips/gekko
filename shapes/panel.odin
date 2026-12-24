#+build darwin
package gekko_shapes

import "core:math"
import gm "../metal"
import gpu "../gpu"

// A rounded panel with border and shadow for popups and cards. Lengths are logical points
// with a top-left origin and colors straight RGBA in 0..1. The caller supplies every value;
// there are no presets.

// The shadow is the panel moved by offset. blur is the half width of the falloff, at least
// half a pixel. It never shows through its own panel. A zero color draws none.
Drop_Shadow :: struct {
	offset: [2]f64,
	blur:   f64,
	color:  [4]f32,
}
// border 0 draws none. A nonzero border is a whole number of device pixels, at least one and
// at most half the short side, so a panel under two pixels thick has a sub-pixel border.
// The border is drawn over the fill. The radius is clamped to half the short side.
Panel :: struct {
	rect:         gpu.Rect,
	radius:       f64,
	border:       f64,
	fill:         [4]f32,
	border_color: [4]f32,
	shadow:       Drop_Shadow,
}
// Largest accepted magnitude of any scaled length or edge, in pixels.
@(private)
EDGE_LIMIT :: f64(1 << 20)

// Writes 0 to 3 records in paint order (shadow, fill, border) for upload and emit. Outer
// edges are snapped to device pixels. ok = false with n = 0: nil out, scale outside 0.25..16,
// pixels outside 1..16384, a negative extent, radius, border or blur, a non-finite value, any
// edge beyond 2^20 pixels, or an invalid color. ok with n = 0: nothing visible. Pure.
panel_records :: proc(p: Panel, clip: gpu.Rect, scale: f64, pixels: [2]int, out: ^[3]Inst) -> (n: int, ok: bool) {
	if out == nil || !(scale >= 0.25 && scale <= 16) || pixels.x <= 0 || pixels.y <= 0 || pixels.x > 16384 || pixels.y > 16384 {return}
	for v in ([13]f64{p.rect.x, p.rect.y, p.rect.x + p.rect.width, p.rect.y + p.rect.height, clip.x, clip.y, clip.x + clip.width, clip.y + clip.height, p.radius, p.border, p.shadow.blur, p.shadow.offset.x, p.shadow.offset.y}) {
		if !(abs(v * scale) <= EDGE_LIMIT) {return}
	}
	if p.rect.width < 0 || p.rect.height < 0 || clip.width < 0 || clip.height < 0 || p.radius < 0 || p.border < 0 || p.shadow.blur < 0 {return}
	if !gm.color_valid(p.fill) || !gm.color_valid(p.border_color) || !gm.color_valid(p.shadow.color) {return}
	snap :: proc(v, scale: f64) -> f32 {return f32(math.floor(v * scale + 0.5))}
	r := [4]f32{snap(p.rect.x, scale), snap(p.rect.y, scale), snap(p.rect.x + p.rect.width, scale), snap(p.rect.y + p.rect.height, scale)}
	l := [2]f64{f64(pixels.x) / scale, f64(pixels.y) / scale}
	c := [4]f32 {
		f32(gm.edge_to_pixel(clip.x, l.x, pixels.x)), f32(gm.edge_to_pixel(clip.y, l.y, pixels.y)),
		f32(gm.edge_to_pixel(clip.x + clip.width, l.x, pixels.x)), f32(gm.edge_to_pixel(clip.y + clip.height, l.y, pixels.y)),
	}
	half := min(r[2] - r[0], r[3] - r[1]) / 2
	if !(half > 0) {return 0, true}
	radius := min(f32(p.radius * scale), half)
	put :: proc(out: ^[3]Inst, n: ^int, kind: Shape, r, c, color, a: [4]f32, pad: f32) {
		box := [4]f32{max(r[0] - pad, c[0]), max(r[1] - pad, c[1]), min(r[2] + pad, c[2]), min(r[3] + pad, c[3])}
		if !(color.a > 0 && box[0] < box[2] && box[1] < box[3]) {return}
		out[n^] = {box = box, clip = c, color = color, a = a, b = r, meta = {u32(kind), 0, 0, 0}}
		n^ += 1
	}
	off := [2]f32{snap(p.shadow.offset.x, scale), snap(p.shadow.offset.y, scale)}
	blur := max(f32(p.shadow.blur * scale), 0.5)
	put(out, &n, .Shadow, r + {off.x, off.y, off.x, off.y}, c, p.shadow.color, {radius, blur, off.x, off.y}, math.ceil(blur) + 1)
	put(out, &n, .Fill, r, c, p.fill, {radius, 0, 0, 0}, 1)
	if p.border > 0 {
		stroke := min(max(snap(p.border, scale), 1), half)
		put(out, &n, .Border, r, c, p.border_color, {radius, stroke, 0, 0}, 1)
	}
	return n, true
}
