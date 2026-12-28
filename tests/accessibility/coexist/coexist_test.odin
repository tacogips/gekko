#+test
#+build darwin
package coexist

import "base:intrinsics"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import ax "../../../accessibility"
import ime "../../../ime"

foreign import appkit "system:AppKit.framework"
@(default_calling_convention = "c")
foreign appkit { NSApplicationLoad :: proc() -> bool --- }

@(private)
check_attachment_order :: proc(t: ^testing.T, cls: NS.Class, bridge_first: bool) {
	view := intrinsics.objc_send(^NS.Object, cast(^NS.Object)cls, "new")
	if !testing.expect(t, view != nil) {return}
	defer intrinsics.objc_send(nil, view, "release")
	session: ime.Session
	if !testing.expect_value(t, ime.session_init(&session, "a", 1, 1, {}, nil), ime.Error.None) {return}
	defer ime.session_destroy(&session)
	defer ime.detach(rawptr(view))
	bridge: ax.Bridge
	defer ax.detach(&bridge)
	if bridge_first {
		if !testing.expect(t, ax.test_attach_view(&bridge, rawptr(view))) {return}
		testing.expect(t, ime.bound_session(rawptr(view)) == nil)
	}
	installed := ime.attach(rawptr(view), &session)
	if !testing.expect(t, installed == .None, "bridge must preserve exact-class text protocol conformance") {return}
	testing.expect(t, ime.bound_session(rawptr(view)) == &session)
	if !bridge_first {
		if !testing.expect(t, ax.test_attach_view(&bridge, rawptr(view))) {return}
	}
	testing.expect(t, ime.bound_session(rawptr(view)) == &session)
	suffix := intrinsics.objc_send(NS.id, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("b"))
	marked := intrinsics.objc_send(NS.id, cast(^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("m"))
	none := NS._NSRange{NS.UInteger(ime.NOT_FOUND), 0}
	intrinsics.objc_send(nil, view, "setMarkedText:selectedRange:replacementRange:", marked, NS._NSRange{1, 0}, none)
	testing.expect(t, intrinsics.objc_send(bool, view, "hasMarkedText"))
	intrinsics.objc_send(nil, view, "insertText:replacementRange:", suffix, none)
	testing.expect_value(t, ime.session_read(&session).text, "ab")
	testing.expect(t, !intrinsics.objc_send(bool, view, "hasMarkedText"))
	testing.expect(t, ax.detach(&bridge))
	testing.expect(t, ime.bound_session(rawptr(view)) == &session)
}

@(test)
ime_coexists_with_bridge :: proc(t: ^testing.T) {
	if !testing.expect(t, NSApplicationLoad()) {return}
	pool := intrinsics.objc_send(^NS.Object, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	base := intrinsics.objc_find_class("NSView")
	cls, err := ime.install_new_class(base, "GekkoAXCoexistTest")
	if !testing.expect(t, err == .None && cls != nil) {return}
	check_attachment_order(t, cls, true)
	check_attachment_order(t, cls, false)
	view := intrinsics.objc_send(^NS.Object, cast(^NS.Object)base, "new")
	if !testing.expect(t, view != nil) {return}
	defer intrinsics.objc_send(nil, view, "release")
	bridge: ax.Bridge
	if !testing.expect(t, ax.test_attach_view(&bridge, rawptr(view))) {return}
	defer ax.detach(&bridge)
	protocol := ObjC.objc_getProtocol("NSTextInputClient")
	testing.expect(t, protocol != nil && !ObjC.class_conformsToProtocol(ObjC.object_getClass(cast(ObjC.id)view), protocol))
}
