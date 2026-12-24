#+build darwin
package main

// External consumer of text_field: a Text_Client window shows one field, inserts
// text through the public API and paints the caret from the field's layout. The
// window is unattended: never shown, never active. No Darwin or vendor import.

import "core:fmt"
import "core:mem"
import "core:os"
import gpu "../../gpu"
import window "../../window"
import tf ".."

App :: struct {
	slot:          tf.Slot,
	field:         tf.Field,
	frames:        int,
	failed:        bool,
}

check :: proc(app: ^App, ok: bool, what: string) -> bool {
	if !ok {
		app.failed = true
		fmt.eprintln("CHECK FAILED:", what)
	}
	return ok
}

on_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gpu.Renderer) -> bool {
	app := (^App)(user)
	if !check(app, tf.slot_init(&app.slot, rawptr(native.view)) == .None, "slot_init") {
		return false
	}
	config := tf.Config{limit = 256, undo_bytes = 512, resolve = .Cancel}
	if !check(app, tf.init(&app.field, config, {}, "") == .None, "init") {
		return false
	}
	done, err := tf.slot_show(&app.slot, &app.field)
	return check(app, done && err == .None, "slot_show") && check(app, tf.insert(&app.field, "text field 日本 👨\u200d👩\u200d👧") == .None, "insert")
}

on_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	app := (^App)(user)
	spec := tf.Layout_Spec{box = {10, 20, 280, 18}, size = 13, line_height = 18}
	if !check(app, tf.layout(&app.field, spec) == .None, "layout") {
		return false
	}
	rect, ok := tf.caret_rect(&app.field)
	if !check(app, ok && rect.x > 10 && rect.y == 20 && rect.h == 18, "caret_rect") {
		return false
	}
	encoder := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if !check(app, encoder != nil, "encoder") {
		return false
	}
	box := gpu.Rect{rect.x, rect.y, rect.w, rect.h}
	quads := [1]gpu.Quad{{bounds = box, clip = box, rgba = {0, 0, 0, 1}}}
	stats: gpu.Encode_Stats
	gpu.emit_quads(f.renderer, encoder, {f64(f.metrics.width), f64(f.metrics.height)}, {f.metrics.pixel_w, f.metrics.pixel_h}, quads[:], &stats)
	encoder->endEncoding()
	return true
}

on_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	app := (^App)(user)
	if committed {
		app.frames += 1
	}
}

on_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	app := (^App)(user)
	done, err := tf.slot_show(&app.slot, nil)
	check(app, done && err == .None, "release the view")
	check(app, tf.slot_destroy(&app.slot) == .None, "slot_destroy")
	check(app, tf.destroy(&app.field) == .None, "destroy")
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	app: App
	hooks := window.Hooks{
		init = on_init,
		draw = on_draw,
		disposition = proc(user: rawptr, sequence: u32, committed: bool) {
			on_disposition(user, sequence, committed)
		},
		close = on_close,
	}
	config := window.Config{
		title = "text field consumer",
		width = 320,
		height = 240,
		unattended = true,
		key_mode = .Text_Client,
		installer = tf.install_class,
	}
	// One frame, then close from the service turn.
	hooks.unattended_service = proc(w: ^window.Window, user: rawptr) {
		if (^App)(user).frames > 0 {
			window.request_close(w)
		}
	}
	res := window.run(config, hooks, &app)
	check(&app, res.failure == .None, "run")
	free_all(context.temp_allocator)
	check(&app, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "leaks or bad frees")
	ok := !app.failed && app.frames == 1
	fmt.printfln("CONSUMER ok=%d frames=%d code=%d", int(ok), app.frames, int(res.failure))
	mem.tracking_allocator_destroy(&track)
	os.exit(0 if ok else 1)
}
