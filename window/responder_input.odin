#+build darwin
package window

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

// Text-client extensions replace the standard responder methods. Decode their
// borrowed arguments synchronously without dispatching a second window event.
// A button release can arrive with other buttons still held. Keep the native
// button number separate from the live mask, even for an unsupported button.
Responder_Input :: struct {
	kind: enum {Ignored, Pointer, Unsupported_Button, Invalid_Point, Magnify},
	pointer: Pointer,
	button: int,
	pressed: u64,
	began: bool,
	magnification: f64,
}

responder_input :: proc(w: ^Window, view: ^MTK.View, sel: NS.SEL, borrowed: rawptr) -> (r: Responder_Input) {
	if w == nil || view == nil || borrowed == nil || bound_window(view) != w {return}
	e := (^AK.Event)(borrowed)
	r = decode_responder(sel,e,synthetic_event(w) == borrowed)
	if r.kind != .Pointer {return}
	ok: bool
	r.pointer,ok = read_pointer(view,e,r.pointer.kind)
	r.kind = .Pointer if ok else .Invalid_Point
	return
}

@(private)
decode_responder :: proc(sel: NS.SEL, e: ^AK.Event, synthetic: bool) -> (r: Responder_Input) {
	k := Pointer_Kind.Move
	switch sel {
	case intrinsics.objc_find_selector("magnifyWithEvent:"):
		r.kind = .Magnify
		r.began = transmute(u64)e->phase() & 1 != 0
		r.magnification = intrinsics.objc_send(f64,(^NS.Object)(e),"magnification")
		return
	case intrinsics.objc_find_selector("mouseDown:"): k = .Down
	case intrinsics.objc_find_selector("mouseDragged:"): k = .Drag
	case intrinsics.objc_find_selector("mouseMoved:"): k = .Move
	case intrinsics.objc_find_selector("mouseUp:"): k = .Up
	case intrinsics.objc_find_selector("rightMouseDown:"): k,r.button = .Down,1
	case intrinsics.objc_find_selector("rightMouseDragged:"): k,r.button = .Drag,1
	case intrinsics.objc_find_selector("rightMouseUp:"): k,r.button = .Up,1
	case intrinsics.objc_find_selector("otherMouseDown:"),intrinsics.objc_find_selector("otherMouseDragged:"),intrinsics.objc_find_selector("otherMouseUp:"):
		r.button = intrinsics.objc_send(int,(^NS.Object)(e),"buttonNumber")
		k = .Drag
		if sel == intrinsics.objc_find_selector("otherMouseDown:") {k = .Down}
		if sel == intrinsics.objc_find_selector("otherMouseUp:") {k = .Up}
		if r.button < 2 || r.button >= 64 {r.kind = .Unsupported_Button}
	case: return
	}
	r.pressed = intrinsics.objc_send(u64,(^NS.Object)(intrinsics.objc_find_class("NSEvent")),"pressedMouseButtons")
	if r.kind == .Unsupported_Button {return}
	if synthetic && r.button == 0 {
		r.pressed = 1 if k == .Down || k == .Drag else 0
	}
	r.pointer.kind = k
	r.kind = .Pointer
	return
}
