#+build darwin
package main

// In-process native driver of the consumer. It plays the part of a user: it clicks status
// menu rows through NSMenu `performActionForItemAtIndex:` and closes the window through
// NSWindow `performClose:`. The status menu is found through NSMenuDidAddItemNotification
// (the notification object is the menu), so no private library state is read. Everything the
// library under test does is reached through its public API; this file is test machinery.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object

foreign import objc_runtime "system:objc"

// NSPoint on 64-bit macOS (CGFloat is a double).
Cg_Point :: struct {
	x, y: f64,
}

@(default_calling_convention = "c")
foreign objc_runtime {
	@(link_name = "objc_setAssociatedObject")
	rt_set_associated :: proc(object, key, value: rawptr, policy: uint) ---
	@(link_name = "objc_getAssociatedObject")
	rt_get_associated :: proc(object, key: rawptr) -> rawptr ---
	@(link_name = "object_getClass")
	rt_object_class :: proc(object: rawptr) -> rawptr ---
}

// ---- deallocation witnesses ----------------------------------------------------------------
// A sentinel object is associated (retained) with each native object under test. Its dealloc
// runs when the target is finally released and increments a process-lifetime counter. The
// sentinel never retains its target.

Witness :: enum {
	Window,
	View,
	Window_Delegate,
	View_Delegate,
	Menu,
}

g_attached: [Witness]int
g_deallocated: [Witness]int
g_sentinel_class: [Witness]rawptr
g_witness_key: u8 // address only; distinct from the MetalKit bridge's own key

imp_sentinel_dealloc :: proc "c" (self: ^NS.Object, _: NS.SEL) {
	cls := rt_object_class(self)
	for k in Witness {
		if g_sentinel_class[k] == cls {
			g_deallocated[k] += 1
		}
	}
	sup := ObjC.objc_super {
		receiver    = cast(ObjC.id)self,
		super_class = intrinsics.objc_find_class("NSObject"),
	}
	send := cast(proc "c" (_: ^ObjC.objc_super, _: ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, ObjC.sel_registerName("dealloc"))
}

witness_register :: proc() -> bool {
	for k in Witness {
		name := strings.clone_to_cstring(fmt.tprintf("ResidentConsumerSentinel%d", int(k)), context.temp_allocator)
		cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), name, 0)
		if cls == nil {
			return false
		}
		if !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("dealloc"), auto_cast imp_sentinel_dealloc, "v@:")) {
			return false
		}
		ObjC.objc_registerClassPair(cls)
		g_sentinel_class[k] = rawptr(cls)
	}
	return true
}

// Attaches one sentinel. A target that already carries one is left alone (and not counted).
witness_attach :: proc(target: Id, kind: Witness) -> bool {
	if target == nil || g_sentinel_class[kind] == nil {
		return false
	}
	if rt_get_associated(target, &g_witness_key) != nil {
		return true
	}
	obj := intrinsics.objc_send(Id, intrinsics.objc_send(Id, Id(g_sentinel_class[kind]), "alloc"), "init")
	if obj == nil {
		return false
	}
	rt_set_associated(target, &g_witness_key, obj, 0o1401) // OBJC_ASSOCIATION_RETAIN
	intrinsics.objc_send(nil, obj, "release") // the target alone owns it now
	g_attached[kind] += 1
	return true
}

witnesses_settled :: proc() -> bool {
	for k in Witness {
		if g_deallocated[k] != g_attached[k] {
			return false
		}
	}
	return true
}

// ---- application state, visibility, events -------------------------------------------------

shared_app :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
}

// Accessory is NSApplicationActivationPolicyAccessory (1), regular is 0.
app_policy :: proc() -> int {
	return int(intrinsics.objc_send(NS.Integer, shared_app(), "activationPolicy"))
}

app_delegate :: proc() -> Id {
	return intrinsics.objc_send(Id, shared_app(), "delegate")
}

// Keeps a native object alive forever. Used only by the gate's held-window negative control,
// which calls it from a mutated private copy.
hold_object :: proc(obj: Id) {
	intrinsics.objc_send(nil, obj, "retain")
}

app_active :: proc() -> bool {
	return intrinsics.objc_send(bool, shared_app(), "isActive")
}

app_running :: proc() -> bool {
	return intrinsics.objc_send(bool, shared_app(), "isRunning")
}

// Number of application windows with this exact title that are visible.
visible_windows :: proc(title: string) -> int {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	list := intrinsics.objc_send(Id, shared_app(), "windows")
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	found := 0
	for i in 0 ..< n {
		w := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		if ns_text(intrinsics.objc_send(Id, w, "title")) == title && intrinsics.objc_send(bool, w, "isVisible") {
			found += 1
		}
	}
	return found
}

delegate_of :: proc(obj: Id) -> Id {
	if obj == nil {
		return nil
	}
	return intrinsics.objc_send(Id, obj, "delegate")
}

// Runs the current thread's run loop briefly. Used only where no resident pump exists (after
// the ordinary blocking run), to let AppKit finish its deferred releases.
pump_run_loop :: proc(seconds: f64) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	date := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSDate")), "dateWithTimeIntervalSinceNow:", seconds)
	loop := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSRunLoop")), "currentRunLoop")
	intrinsics.objc_send(nil, loop, "runUntilDate:", date)
}

// Posts a benign process-local application-defined event (NSEventTypeApplicationDefined).
post_benign_event :: proc() -> bool {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	ev := intrinsics.objc_send(
		Id,
		Id(intrinsics.objc_find_class("NSEvent")),
		"otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
		NS.UInteger(15),
		Cg_Point{0, 0},
		NS.UInteger(0),
		f64(0),
		NS.Integer(0),
		Id(nil),
		i16(0),
		NS.Integer(0),
		NS.Integer(0),
	)
	if ev == nil {
		return false
	}
	intrinsics.objc_send(nil, shared_app(), "postEvent:atStart:", ev, bool(false))
	return true
}

// performClose: delivered by the run loop after a delay, for the blocking `window.run`
// scenario whose caller cannot act between frames.
perform_close_later :: proc(title: string, seconds: f64) -> bool {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	list := intrinsics.objc_send(Id, shared_app(), "windows")
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	for i in 0 ..< n {
		w := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		if ns_text(intrinsics.objc_send(Id, w, "title")) == title {
			intrinsics.objc_send(nil, w, "performSelector:withObject:afterDelay:", ObjC.sel_registerName("performClose:"), Id(nil), seconds)
			return true
		}
	}
	return false
}

g_menu: Id // retained latest menu
g_menu_notes: int
g_observer: Id

imp_menu_added :: proc "c" (self: ^NS.Object, _: NS.SEL, note: ^NS.Notification) {
	context = runtime.default_context()
	if note == nil {
		return
	}
	menu := intrinsics.objc_send(Id, note, "object")
	if menu == nil {
		return
	}
	g_menu_notes += 1
	witness_attach(menu, .Menu) // once per publication: a menu already carrying one is skipped
	if menu != g_menu {
		intrinsics.objc_send(nil, menu, "retain")
		if g_menu != nil {
			intrinsics.objc_send(nil, g_menu, "release")
		}
		g_menu = menu
	}
}

// Registers the observer. Must run before the status item is attached.
observe_menus :: proc() -> bool {
	name := "ResidentConsumerMenuObserver"
	cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), strings.clone_to_cstring(name, context.temp_allocator), 0)
	if cls == nil {
		return false
	}
	ok := bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("menuAdded:"), auto_cast imp_menu_added, "v@:@"))
	if !ok {
		ObjC.objc_disposeClassPair(cls)
		return false
	}
	ObjC.objc_registerClassPair(cls)
	obj := intrinsics.objc_send(Id, intrinsics.objc_send(Id, Id(cls), "alloc"), "init")
	if obj == nil {
		return false
	}
	g_observer = obj
	center := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSNotificationCenter")), "defaultCenter")
	nstr := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", cstring("NSMenuDidAddItemNotification"))
	intrinsics.objc_send(nil, center, "addObserver:selector:name:object:", obj, ObjC.sel_registerName("menuAdded:"), nstr, Id(nil))
	return true
}

unobserve_menus :: proc() {
	if g_observer != nil {
		center := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSNotificationCenter")), "defaultCenter")
		intrinsics.objc_send(nil, center, "removeObserver:", g_observer)
		intrinsics.objc_send(nil, g_observer, "release")
		g_observer = nil
	}
	release_menu()
}

// Relinquishes the retained capture of the current menu revision. Called before every update
// and before detach; the notification recaptures the new revision.
release_menu :: proc() {
	if g_menu != nil {
		intrinsics.objc_send(nil, g_menu, "release")
		g_menu = nil
	}
}

ns_text :: proc(s: Id) -> string {
	if s == nil {
		return ""
	}
	c := intrinsics.objc_send(cstring, s, "UTF8String")
	return string(c) if c != nil else ""
}

// Clicks the row with this exact title. False when there is no such enabled row.
click_menu_row :: proc(title: string) -> bool {
	if g_menu == nil {
		return false
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	n := int(intrinsics.objc_send(NS.Integer, g_menu, "numberOfItems"))
	for i in 0 ..< n {
		item := intrinsics.objc_send(Id, g_menu, "itemAtIndex:", NS.Integer(i))
		if item == nil || ns_text(intrinsics.objc_send(Id, item, "title")) != title {
			continue
		}
		if !intrinsics.objc_send(bool, item, "isEnabled") {
			return false
		}
		intrinsics.objc_send(nil, g_menu, "performActionForItemAtIndex:", NS.Integer(i))
		return true
	}
	return false
}

menu_row_checked :: proc(title: string) -> (checked, found: bool) {
	if g_menu == nil {
		return false, false
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	n := int(intrinsics.objc_send(NS.Integer, g_menu, "numberOfItems"))
	for i in 0 ..< n {
		item := intrinsics.objc_send(Id, g_menu, "itemAtIndex:", NS.Integer(i))
		if item != nil && ns_text(intrinsics.objc_send(Id, item, "title")) == title {
			return intrinsics.objc_send(NS.Integer, item, "state") == 1, true
		}
	}
	return false, false
}

// Number of application windows with this exact title (visible or not).
count_windows :: proc(title: string) -> int {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	app := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
	list := intrinsics.objc_send(Id, app, "windows")
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	found := 0
	for i in 0 ..< n {
		w := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		if ns_text(intrinsics.objc_send(Id, w, "title")) == title {
			found += 1
		}
	}
	return found
}

// Closes the uniquely titled window the way the close button does.
perform_close :: proc(title: string) -> bool {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	app := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
	list := intrinsics.objc_send(Id, app, "windows")
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	for i in 0 ..< n {
		w := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		if ns_text(intrinsics.objc_send(Id, w, "title")) == title {
			intrinsics.objc_send(nil, w, "performClose:", Id(nil))
			return true
		}
	}
	return false
}
