#+build darwin
package main

// Example: a square glides to where the user clicks, built from public API only. The frame
// clock paces the glide, and the reduce-motion setting turns it into a jump.
//
//   consumer                    opens a window. Click to move the square.
//   consumer --scenario NAME    frames, hidden, idle, move or setting, scripted by driver.odin

import "core:fmt"
import "core:os"
import gm "../../../metal"
import "../../../window"

SIZE :: 24.0
GLIDE_US :: i64(400_000)

Glide :: struct {
	from, to, at: [2]f64,
	start_us:     i64, // animation time of the first tick that saw the glide
	started:      bool,
	active:       bool,
}

App :: struct {
	w:      ^window.Window,
	glide:  Glide,
	script: Script, // driver.odin
}

begin :: proc(g: ^Glide, target: [2]f64) {
	g.from, g.to = g.at, target
	g.started, g.active = false, true
}

finish :: proc(g: ^Glide) {
	g.at, g.active = g.to, false
}

step :: proc(g: ^Glide, time_us: i64) {
	if !g.active {return}
	if !g.started {
		g.start_us, g.started = time_us, true
	}
	t := f64(time_us - g.start_us) / f64(GLIDE_US)
	if t >= 1 {
		finish(g)
		return
	}
	left := 1 - t
	k := 1 - left * left * left
	g.at = g.from + (g.to - g.from) * k
}

glide_to :: proc(a: ^App, target: [2]f64) {
	begin(&a.glide, target)
	if window.reduced_motion(a.w) || !window.frame_clock_start(a.w) {
		finish(&a.glide)
		window.request_display(a.w)
	}
}

on_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
	a := (^App)(user)
	a.w = w
	a.glide.at = {20, 20}
	a.glide.to = a.glide.at
	return script_start(a)
}

on_tick :: proc(w: ^window.Window, user: rawptr, t: window.Frame_Tick) -> bool {
	a := (^App)(user)
	step(&a.glide, t.time_us)
	window.request_display(w)
	// The script may keep the clock running without a glide.
	return script_tick(a, t) || a.glide.active
}

on_reduce_motion :: proc(w: ^window.Window, user: rawptr, reduced: bool) {
	a := (^App)(user)
	script_setting(a, reduced)
	if reduced && a.glide.active {
		finish(&a.glide)
		window.frame_clock_stop(w)
		window.request_display(w)
	}
}

on_pointer :: proc(w: ^window.Window, user: rawptr, p: window.Pointer) {
	if p.kind == .Down {
		glide_to((^App)(user), {p.x - SIZE / 2, p.y - SIZE / 2})
	}
}

on_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	a := (^App)(user)
	clip := gm.Rect{0, 0, f.metrics.width, f.metrics.height}
	square := [1]gm.Quad{{bounds = {a.glide.at.x, a.glide.at.y, SIZE, SIZE}, clip = clip, rgba = {0.2, 0.4, 0.85, 1}}}
	ok, err := gm.encode_quads(f.renderer, f.command_buffer, f.pass, f.metrics.width, f.metrics.height, square[:])
	if !ok {fmt.eprintln("draw:", err)}
	return ok
}

on_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	script_closed((^App)(user))
}

main :: proc() {
	scenario := ""
	if len(os.args) == 3 && os.args[1] == "--scenario" {scenario = os.args[2]}
	switch scenario {
	case "", "frames", "hidden", "idle", "move", "setting":
	case:
		fmt.eprintln("unknown scenario", scenario)
		os.exit(2)
	}
	a: App
	a.script.name = scenario
	hooks := window.Hooks{
		init = on_init, draw = on_draw, close = on_close, pointer = on_pointer,
		frame_tick = on_tick, reduce_motion = on_reduce_motion,
	}
	res := window.run({title = "Gekko motion: click to glide", width = 320, height = 200, nonactivating = scenario != ""}, hooks, &a)
	if scenario != "" {os.exit(script_finish(&a, res))}
	fmt.printfln("closed: %v", res.reason)
	os.exit(0 if window.result_ok(res) else 1)
}
