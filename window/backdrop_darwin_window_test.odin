#+build darwin
#+test
package window

// Bounded native tests for the Darwin appearance helpers in
// backdrop_darwin.odin. They build controlled test-owned windows and
// views without activation or a run loop, exercise the real hierarchy,
// layer, backing and token-release code, and balance every +1.

import "base:intrinsics"
import "core:testing"
import bd "backdrop"
import gm "../metal"
import ime "../ime"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

BDT_FRAME :: NS.Rect{{0, 0}, {NS.Float(360), NS.Float(220)}}

bdtest_renderer :: proc(t: ^testing.T, r: ^gm.Renderer) -> bool {
	err := gm.renderer_init(r)
	if err != "" {
		testing.expect(t, false, "metal renderer init failed")
		delete(err)
		return false
	}
	return true
}

bdtest_window :: proc(w: ^Window) -> bool {
	win := AK.Window.alloc()->initWithContentRect(BDT_FRAME, {.Titled, .Closable, .Resizable, .Miniaturizable}, .Buffered, false)
	if win == nil {return false}
	win->setReleasedWhenClosed(false)
	w.native_state.window = win
	bd_token_push(w, .Window)
	return true
}

bdtest_root :: proc(w: ^Window, view: Id) -> bool {
	raw := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSView")), "alloc")
	if raw == nil {return false}
	root := intrinsics.objc_send(Id, raw, "initWithFrame:", BDT_FRAME)
	if root == nil {return false}
	w.native_state.root = root
	bd_token_push(w, .Root)
	intrinsics.objc_send(nil, root, "setAutoresizingMask:", NS.UInteger(2 | 16))
	intrinsics.objc_send(nil, view, "setAutoresizingMask:", NS.UInteger(2 | 16))
	return true
}

bdtest_effect :: proc(w: ^Window, root: Id) -> bool {
	raw := intrinsics.objc_send(Id, Id(blur_effect_class()), "alloc")
	if raw == nil {return false}
	eff := intrinsics.objc_send(Id, raw, "initWithFrame:", BDT_FRAME)
	if eff == nil {return false}
	w.native_state.effect = eff
	bd_token_push(w, .Effect)
	intrinsics.objc_send(nil, eff, "setMaterial:", NS.Integer(21))
	intrinsics.objc_send(nil, eff, "setBlendingMode:", NS.Integer(0))
	intrinsics.objc_send(nil, eff, "setState:", NS.Integer(1))
	intrinsics.objc_send(nil, eff, "setAutoresizingMask:", NS.UInteger(2 | 16))
	intrinsics.objc_send(nil, root, "addSubview:", eff)
	bd_token_push(w, .Effect_Parent)
	return true
}

bdtest_view :: proc(w: ^Window, cls: NS.Class, r: ^gm.Renderer) -> bool {
	raw := intrinsics_alloc_view(cls)
	if raw == nil {return false}
	view := raw->initWithFrame(BDT_FRAME, r.device)
	if view == nil {return false}
	w.native_state.view = view
	bd_token_push(w, .Metal)
	return true
}

bdtest_alpha_cls :: proc(t: ^testing.T, mode: Key_Mode) -> NS.Class {
	installer: Class_Installer = nil
	if mode == .Text_Client {installer = ime_adapter}
	base, err := view_class_for(mode, installer)
	testing.expect_value(t, err, Class_Error.None)
	if base == nil {return nil}
	alpha, aerr := alpha_view_class_for(base, mode, installer)
	testing.expect_value(t, aerr, Class_Error.None)
	testing.expect(t, alpha != nil && alpha != base)
	return alpha
}

@(test)
backdrop_darwin_layer_flags_and_solid_backing :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	// Color helpers: a nil color fails both endpoint checks.
	testing.expect(t, bd_color_alpha(nil) != 0 && bd_color_alpha(nil) != 1, "nil color alpha fails")
	solid := bd_solid_backing_color()
	testing.expect(t, solid != nil && bd_color_alpha(solid) == 1, "solid backing alpha 1")
	testing.expect(t, bd_color_alpha(bd_clear_color()) == 0, "clear color alpha 0")
	// The reduced-transparency probe must not crash and reports a bool.
	_ = bd_reduced_transparency()
	_ = bd_material_supported()

	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Normal)
	if alpha == nil {return}
	// Transmitting plan: layer forced nonopaque with no background.
	{
		w: Window
		w.config.appearance = {surface = .Transparent, transparent_titlebar = true}
		w.native_state.plan_surface = .Transparent
		testing.expect(t, bdtest_view(&w, alpha, &r))
		testing.expect(t, bd_apply_layer_flags(&w), "layer flags applied")
		layer := bd_view_layer(&w)
		testing.expect(t, layer != nil && !bool(intrinsics.objc_send(bool, layer, "isOpaque")), "layer nonopaque")
		testing.expect(t, intrinsics.objc_send(Id, layer, "backgroundColor") == nil, "layer background clear")
		testing.expect(t, w.native_state.layer_id == rawptr(layer), "layer identity seeded")
		bd_release_tokens(&w)
		testing.expect(t, w.native_state.view == nil && bd_held_count(&w) == 0, "view released")
	}
	// Initial fallback (solid plan, transmitting request) also forces
	// the nonopaque layer over the solid window backing.
	{
		w: Window
		w.config.appearance = {surface = .Blurred, transparent_titlebar = true}
		w.native_state.plan_surface = .Opaque
		w.appearance = {valid = true, surface = .Opaque, fallback = .Reduced_Transparency}
		testing.expect(t, bd_layer_must_be_nonopaque(&w), "fallback layer nonopaque")
		testing.expect(t, bdtest_view(&w, alpha, &r))
		testing.expect(t, bd_apply_layer_flags(&w), "fallback layer flags")
		bd_release_tokens(&w)
		testing.expect(t, bd_held_count(&w) == 0)
	}
}

@(test)
backdrop_darwin_blurred_hierarchy_downgrade_and_token_unwind :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	// A .Text_Client alpha view carries the blurred hierarchy and its
	// live downgrade, exercising the IME view class end to end.
	alpha := bdtest_alpha_cls(t, .Text_Client)
	if alpha == nil {return}

	w: Window
	w.config.appearance = {surface = .Blurred, transparent_titlebar = true}
	w.native_state.plan_surface = .Blurred
	testing.expect(t, bdtest_window(&w))
	testing.expect(t, bdtest_view(&w, alpha, &r))
	view := Id(w.native_state.view)
	root: Id = nil
	eff_view: Id = nil
	{
		testing.expect(t, bdtest_root(&w, view))
		root = w.native_state.root
		testing.expect(t, bdtest_effect(&w, root))
		eff_view = w.native_state.effect
		intrinsics.objc_send(nil, root, "addSubview:", view)
		bd_token_push(&w, .Metal_Parent)
	}
	testing.expect(t, bd_set_window_backing(&w, false, bd_clear_color()), "clear backing")
	intrinsics.objc_send(nil, w.native_state.window, "setTitlebarAppearsTransparent:", bool(true))
	testing.expect(t, bd_apply_layer_flags(&w), "blurred layer flags")
	intrinsics.objc_send(nil, w.native_state.window, "setContentView:", root)
	bd_token_push(&w, .Content)
	blurred_eff := Appearance{valid = true, surface = .Blurred, transparent_titlebar = true}
	testing.expect(t, bd_verify(&w, blurred_eff), "blurred hierarchy verifies")
	testing.expect(t, bd_hit_reaches_view(&w), "root hit test reaches MTK")
	testing.expect_value(t, bd_held_count(&w), 7)

	// Live downgrade: solid backing, effect hidden, verified opaque.
	testing.expect(t, bd_apply_solid_backing(&w), "solid backing applied")
	solid_eff := Appearance{valid = true, surface = .Opaque, fallback = .Reduced_Transparency}
	testing.expect(t, bd_verify(&w, solid_eff), "downgraded hierarchy verifies")
	testing.expect(t, !bd_verify(&w, blurred_eff), "blurred no longer verifies")
	testing.expect(t, bool(intrinsics.objc_send(bool, eff_view, "isHidden")), "effect hidden after downgrade")

	// Independent per-token unwind: disconnects, then releases, then
	// the window close, each exactly once.
	pop_expect :: proc(t: ^testing.T, w: ^Window, tok: bd.Token) {
		got, ok := bd_token_pop(w)
		testing.expect(t, ok && got == tok, "token popped in reverse")
		bd_release_one(w, tok)
	}
	pop_expect(t, &w, .Content)
	testing.expect(t, intrinsics.objc_send(Id, w.native_state.window, "contentView") == nil, "content disconnected")
	pop_expect(t, &w, .Metal_Parent)
	testing.expect(t, intrinsics.objc_send(Id, view, "superview") == nil, "MTK disconnected")
	pop_expect(t, &w, .Effect_Parent)
	testing.expect(t, intrinsics.objc_send(Id, eff_view, "superview") == nil, "effect disconnected")
	pop_expect(t, &w, .Effect)
	testing.expect(t, w.native_state.effect == nil, "effect released")
	pop_expect(t, &w, .Root)
	testing.expect(t, w.native_state.root == nil, "root released")
	pop_expect(t, &w, .Metal)
	testing.expect(t, w.native_state.view == nil && w.native_state.layer_id == nil, "MTK released")
	pop_expect(t, &w, .Window)
	testing.expect(t, w.native_state.window == nil && bd_held_count(&w) == 0, "window released last")
	bd_release_tokens(&w) // repeated cleanup emits nothing
	testing.expect(t, bd_held_count(&w) == 0)
}

@(test)
backdrop_darwin_occlusion_guards_and_stale_timer :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	blurred := Appearance{valid = true, surface = .Blurred, transparent_titlebar = true}
	// Guards: only a bound Live session samples visibility.
	for phase in ([5]Phase{.New, .Starting, .Stopping, .Draining, .Closed}) {
		w: Window
		w.phase = phase
		w.appearance = blurred
		w.native_state.bound = true
		w.native_state.vis_seeded = true
		w.native_state.vis_cached = true
		bd_occlusion(&w)
		bd_health_recheck(&w)
		testing.expect(t, w.native_state.vis_cached, "non-live phase leaves cache untouched")
	}
	{
		w: Window
		w.phase = .Live
		w.stopped = true
		w.appearance = blurred
		w.native_state.bound = true
		w.native_state.vis_seeded = true
		w.native_state.vis_cached = true
		bd_occlusion(&w)
		bd_health_recheck(&w)
		testing.expect(t, w.native_state.vis_cached, "stopped session leaves cache untouched")
	}
	{
		w: Window
		w.phase = .Live
		w.appearance = blurred
		w.native_state.bound = false
		w.native_state.vis_seeded = true
		w.native_state.vis_cached = true
		bd_occlusion(&w)
		bd_health_recheck(&w)
		testing.expect(t, w.native_state.vis_cached, "unbound session leaves cache untouched")
	}
	{
		// Pre-seed notifications during fronting are ignored.
		w: Window
		w.phase = .Live
		w.appearance = blurred
		w.native_state.bound = true
		w.native_state.vis_seeded = false
		w.native_state.vis_cached = true
		bd_occlusion(&w)
		bd_health_recheck(&w)
		testing.expect(t, !w.native_state.vis_seeded && w.native_state.vis_cached, "pre-seed sample ignored")
	}
	{
		// A real, never-fronted window samples not-visible: the
		// falling edge updates the cache and schedules nothing.
		w: Window
		w.phase = .Live
		w.appearance = blurred
		w.native_state.bound = true
		testing.expect(t, bdtest_window(&w))
		window_seed_visibility(&w, true)
		bd_occlusion(&w)
		testing.expect(t, w.native_state.vis_seeded && !w.native_state.vis_cached, "falling edge cached")
		testing.expect(t, !w.metrics_stale, "falling edge marks nothing stale")
		bd_release_tokens(&w)
	}
	{
		// Stale timer senders (nil or not the owned timer) are rejected
		// before any health recheck runs.
		w: Window
		w.phase = .Live
		w.appearance = blurred
		w.native_state.bound = true
		w.native_state.vis_seeded = true
		w.native_state.vis_cached = true
		w.native_state.timer = (^NS.Timer)(rawptr(uintptr(0x1000)))
		ak_health_tick(&w, nil)
		ak_health_tick(&w, (^NS.Timer)(rawptr(uintptr(0x2000))))
		testing.expect(t, w.native_state.vis_cached, "stale timer leaves cache untouched")
		testing.expect(t, !w.stopped, "stale timer stops nothing")
	}
}

@(test)
backdrop_darwin_text_client_alpha_view_ime_round_trip :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	r: gm.Renderer
	if !bdtest_renderer(t, &r) {return}
	defer gm.renderer_destroy(&r)
	alpha := bdtest_alpha_cls(t, .Text_Client)
	if alpha == nil {return}
	again, _ := alpha_view_class_for(class_getSuperclass(alpha), .Text_Client, ime_adapter)
	testing.expect_value(t, again, alpha) // cached alpha class reused

	w: Window
	w.config.key_mode = .Text_Client
	w.config.installer = ime_adapter
	w.config.appearance = {surface = .Transparent, transparent_titlebar = true}
	w.native_state.plan_surface = .Transparent
	testing.expect(t, bdtest_view(&w, alpha, &r))
	view := w.native_state.view
	testing.expect_value(t, ObjC.object_getClass((ObjC.id)(view)), alpha)
	testing.expect(t, !bool(intrinsics.objc_send(bool, (^NS.Object)(view), "isOpaque")), "alpha view not opaque")
	proto := objc_getProtocol("NSTextInputClient")
	testing.expect(t, proto != nil && class_conformsToProtocol(alpha, proto), "exact-class protocol conformance")
	testing.expect(t, bd_imp_accepts(alpha) == bd_imp_accepts(class_getSuperclass(alpha)), "identical acceptsFirstResponder IMP")
	testing.expect(t, bd_imp_key_down(alpha) == bd_imp_key_down(class_getSuperclass(alpha)), "identical keyDown IMP")
	// Inherited session ivar: ime attach/detach on the initialized view.
	testing.expect(t, bind_view(view, &w), "view bound")
	sess: ime.Session
	testing.expect_value(t, ime.session_init(&sess, "", 0, 0, {}, nil), ime.Error.None)
	defer ime.session_destroy(&sess)
	testing.expect_value(t, ime.attach(rawptr(view), &sess), ime.Attach_Error.None)
	testing.expect_value(t, ime.bound_session(rawptr(view)), &sess)
	testing.expect_value(t, ime.detach(rawptr(view)), ime.Error.None)
	testing.expect(t, ime.bound_session(rawptr(view)) == nil)
	testing.expect(t, bd_apply_layer_flags(&w), "text-client layer flags")
	bd_release_tokens(&w)
	testing.expect(t, w.native_state.view == nil && bd_held_count(&w) == 0)
	// Initial-fallback .Text_Client view: solid plan, transmitting
	// request, same cached alpha class, nonopaque layer.
	{
		w2: Window
		w2.config.key_mode = .Text_Client
		w2.config.installer = ime_adapter
		w2.config.appearance = {surface = .Blurred, transparent_titlebar = true}
		w2.native_state.plan_surface = .Opaque
		w2.appearance = {valid = true, surface = .Opaque, fallback = .Reduced_Transparency}
		testing.expect(t, bdtest_view(&w2, alpha, &r))
		testing.expect_value(t, ObjC.object_getClass((ObjC.id)(w2.native_state.view)), alpha)
		testing.expect(t, bd_apply_layer_flags(&w2), "text-client fallback layer flags")
		bd_release_tokens(&w2)
		testing.expect(t, bd_held_count(&w2) == 0)
	}
}

@(test)
backdrop_fake_per_token_view_failure_independent_counts :: proc(t: ^testing.T) {
	plan := [7]bd.Token{.Window, .Metal, .Root, .Effect, .Effect_Parent, .Metal_Parent, .Content}
	for fail_at in 0 ..< 7 {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_token = plan[fail_at]
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, Failure.View)
		testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid, "failed .View never publishes")
		disconnects, releases, closes := 0, 0, 0
		for i in 0 ..< fail_at {
			switch plan[i] {
			case .Content, .Metal_Parent, .Effect_Parent: disconnects += 1
			case .Window: closes += 1; releases += 1
			case .Metal, .Root, .Effect: releases += 1
			}
		}
		testing.expect_value(t, f.phys_disconnects, disconnects)
		testing.expect_value(t, f.phys_releases, releases)
		testing.expect_value(t, f.phys_closes, closes)
		testing.expect_value(t, w.native_state.n_tokens, 0)
		testing.expect(t, finish(&w))
		testing.expect_value(t, f.phys_disconnects, disconnects)
		testing.expect_value(t, f.phys_releases, releases)
		testing.expect_value(t, f.phys_closes, closes)
	}
	// Post-token-7 .Delegates (tracking) failure: the full prefix is
	// still held until cleanup, then counts balance independently.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_tracking = true
		p := BProbe{}
		w: Window
		testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect_value(t, w.failure, Failure.Delegate)
		testing.expect_value(t, w.native_state.n_tokens, 7)
		testing.expect(t, !current_appearance(&w).valid && !w.last_appearance.valid)
		testing.expect(t, finish(&w))
		testing.expect_value(t, f.phys_disconnects, 3)
		testing.expect_value(t, f.phys_releases, 4)
		// Cleanup closes natively once before the token pop, so the
		// close is counted by Close_Native, not by the window token.
		testing.expect_value(t, f.phys_closes, 0)
		testing.expect_value(t, f.counts[.Close_Native], 1)
		res := window_result(&w)
		testing.expect(t, !res.appearance.valid)
	}
}

@(test)
backdrop_material_reapplies_without_covering_metal :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	base := intrinsics.objc_find_class("NSVisualEffectView")
	cls := blur_effect_class()
	if !testing.expect(t, cls != nil && cls != base && blur_effect_class() == cls) {return}
	raw := intrinsics.objc_send(Id, Id(cls), "alloc")
	effect := intrinsics.objc_send(Id, raw, "initWithFrame:", BDT_FRAME)
	if !testing.expect(t, effect != nil) {return}
	defer effect->release()
	intrinsics.objc_send(nil, effect, "setWantsLayer:", bool(true))
	layer := intrinsics.objc_send(Id, effect, "layer")
	if !testing.expect(t, layer != nil) {return}
	child := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("CALayer")), "layer")
	intrinsics.objc_send(nil, layer, "addSublayer:", child)
	color := intrinsics.objc_send(rawptr, bd_solid_backing_color(), "CGColor")
	if !testing.expect(t, color != nil) {return}
	for _ in 0..<2 {
		intrinsics.objc_send(nil, child, "setBackgroundColor:", color)
		testing.expect(t, intrinsics.objc_send(rawptr, child, "backgroundColor") != nil)
		intrinsics.objc_send(nil, effect, "updateLayer")
		testing.expect(t, (intrinsics.objc_send(rawptr, child, "backgroundColor") != nil) == bd_reduced_transparency())
		testing.expect(t, !intrinsics.objc_send(bool, child, "isHidden"))
	}
}
