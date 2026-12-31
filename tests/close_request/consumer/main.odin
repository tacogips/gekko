#+build darwin
package main

// Example: an editor that asks about unsaved text before its window closes or the
// application quits. Public window API only; no AppKit.
//
//   consumer                    opens a visible window. Type to edit. The close button,
//                               Command-W and Command-Q ask while text is unsaved:
//                               S saves, D discards, Escape keeps the window open.
//   consumer --scenario NAME    drives the same editor unattended (driver.odin)

import "core:fmt"
import "core:os"
import ime "../../../ime"
import gm "../../../metal"
import "../../../window"
import MTL "vendor:darwin/Metal"

KEY_ESCAPE :: 53
KEY_S :: 1
KEY_D :: 2

Choice :: enum {
	Save,
	Discard,
	Keep,
}

Editor :: struct {
	w:        ^window.Window,
	dirty:    bool,
	saves:    int,
	asks:     int,
	closes:   int,
	question: window.Close_Id, // zero while nothing is asked
	source:   window.Close_Source,
	script:   ^Script, // unattended runs only
}

save :: proc(e: ^Editor) {
	e.dirty = false
	e.saves += 1
}

// Nothing unsaved: allow. Otherwise show the question and answer later.
on_close_request :: proc(w: ^window.Window, user: rawptr, request: window.Close_Request) -> window.Close_Answer {
	e := (^Editor)(user)
	e.asks += 1
	if !e.dirty {
		return .Allow
	}
	e.question, e.source = request.id, request.source
	window.request_display(w)
	return .Defer
}

// Save before allowing: allowing a quit ends the process inside complete_close.
answer :: proc(e: ^Editor, choice: Choice) -> bool {
	id := e.question
	e.question = 0
	switch choice {
	case .Save:
		save(e)
	case .Discard:
		e.dirty = false
	case .Keep:
		window.request_display(e.w)
		return window.complete_close(id, false)
	}
	return window.complete_close(id, true)
}

on_key :: proc(w: ^window.Window, user: rawptr, k: window.Key) -> bool {
	e := (^Editor)(user)
	if k.kind != .Down {
		return false
	}
	if .Command in k.modifiers {
		key, _ := ime.command_key(k.event)
		switch key {
		case 'w':
			window.perform_close(w)
			return true
		case 'q':
			window.request_quit(w)
			return true
		}
		return false
	}
	if e.question != 0 {
		switch k.key_code {
		case KEY_S:
			answer(e, .Save)
		case KEY_D:
			answer(e, .Discard)
		case KEY_ESCAPE:
			answer(e, .Keep)
		}
		return true
	}
	e.dirty = true
	window.request_display(w)
	return true
}

on_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
	(^Editor)(user).w = w
	return true
}

// Gray: saved. Blue: unsaved. Amber: the question is open.
on_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	e := (^Editor)(user)
	color := MTL.ClearColor{0.2, 0.2, 0.2, 1}
	if e.question != 0 {
		color = {0.8, 0.5, 0.1, 1}
	} else if e.dirty {
		color = {0.1, 0.2, 0.6, 1}
	}
	att := f.pass->colorAttachments()->object(0)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(color)
	enc := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if enc == nil {
		return false
	}
	enc->endEncoding()
	return true
}

on_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	(^Editor)(user).closes += 1
}

hooks :: proc() -> window.Hooks {
	return {init = on_init, draw = on_draw, key = on_key, close = on_close, close_request = on_close_request}
}

main :: proc() {
	if len(os.args) == 3 && os.args[1] == "--scenario" {
		os.exit(run_scenario(os.args[2]))
	}
	e: Editor
	res := window.run({title = "Unsaved text: S save, D discard, Esc keep", width = 480, height = 240}, hooks(), &e)
	fmt.printfln("closed: %v, saves %d", res.reason, e.saves)
	os.exit(0 if window.result_ok(res) else 1)
}
