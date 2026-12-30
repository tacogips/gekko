#+build darwin
package gekko_ime

import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

// The view owner keeps user and the installed Gate alive through the last leave.
Gate :: struct {
	user:   rawptr,
	enter:  proc(user: rawptr),
	permit: proc(user: rawptr, kind: Message_Kind) -> bool,
	clip:   proc(user: rawptr, r: Rect) -> (Rect, bool),
	leave:  proc(user: rawptr),
}

GATE_IVAR: cstring : "gekko_ime_gate"

install_gated :: proc(cls: NS.Class) -> Install_Error {
	if err := install_routed(cls); err != .None do return err
	if !ObjC.class_addIvar(cls, GATE_IVAR, size_of(rawptr), 3, "^v") do return .Ivar_Failed
	return .None
}

@(private)
gate_slot :: proc(view: rawptr) -> ^^Gate {
	if view == nil do return nil
	cls := ObjC.object_getClass(ObjC.id(view))
	if cls == nil do return nil
	iv := ObjC.class_getInstanceVariable(cls, GATE_IVAR)
	if iv == nil do return nil
	off := ObjC.ivar_getOffset(iv)
	if off < 0 || uint(off) + size_of(rawptr) > uint(ObjC.class_getInstanceSize(cls)) do return nil
	// lifetime: the Objective-C view owns the ivar storage.
	return (^^Gate)(rawptr(uintptr(view) + uintptr(off)))
}

// lifetime: the view borrows g from its owner until the gate is cleared.
view_set_gate :: proc(view: rawptr, g: ^Gate) -> bool {
	slot := gate_slot(view)
	if slot == nil || bound_session(view) != nil do return false
	slot^ = g
	return true
}

// The document is borrowed from the bound client for immediate use.
view_document :: proc(view: rawptr) -> (View, bool) {
	s := bound_session(view)
	if s == nil || !s.inited do return {}, false
	return query_view(s)
}

@(private)
pin :: proc(s: ^Session) {
	if s.gate.enter != nil do s.gate.enter(s.gate.user)
	s.pins += 1
}

@(private)
gate_permitted :: proc(s: ^Session, kind: Message_Kind) -> bool {
	return s.gate.permit == nil || s.gate.permit(s.gate.user, kind)
}
