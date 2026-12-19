#+build darwin
#+test
package window

// Second-round Darwin tests from the test step: bd_recheck_ex on a
// real opaque hierarchy (unchanged and layer-replaced paths), a
// failed verification retaining both verified snapshots, and
// bd_verify negative branches (alphaValue, titlebar, content view,
// effect material/hidden, layer opacity). Bounded test-owned
// windows/views, no activation or run loop; every +1 is balanced
// through bd_release_tokens.

import "base:intrinsics"
import "core:testing"
import gm "../metal"
import NS "core:sys/darwin/Foundation"

v2_make_opaque :: proc(w: ^Window, f: ^Fake, cls: NS.Class, r: ^gm.Renderer) -> bool {
	w.b = &f.b
	w.config.appearance = {surface = .Opaque}
	w.native_state.plan_surface = .Opaque
	if !bdtest_window(w) {return false}
	if !bdtest_view(w, cls, r) {return false}
	// Layer-back the view explicitly so the recheck layer identity
	// is observable (the default opaque path may have no layer).
	intrinsics.objc_send(nil, Id(w.native_state.view), "setWantsLayer:", bool(true))
	intrinsics.objc_send(nil, w.native_state.window, "setContentView:", Id(w.native_state.view))
	bd_token_push(w, .Content)
	w.appearance = {valid = true, surface = .Opaque}
	w.last_appearance = w.appearance
	return bd_apply_layer_flags(w)
}

v2_make_blurred :: proc(w: ^Window, f: ^Fake, cls: NS.Class, r: ^gm.Renderer) -> bool {
	w.b = &f.b
	w.config.appearance = {surface = .Blurred, transparent_titlebar = true}
	w.native_state.plan_surface = .Blurred
	if !bdtest_window(w) {return false}
	if !bdtest_view(w, cls, r) {return false}
	view := Id(w.native_state.view)
	if !bdtest_root(w, view) {return false}
	root := w.native_state.root
	if !bdtest_effect(w, root) {return false}
	intrinsics.objc_send(nil, root, "addSubview:", view)
	bd_token_push(w, .Metal_Parent)
	if !bd_set_window_backing(w, false, bd_clear_color()) {return false}
	intrinsics.objc_send(nil, w.native_state.window, "setTitlebarAppearsTransparent:", bool(true))
	if !bd_apply_layer_flags(w) {return false}
	intrinsics.objc_send(nil, w.native_state.window, "setContentView:", root)
	bd_token_push(w, .Content)
	w.appearance = {valid = true, surface = .Blurred, transparent_titlebar = true}
	w.last_appearance = w.appearance
	return bd_verify(w, w.appearance)
}

@(test)
backdrop_verify2_darwin_opaque_recheck_and_layer_reseed :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
	eff := w.appearance
	testing.expect(t, bd_verify(&w, eff), "opaque hierarchy verifies")
	// Unchanged recheck: no change reported, snapshots untouched.
	changed := false
	testing.expect(t, bd_recheck_ex(&w, &changed), "unchanged recheck passes")
	testing.expect(t, !changed, "unchanged recheck reports no change")
	testing.expect(t, w.appearance == eff)
	testing.expect(t, w.last_appearance == eff)
	testing.expect_value(t, w.failure, Failure.None)
	// A stale layer identity is a replacement: the recheck reseeds
	// it, reflags the layer and reports exactly one change.
	layer := bd_view_layer(&w)
	testing.expect(t, layer != nil && w.native_state.layer_id == rawptr(layer), "layer seeded at install")
	w.native_state.layer_id = rawptr(uintptr(0xdead00))
	changed = false
	testing.expect(t, bd_recheck_ex(&w, &changed), "layer-replaced recheck passes")
	testing.expect(t, changed, "layer replacement reported once")
	testing.expect(t, w.native_state.layer_id == rawptr(layer), "layer identity reseeded")
	testing.expect_value(t, w.failure, Failure.None)
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
}

@(test)
backdrop_verify2_darwin_failed_verify_retains_snapshots :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
	eff := w.appearance
	// alphaValue below 1 fails verification; the recheck must stop
	// through bd_live_fail (.View) leaving both snapshots at the
	// last verified result, and restoring alpha verifies again.
	intrinsics.objc_send(nil, w.native_state.window, "setAlphaValue:", f64(0.5))
	testing.expect(t, !bd_verify(&w, eff), "alphaValue below 1 fails verify")
	changed := false
	testing.expect(t, !bd_recheck_ex(&w, &changed), "failed recheck reports failure")
	testing.expect(t, !changed, "failed recheck reports no change")
	testing.expect(t, w.appearance == eff)
	testing.expect(t, w.last_appearance == eff)
	testing.expect_value(t, w.failure, Failure.View)
	intrinsics.objc_send(nil, w.native_state.window, "setAlphaValue:", f64(1))
	testing.expect(t, bd_verify(&w, eff), "restored alphaValue verifies again")
	bd_release_tokens(&w)
	testing.expect_value(t, bd_held_count(&w), 0)
}

@(test)
backdrop_verify2_darwin_verify_negative_branches :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	// Opaque hierarchy: titlebar mismatch and a missing content
	// view each fail verification; restoring each passes again.
	{
		w: Window
		testing.expect(t, v2_make_opaque(&w, &f, alpha, &r), "opaque hierarchy installed")
		eff := w.appearance
		testing.expect(t, bd_verify(&w, eff), "opaque verifies before mutations")
		intrinsics.objc_send(nil, w.native_state.window, "setTitlebarAppearsTransparent:", bool(true))
		testing.expect(t, !bd_verify(&w, eff), "titlebar mismatch fails verify")
		intrinsics.objc_send(nil, w.native_state.window, "setTitlebarAppearsTransparent:", bool(false))
		testing.expect(t, bd_verify(&w, eff), "titlebar restored verifies")
		intrinsics.objc_send(nil, w.native_state.window, "setContentView:", Id(nil))
		testing.expect(t, !bd_verify(&w, eff), "missing content view fails verify")
		intrinsics.objc_send(nil, w.native_state.window, "setContentView:", Id(w.native_state.view))
		testing.expect(t, bd_verify(&w, eff), "content restored verifies")
		bd_release_tokens(&w)
		testing.expect_value(t, bd_held_count(&w), 0)
	}
	// Blurred hierarchy: wrong material, a hidden effect, and an
	// opaque layer background each fail verification.
	{
		w: Window
		testing.expect(t, v2_make_blurred(&w, &f, alpha, &r), "blurred hierarchy installed")
		eff := w.appearance
		eff_view := w.native_state.effect
		intrinsics.objc_send(nil, eff_view, "setMaterial:", NS.Integer(1))
		testing.expect(t, !bd_verify(&w, eff), "wrong material fails verify")
		intrinsics.objc_send(nil, eff_view, "setMaterial:", NS.Integer(21))
		testing.expect(t, bd_verify(&w, eff), "material restored verifies")
		intrinsics.objc_send(nil, eff_view, "setHidden:", bool(true))
		testing.expect(t, !bd_verify(&w, eff), "hidden effect fails blurred verify")
		intrinsics.objc_send(nil, eff_view, "setHidden:", bool(false))
		testing.expect(t, bd_verify(&w, eff), "effect shown verifies")
		layer := bd_view_layer(&w)
		testing.expect(t, layer != nil)
		intrinsics.objc_send(nil, layer, "setOpaque:", bool(true))
		testing.expect(t, !bd_verify(&w, eff), "opaque layer fails verify")
		testing.expect(t, bd_apply_layer_flags(&w), "layer flags restored")
		testing.expect(t, bd_verify(&w, eff), "layer restored verifies")
		bd_release_tokens(&w)
		testing.expect_value(t, bd_held_count(&w), 0)
	}
}
