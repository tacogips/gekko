#+build darwin
package fixture

// Darwin adapter: every native pointer lives in this file and in
// fixture.odin's retained drawable/timer. All Objective-C access goes
// through literal-selector sends on borrowed public window accessors, so
// no generated-binding signature is load-bearing. Main thread only;
// callers in fixture.odin validate that before any send.

import "base:intrinsics"
import win "../"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import pol "policy"

@(private)
Id :: ^NS.Object

@(private)
to_id :: proc(p: rawptr) -> Id {
	return (^NS.Object)(p)
}

// objc_send requires a constant selector string, so every send below
// names its selector literally at the call site.
@(private)
id_device_description :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "deviceDescription")
}

@(private)
id_screen :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "screen")
}

@(private)
id_window :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "window")
}

@(private)
id_content_view :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "contentView")
}

@(private)
id_current_drawable :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "currentDrawable")
}

@(private)
id_texture :: proc(o: Id) -> Id {
	if o == nil {return nil}
	return intrinsics.objc_send(Id, o, "texture")
}

@(private)
f64_backing_scale_factor :: proc(o: Id) -> f64 {
	if o == nil {return 0}
	return f64(intrinsics.objc_send(f64, o, "backingScaleFactor"))
}

@(private)
bool_is_visible :: proc(o: Id) -> bool {
	if o == nil {return false}
	return bool(intrinsics.objc_send(bool, o, "isVisible"))
}

@(private)
bool_is_miniaturized :: proc(o: Id) -> bool {
	if o == nil {return false}
	return bool(intrinsics.objc_send(bool, o, "isMiniaturized"))
}

@(private)
uint_count :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "count")
}

@(private)
uint_autoresizing_mask :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "autoresizingMask")
}

// MTKView.autoResizeDrawable. Guarded by respondsToSelector so a view
// without the property reports (false, false) instead of throwing.
@(private)
bool_auto_resize_drawable :: proc(o: Id) -> (bool, bool) {
	if o == nil || !responds(o, "autoResizeDrawable") {
		return false, false
	}
	return bool(intrinsics.objc_send(bool, o, "autoResizeDrawable")), true
}

@(private)
uint_occlusion_state :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "occlusionState")
}

@(private)
uint_width :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "width")
}

@(private)
uint_height :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "height")
}

@(private)
uint_style_mask :: proc(o: Id) -> NS.UInteger {
	if o == nil {return 0}
	return intrinsics.objc_send(NS.UInteger, o, "styleMask")
}

@(private)
rect_frame :: proc(o: Id) -> NS.Rect {
	if o == nil {return {}}
	return intrinsics.objc_send(NS.Rect, o, "frame")
}

@(private)
rect_visible_frame :: proc(o: Id) -> NS.Rect {
	if o == nil {return {}}
	return intrinsics.objc_send(NS.Rect, o, "visibleFrame")
}

@(private)
rect_bounds :: proc(o: Id) -> NS.Rect {
	if o == nil {return {}}
	return intrinsics.objc_send(NS.Rect, o, "bounds")
}

@(private)
size_drawable_size :: proc(o: Id) -> NS.Size {
	if o == nil {return {}}
	return intrinsics.objc_send(NS.Size, o, "drawableSize")
}

@(private)
responds :: proc(o: Id, name: cstring) -> bool {
	if o == nil {
		return false
	}
	sel := ObjC.sel_registerName(name)
	if sel == nil {
		return false
	}
	return bool(intrinsics.objc_send(bool, o, "respondsToSelector:", sel))
}

@(private)
retain_id :: proc(o: Id) {
	if o != nil {
		intrinsics.objc_send(Id, o, "retain")
	}
}

@(private)
release_id :: proc(o: Id) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
	}
}

@(private)
to_rect :: proc(r: NS.Rect) -> pol.Rect {
	return pol.Rect{x = f64(r.origin.x), y = f64(r.origin.y), w = f64(r.size.width), h = f64(r.size.height)}
}

@(private)
from_rect :: proc(r: pol.Rect) -> NS.Rect {
	return NS.Rect {
		origin = NS.Point{NS.Float(r.x), NS.Float(r.y)},
		size = NS.Size{NS.Float(r.w), NS.Float(r.h)},
	}
}

// The NSScreenNumber key. Allocated once per transaction by the caller,
// retained in Fixture.key_string, released on terminal/close. A nil
// argument allocates a temporary balanced within this call.
@(private)
screen_number :: proc(screen: Id, key: Id) -> (i64, bool) {
	if screen == nil {
		return 0, false
	}
	desc := id_device_description(screen)
	if desc == nil {
		return 0, false
	}
	owned_key: Id = nil
	k := key
	if k == nil {
		ks := NS.String.alloc()->initWithOdinString("NSScreenNumber")
		if ks == nil {
			return 0, false
		}
		owned_key = to_id(rawptr(ks))
		k = owned_key
	}
	defer release_id(owned_key)
	num := intrinsics.objc_send(Id, desc, "objectForKey:", k)
	if num == nil || !responds(num, "integerValue") {
		return 0, false
	}
	return i64(intrinsics.objc_send(NS.Integer, num, "integerValue")), true
}

@(private)
make_key_string :: proc() -> Id {
	ks := NS.String.alloc()->initWithOdinString("NSScreenNumber")
	if ks == nil {
		return nil
	}
	return to_id(rawptr(ks))
}

// Enumerate NSScreen into fixed caller storage. Screens beyond the
// buffer make the enumeration incomplete (reported via count > len
// handling in the caller, which fails closed).
@(private)
collect_screens :: proc(key: Id, out: []pol.Screen_Info) -> int {
	cls := intrinsics.objc_find_class("NSScreen")
	if cls == nil {
		return 0
	}
	list := intrinsics.objc_send(Id, Id(cls), "screens")
	if list == nil {
		return 0
	}
	n := int(uint_count(list))
	for i in 0 ..< min(n, len(out)) {
		scr := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		info := pol.Screen_Info{frame = to_rect(rect_frame(scr)), visible = to_rect(rect_visible_frame(scr))}
		if id, ok := screen_number(scr, key); ok {
			info.id = id
			bf := f64_backing_scale_factor(scr)
			if sc, ok2 := pol.decode_scale(bf); ok2 {
				info.backing = i64(sc)
				info.backing_ok = true
			}
		}
		out[i] = info
	}
	return n
}

// Live native snapshot of the borrowed window/view, by value only.
@(private)
Native_Snap :: struct {
	win_ptr:      rawptr,
	view_ptr:     rawptr,
	frame:        pol.Rect,
	screen_id:    i64,
	screen_ok:    bool,
	backing:      f64,
	bounds:       pol.Rect,
	bounds_ok:    bool,
	drawable_w:   f64,
	drawable_h:   f64,
	autoresize:   NS.UInteger,
	auto_resize:  bool, // MTKView.autoResizeDrawable (saved auto sizing state)
	auto_ok:      bool, // autoResizeDrawable was queryable
	visible:      bool,
	occluded:     bool, // true when the Visible occlusion bit is clear
	mini:         bool,
	fullscreen:   bool,
	hierarchy_ok: bool,
}

@(private)
FULLSCREEN_MASK :: NS.UInteger(1 << 14)
@(private)
OCCLUSION_VISIBLE :: NS.UInteger(2)

@(private)
snapshot_native :: proc(w: ^win.Window, key: Id) -> Native_Snap {
	snap: Native_Snap
	nw := win.native_window(w)
	nv := win.native_view(w)
	if nw == nil || nv == nil {
		return snap
	}
	snap.win_ptr = rawptr(nw)
	snap.view_ptr = rawptr(nv)
	win_id := to_id(rawptr(nw))
	view_id := to_id(rawptr(nv))
	snap.frame = to_rect(rect_frame(win_id))
	scr := id_screen(win_id)
	if scr != nil {
		snap.screen_id, snap.screen_ok = screen_number(scr, key)
	}
	snap.backing = f64_backing_scale_factor(win_id)
	b := rect_bounds(view_id)
	snap.bounds = to_rect(b)
	snap.bounds_ok = pol.rect_finite(snap.bounds)
	ds := size_drawable_size(view_id)
	snap.drawable_w = f64(ds.width)
	snap.drawable_h = f64(ds.height)
	snap.autoresize = uint_autoresizing_mask(view_id)
	snap.auto_resize, snap.auto_ok = bool_auto_resize_drawable(view_id)
	snap.visible = bool_is_visible(win_id)
	snap.occluded = (uint_occlusion_state(win_id) & OCCLUSION_VISIBLE) == 0
	snap.mini = bool_is_miniaturized(win_id)
	snap.fullscreen = (uint_style_mask(win_id) & FULLSCREEN_MASK) != 0
	// Hierarchy: the view's window is this window and the view descends
	// from the content view (either the view itself or a wrapper root).
	view_win := id_window(view_id)
	content := id_content_view(win_id)
	hier := view_win == win_id && content != nil
	if hier && content != view_id {
		hier = bool(intrinsics.objc_send(bool, view_id, "isDescendantOf:", content))
	}
	snap.hierarchy_ok = hier
	return snap
}

// Backing-converted size of the view bounds rect, decoded by the caller.
@(private)
backing_size :: proc(w: ^win.Window) -> NS.Size {
	nw := win.native_window(w)
	nv := win.native_view(w)
	if nw == nil || nv == nil {
		return {}
	}
	bounds := intrinsics.objc_send(NS.Rect, to_id(rawptr(nv)), "bounds")
	converted := intrinsics.objc_send(NS.Rect, to_id(rawptr(nw)), "convertRectToBacking:", bounds)
	return converted.size
}

@(private)
set_frame :: proc(w: ^win.Window, frame: pol.Rect) {
	nw := win.native_window(w)
	if nw == nil {
		return
	}
	intrinsics.objc_send(nil, to_id(rawptr(nw)), "setFrame:display:animate:", from_rect(frame), bool(true), bool(false))
}

@(private)
current_drawable :: proc(w: ^win.Window) -> Id {
	nv := win.native_view(w)
	if nv == nil {
		return nil
	}
	return id_current_drawable(to_id(rawptr(nv)))
}

@(private)
drawable_texture :: proc(d: Id) -> Id {
	return id_texture(d)
}

@(private)
texture_extent :: proc(tex: Id) -> (u64, u64, bool) {
	if tex == nil {
		return 0, 0, false
	}
	return u64(uint_width(tex)), u64(uint_height(tex)), true
}

@(private)
attachment_texture :: proc(pass: ^MTL.RenderPassDescriptor) -> Id {
	if pass == nil {
		return nil
	}
	att := pass->colorAttachments()->object(0)->texture()
	if att == nil {
		return nil
	}
	return to_id(rawptr(att))
}

@(private)
presented_time_supported :: proc(d: Id) -> bool {
	return responds(d, "presentedTime")
}

@(private)
presented_time :: proc(d: Id) -> f64 {
	if d == nil {return 0}
	// Missing presentation evidence fails closed (0 is never a valid
	// presented time) instead of sending an unchecked selector.
	if !responds(d, "presentedTime") {return 0}
	return f64(intrinsics.objc_send(f64, d, "presentedTime"))
}

@(private)
send_invalidate :: proc(o: Id) {
	if o != nil {
		intrinsics.objc_send(nil, o, "invalidate")
	}
}

@(private)
main_thread :: proc() -> bool {
	return bool(NS.Thread.isMainThreadStatic())
}
