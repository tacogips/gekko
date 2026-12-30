#+build darwin
#+private package
package window

// Darwin appearance wiring: capability sampling, token ownership, native
// hierarchy installation checks, live rechecks and downgrades. The portable
// decisions live in `backdrop`; this file owns every native pointer. All of it is private to
// `window`: a token edit or a native release from outside would bypass the owner.

import "base:intrinsics"
import bd "backdrop"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object

// AppKit NSVisualEffectMaterialUnderWindowBackground (macOS 10.14+).
// WindowBackground paints the normal window fill behind the Metal tint.
@(private = "package")
BLUR_MATERIAL :: 21

// ---- capability sampling ---------------------------------------------------------

bd_reduced_transparency :: proc() -> bool {
	cls := intrinsics.objc_find_class("NSWorkspace")
	if cls == nil {return true} // unreadable setting is treated as reduced
	sel := ObjC.sel_registerName("accessibilityDisplayShouldReduceTransparency")
	if class_getInstanceMethod(cls, sel) == nil {return true}
	ws := intrinsics.objc_send(Id, Id(cls), "sharedWorkspace")
	if ws == nil {return true}
	if !bool(intrinsics.objc_send(bool, ws, "respondsToSelector:", sel)) {return true}
	return bool(intrinsics.objc_send(bool, ws, "accessibilityDisplayShouldReduceTransparency"))
}

bd_material_supported :: proc() -> bool {
	cls := intrinsics.objc_find_class("NSVisualEffectView")
	if cls == nil {return false}
	for sel in ([?]cstring{"material", "setMaterial:", "blendingMode", "setBlendingMode:", "state", "setState:"}) {
		if class_getInstanceMethod(cls, ObjC.sel_registerName(sel)) == nil {return false}
	}
	return true
}

bd_sample_visible :: proc(w: ^Window) -> bool {
	win := w.native_state.window
	if win == nil {return false}
	if !bool(intrinsics.objc_send(bool, win, "isVisible")) {return false}
	occ := u64(intrinsics.objc_send(NS.UInteger, win, "occlusionState"))
	return occ & 2 != 0 // AK.WindowOcclusionState.Visible
}

// ---- colors ------------------------------------------------------------------------

bd_clear_color :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSColor")), "clearColor")
}

bd_solid_backing_color :: proc() -> Id {
	cls := Id(intrinsics.objc_find_class("NSColor"))
	c := intrinsics.objc_send(Id, cls, "windowBackgroundColor")
	if c == nil {return nil}
	return intrinsics.objc_send(Id, c, "colorWithAlphaComponent:", f64(1))
}

bd_color_alpha :: proc(c: Id) -> f64 {
	// A missing color fails both the clear (0) and solid (1) checks.
	if c == nil {return -1}
	return f64(intrinsics.objc_send(f64, c, "alphaComponent"))
}

// ---- tokens -------------------------------------------------------------------------

bd_token_push :: proc(w: ^Window, tok: bd.Token) {
	ns := &w.native_state
	if ns.n_tokens < len(ns.tokens) {
		ns.tokens[ns.n_tokens] = tok
		ns.n_tokens += 1
	}
}

bd_token_pop :: proc(w: ^Window) -> (bd.Token, bool) {
	ns := &w.native_state
	if ns.n_tokens == 0 {return .Window, false}
	ns.n_tokens -= 1
	return ns.tokens[ns.n_tokens], true
}

bd_has_token :: proc(w: ^Window, tok: bd.Token) -> bool {
	ns := &w.native_state
	for i in 0 ..< ns.n_tokens {
		if ns.tokens[i] == tok {return true}
	}
	return false
}

// Removes one token wherever it sits (content is normally on top).
bd_token_remove :: proc(w: ^Window, tok: bd.Token) {
	ns := &w.native_state
	for i in 0 ..< ns.n_tokens {
		if ns.tokens[i] == tok {
			for j in i + 1 ..< ns.n_tokens {
				ns.tokens[j - 1] = ns.tokens[j]
			}
			ns.n_tokens -= 1
			return
		}
	}
}

bd_held_count :: proc(w: ^Window) -> int {
	return w.native_state.n_tokens
}

// ---- layer ---------------------------------------------------------------------------

bd_view_layer :: proc(w: ^Window) -> Id {
	v := w.native_state.view
	if v == nil {return nil}
	return intrinsics.objc_send(Id, v, "layer")
}

// The MTK layer stays nonopaque with no opaque background for every
// transmitting plan and for an initial fallback over the solid backing.
bd_layer_must_be_nonopaque :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	return ns.plan_surface != .Opaque || w.config.appearance.surface != .Opaque || w.appearance.surface != .Opaque
}

bd_apply_layer_flags :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	if bd_layer_must_be_nonopaque(w) && ns.view != nil {
		intrinsics.objc_send(nil, ns.view, "setWantsLayer:", bool(true))
	}
	layer := bd_view_layer(w)
	if layer == nil {return false}
	ns.layer_id = rawptr(layer)
	if bd_layer_must_be_nonopaque(w) {
		intrinsics.objc_send(nil, layer, "setOpaque:", bool(false))
		intrinsics.objc_send(nil, layer, "setBackgroundColor:", rawptr(nil))
		if bool(intrinsics.objc_send(bool, layer, "isOpaque")) {return false}
		if intrinsics.objc_send(Id, layer, "backgroundColor") != nil {return false}
	}
	return true
}

// ---- window chrome --------------------------------------------------------------------

bd_set_window_backing :: proc(w: ^Window, opaque: bool, bg: Id) -> bool {
	win := w.native_state.window
	if win == nil || bg == nil {return false}
	intrinsics.objc_send(nil, win, "setOpaque:", opaque)
	intrinsics.objc_send(nil, win, "setBackgroundColor:", bg)
	return true
}

bd_apply_solid_backing :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	if ns.window == nil {return false}
	if !bd_set_window_backing(w, true, bd_solid_backing_color()) {return false}
	intrinsics.objc_send(nil, ns.window, "setTitlebarAppearsTransparent:", bool(false))
	if ns.effect != nil {
		intrinsics.objc_send(nil, ns.effect, "setHidden:", bool(true))
	}
	return bd_apply_layer_flags(w)
}

bd_subviews :: proc(v: Id) -> (first, second: Id, n: int) {
	if v == nil {return nil, nil, 0}
	list := intrinsics.objc_send(Id, v, "subviews")
	if list == nil {return nil, nil, 0}
	n = int(intrinsics.objc_send(NS.UInteger, list, "count"))
	if n > 0 {first = intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(0))}
	if n > 1 {second = intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(1))}
	return
}

// Root hit tests must reach the MTK view even where the scene clear is
// fractional (NSView hit testing ignores alpha). The test point is taken
// in root bounds coordinates and converted to the superview's
// coordinates, which is what root->hitTest: expects.
bd_hit_reaches_view :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	root: Id = Id(ns.view)
	if container := side_native_root(w); container != nil do root = container
	if root == nil || ns.view == nil {return false}
	bounds := intrinsics.objc_send(NS.Rect, root, "bounds")
	if bounds.size.width <= 0 || bounds.size.height <= 0 {return false}
	pt := NS.Point{NS.Float(f64(bounds.size.width) / 2), NS.Float(f64(bounds.size.height) / 2)}
	if w.side.layout.fits {
		l := w.side.layout
		lef, wid := l.content.x, l.content.w
		if w.side.config.overlay {
			if w.side.config.edge == .Right {wid = l.divider.x} else {lef = l.divider.x + l.divider.w; wid -= lef}
		}
		if wid <= 0 do return true // overlay can leave no uncovered content point
		pt.x = NS.Float(lef + wid / 2)
	}
	sup := intrinsics.objc_send(Id, root, "superview")
	if sup == nil {return false}
	in_super := intrinsics.objc_send(NS.Point, root, "convertPoint:toView:", pt, sup)
	hit := intrinsics.objc_send(Id, root, "hitTest:", in_super)
	return hit == Id(ns.view) || hit != nil && (w.side.opened || w.side.pane != nil || w.text_subviews) && intrinsics.objc_send(bool, hit, "isDescendantOf:", ns.view)
}

// Verifies the live hierarchy and properties for an effective appearance.
bd_verify :: proc(w: ^Window, eff: Appearance) -> bool {
	ns := &w.native_state
	win := ns.window
	if win == nil || ns.view == nil {return false}
	transmitting := eff.surface != .Opaque
	win_opaque := bool(intrinsics.objc_send(bool, win, "isOpaque"))
	if transmitting {
		if win_opaque {return false}
		if bd_color_alpha(intrinsics.objc_send(Id, win, "backgroundColor")) != 0 {return false}
	} else if ns.plan_surface != .Opaque || w.config.appearance.surface != .Opaque {
		// Initial fallback or live downgrade over forced solid backing.
		if !win_opaque {return false}
		if bd_color_alpha(intrinsics.objc_send(Id, win, "backgroundColor")) != 1 {return false}
	}
	if f64(intrinsics.objc_send(f64, win, "alphaValue")) != 1 {return false}
	titlebar := bool(intrinsics.objc_send(bool, win, "titlebarAppearsTransparent"))
	if titlebar != eff.transparent_titlebar {return false}
	if bd_layer_must_be_nonopaque(w) {
		layer := bd_view_layer(w)
		if layer == nil {return false}
		if bool(intrinsics.objc_send(bool, layer, "isOpaque")) {return false}
		if intrinsics.objc_send(Id, layer, "backgroundColor") != nil {return false}
	}
	if !bd_hit_reaches_view(w) {return false}
	content := intrinsics.objc_send(Id, win, "contentView")
	extra := 0
	if p := w.side.pane; p != nil && p.side.native.divider != nil {
		root := side_native_root(w)
		if intrinsics.objc_send(Id, p.side.native.divider, "superview") != root ||
		   intrinsics.objc_send(Id, p.native_state.view, "superview") != root {return false}
		extra = 2
	}
	if ns.plan_surface == .Opaque {
		if root := w.side.native.container; root != nil {
			first, _, n := bd_subviews(root)
			if content != root || first != Id(ns.view) || n != 1 + extra do return false
		} else if content != Id(ns.view) {return false}
	} else {
		if content != ns.root {return false}
		if intrinsics.objc_send(Id, ns.view, "superview") != ns.root {return false}
		first, second, n := bd_subviews(ns.root)
		if ns.plan_surface == .Blurred {
			if n != 2 + extra || first != ns.effect || second != Id(ns.view) {return false}
			if ns.effect == nil {return false}
			if eff.surface == .Blurred {
				if bool(intrinsics.objc_send(bool, ns.effect, "isHidden")) {return false}
				if int(intrinsics.objc_send(NS.Integer, ns.effect, "material")) != BLUR_MATERIAL {return false}
				if int(intrinsics.objc_send(NS.Integer, ns.effect, "blendingMode")) != 0 {return false}
				if int(intrinsics.objc_send(NS.Integer, ns.effect, "state")) != 1 {return false}
			} else {
				if !bool(intrinsics.objc_send(bool, ns.effect, "isHidden")) {return false}
			}
		} else {
			if n != 1 + extra || first != Id(ns.view) {return false}
		}
	}
	return true
}

// Install-time verification against the private candidate.
bd_verify_install :: proc(w: ^Window) -> bool {
	return bd_verify(w, w.native_state.candidate)
}

// ---- live recheck -----------------------------------------------------------------------

bd_live_fail :: proc(w: ^Window) {
	window_fail(w, .View, "appearance invariant failed")
	if ns := &w.native_state; ns.window != nil {
		intrinsics.objc_send(nil, ns.window, "orderOut:", Id(nil))
	}
}

// Rechecks reduced transparency, layer identity and native flags. A needed
// downgrade first supplies opaque backing and hides the effect, then the
// target appearance is verified against the live native state before
// either snapshot is published; a verification failure retains the last
// verified result and stops through bd_live_fail. Simultaneous downgrade
// and layer replacement coalesce into one Waiting-aware invalidation.
bd_recheck_ex :: proc(w: ^Window, changed: ^bool) -> bool {
	if changed != nil {changed^ = false}
	if w == nil || !w.appearance.valid || w.side.host != nil {return true}
	ns := &w.native_state
	if ns.in_appearance {return true}
	ns.in_appearance = true
	defer ns.in_appearance = false
	reduced := bd_reduced_transparency()
	next := bd.refresh(w.appearance, reduced)
	appearance_changed := next != w.appearance
	layer := bd_view_layer(w)
	if ns.view != nil && layer == nil {
		bd_live_fail(w)
		return false
	}
	// Only a non-nil prior identity can be replaced; an unseeded layer
	// (default opaque path) is seeded silently, never invalidated.
	layer_replaced := layer != nil && ns.layer_id != nil && rawptr(layer) != ns.layer_id
	if appearance_changed {
		if !bd_apply_solid_backing(w) {
			bd_live_fail(w)
			return false
		}
	}
	if layer_replaced {
		if !bd_apply_layer_flags(w) {
			bd_live_fail(w)
			return false
		}
	}
	effective := w.appearance
	if appearance_changed {effective = next}
	if !bd_verify(w, effective) {
		bd_live_fail(w)
		return false
	}
	if layer != nil && ns.layer_id == nil {ns.layer_id = rawptr(layer)}
	if appearance_changed {
		window_publish_verified_appearance(w, next)
	}
	if appearance_changed || layer_replaced {
		if changed != nil {changed^ = true}
		window_appearance_invalidate(w)
	}
	return true
}

bd_recheck :: proc(w: ^Window) -> bool {
	return bd_recheck_ex(w, nil)
}

bd_front_recheck :: proc(w: ^Window) -> bool {
	return bd_recheck(w)
}

bd_geometry_recheck :: proc(w: ^Window) {
	if w != nil && w.appearance.valid {
		bd_recheck(w)
	}
}

// A bound live session is required; pre-seed notifications arriving
// during fronting (before window_seed_visibility) are ignored. The
// cached bit is updated before any revalidation or scheduling so
// reentrant repeats coalesce, and a failed recheck (which stops the
// session) marks nothing stale and schedules nothing.
bd_occlusion :: proc(w: ^Window) {
	if w == nil || w.phase != .Live || w.stopped || !w.native_state.bound {return}
	ns := &w.native_state
	if !ns.vis_seeded {return}
	now := bd_sample_visible(w)
	edge := bd.visibility_transition(ns.vis_seeded, ns.vis_cached, now)
	ns.vis_cached = now
	if edge == .Rising && w.appearance.valid {
		changed := false
		if !bd_recheck_ex(w, &changed) {return}
		if w.stopped || w.phase != .Live {return}
		w.metrics_stale = true
		if !changed {window_appearance_invalidate(w)}
	}
}

bd_health_recheck :: proc(w: ^Window) {
	if w == nil || w.phase != .Live || w.stopped || !w.native_state.bound || !w.appearance.valid {return}
	ns := &w.native_state
	if !ns.vis_seeded {return}
	now := bd_sample_visible(w)
	edge := bd.visibility_transition(ns.vis_seeded, ns.vis_cached, now)
	ns.vis_cached = now
	if edge == .Rising {
		changed := false
		if !bd_recheck_ex(w, &changed) {return}
		if w.stopped || w.phase != .Live {return}
		w.metrics_stale = true
		if !changed {window_appearance_invalidate(w)}
		return
	}
	bd_recheck(w)
}

// ---- token release ------------------------------------------------------------------------

bd_release_one :: proc(w: ^Window, tok: bd.Token) {
	ns := &w.native_state
	switch tok {
	case .Content:
		if ns.window != nil {
			intrinsics.objc_send(nil, ns.window, "setContentView:", Id(nil))
		}
	case .Metal_Parent:
		if ns.view != nil {
			intrinsics.objc_send(nil, ns.view, "removeFromSuperview")
		}
	case .Effect_Parent:
		if ns.effect != nil {
			intrinsics.objc_send(nil, ns.effect, "removeFromSuperview")
		}
	case .Effect:
		if ns.effect != nil {
			ns.effect->release()
			ns.effect = nil
		}
	case .Root:
		if ns.root != nil {
			ns.root->release()
			ns.root = nil
		}
	case .Metal:
		if ns.view != nil {
			unbind_view(ns.view)
			ns.view->release()
			ns.view = nil
			ns.layer_id = nil
		}
	case .Window:
		if ns.window != nil {
			intrinsics.objc_send(nil, ns.window, "setDelegate:", Id(nil))
			if !ns.native_close_issued && !w.native_closed {
				ns.window->close()
				ns.native_close_issued = true
			}
			ns.window->release()
			ns.window = nil
		}
		ns.vis_seeded = false
		ns.vis_cached = false
		ns.candidate = {}
	}
}

// Pops and releases the exact remaining prefix in reverse order.
bd_release_tokens :: proc(w: ^Window) {
	for {
		tok, ok := bd_token_pop(w)
		if !ok {break}
		bd_release_one(w, tok)
	}
}
