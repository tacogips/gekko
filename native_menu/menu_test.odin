#+test
#+build darwin
package gekko_native_menu

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private = "file")
Id :: ^NS.Object

@(private = "file")
TEST_TARGET_CLASS: cstring : "GekkoNativeMenuTestTarget"

@(private = "file")
g_test_target_cls: NS.Class
@(private = "file")
g_action_calls: int
@(private = "file")
g_action_tag: int
@(private = "file")
g_action_sender: rawptr

@(private = "file")
imp_test_action :: proc "c" (_: ^NS.Object, _: NS.SEL, sender: ^NS.Object) {
	context = runtime.default_context()
	g_action_calls += 1
	g_action_sender = rawptr(sender)
	if sender != nil {
		g_action_tag = int(intrinsics.objc_send(NS.Integer, sender, "tag"))
	}
}

@(private = "file")
ensure_test_target_class :: proc() -> NS.Class {
	if g_test_target_cls != nil {
		return g_test_target_cls
	}
	if existing := ObjC.objc_lookUpClass(TEST_TARGET_CLASS); existing != nil {
		g_test_target_cls = existing
		return existing
	}
	super := ObjC.objc_lookUpClass("NSObject")
	c := ObjC.objc_allocateClassPair(super, TEST_TARGET_CLASS, 0)
	if c == nil {
		return nil
	}
	if !bool(ObjC.class_addMethod(c, ObjC.sel_registerName("handleMenuItem:"), auto_cast imp_test_action, "v@:@")) {
		ObjC.objc_disposeClassPair(c)
		return nil
	}
	ObjC.objc_registerClassPair(c)
	g_test_target_cls = c
	return c
}

@(private = "file")
ns_string_to_odin :: proc(s: Id) -> string {
	if s == nil {
		return ""
	}
	cs := intrinsics.objc_send(cstring, s, "UTF8String")
	if cs == nil {
		return ""
	}
	return string(cs)
}

@(private = "file")
ensure_test_app :: proc() {
	cls := (Id)(ObjC.objc_lookUpClass("NSApplication"))
	if cls == nil {
		return
	}
	app := intrinsics.objc_send(Id, cls, "sharedApplication")
	if app != nil {
		// NSApplicationActivationPolicyProhibited = 2: no Dock icon during tests.
		_ = intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(2))
	}
}

@(test)
menu_builds_rows_and_dispatches_action :: proc(t: ^testing.T) {
	ensure_test_app()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	cls := ensure_test_target_class()
	testing.expect(t, cls != nil)
	raw_target := intrinsics.objc_send(Id, Id(cls), "alloc")
	target := intrinsics.objc_send(Id, raw_target, "init")
	testing.expect(t, target != nil)
	defer intrinsics.objc_send(nil, target, "release")

	rows := [?]Row{
		{title = "Status: Ready", tag = 1, enabled = false, checked = false},
		{separator = true},
		{title = "Auto Mode", tag = 10, enabled = true, checked = true, key_equivalent = "a"},
		{title = "日本語メニュー", tag = 20, enabled = true, checked = false},
	}

	test_reset_counters(true)
	m, err := build(rows[:], rawptr(target), "handleMenuItem:", "Tools")
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	defer destroy(&m)

	ns_menu := Id(native(m))
	testing.expect(t, ns_menu != nil)
	testing.expect(t, !intrinsics.objc_send(bool, ns_menu, "autoenablesItems"))
	testing.expect_value(t, ns_string_to_odin(intrinsics.objc_send(Id, ns_menu, "title")), "Tools")
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, ns_menu, "numberOfItems")), len(rows))

	want_sel := ObjC.sel_registerName("handleMenuItem:")

	// Row 0: disabled status row.
	item0 := intrinsics.objc_send(Id, ns_menu, "itemAtIndex:", NS.Integer(0))
	testing.expect_value(t, ns_string_to_odin(intrinsics.objc_send(Id, item0, "title")), "Status: Ready")
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, item0, "tag")), 1)
	testing.expect(t, !intrinsics.objc_send(bool, item0, "isEnabled"))
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, item0, "state")), 0)
	testing.expect(t, !intrinsics.objc_send(bool, item0, "isSeparatorItem"))
	testing.expect_value(t, intrinsics.objc_send(Id, item0, "target"), target)
	testing.expect_value(t, intrinsics.objc_send(NS.SEL, item0, "action"), want_sel)

	// Row 1: separator.
	item1 := intrinsics.objc_send(Id, ns_menu, "itemAtIndex:", NS.Integer(1))
	testing.expect(t, intrinsics.objc_send(bool, item1, "isSeparatorItem"))

	// Row 2: enabled, checked, key equivalent.
	item2 := intrinsics.objc_send(Id, ns_menu, "itemAtIndex:", NS.Integer(2))
	testing.expect_value(t, ns_string_to_odin(intrinsics.objc_send(Id, item2, "title")), "Auto Mode")
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, item2, "tag")), 10)
	testing.expect(t, intrinsics.objc_send(bool, item2, "isEnabled"))
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, item2, "state")), 1)
	testing.expect_value(t, ns_string_to_odin(intrinsics.objc_send(Id, item2, "keyEquivalent")), "a")

	// Row 3: UTF-8 title.
	item3 := intrinsics.objc_send(Id, ns_menu, "itemAtIndex:", NS.Integer(3))
	testing.expect_value(t, ns_string_to_odin(intrinsics.objc_send(Id, item3, "title")), "日本語メニュー")
	testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, item3, "tag")), 20)

	// Performing action on item 0 (disabled) does not fire, while item 2 (enabled) delivers exact sender and tag.
	g_action_calls = 0
	g_action_tag = 0
	g_action_sender = nil
	intrinsics.objc_send(nil, ns_menu, "performActionForItemAtIndex:", NS.Integer(0))
	testing.expect_value(t, g_action_calls, 0)
	intrinsics.objc_send(nil, ns_menu, "performActionForItemAtIndex:", NS.Integer(2))
	testing.expect_value(t, g_action_calls, 1)
	testing.expect_value(t, g_action_tag, 10)
	testing.expect_value(t, g_action_sender, rawptr(item2))

	// Nil target (responder chain) and empty rows work cleanly.
	m2, err2 := build(rows[:], nil, "handleMenuItem:")
	testing.expect_value(t, err2, Error.None)
	if err2 == .None {
		ns2 := Id(native(m2))
		it := intrinsics.objc_send(Id, ns2, "itemAtIndex:", NS.Integer(2))
		testing.expect(t, intrinsics.objc_send(Id, it, "target") == nil)
		testing.expect_value(t, intrinsics.objc_send(NS.SEL, it, "action"), want_sel)
		destroy(&m2)
	}
	m3, err3 := build(nil, nil, "")
	testing.expect_value(t, err3, Error.None)
	if err3 == .None {
		testing.expect_value(t, int(intrinsics.objc_send(NS.Integer, Id(native(m3)), "numberOfItems")), 0)
		destroy(&m3)
	}
}

@(test)
menu_release_autorelease_and_fault_injection :: proc(t: ^testing.T) {
	rows := [?]Row{
		{title = "First", tag = 1, enabled = true, checked = true, key_equivalent = "1"},
		{separator = true},
		{title = "Second", tag = 2, enabled = false, checked = false},
	}

	// Explicit destroy releases menu and all items.
	test_reset_counters(true)
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		m, err := build(rows[:], nil, "doThing:")
		testing.expect_value(t, err, Error.None)
		destroy(&m)
		testing.expect(t, native(m) == nil)
		destroy(&m) // double destroy is a safe no-op
	}
	for k in Object_Kind {
		testing.expectf(t, g_acquired[k] == g_released[k], "destroy kind %v acq=%d rel=%d", k, g_acquired[k], g_released[k])
	}
	testing.expect_value(t, g_dealloc[.Menu], 1)
	testing.expect_value(t, g_dealloc[.Menu_Item], len(rows))

	// Autorelease transfers ownership to the active autorelease pool and deallocates on drain.
	test_reset_counters(true)
	{
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		m, err := build(rows[:], nil, "doThing:")
		testing.expect_value(t, err, Error.None)
		ptr := autorelease(&m)
		testing.expect(t, ptr != nil && native(m) == nil)
		testing.expect(t, autorelease(&m) == nil)
	}
	for k in Object_Kind {
		testing.expectf(t, g_acquired[k] == g_released[k], "autorelease kind %v acq=%d rel=%d", k, g_acquired[k], g_released[k])
	}
	testing.expect_value(t, g_dealloc[.Menu], 1)
	testing.expect_value(t, g_dealloc[.Menu_Item], len(rows))

	// Fault injection at every seam during build: clean unwind, zero leaks.
	for seam in 1 ..= 12 {
		test_reset_counters(true, seam)
		{
			pool := NS.AutoreleasePool.alloc()->init()
			defer pool->drain()
			m, err := build(rows[:], nil, "doThing:", "Title")
			if err == .None {
				destroy(&m)
			} else {
				testing.expect_value(t, err, Error.Native_Failure)
				testing.expect(t, native(m) == nil)
			}
		}
		for k in Object_Kind {
			testing.expectf(t, g_acquired[k] == g_released[k], "seam %d kind %v acq=%d rel=%d", seam, k, g_acquired[k], g_released[k])
		}
		testing.expect_value(t, g_dealloc[.Menu], g_acquired[.Menu])
	}
}

@(test)
menu_validation_and_off_main_thread :: proc(t: ^testing.T) {
	test_reset_counters(false)
	// Embedded NUL in selector is rejected.
	bad_sel := "foo\x00bar:"
	m, err := build(nil, nil, bad_sel)
	testing.expect_value(t, err, Error.Invalid_Argument)
	testing.expect(t, native(m) == nil)

	// Off-main thread call is rejected cleanly.
	Off_Main :: struct {
		err:  Error,
		done: u32,
	}
	res := new(Off_Main)
	defer free(res)
	// lifetime: `res` outlives `th`, joined by thread.destroy before `res` is freed.
	th := thread.create_and_start_with_poly_data(res, proc(r: ^Off_Main) {
		_, r.err = build(nil, nil, "action:")
		sync.atomic_store_explicit(&r.done, 1, .Release)
	})
	testing.expect(t, th != nil)
	if th != nil {
		thread.destroy(th)
		testing.expect_value(t, sync.atomic_load_explicit(&res.done, .Acquire), u32(1))
		testing.expect_value(t, res.err, Error.Not_Main_Thread)
	}
}
