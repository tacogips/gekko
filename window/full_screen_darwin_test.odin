#+build darwin
#+test
#+private
package window

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"

FS_TEST_IVAR :: "_gekkoFullScreenProbe"

Full_Screen_Native_Probe :: struct {
	style, behavior: NS.UInteger,
	visible, minimized: bool,
	toggles, behavior_writes: int,
	nil_sender: bool,
}

full_screen_native_probe :: proc "contextless" (self: ^NS.Object) -> ^Full_Screen_Native_Probe {
	// lifetime: the test owns the probe until it clears the fixture's slot.
	slot := (^^Full_Screen_Native_Probe)(rawptr(slot_for(self, FS_TEST_IVAR)))
	if slot == nil do return nil
	return slot^
}

full_screen_test_object :: proc(name: cstring, probe: ^Full_Screen_Native_Probe) -> ^NS.Object {
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), name, 0)
	if cls == nil do return nil
	ok := class_addIvar(cls, FS_TEST_IVAR, size_of(rawptr), 3, "^v")
	add :: proc(c: NS.Class, name, encoding: cstring, imp: rawptr) -> bool {
		return bool(ObjC.class_addMethod(c, ObjC.sel_registerName(name), auto_cast imp, encoding))
	}
	ok = add(cls, "styleMask", "Q@:", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL) -> NS.UInteger {
		context = runtime.default_context()
		if p := full_screen_native_probe(self); p != nil do return p.style
		return 0
	}) && ok
	ok = add(cls, "collectionBehavior", "Q@:", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL) -> NS.UInteger {
		context = runtime.default_context()
		if p := full_screen_native_probe(self); p != nil do return p.behavior
		return 0
	}) && ok
	ok = add(cls, "setCollectionBehavior:", "v@:Q", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL, value: NS.UInteger) {
		context = runtime.default_context()
		if p := full_screen_native_probe(self); p != nil {
			p.behavior = value
			p.behavior_writes += 1
		}
	}) && ok
	ok = add(cls, "isVisible", "B@:", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL) -> bool {
		context = runtime.default_context()
		p := full_screen_native_probe(self)
		return p != nil && p.visible
	}) && ok
	ok = add(cls, "isMiniaturized", "B@:", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL) -> bool {
		context = runtime.default_context()
		p := full_screen_native_probe(self)
		return p != nil && p.minimized
	}) && ok
	ok = add(cls, "toggleFullScreen:", "v@:@", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL, sender: ^NS.Object) {
		context = runtime.default_context()
		if p := full_screen_native_probe(self); p != nil {
			p.toggles += 1
			p.nil_sender = sender == nil
		}
	}) && ok
	ok = add(cls, "object", "@@:", auto_cast proc "c" (self: ^NS.Object, sel: NS.SEL) -> ^NS.Object {
		return nil
	}) && ok
	if !ok {
		ObjC.objc_disposeClassPair(cls)
		return nil
	}
	ObjC.objc_registerClassPair(cls)
	obj := intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "alloc")
	if obj == nil do return nil
	obj = obj->init()
	if obj == nil do return nil
	// lifetime: the test clears the slot and releases obj before its probe goes out of scope.
	slot := (^^Full_Screen_Native_Probe)(rawptr(slot_for(obj, FS_TEST_IVAR)))
	if slot == nil {
		obj->release()
		return nil
	}
	slot^ = probe
	return obj
}

full_screen_test_release :: proc(obj: ^NS.Object) {
	// lifetime: the test owns obj and its probe through this release.
	if slot := slot_for(obj, FS_TEST_IVAR); slot != nil do slot^ = nil
	obj->release()
}

@(test)
full_screen_delegate_calls :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	p: Full_Screen_Probe
	if !testing.expect(t, full_screen_start(&w, &f, &p, full_screen_test_hooks())) do return
	defer side_test_end(&w)
	cls := window_delegate_class()
	if !testing.expect(t, cls != nil) do return
	del := intrinsics.objc_send(^NS.Object, (^NS.Object)(cls), "alloc")
	if !testing.expect(t, del != nil) do return
	del = del->init()
	if !testing.expect(t, del != nil) do return
	defer del->release()
	probe: Full_Screen_Native_Probe
	mine := full_screen_test_object("GekkoFullScreenDelegateFixture", &probe)
	if !testing.expect(t, mine != nil) do return
	defer full_screen_test_release(mine)
	foreign_probe: Full_Screen_Native_Probe
	other := full_screen_test_object("GekkoFullScreenForeignFixture", &foreign_probe)
	if !testing.expect(t, other != nil) do return
	defer full_screen_test_release(other)
	name := NS.MakeConstantString("GekkoFullScreenTest")
	note_class := (^NS.Notification)(intrinsics.objc_find_class("NSNotification"))
	mine_note := intrinsics.objc_send(^NS.Notification, note_class, "notificationWithName:object:", name, mine)
	foreign_note := intrinsics.objc_send(^NS.Notification, note_class, "notificationWithName:object:", name, other)
	if !testing.expect(t, mine_note != nil && foreign_note != nil) do return
	w.native_state.window = (^AK.Window)(rawptr(mine))
	w.native_state.window_delegate = del
	// lifetime: test owns w, and clears the delegate slot before releasing the delegate.
	slot := slot_for(del, DELEGATE_IVAR)
	if !testing.expect(t, slot != nil) do return
	slot^ = &w
	defer {
		slot^ = nil
		w.native_state.window = nil
		w.native_state.window_delegate = nil
		w.native_state.bound = false
	}

	intrinsics.objc_send(nil, del, "windowWillEnterFullScreen:", mine_note) // unbound
	w.native_state.bound = true
	intrinsics.objc_send(nil, del, "windowWillEnterFullScreen:", (^NS.Notification)(nil))
	intrinsics.objc_send(nil, del, "windowWillEnterFullScreen:", foreign_note)
	testing.expect(t, full_screen(&w) == .No && p.n == 0)

	intrinsics.objc_send(nil, del, "windowWillEnterFullScreen:", mine_note)
	testing.expect_value(t, full_screen(&w), Full_Screen.Entering)
	intrinsics.objc_send(nil, del, "windowDidFailToEnterFullScreen:", other)
	intrinsics.objc_send(nil, del, "windowDidFailToEnterFullScreen:", (^NS.Object)(nil))
	testing.expect_value(t, full_screen(&w), Full_Screen.Entering)
	intrinsics.objc_send(nil, del, "windowDidFailToEnterFullScreen:", mine)
	testing.expect(t, p.heard[1] == Full_Screen_Change{.No, true}, "failure selector takes the window")
	intrinsics.objc_send(nil, del, "windowDidEnterFullScreen:", mine_note)
	testing.expect_value(t, full_screen(&w), Full_Screen.Yes)
	intrinsics.objc_send(nil, del, "windowWillExitFullScreen:", mine_note)
	testing.expect_value(t, full_screen(&w), Full_Screen.Leaving)
	intrinsics.objc_send(nil, del, "windowDidFailToExitFullScreen:", mine)
	testing.expect(t, p.heard[4] == Full_Screen_Change{.Yes, true}, "exit failure selector takes the window")
	intrinsics.objc_send(nil, del, "windowDidExitFullScreen:", mine_note)
	testing.expect_value(t, full_screen(&w), Full_Screen.No)
	slot^ = nil
	intrinsics.objc_send(nil, del, "windowDidEnterFullScreen:", mine_note)
	testing.expect(t, full_screen(&w) == .No && p.n == 6)
}

@(test)
full_screen_native_facts :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	probe: Full_Screen_Native_Probe
	obj := full_screen_test_object("GekkoFullScreenFactsFixture", &probe)
	if !testing.expect(t, obj != nil) do return
	defer full_screen_test_release(obj)
	w := Window{native_state = {window = (^AK.Window)(rawptr(obj))}}
	for mask in 0..<32 {
		probe.visible, probe.minimized = mask & 8 != 0, mask & 16 != 0
		probe.behavior = NS.UInteger(512 * ((mask >> 1) & 1) + 256 * ((mask >> 2) & 1))
		for full in ([2]bool{false, true}) {
			probe.style = NS.UInteger(8 * (mask & 1) + 16384 * int(full))
			testing.expect_value(t, ak_full_screen(nil, &w), Full_Screen_Facts{full, mask == 9})
		}
	}
}

@(test)
full_screen_native_toggle :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	probe: Full_Screen_Native_Probe
	obj := full_screen_test_object("GekkoFullScreenToggleFixture", &probe)
	if !testing.expect(t, obj != nil) do return
	defer full_screen_test_release(obj)
	w := Window{native_state = {window = (^AK.Window)(rawptr(obj))}}
	w.full.sent = true
	for behavior in ([?]NS.UInteger{0, 128, 256, 512}) {
		probe = {behavior = behavior}
		ak_toggle_full_screen(nil, &w)
		testing.expect_value(t, probe.behavior, 128 if behavior == 0 else behavior)
		testing.expect_value(t, probe.behavior_writes, int(behavior == 0))
		testing.expect(t, probe.toggles == 1 && probe.nil_sender)
	}
}

@(test)
full_screen_unordered_window :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	if !testing.expect(t, AK.Application.sharedApplication() != nil) do return
	win := AK.Window.alloc()
	if !testing.expect(t, win != nil) do return
	win = win->initWithContentRect({{0, 0}, {80, 60}}, {.Titled, .Closable, .Resizable, .Miniaturizable}, .Buffered, false)
	if !testing.expect(t, win != nil) do return
	defer win->release()
	win->setReleasedWhenClosed(false)
	defer win->close()
	w := Window{b = &appkit_backend, phase = .Live, callbacks = true, native_state = {window = win}}
	testing.expect_value(t, ak_full_screen(w.b, &w), Full_Screen_Facts{})
	testing.expect_value(t, request_full_screen(&w, .Enter), Full_Screen_Answer.Unavailable)
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, win, "collectionBehavior"), NS.UInteger(0))
	testing.expect(t, !intrinsics.objc_send(bool, win, "isVisible"))
}
