#+build darwin
#+test
package window

import "core:testing"
import NS "core:sys/darwin/Foundation"
import gm "../metal"

@(test)
native_controls_on_unordered_window :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	if !testing.expect(t, pool != nil) do return
	defer pool->drain()
	renderer: gm.Renderer
	if !bdtest_renderer(t, &renderer) do return
	defer gm.renderer_destroy(&renderer)
	cls := bdtest_alpha_cls(t, .Normal)
	if cls == nil do return
	fake: Fake
	fake_init(&fake)
	defer fake_destroy(&fake)
	w: Window
	defer bd_release_tokens(&w)
	if !testing.expect(t, v2_make_opaque(&w, &fake, cls, &renderer)) do return

	// lifetime: w owns both native objects through bd_release_tokens.
	native := Native{w.native_state.window, w.native_state.view}
	testing.expect(t, !bool(native.window->isVisible()))
	testing.expect(t, set_title(native, "Test window"))
	testing.expect_value(t, native.window->title()->odinString(), "Test window")
	original :: "The window keeps its title when the caller reuses the title buffer."
	buffer: [len(original)]u8
	copy(buffer[:], original)
	testing.expect(t, set_title(native, string(buffer[:])))
	for &b in buffer do b = 'x'
	testing.expect_value(t, native.window->title()->odinString(), original)
	testing.expect(t, set_title(native, "窓 café"))
	testing.expect_value(t, native.window->title()->odinString(), "窓 café")
	too_long: [MAX_TITLE_BYTES + 1]u8
	for &b in too_long do b = 'x'
	testing.expect(t, !set_title(native, string(too_long[:])))
	testing.expect(t, !set_title(native, "\xff"))
	testing.expect(t, !set_title(Native{}, "Unused"))
	testing.expect_value(t, native.window->title()->odinString(), "窓 café")

	testing.expect(t, bool(native.window->makeFirstResponder(nil)))
	testing.expect(t, rawptr(native.window->firstResponder()) != rawptr(native.view))
	testing.expect(t, focus_content(native))
	testing.expect(t, rawptr(native.window->firstResponder()) == rawptr(native.view))
	testing.expect(t, !focus_content(Native{}))
	testing.expect(t, !focus_content(Native{window = native.window}))
	testing.expect(t, !bool(native.window->isVisible()))
	testing.expect(t, !bool(native.window->isKeyWindow()))
}
