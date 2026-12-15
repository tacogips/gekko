#+build darwin
package main

// Compile probe: must compile. Uses only the public scene_paint API, so every fail_*.odin
// probe differs from it by exactly one non-public reference.

import paint ".."
import ui "../../ui"
import window "../../window"

on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
	return paint.draw(h.painter, f, h.scene) == .None
}

main :: proc() {
	p: paint.Painter
	if paint.init(&p, {max_quads = 4, max_labels = 2}) != .None {return}
	defer paint.destroy(&p)
	committed: ui.Window
	s := paint.Scene{scene = &committed, generation = 1, width = 1, height = 1, scale = 1}
	img, err := paint.capture(&p, s)
	defer paint.release(&img)
	_ = err
	h := paint.Host{painter = &p, draw = on_draw}
	hk := paint.hooks()
	_ = hk
	_ = h
	_ = paint.Format.BGRA8_Unorm
	_ = paint.Label{}
}
