#+build darwin
#+test
package window

import "base:intrinsics"
import "base:runtime"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import gm "../metal"

@(private)
text_test_child :: proc(w: ^Window) -> Id {
	cls := ObjC.objc_lookUpClass("GekkoTestTextSubview")
	if cls == nil {
		cls = ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSView"), "GekkoTestTextSubview", 0)
		assert(cls != nil)
		assert(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("acceptsFirstResponder"), auto_cast test_key_window, "B@:"))
		ObjC.objc_registerClassPair(cls)
	}
	v := intrinsics.objc_send(Id, Id(cls), "alloc")
	assert(v != nil)
	child := intrinsics.objc_send(Id, v, "initWithFrame:", BDT_FRAME)
	assert(child != nil)
	intrinsics.objc_send(nil, Id(w.native_state.view), "addSubview:", child)
	return child
}

@(test)
text_subviews_keep_the_window_verified :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) do return
	defer gm.renderer_destroy(&r)
	cls := bdtest_alpha_cls(t, .Normal)
	if cls == nil do return
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	defer bd_release_tokens(&w)
	if !testing.expect(t, v2_make_blurred(&w, &f, cls, &r)) do return
	child := text_test_child(&w)
	defer intrinsics.objc_send(nil, child, "release")
	w.phase = .Live
	testing.expect(t, !bd_verify(&w, w.appearance))
	testing.expect(t, allow_text_subviews(&w, true))
	testing.expect(t, bd_verify(&w, w.appearance), "verified content accepts hits on a text subview")
}

@(private)
test_key_window :: proc "c" (self: rawptr, _: NS.SEL) -> bool {
	context = runtime.default_context()
	return true
}

@(test)
text_subviews_count_as_focus :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	assert(pool != nil)
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) do return
	defer gm.renderer_destroy(&r)
	cls := bdtest_alpha_cls(t, .Normal)
	if cls == nil do return
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	defer bd_release_tokens(&w)
	if !testing.expect(t, v2_make_blurred(&w, &f, cls, &r)) do return
	win := ObjC.id(w.native_state.window)
	base := ObjC.object_getClass(win)
	key_class := ObjC.objc_allocateClassPair(base, "GekkoTestTextSubviewKeyWindow", 0)
	assert(key_class != nil)
	assert(ObjC.class_addMethod(key_class, intrinsics.objc_find_selector("isKeyWindow"), auto_cast test_key_window, "B@:"))
	ObjC.objc_registerClassPair(key_class)
	ObjC.object_setClass(win, key_class)
	defer ObjC.object_setClass(win, base)
	child := text_test_child(&w)
	defer intrinsics.objc_send(nil, child, "release")
	assert(bind_view(rawptr(w.native_state.view), &w))
	w.native_state.bound = true
	defer unbind_view(rawptr(w.native_state.view))
	w.phase = .Live
	w.callbacks = true
	assert(intrinsics.objc_send(bool, w.native_state.window, "makeFirstResponder:", child))
	assert(Id(w.native_state.window->firstResponder()) == child)
	focus_sync(&w)
	testing.expect(t, !w.native_state.focus.effective)
	testing.expect(t, allow_text_subviews(&w, true))
	focus_sync(&w)
	testing.expect(t, w.native_state.focus.effective)
	imp_resign_first_responder(w.native_state.view, nil)
	testing.expect(t, w.native_state.focus.effective)
	assert(intrinsics.objc_send(bool, w.native_state.window, "makeFirstResponder:", Id(nil)))
	window_health_tick(&w)
	testing.expect(t, !w.native_state.focus.effective)
}
