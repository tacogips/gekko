#+build darwin
package main

// Read-only native inspection for the consumer witness. Nothing here
// mutates the window, activates the application or synthesizes input;
// every fact is read back through Objective-C sends on the live objects
// reached through the public window accessors.

import "base:intrinsics"
import "core:fmt"
import window "../../../window"
import NS "core:sys/darwin/Foundation"

Id :: ^NS.Object

// One literal-selector wrapper per message: objc_send requires a
// constant selector string, so no generic send helper is possible.
is_opaque :: proc(v: Id) -> bool {
	if v == nil {return false}
	return bool(intrinsics.objc_send(bool, v, "isOpaque"))
}

is_hidden :: proc(v: Id) -> bool {
	if v == nil {return false}
	return bool(intrinsics.objc_send(bool, v, "isHidden"))
}

titlebar_transparent :: proc(w_: Id) -> bool {
	if w_ == nil {return false}
	return bool(intrinsics.objc_send(bool, w_, "titlebarAppearsTransparent"))
}

superview_of :: proc(v: Id) -> Id {
	if v == nil {return nil}
	return intrinsics.objc_send(Id, v, "superview")
}

obj_material :: proc(v: Id) -> int {
	if v == nil {return 0}
	return int(intrinsics.objc_send(NS.Integer, v, "material"))
}

obj_blending_mode :: proc(v: Id) -> int {
	if v == nil {return 0}
	return int(intrinsics.objc_send(NS.Integer, v, "blendingMode"))
}

obj_state :: proc(v: Id) -> int {
	if v == nil {return 0}
	return int(intrinsics.objc_send(NS.Integer, v, "state"))
}

subviews_of :: proc(v: Id) -> (first, second: Id, n: int) {
	if v == nil {return nil, nil, 0}
	list := intrinsics.objc_send(Id, v, "subviews")
	if list == nil {return nil, nil, 0}
	n = int(intrinsics.objc_send(NS.UInteger, list, "count"))
	if n > 0 {first = intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(0))}
	if n > 1 {second = intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(1))}
	return
}

// hit_content: probe a clear-region point (top-left margin, outside the
// opaque panel at scene x<24 / y<52), convert it from the content view's
// bounds into its superview's coordinates, then hitTest from there. The
// hit must land on the MTK view even where the scene clear is fractional.
hit_content :: proc(content, view: Id) -> bool {
	if content == nil || view == nil {return false}
	bounds := intrinsics.objc_send(NS.Rect, content, "bounds")
	pt := NS.Point{NS.Float(12), NS.Float(f64(bounds.size.height) - 12)}
	sup := superview_of(content)
	if sup == nil {return false}
	in_super := intrinsics.objc_send(NS.Point, content, "convertPoint:toView:", pt, sup)
	hit := intrinsics.objc_send(Id, content, "hitTest:", in_super)
	return hit == view
}

inspect_session :: proc(a: ^App, w: ^window.Window) -> bool {
	ok := true
	nw := Id(window.native_window(w))
	nv := Id(window.native_view(w))
	if nw == nil || nv == nil {
		a.failed = true
		return false
	}
	snap := window.current_appearance(w)
	exp := expected_surface(a.current)
	note := proc(cond: bool, what: string, ok_: ^bool) {
		if !cond {
			fmt.eprintln("BACKDROP_CONSUMER check failed:", what)
			ok_^ = false
		}
	}
	note(snap.valid, "snapshot valid in draw", &ok)
	note(snap.surface == exp, "snapshot surface matches attempt", &ok)
	note(snap.fallback == .None, "no fallback on this host", &ok)
	note(snap.transparent_titlebar, "snapshot transparent titlebar", &ok)
	note(is_opaque(nw) == (exp == .Opaque), "window opaque flag", &ok)
	note(titlebar_transparent(nw), "native titlebarAppearsTransparent", &ok)
	note(f64(intrinsics.objc_send(f64, nw, "alphaValue")) == 1, "window alphaValue 1", &ok)
	bg: Id = nil
	if nw != nil {bg = intrinsics.objc_send(Id, nw, "backgroundColor")}
	if exp != .Opaque {
		note(bg != nil && f64(intrinsics.objc_send(f64, bg, "alphaComponent")) == 0, "clear window background", &ok)
	}
	// Transmitting surfaces use the alpha subclass (isOpaque false); the
	// default opaque path keeps the original MTK class, whose isOpaque is
	// also false, so window opacity above is the opaque witness.
	if exp != .Opaque {
		note(!is_opaque(nv), "view isOpaque", &ok)
	}
	layer: Id = nil
	if nv != nil {layer = intrinsics.objc_send(Id, nv, "layer")}
	note(layer != nil, "MTK layer exists", &ok)
	if exp != .Opaque && layer != nil {
		note(!is_opaque(layer), "MTK layer nonopaque", &ok)
		note(intrinsics.objc_send(Id, layer, "backgroundColor") == nil, "MTK layer no opaque background", &ok)
	}
	content: Id = nil
	if nw != nil {content = intrinsics.objc_send(Id, nw, "contentView")}
	note(content != nil, "content view installed", &ok)
	switch exp {
	case .Opaque:
		note(content == nv, "direct MTK content", &ok)
	case .Transparent:
		note(content != nil && content != nv, "wrapper root content", &ok)
		first, _, n := subviews_of(content)
		note(n == 1 && first == nv, "root holds only MTK", &ok)
		note(superview_of(nv) == content, "MTK superview is root", &ok)
	case .Blurred:
		note(content != nil && content != nv, "blur wrapper root content", &ok)
		first, second, n := subviews_of(content)
		note(n == 2 && second == nv, "MTK above effect", &ok)
		note(first != nil && first != nv, "effect below MTK", &ok)
		if first != nil {
			note(obj_material(first) == 21, "effect UnderWindowBackground material", &ok)
			note(obj_blending_mode(first) == 0, "effect behind-window blending", &ok)
			note(obj_state(first) == 1, "effect active", &ok)
			note(!is_hidden(first), "effect visible", &ok)
			note(superview_of(first) == content, "effect in root", &ok)
		}
	}
	fr: Id = nil
	if nw != nil {fr = intrinsics.objc_send(Id, nw, "firstResponder")}
	note(fr == nv, "MTK is first responder", &ok)
	hit_ok := hit_content(content, nv)
	a.hit_all = a.hit_all && hit_ok
	note(hit_ok, "content hit test reaches MTK", &ok)
	return ok
}
