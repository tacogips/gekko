#+build darwin
package gekko_overlay

// AppKit / CoreGraphics / QuartzCore implementation of the non-activating overlay panel.
// Main thread only. Works with or without a running NSApplication run loop.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:mem"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import objc_lib "system:objc"
foreign import system_lib "system:System.framework"
foreign import appkit_lib "system:AppKit.framework"
foreign import quartz_lib "system:QuartzCore.framework"

@(private = "file", default_calling_convention = "c")
foreign objc_lib {
	class_addIvar :: proc(cls: NS.Class, name: cstring, size: uint, alignment: u8, types: cstring) -> bool ---
	class_getInstanceVariable :: proc(cls: NS.Class, name: cstring) -> rawptr ---
	class_getInstanceSize :: proc(cls: NS.Class) -> uint ---
	class_getInstanceMethod :: proc(cls: NS.Class, sel: NS.SEL) -> rawptr ---
	class_getSuperclass :: proc(cls: NS.Class) -> NS.Class ---
	method_getImplementation :: proc(m: rawptr) -> rawptr ---
	ivar_getOffset :: proc(iv: rawptr) -> int ---
	object_getClass :: proc(obj: rawptr) -> NS.Class ---
	objc_setAssociatedObject :: proc(obj: rawptr, key: rawptr, value: rawptr, policy: uint) ---
}

@(private = "file", default_calling_convention = "c")
foreign system_lib {
	pthread_main_np :: proc() -> i32 ---
	dlsym :: proc(handle: rawptr, name: cstring) -> rawptr ---
}

@(private = "file", default_calling_convention = "c")
foreign appkit_lib {
	NSApplicationMain :: proc(argc: i32, argv: [^]cstring) -> i32 ---
}

@(private = "file", default_calling_convention = "c")
foreign quartz_lib {
	CACurrentMediaTime :: proc() -> f64 ---
}

@(private = "file")
Id :: ^NS.Object

@(private = "file")
PANEL_CLASS_NAME: cstring : "GekkoOverlayPanel"
@(private = "file")
VIEW_CLASS_NAME: cstring : "GekkoOverlayView"
@(private = "file")
VIEW_IVAR: cstring : "gekko_overlay"
@(private = "file")
WITNESS_CLASS_NAME: cstring : "GekkoOverlayWitness"
@(private = "file")
WITNESS_IVAR: cstring : "gekko_witness_kind"

@(private)
STYLE_BORDERLESS :: NS.UInteger(0)
@(private)
STYLE_NONACTIVATING_PANEL :: NS.UInteger(1 << 7)
@(private)
BACKING_BUFFERED :: NS.UInteger(2)
@(private)
COLLECTION_CAN_JOIN_ALL_SPACES :: NS.UInteger(1 << 0)
@(private)
COLLECTION_IGNORES_CYCLE :: NS.UInteger(1 << 6)
@(private)
COLLECTION_FULL_SCREEN_AUXILIARY :: NS.UInteger(1 << 8)
@(private)
COLLECTION_MASK :: COLLECTION_CAN_JOIN_ALL_SPACES | COLLECTION_IGNORES_CYCLE | COLLECTION_FULL_SCREEN_AUXILIARY

@(private = "file")
TRACKING_MOUSE_MOVED :: NS.UInteger(0x02)
@(private = "file")
TRACKING_ACTIVE_ALWAYS :: NS.UInteger(0x80)
@(private = "file")
TRACKING_IN_VISIBLE_RECT :: NS.UInteger(0x200)
@(private = "file")
TRACKING_OPTIONS :: TRACKING_MOUSE_MOVED | TRACKING_ACTIVE_ALWAYS | TRACKING_IN_VISIBLE_RECT

@(private = "file")
MAX_SCREENS :: 32

@(private)
State :: struct {
	allocator:            runtime.Allocator,
	hooks:                Hooks,
	panel:                Id,          // +1 GekkoOverlayPanel
	view:                 Id,          // +1 GekkoOverlayView
	tracking:             Id,          // +1 NSTrackingArea
	image:                CG.ImageRef, // +1 current CGImage installed on layer
	visible:              bool,
	suppress_order_front: bool,        // test seam: keeps panel hidden during present()
}

@(private)
Object_Kind :: enum u8 {
	Panel,
	View,
	Tracking,
	Image,
}

@(private = "file")
g_panel_class: NS.Class
@(private = "file")
g_view_class: NS.Class
@(private = "file")
g_witness_class: NS.Class
@(private = "file")
g_witness_key: u8

// Test observability and fault injection (zero overhead in production).
@(private)
g_acquired: [Object_Kind]int
@(private)
g_released: [Object_Kind]int
@(private)
g_dealloc: [Object_Kind]int
@(private)
g_witness_on: bool
@(private)
g_fault_at: int
@(private)
g_fault_n: int

@(private = "file")
on_main :: proc "contextless" () -> bool {
	return pthread_main_np() == 1
}

@(private = "file")
frameworks_linked :: proc() -> bool {
	return NSApplicationMain != nil && CACurrentMediaTime != nil
}

@(private = "file")
class_id :: proc(name: cstring) -> Id {
	return (Id)(ObjC.objc_lookUpClass(name))
}

@(private = "file")
existing_app :: proc() -> Id {
	p := dlsym(rawptr(~uintptr(1)), "NSApp") // RTLD_DEFAULT
	if p == nil {
		return nil
	}
	return (^Id)(p)^
}

// Ensures AppKit's sharedApplication exists when called outside an existing run loop.
// Never changes an existing application's activation policy or delegate.
@(private = "file")
ensure_app :: proc() {
	if existing_app() == nil {
		if cls := class_id("NSApplication"); cls != nil {
			_ = intrinsics.objc_send(Id, cls, "sharedApplication")
		}
	}
}

@(private = "file")
fault :: proc() -> bool {
	g_fault_n += 1
	return g_fault_at != 0 && g_fault_n == g_fault_at
}

@(private = "file")
own :: proc(k: Object_Kind, o: Id) -> Id {
	if o != nil {
		g_acquired[k] += 1
	}
	return o
}

@(private = "file")
release_obj :: proc(k: Object_Kind, o: Id) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
		g_released[k] += 1
	}
}

@(private = "file")
release_cg_image :: proc(img: CG.ImageRef) {
	if img != nil {
		CG.ImageRelease(img)
		g_released[.Image] += 1
	}
}

// ---- Objective-C classes --------------------------------------------------------------

@(private = "file")
imp_return_false :: proc "c" (_: ^NS.Object, _: NS.SEL) -> bool {
	return false
}

@(private = "file")
imp_accepts_first_mouse :: proc "c" (_: ^NS.Object, _: NS.SEL, _: ^NS.Object) -> bool {
	return true
}

@(private = "file")
imp_constrain_frame :: proc "c" (_: ^NS.Object, _: NS.SEL, frame: NS.Rect, _: ^NS.Object) -> NS.Rect {
	return frame
}

@(private = "file")
state_slot :: proc "contextless" (view: rawptr) -> ^^State {
	if view == nil || g_view_class == nil {
		return nil
	}
	cls := object_getClass(view)
	if cls == nil || cls != g_view_class {
		return nil
	}
	iv := class_getInstanceVariable(cls, VIEW_IVAR)
	if iv == nil {
		return nil
	}
	off := ivar_getOffset(iv)
	if off < 0 || uint(off) + size_of(rawptr) > class_getInstanceSize(cls) {
		return nil
	}
	return (^^State)(rawptr(uintptr(view) + uintptr(off)))
}

@(private = "file")
bound_state :: proc "contextless" (view: rawptr) -> ^State {
	slot := state_slot(view)
	if slot == nil || slot^ == nil {
		return nil
	}
	st := slot^
	if rawptr(st.view) != view {
		return nil
	}
	return st
}

@(private = "file")
event_local_point :: proc(view: Id, event: Id) -> (x, y: f64, ok: bool) {
	loc := intrinsics.objc_send(NS.Point, event, "locationInWindow")
	pt := intrinsics.objc_send(NS.Point, view, "convertPoint:fromView:", loc, Id(nil))
	bounds := intrinsics.objc_send(NS.Rect, view, "bounds")
	lx := f64(pt.x - bounds.origin.x)
	ly := f64(bounds.size.height - (pt.y - bounds.origin.y))
	if !is_finite(lx) || !is_finite(ly) {
		return 0, 0, false
	}
	return lx, ly, true
}

@(private = "file")
imp_mouse_down :: proc "c" (self: ^NS.Object, _: NS.SEL, event: ^NS.Object) {
	if !on_main() || event == nil {
		return
	}
	context = runtime.default_context()
	st := bound_state(self)
	if st == nil || st.hooks.pointer_down == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if x, y, ok := event_local_point(self, event); ok {
		st.hooks.pointer_down(st.hooks.user, x, y)
	}
}

@(private = "file")
imp_mouse_moved :: proc "c" (self: ^NS.Object, _: NS.SEL, event: ^NS.Object) {
	if !on_main() || event == nil {
		return
	}
	context = runtime.default_context()
	st := bound_state(self)
	if st == nil || st.hooks.pointer_move == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	if x, y, ok := event_local_point(self, event); ok {
		st.hooks.pointer_move(st.hooks.user, x, y)
	}
}

@(private = "file")
imp_scroll_wheel :: proc "c" (self: ^NS.Object, _: NS.SEL, event: ^NS.Object) {
	if !on_main() || event == nil {
		return
	}
	context = runtime.default_context()
	st := bound_state(self)
	if st == nil || st.hooks.scroll == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	x, y, ok := event_local_point(self, event)
	if !ok {
		return
	}
	dx := f64(intrinsics.objc_send(NS.Float, event, "scrollingDeltaX"))
	dy := f64(intrinsics.objc_send(NS.Float, event, "scrollingDeltaY"))
	if !is_finite(dx) || !is_finite(dy) {
		return
	}
	st.hooks.scroll(st.hooks.user, x, y, dx, dy)
}

@(private = "file")
ensure_classes :: proc() -> bool {
	if g_panel_class != nil && g_view_class != nil {
		return true
	}
	if !frameworks_linked() {
		return false
	}
	if g_panel_class == nil {
		if existing := ObjC.objc_lookUpClass(PANEL_CLASS_NAME); existing != nil {
			g_panel_class = existing
		} else {
			super := ObjC.objc_lookUpClass("NSPanel")
			if super == nil {
				return false
			}
			c := ObjC.objc_allocateClassPair(super, PANEL_CLASS_NAME, 0)
			if c == nil {
				return false
			}
			ok := true
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("canBecomeKeyWindow"), auto_cast imp_return_false, "B@:")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("canBecomeMainWindow"), auto_cast imp_return_false, "B@:")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("constrainFrameRect:toScreen:"), auto_cast imp_constrain_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{CGRect={CGPoint=dd}{CGSize=dd}}@")) && ok
			if !ok || class_getSuperclass(c) != super {
				ObjC.objc_disposeClassPair(c)
				return false
			}
			ObjC.objc_registerClassPair(c)
			g_panel_class = c
		}
	}
	if g_view_class == nil {
		if existing := ObjC.objc_lookUpClass(VIEW_CLASS_NAME); existing != nil {
			g_view_class = existing
		} else {
			super := ObjC.objc_lookUpClass("NSView")
			if super == nil {
				return false
			}
			c := ObjC.objc_allocateClassPair(super, VIEW_CLASS_NAME, 0)
			if c == nil {
				return false
			}
			ok := class_addIvar(c, VIEW_IVAR, size_of(rawptr), 3, "^v")
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("acceptsFirstResponder"), auto_cast imp_return_false, "B@:")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("acceptsFirstMouse:"), auto_cast imp_accepts_first_mouse, "B@:@")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("isOpaque"), auto_cast imp_return_false, "B@:")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("mouseDown:"), auto_cast imp_mouse_down, "v@:@")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("mouseMoved:"), auto_cast imp_mouse_moved, "v@:@")) && ok
			ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("scrollWheel:"), auto_cast imp_scroll_wheel, "v@:@")) && ok
			if !ok || class_getSuperclass(c) != super || class_getInstanceVariable(c, VIEW_IVAR) == nil {
				ObjC.objc_disposeClassPair(c)
				return false
			}
			ObjC.objc_registerClassPair(c)
			iv := class_getInstanceVariable(c, VIEW_IVAR)
			if iv == nil || ivar_getOffset(iv) < 0 || uint(ivar_getOffset(iv)) + size_of(rawptr) > class_getInstanceSize(c) {
				return false
			}
			g_view_class = c
		}
	}
	return g_panel_class != nil && g_view_class != nil
}

// ---- deallocation witness (tests only) ------------------------------------------------

@(private = "file")
imp_witness_dealloc :: proc "c" (self: ^NS.Object, _: NS.SEL) {
	context = runtime.default_context()
	if iv := class_getInstanceVariable(object_getClass(self), WITNESS_IVAR); iv != nil {
		off := ivar_getOffset(iv)
		k := (^u64)(rawptr(uintptr(self) + uintptr(off)))^
		if k < u64(len(Object_Kind)) {
			g_dealloc[Object_Kind(k)] += 1
		}
	}
	sup := ObjC.objc_super{
		receiver    = cast(ObjC.id)self,
		super_class = intrinsics.objc_find_class("NSObject"),
	}
	send := cast(proc "c" (_: ^ObjC.objc_super, _: ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, ObjC.sel_registerName("dealloc"))
}

@(private = "file")
ensure_witness_class :: proc() -> bool {
	if g_witness_class != nil {
		return true
	}
	if existing := ObjC.objc_lookUpClass(WITNESS_CLASS_NAME); existing != nil {
		g_witness_class = existing
		return true
	}
	super := ObjC.objc_lookUpClass("NSObject")
	if super == nil {
		return false
	}
	c := ObjC.objc_allocateClassPair(super, WITNESS_CLASS_NAME, 0)
	if c == nil {
		return false
	}
	ok := class_addIvar(c, WITNESS_IVAR, size_of(u64), 3, "Q")
	ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("dealloc"), auto_cast imp_witness_dealloc, "v@:")) && ok
	if !ok {
		ObjC.objc_disposeClassPair(c)
		return false
	}
	ObjC.objc_registerClassPair(c)
	g_witness_class = c
	return true
}

@(private = "file")
attach_witness :: proc(obj: Id, k: Object_Kind) {
	if !g_witness_on || obj == nil || !ensure_witness_class() {
		return
	}
	raw := intrinsics.objc_send(Id, Id(g_witness_class), "alloc")
	w := intrinsics.objc_send(Id, raw, "init")
	if w == nil {
		return
	}
	iv := class_getInstanceVariable(g_witness_class, WITNESS_IVAR)
	if iv == nil {
		intrinsics.objc_send(nil, w, "release")
		return
	}
	(^u64)(rawptr(uintptr(w) + uintptr(ivar_getOffset(iv))))^ = u64(k)
	objc_setAssociatedObject(rawptr(obj), &g_witness_key, rawptr(w), 1) // OBJC_ASSOCIATION_RETAIN_NONATOMIC
	intrinsics.objc_send(nil, w, "release")
}

// ---- screens --------------------------------------------------------------------------

@(private = "file")
ns_rect_to_rect :: proc "contextless" (r: NS.Rect) -> Rect {
	return Rect{x = f64(r.origin.x), y = f64(r.origin.y), w = f64(r.size.width), h = f64(r.size.height)}
}

// Primary screen height comes from NSScreen.screens[0], never mainScreen.
@(private)
primary_screen_height :: proc() -> (f64, bool) {
	cls := class_id("NSScreen")
	if cls == nil {
		return 0, false
	}
	list := intrinsics.objc_send(Id, cls, "screens")
	if list == nil {
		return 0, false
	}
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	if n <= 0 {
		return 0, false
	}
	primary := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(0))
	if primary == nil {
		return 0, false
	}
	fr := intrinsics.objc_send(NS.Rect, primary, "frame")
	h := f64(fr.size.height)
	if !is_finite(h) || h <= 0 {
		return 0, false
	}
	return h, true
}

// Returns the display containing (x, y) in primary top-left coordinates, or the nearest
// display if (x, y) lies on a boundary or outside all displays. Main thread only.
screen_at :: proc(x, y: f64) -> (Screen, bool) {
	if !on_main() || !is_finite(x) || !is_finite(y) {
		return {}, false
	}
	if !frameworks_linked() {
		return {}, false
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	ensure_app()
	cls := class_id("NSScreen")
	if cls == nil {
		return {}, false
	}
	list := intrinsics.objc_send(Id, cls, "screens")
	if list == nil {
		return {}, false
	}
	n := int(intrinsics.objc_send(NS.UInteger, list, "count"))
	if n <= 0 {
		return {}, false
	}
	primary := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(0))
	if primary == nil {
		return {}, false
	}
	primary_h := f64(intrinsics.objc_send(NS.Rect, primary, "frame").size.height)
	if !is_finite(primary_h) || primary_h <= 0 {
		return {}, false
	}
	buf: [MAX_SCREENS]Screen
	count := min(n, MAX_SCREENS)
	for i in 0 ..< count {
		scr := intrinsics.objc_send(Id, list, "objectAtIndex:", NS.UInteger(i))
		if scr == nil {
			return {}, false
		}
		fr := ns_rect_to_rect(intrinsics.objc_send(NS.Rect, scr, "frame"))
		vis := ns_rect_to_rect(intrinsics.objc_send(NS.Rect, scr, "visibleFrame"))
		scale := f64(intrinsics.objc_send(NS.Float, scr, "backingScaleFactor"))
		if !is_finite(scale) || scale <= 0 {
			scale = 1.0
		}
		buf[i] = screen_from_cocoa(fr, vis, scale, primary_h)
	}
	return screen_for_point(buf[:count], x, y)
}

// ---- pixel copy to CGImage ------------------------------------------------------------

// Copies premultiplied BGRA8 pixels into an owned +1 CGImage backed by CoreFoundation memory.
@(private = "file")
make_cg_image :: proc(img: Image) -> CG.ImageRef {
	if fault() {
		return nil
	}
	row_bytes := img.width * 4
	total_bytes := img.height * row_bytes
	cf_data: CF.DataRef
	if img.stride == row_bytes {
		cf_data = CF.DataCreate(nil, raw_data(img.data), CF.Index(total_bytes))
	} else {
		mdata := CF.DataCreateMutable(nil, CF.Index(total_bytes))
		if mdata == nil {
			return nil
		}
		CF.DataSetLength(mdata, CF.Index(total_bytes))
		dst := CF.DataGetMutableBytePtr(mdata)
		if dst == nil {
			CF.Release(CF.TypeRef(mdata))
			return nil
		}
		dst_bytes := ([^]u8)(dst)
		for row in 0 ..< img.height {
			mem.copy(rawptr(&dst_bytes[row * row_bytes]), rawptr(&img.data[row * img.stride]), row_bytes)
		}
		cf_data = CF.DataRef(mdata)
	}
	if cf_data == nil {
		return nil
	}
	defer CF.Release(CF.TypeRef(cf_data))

	if fault() {
		return nil
	}
	provider := CG.DataProviderCreateWithCFData(cf_data)
	if provider == nil {
		return nil
	}
	defer CG.DataProviderRelease(provider)

	if fault() {
		return nil
	}
	space := CG.ColorSpaceCreateDeviceRGB()
	if space == nil {
		return nil
	}
	defer CG.ColorSpaceRelease(space)

	if fault() {
		return nil
	}
	info := CG.BitmapInfo(u32(CG.ImageAlphaInfo.PremultipliedFirst) | u32(CG.BitmapInfo.ByteOrder32Little))
	cg_img := CG.ImageCreate(
		c.size_t(img.width),
		c.size_t(img.height),
		8,
		32,
		c.size_t(row_bytes),
		space,
		info,
		provider,
		nil,
		false,
		.Default,
	)
	if cg_img != nil {
		g_acquired[.Image] += 1
	}
	return cg_img
}

// ---- lifecycle ------------------------------------------------------------------------

@(private)
state_of :: proc "contextless" (o: ^Overlay) -> ^State {
	if o == nil || o.state == nil {
		return nil
	}
	return (^State)(o.state)
}

@(private = "file")
cleanup_state :: proc(st: ^State) {
	if st == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	if st.view != nil {
		if slot := state_slot(st.view); slot != nil {
			slot^ = nil
		}
		if st.tracking != nil {
			intrinsics.objc_send(nil, st.view, "removeTrackingArea:", st.tracking)
		}
		if layer := intrinsics.objc_send(Id, st.view, "layer"); layer != nil {
			intrinsics.objc_send(nil, layer, "setContents:", rawptr(nil))
		}
	}
	if st.panel != nil {
		intrinsics.objc_send(nil, st.panel, "orderOut:", Id(nil))
		intrinsics.objc_send(nil, st.panel, "setContentView:", Id(nil))
	}
	release_cg_image(st.image)
	st.image = nil
	release_obj(.Tracking, st.tracking)
	st.tracking = nil
	release_obj(.View, st.view)
	st.view = nil
	release_obj(.Panel, st.panel)
	st.panel = nil
	st.visible = false
	alloc := st.allocator
	free(st, alloc)
}

// Initializes a hidden, borderless, non-activating overlay panel. Main thread only.
// On error, `o` remains zero and no native or heap resources are retained.
init :: proc(o: ^Overlay, hooks: Hooks, allocator := context.allocator) -> Error {
	if !on_main() {
		return .Not_Main_Thread
	}
	if o == nil {
		return .Nil_Overlay
	}
	if o.state != nil {
		return .Already_Initialized
	}
	if !ensure_classes() {
		return .Native_Failure
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	ensure_app()

	st, alloc_err := new(State, allocator)
	if alloc_err != .None || st == nil {
		return .Out_Of_Memory
	}
	st.allocator = allocator
	st.hooks = hooks
	published := false
	defer if !published {
		cleanup_state(st)
	}

	if fault() {
		return .Native_Failure
	}
	init_rect := NS.Rect{{0, 0}, {1, 1}}
	raw_panel := intrinsics.objc_send(Id, Id(g_panel_class), "alloc")
	if raw_panel == nil {
		return .Native_Failure
	}
	panel := own(
		.Panel,
		intrinsics.objc_send(
			Id,
			raw_panel,
			"initWithContentRect:styleMask:backing:defer:",
			init_rect,
			STYLE_BORDERLESS | STYLE_NONACTIVATING_PANEL,
			BACKING_BUFFERED,
			bool(false),
		),
	)
	if panel == nil {
		return .Native_Failure
	}
	st.panel = panel
	attach_witness(panel, .Panel)

	intrinsics.objc_send(nil, panel, "setReleasedWhenClosed:", bool(false))
	intrinsics.objc_send(nil, panel, "setHidesOnDeactivate:", bool(false))
	intrinsics.objc_send(nil, panel, "setOpaque:", bool(false))
	if color_cls := class_id("NSColor"); color_cls != nil {
		clear := intrinsics.objc_send(Id, color_cls, "clearColor")
		intrinsics.objc_send(nil, panel, "setBackgroundColor:", clear)
	}
	intrinsics.objc_send(nil, panel, "setHasShadow:", bool(false))
	intrinsics.objc_send(nil, panel, "setCollectionBehavior:", COLLECTION_MASK)
	intrinsics.objc_send(nil, panel, "setIgnoresMouseEvents:", bool(false))
	intrinsics.objc_send(nil, panel, "setAcceptsMouseMovedEvents:", bool(true))
	intrinsics.objc_send(nil, panel, "setWorksWhenModal:", bool(true))

	if fault() {
		return .Native_Failure
	}
	raw_view := intrinsics.objc_send(Id, Id(g_view_class), "alloc")
	if raw_view == nil {
		return .Native_Failure
	}
	view := own(.View, intrinsics.objc_send(Id, raw_view, "initWithFrame:", init_rect))
	if view == nil {
		return .Native_Failure
	}
	st.view = view
	attach_witness(view, .View)

	if slot := state_slot(view); slot != nil {
		slot^ = st
	} else {
		return .Native_Failure
	}
	intrinsics.objc_send(nil, view, "setWantsLayer:", bool(true))
	intrinsics.objc_send(nil, panel, "setContentView:", view)

	if fault() {
		return .Native_Failure
	}
	raw_track := intrinsics.objc_send(Id, class_id("NSTrackingArea"), "alloc")
	if raw_track == nil {
		return .Native_Failure
	}
	tracking := own(
		.Tracking,
		intrinsics.objc_send(
			Id,
			raw_track,
			"initWithRect:options:owner:userInfo:",
			NS.Rect{},
			TRACKING_OPTIONS,
			view,
			Id(nil),
		),
	)
	if tracking == nil {
		return .Native_Failure
	}
	st.tracking = tracking
	attach_witness(tracking, .Tracking)
	intrinsics.objc_send(nil, view, "addTrackingArea:", tracking)

	if intrinsics.objc_send(Id, view, "layer") == nil {
		return .Native_Failure
	}

	o.state = rawptr(st)
	published = true
	return .None
}

// Copies premultiplied BGRA8 pixels into the overlay, moves it to `frame` (primary
// top-left screen points) at window `level`, and orders it front without activating.
// Main thread only.
present :: proc(o: ^Overlay, image: Image, frame: Rect, level: i32) -> Error {
	if !on_main() {
		return .Not_Main_Thread
	}
	if o == nil {
		return .Nil_Overlay
	}
	st := state_of(o)
	if st == nil {
		return .Not_Initialized
	}
	if !rect_valid(frame) || !image_valid(image) {
		return .Invalid_Argument
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	primary_h, ok := primary_screen_height()
	if !ok {
		return .No_Screens
	}
	cg_img := make_cg_image(image)
	if cg_img == nil {
		return .Native_Failure
	}
	layer := intrinsics.objc_send(Id, st.view, "layer")
	if layer == nil {
		release_cg_image(cg_img)
		return .Native_Failure
	}

	cocoa := to_cocoa(frame, primary_h)
	ns_frame := NS.Rect{{NS.Float(cocoa.x), NS.Float(cocoa.y)}, {NS.Float(cocoa.w), NS.Float(cocoa.h)}}
	view_frame := NS.Rect{{0, 0}, {NS.Float(cocoa.w), NS.Float(cocoa.h)}}
	scale := f64(image.width) / frame.w
	if !is_finite(scale) || scale <= 0 {
		scale = 1.0
	}

	tx_cls := class_id("CATransaction")
	if tx_cls != nil {
		intrinsics.objc_send(nil, tx_cls, "begin")
		intrinsics.objc_send(nil, tx_cls, "setDisableActions:", bool(true))
	}
	intrinsics.objc_send(nil, st.panel, "setLevel:", NS.Integer(level))
	intrinsics.objc_send(nil, st.panel, "setFrame:display:", ns_frame, bool(false))
	intrinsics.objc_send(nil, st.view, "setFrame:", view_frame)
	intrinsics.objc_send(nil, layer, "setContentsScale:", NS.Float(scale))
	intrinsics.objc_send(nil, layer, "setContents:", rawptr(cg_img))
	if tx_cls != nil {
		intrinsics.objc_send(nil, tx_cls, "commit")
	}

	release_cg_image(st.image)
	st.image = cg_img

	if !st.suppress_order_front {
		intrinsics.objc_send(nil, st.panel, "orderFrontRegardless")
		st.visible = true
	}
	return .None
}

// Hides the overlay panel without destroying it. Safe on nil or uninitialized handles.
hide :: proc(o: ^Overlay) {
	if !on_main() {
		return
	}
	st := state_of(o)
	if st == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	intrinsics.objc_send(nil, st.panel, "orderOut:", Id(nil))
	st.visible = false
}

// Controls unattended presentation: when true, `present` still validates, copies pixels,
// updates frame, level, and layer contents, but keeps the native panel ordered out so
// automated tests and self-tests never display a window on screen. Main thread only.
set_unattended :: proc(o: ^Overlay, unattended: bool) {
	if !on_main() {
		return
	}
	st := state_of(o)
	if st == nil {
		return
	}
	st.suppress_order_front = unattended
	if unattended && st.visible {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		intrinsics.objc_send(nil, st.panel, "orderOut:", Id(nil))
		st.visible = false
	}
}

// Reports whether the underlying native panel is currently ordered on screen. Main thread only.
is_visible :: proc(o: ^Overlay) -> bool {
	if !on_main() {
		return false
	}
	st := state_of(o)
	if st == nil {
		return false
	}
	return intrinsics.objc_send(bool, st.panel, "isVisible")
}

// Controls whether the overlay panel ignores mouse events (click-through). Main thread only.
set_ignores_mouse_events :: proc(o: ^Overlay, ignores: bool) {
	if !on_main() {
		return
	}
	st := state_of(o)
	if st == nil || st.panel == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	intrinsics.objc_send(nil, st.panel, "setIgnoresMouseEvents:", bool(ignores))
	intrinsics.objc_send(nil, st.panel, "setAcceptsMouseMovedEvents:", bool(!ignores))
}

// Reports whether the underlying native panel ignores mouse events (click-through). Main thread only.
ignores_mouse_events :: proc(o: ^Overlay) -> bool {
	if !on_main() {
		return false
	}
	st := state_of(o)
	if st == nil || st.panel == nil {
		return false
	}
	return intrinsics.objc_send(bool, st.panel, "ignoresMouseEvents")
}

// Unbinds callbacks, hides and releases all native objects, frees internal state and
// clears `o`. Safe on nil or already destroyed handles. Main thread only.
destroy :: proc(o: ^Overlay) {
	if !on_main() || o == nil || o.state == nil {
		return
	}
	st := state_of(o)
	o.state = nil
	cleanup_state(st)
}

when ODIN_TEST {
	// Keeps the panel hidden during `present` so automated tests never flash a window on screen.
	@(private)
	test_keep_hidden :: proc(o: ^Overlay, hidden: bool) {
		set_unattended(o, hidden)
	}

	@(private)
	test_reset_counters :: proc(witness_on: bool, fault_at := 0) {
		g_acquired = {}
		g_released = {}
		g_dealloc = {}
		g_witness_on = witness_on
		g_fault_at = fault_at
		g_fault_n = 0
	}
}
