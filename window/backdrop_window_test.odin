#+test
package window

import "base:intrinsics"
import "core:testing"
import ime "../ime"
import gm "../metal"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

BProbe :: struct {
	draw_snap:  Appearance,
	close_snap: Appearance,
	closes:     int,
}

b_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	return true
}

b_draw :: proc(w: ^Window, user: rawptr, f: Frame) -> bool {
	(^BProbe)(user).draw_snap = current_appearance(w)
	return true
}

b_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^BProbe)(user)
	p.closes += 1
	p.close_snap = current_appearance(w)
}

b_hooks :: proc() -> Hooks {
	return Hooks{init = b_init, draw = b_draw, close = b_close}
}

b_config :: proc(f: ^Fake, surf: Surface, title: bool) -> Config {
	return Config {
		title      = "backdrop-test",
		width      = 360,
		height     = 220,
		backend    = &f.b,
		appearance = {surface = surf, transparent_titlebar = title},
	}
}

b_go_live :: proc(w: ^Window, f: ^Fake, p: ^BProbe, surf: Surface) -> bool {
	if !window_begin(w, b_config(f, surf, true), b_hooks(), p, &f.b) {return false}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

@(test)
backdrop_unknown_surface_rejected_before_acquisition :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	cfg := b_config(&f, Surface(9), true)
	testing.expect(t, !window_begin(&w, cfg, b_hooks(), &p, &f.b))
	testing.expect_value(t, w.failure, Failure.Bad_Config)
	testing.expect_value(t, w.acquired, Slots{})
	testing.expect(t, !current_appearance(&w).valid)
	testing.expect(t, current_appearance(nil) == Appearance{}, "nil snapshot invalid")
	res := window_result(&w)
	testing.expect(t, !res.appearance.valid)
}

@(test)
backdrop_fake_publication_modes_and_fallbacks :: proc(t: ^testing.T) {
	// Opaque zero configuration publishes a valid solid snapshot.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, .Opaque))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .None && snap.transparent_titlebar)
		testing.expect(t, finish(&w))
		res := window_result(&w)
		testing.expect(t, res.appearance.valid && res.appearance.surface == .Opaque)
		testing.expect(t, !current_appearance(&w).valid) // live cleared, result kept
	}
	// Transparent and blurred publish their surfaces.
	for surf in ([2]Surface{.Transparent, .Blurred}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.complete_on_commit = 1
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, surf))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == surf && snap.fallback == .None)
		window_frame_cycle(&w)
		testing.expect(t, p.draw_snap.valid && p.draw_snap.surface == surf)
		testing.expect(t, finish(&w))
		testing.expect(t, p.closes == 1 && p.close_snap.valid && p.close_snap.surface == surf)
		res := window_result(&w)
		testing.expect(t, res.appearance.valid && res.appearance.surface == surf)
	}
	// Reduced transparency falls back to solid with chrome off.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced = true
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar)
		testing.expect(t, finish(&w))
	}
	// Unsupported material falls back the same way, with its own reason.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.material_supported = false
		p := BProbe{}
		w: Window
		testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
		snap := current_appearance(&w)
		testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Unsupported_Material)
		testing.expect(t, finish(&w))
		// Transparent is unaffected by material support.
		f2: Fake
		fake_init(&f2)
		defer fake_destroy(&f2)
		f2.material_supported = false
		p2 := BProbe{}
		w2: Window
		testing.expect(t, b_go_live(&w2, &f2, &p2, .Transparent))
		testing.expect_value(t, current_appearance(&w2).surface, Surface.Transparent)
		testing.expect(t, finish(&w2))
	}
}

@(test)
backdrop_tracking_failure_never_publishes :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.fail_tracking = true
	p := BProbe{}
	w: Window
	testing.expect(t, window_begin(&w, b_config(&f, .Blurred, true), b_hooks(), &p, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect_value(t, w.failure, Failure.Delegate)
	testing.expect(t, !w.init_entered)
	testing.expect(t, !current_appearance(&w).valid)
	testing.expect(t, finish(&w))
	testing.expect_value(t, f.counts[.Close_Native], 1) // exactly one disconnect close
	testing.expect_value(t, p.closes, 0) // init never entered, no close hook
	res := window_result(&w)
	testing.expect(t, !res.appearance.valid)
	testing.expect_value(t, res.failure, Failure.Delegate)
}

@(test)
backdrop_later_failure_keeps_last_appearance :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	window_fail(&w, .Timer, "simulated later failure")
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect_value(t, res.failure, Failure.Timer)
	testing.expect(t, res.appearance.valid && res.appearance.surface == .Blurred)
	testing.expect(t, !current_appearance(&w).valid)
}

@(test)
backdrop_downgrade_clean_and_waiting :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	w.dirty = false
	before := f.counts[.Display]
	// Unchanged sampling adds nothing.
	testing.expect(t, !window_apply_appearance_refresh(&w, false))
	testing.expect_value(t, f.counts[.Display], before)
	// Clean downgrade publishes and requests display once.
	testing.expect(t, window_apply_appearance_refresh(&w, true))
	snap := current_appearance(&w)
	testing.expect(t, snap.valid && snap.surface == .Opaque && snap.fallback == .Reduced_Transparency && !snap.transparent_titlebar)
	testing.expect_value(t, f.counts[.Display], before + 1)
	// Sticky: neither repeat nor clearing re-enables.
	testing.expect(t, !window_apply_appearance_refresh(&w, true))
	testing.expect(t, !window_apply_appearance_refresh(&w, false))
	testing.expect_value(t, current_appearance(&w).surface, Surface.Opaque)
	testing.expect(t, finish(&w))
}

@(test)
backdrop_waiting_preserved_by_downgrade_layer_and_visibility :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Transparent))
	w.dirty = false
	w.frame_deferral = .Waiting
	before := f.counts[.Display]
	testing.expect(t, window_apply_appearance_refresh(&w, true))
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty)
	testing.expect(t, !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], before)
	snap := current_appearance(&w)
	testing.expect(t, snap.surface == .Opaque && snap.fallback == .Reduced_Transparency)
	// Layer replacement while Waiting.
	w.dirty = false
	window_layer_replaced(&w)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, w.dirty && !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], before)
	// Explicit wake clears Waiting under the existing rules, one display.
	w.frame_deferral = .None
	window_layer_replaced(&w)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, finish(&w))
}

@(test)
backdrop_visibility_edges_coalesce :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := BProbe{}
	w: Window
	testing.expect(t, b_go_live(&w, &f, &p, .Blurred))
	// Front seeded visible=true.
	testing.expect(t, w.native_state.vis_seeded && w.native_state.vis_cached)
	w.dirty = false
	before := f.counts[.Display]
	window_visibility_sampled(&w, true) // unchanged
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, false) // falling: recorded, no schedule
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, false) // duplicate falling
	testing.expect_value(t, f.counts[.Display], before)
	window_visibility_sampled(&w, true) // rising: stale + one display
	testing.expect(t, w.metrics_stale)
	testing.expect_value(t, f.counts[.Display], before + 1)
	window_visibility_sampled(&w, true) // duplicate rising coalesced
	testing.expect_value(t, f.counts[.Display], before + 1)
	// Rising while Waiting: dirty only for scheduling, stale retained.
	w.metrics_stale = false
	w.dirty = false
	w.frame_deferral = .Waiting
	window_visibility_sampled(&w, false)
	window_visibility_sampled(&w, true)
	testing.expect(t, w.metrics_stale && w.dirty)
	testing.expect_value(t, w.frame_deferral, Frame_Deferral.Waiting)
	testing.expect(t, !w.deferred_display)
	testing.expect_value(t, f.counts[.Display], before + 1)
	testing.expect(t, finish(&w))
}

// ---- alpha-capable subclass and IME ------------------------------------------------

ime_adapter :: proc(cls: NS.Class) -> bool {
	return ime.install(cls) == .None
}

bd_imp_accepts :: proc(cls: NS.Class) -> rawptr {
	m := class_getInstanceMethod(cls, intrinsics.objc_find_selector("acceptsFirstResponder"))
	if m == nil {return nil}
	return method_getImplementation(m)
}

bd_imp_key_down :: proc(cls: NS.Class) -> rawptr {
	m := class_getInstanceMethod(cls, intrinsics.objc_find_selector("keyDown:"))
	if m == nil {return nil}
	return method_getImplementation(m)
}

@(test)
backdrop_alpha_text_client_class_ime_round_trip :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	base, err := build_view_class(.Text_Client, ime_adapter, "GekkoTestAlphaBaseView")
	testing.expect_value(t, err, Class_Error.None)
	if base == nil {return}
	alpha, aerr := alpha_view_class_for(base, .Text_Client, ime_adapter)
	testing.expect_value(t, aerr, Class_Error.None)
	testing.expect(t, alpha != nil && alpha != base)
	if alpha == nil {return}
	testing.expect_value(t, class_getSuperclass(alpha), base)
	again, _ := alpha_view_class_for(base, .Text_Client, ime_adapter)
	testing.expect_value(t, again, alpha) // cached, registered once

	obj := ObjC.class_createInstance(alpha, 0)
	testing.expect(t, obj != nil)
	if obj == nil {return}
	defer ObjC.object_dispose(obj)
	testing.expect_value(t, ObjC.object_getClass((ObjC.id)(obj)), alpha)
	proto := objc_getProtocol("NSTextInputClient")
	testing.expect(t, proto != nil)
	testing.expect(t, class_conformsToProtocol(base, proto))
	testing.expect(t, class_conformsToProtocol(alpha, proto)) // exact-class check in ime
	// The protocol is adopted directly on the subclass, not only inherited.
	{
		cnt: uint
		list := class_copyProtocolList(alpha, &cnt)
		direct := false
		for i in 0 ..< int(cnt) {
			if rawptr(list[i]) == proto {direct = true}
		}
		if list != nil {bd_free(rawptr(list))}
		testing.expect(t, direct)
	}
	// Inherited implementations are identical to the base's.
	testing.expect(t, bd_imp_accepts(alpha) == bd_imp_accepts(base), "identical acceptsFirstResponder IMP")
	testing.expect(t, bd_imp_key_down(alpha) == bd_imp_key_down(base), "identical keyDown IMP")
	// Only isOpaque is overridden locally.
	testing.expect(t, !bool(intrinsics.objc_send(bool, (^NS.Object)(obj), "isOpaque")))
	// Inherited session ivar plus a full ime attach round-trip.
	sess: ime.Session
	testing.expect_value(t, ime.session_init(&sess, "", 0, 0, {}, nil), ime.Error.None)
	defer ime.session_destroy(&sess)
	testing.expect_value(t, ime.attach(obj, &sess), ime.Attach_Error.None)
	testing.expect_value(t, ime.bound_session(obj), &sess)
	testing.expect_value(t, ime.detach(obj), ime.Error.None)
	testing.expect(t, ime.bound_session(obj) == nil)
}

@(test)
backdrop_alpha_requires_text_client_conformance :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	base, err := build_view_class(.Normal, nil, "GekkoTestAlphaNormalBase")
	testing.expect_value(t, err, Class_Error.None)
	if base == nil {return}
	cls, aerr := build_alpha_view_class(base, .Text_Client, "GekkoTestAlphaFailView")
	testing.expect(t, aerr != Class_Error.None)
	testing.expect(t, cls == nil)
	testing.expect(t, ObjC.objc_lookUpClass("GekkoTestAlphaFailView") == nil) // disposed, never registered
	// The same base in Normal mode builds a valid alpha subclass.
	alpha, nerr := alpha_view_class_for(base, .Normal, nil)
	testing.expect_value(t, nerr, Class_Error.None)
	testing.expect(t, alpha != nil && alpha != base)
}
