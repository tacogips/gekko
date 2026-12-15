#+build darwin
package main

// External consumer of the public scene_paint API only. It imports no Metal, AppKit,
// gpu, gputest or core:sys/darwin package, defines no test hooks and names no native
// type. It compiles the documented borrowed-frame example (`show_example`, run only with
// --window because it opens a window) and exercises offscreen capture of a committed ui
// scene with Latin and Japanese labels at 1x and 2x. Exit code 0 only if every check
// passed and no allocation leaked. Prints one CONSUMER line.

import "core:fmt"
import "core:mem"
import "core:os"
import paint ".."
import ui "../../ui"
import window "../../window"

checks: int
failures: int

check :: proc(ok: bool, what: string) {
	checks += 1
	if !ok {
		failures += 1
		fmt.eprintln("CONSUMER check failed:", what)
	}
}

// ---- the documented minimal borrowed-frame example --------------------------------------

on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
	s := h.scene
	s.width, s.height, s.scale = f.metrics.width, f.metrics.height, f.metrics.scale
	return paint.draw(h.painter, f, s) == .None
}

show_example :: proc(committed: ^ui.Window) -> bool {
	p: paint.Painter
	if paint.init(&p, {max_quads = 512, max_labels = 16}) != .None {return false}
	defer paint.destroy(&p)
	labels := [?]paint.Label {
		{text = "東京", family = "", size_pt = 18, tint = {1, 1, 1, 1}, baseline = {12, 28}, clip = {10.25, 4, 120, 32}},
	}
	h := paint.Host {
		painter = &p,
		draw    = on_draw,
		scene   = {scene = committed, generation = 1, clear = {0, 0, 0, 1}, labels = labels[:]},
	}
	r := window.run({title = "Example", width = 320, height = 180}, paint.hooks(), &h)
	return window.result_ok(r)
}

// ---- offscreen exercise -------------------------------------------------------------------

LW :: 200.0
LH :: 100.0

CLIP_A :: ui.Rect{10, 10, 100, 50}
CLIP_B :: ui.Rect{110, 10, 80, 50}

build_scene :: proc(w: ^ui.Window) -> bool {
	ui.window_init(w)
	if ui.begin_frame(w, {0, 0, LW, LH}) != .None {return false}
	if ui.add_decoration(w, {0, 0, LW, LH}, .Ordinary, {0.1, 0.2, 0.6, 1}) != .None {return false}
	if ui.add_decoration(w, {20, 20, 60, 40}, .Ordinary, {0.9, 0.4, 0.1, 0.5}) != .None {return false}
	if _, err := ui.commit_frame(w); err != .None {return false}
	return true
}

// Outside every label clip, widened by one pixel, labels must not change a single byte.
outside_clips :: proc(x, y: int, s: f64) -> bool {
	for c in ([2]ui.Rect{CLIP_A, CLIP_B}) {
		x0, x1 := int(f64(c.left) * s) - 1, int(f64(c.left + c.width) * s) + 1
		y0, y1 := int(f64(c.top) * s) - 1, int(f64(c.top + c.height) * s) + 1
		if x >= x0 && x < x1 && y >= y0 && y < y1 {return false}
	}
	return true
}

differs :: proc(a, b: paint.Pixels, x, y: int) -> bool {
	i := y * a.stride + 4 * x
	for k in 0 ..< 4 {
		if a.data[i + k] != b.data[i + k] {return true}
	}
	return false
}

exercise_scale :: proc(p: ^paint.Painter, w: ^ui.Window, scale: f64, gen: ^u64) -> bool {
	labels := [?]paint.Label {
		{text = "Hello", size_pt = 24, tint = {1, 1, 1, 1}, baseline = {14, 44}, clip = CLIP_A},
		{text = "東京タワー", size_pt = 24, tint = {1, 1, 0, 1}, baseline = {114, 44}, clip = CLIP_B},
	}
	base := paint.Scene {
		scene  = w,
		width  = LW,
		height = LH,
		scale  = scale,
		clear  = {0, 0, 0, 1},
	}
	gen^ += 1
	on_scene := base
	on_scene.generation = gen^
	on_scene.labels = labels[:]
	on, e1 := paint.capture(p, on_scene)
	check(e1 == .None, "capture with labels")
	gen^ += 1
	off_scene := base
	off_scene.generation = gen^
	off, e2 := paint.capture(p, off_scene)
	check(e2 == .None, "capture without labels")
	defer paint.release(&on)
	defer paint.release(&off)
	if e1 != .None || e2 != .None {return false}

	pw, ph := int(LW * scale), int(LH * scale)
	check(on.format == .BGRA8_Unorm && off.format == .BGRA8_Unorm, "format")
	check(on.width == pw && on.height == ph, "dimensions")
	check(on.stride == 4 * pw && len(on.data) == on.stride * ph, "stride and length")
	check(off.width == pw && off.stride == on.stride, "paired layout")

	ink_a, ink_b, outside_diff := 0, 0, 0
	yellow := false
	for y in 0 ..< ph {
		for x in 0 ..< pw {
			if !differs(on, off, x, y) {continue}
			if outside_clips(x, y, scale) {outside_diff += 1}
			if f64(x) < 110 * scale {ink_a += 1} else {ink_b += 1}
			if f64(x) >= 110 * scale {
				i := y * on.stride + 4 * x
				if on.data[i + 2] > 150 && on.data[i + 1] > 150 {yellow = true}
			}
		}
	}
	check(ink_a > 0, "Latin label inked")
	check(ink_b > 0, "Japanese label inked")
	check(outside_diff == 0, "labels leave pixels outside the clips untouched")
	check(yellow, "yellow tint dominates the Japanese ink")
	// Known clear and fill samples of the label-free image (BGRA, opaque blue clear fill).
	i := (ph - 2) * off.stride + 4 * (pw - 2)
	check(off.data[i + 3] == 255 && off.data[i] > off.data[i + 2], "opaque blue background")
	return true
}

exercise :: proc() -> bool {
	checks, failures = 0, 0
	w: ui.Window
	if !build_scene(&w) {
		check(false, "build scene")
		return false
	}
	defer ui.window_close(&w)

	p: paint.Painter
	check(paint.init(&p, {max_quads = 16, max_labels = 4}) == .None, "init")
	gen := u64(0)
	check(exercise_scale(&p, &w, 1, &gen), "1x")
	check(exercise_scale(&p, &w, 2, &gen), "2x")

	// Pixels outlive the painter and are released exactly once.
	gen += 1
	img, err := paint.capture(&p, {scene = &w, generation = gen, width = LW, height = LH, scale = 1, clear = {0, 0, 0, 0}})
	check(err == .None, "transparent capture")
	paint.destroy(&p)
	check(p.state == nil, "destroy zeroes the painter")
	paint.destroy(&p)
	if err == .None {
		sum := 0
		for b in img.data {sum += int(b)}
		check(img.width == int(LW) && sum > 0, "pixels readable after destroy")
	}
	paint.release(&img)
	paint.release(&img)
	check(img.data == nil, "double release is harmless")

	// Public misuse is reported, not crashed.
	var_p: paint.Painter
	_, nerr := paint.capture(&var_p, {})
	check(nerr == .Not_Ready, "uninitialized painter")
	return failures == 0
}

main :: proc() {
	for arg in os.args[1:] {
		if arg == "--window" {
			w: ui.Window
			if !build_scene(&w) {os.exit(1)}
			ok := show_example(&w)
			ui.window_close(&w)
			os.exit(0 if ok else 1)
		}
		fmt.eprintln("CONSUMER: unknown argument", arg)
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	ok := exercise()
	code := 0 if ok else 1
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	if outstanding != 0 {
		code = 3
	}
	if code == 0 {
		fmt.printfln("CONSUMER ok checks=%d", checks)
	} else {
		fmt.printfln("CONSUMER FAILED checks=%d failures=%d outstanding=%d code=%d", checks, failures, outstanding, code)
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
