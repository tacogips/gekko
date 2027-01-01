#+build darwin
#+private
package status_item

// AppKit backend: owned native graphs, the registered action target class, counted
// acquisitions with fault injection, and the retained row table. Main thread only.
// Raw typed Objective-C sends keep every selector explicit and reviewable. Nothing here
// stores an Odin pointer inside a native object: targets carry numeric tokens only.

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import st "state"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import objc_lib "system:objc"
foreign import system_lib "system:System.framework"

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

foreign import appkit_lib "system:AppKit.framework"

@(private = "file", default_calling_convention = "c")
foreign appkit_lib {
	NSApplicationMain :: proc(argc: i32, argv: [^]cstring) -> i32 ---
}

// Referencing an AppKit symbol keeps the framework linked: the Objective-C class lookups
// below (NSStatusBar, NSMenu, NSBitmapImageRep, ...) need it loaded.
appkit_linked :: proc() -> bool {
	return NSApplicationMain != nil
}


Id :: ^NS.Object

Size :: struct {
	width, height: f64,
}

TOKEN_IVAR: cstring : "gekko_token"
TARGET_CLASS_NAME: cstring : "GekkoStatusItemTarget"
WITNESS_CLASS_NAME: cstring : "GekkoStatusItemWitness"
UTF8_ENCODING :: 4
ALPHA_NONPREMULTIPLIED :: 2 // NSBitmapFormatAlphaNonpremultiplied; alpha last means no AlphaFirst bit
IMAGE_NONE :: 0 // NSNoImage
IMAGE_ONLY :: 1 // NSImageOnly
IMAGE_LEFT :: 2 // NSImageLeft
IMAGE_SCALE_NONE :: 2 // NSImageScaleNone: intrinsic point size on the button
POLICY_ACCESSORY :: 1
VARIABLE_LENGTH :: -1.0

// ---- thread ------------------------------------------------------------------------

on_main :: proc "contextless" () -> bool {
	return pthread_main_np() == 1
}

// ---- counted acquisitions and fault injection -------------------------------------

Kind :: enum {
	String,
	Image,
	Rep,
	Target,
	Menu,
	Menu_Item,
	Status_Item,
	Status_Bar,
	Witness,
	Button, // the standalone NSButton owned by a detached graph
	Panel,
	Effect,
	Content,
	Pop_Button,
}

@(private = "package")
g_acquired: [Kind]int
@(private = "package")
g_released: [Kind]int
@(private = "package")
g_status_registered: int
@(private = "package")
g_status_removed: int
@(private = "package")
g_status_peak: int // peak outstanding registrations from process start, never reset
@(private = "package")
g_bar_lookups: int // attempts at the systemStatusBar call site (registered branch only)
@(private = "package")
g_item_attempts: int // attempts at the statusItemWithLength: call site (registered branch only)
@(private = "package")
g_dealloc: [Kind]int // deallocation witnesses (test seam)
@(private = "package")
g_witness_on: bool
@(private = "package")
g_fault_at: int // 0 disabled; otherwise the 1-based acquisition that fails
@(private = "package")
g_fault_n: int
@(private = "package")
g_outcomes: [st.Send_Outcome]int // internal diagnostics of native action decisions

// One recorded acquisition seam (test seam): the calling procedure and line, and the row
// and representation being built (-1 outside rows and representations).
Seam :: struct {
	name:           string,
	line:           i32,
	row, member:    int,
}

SEAM_MAX :: 512

@(private = "package")
g_seam_trace: bool
@(private = "package")
g_seam_n: int
@(private = "package")
g_seams: [SEAM_MAX]Seam
@(private = "package")
g_ctx_row: int = -1
@(private = "package")
g_ctx_member: int = -1

// Counts one acquisition attempt and reports whether this one is injected to fail. With
// tracing on, records the ordered seam label.
fault :: proc(loc := #caller_location) -> bool {
	if g_seam_trace {
		if g_seam_n < SEAM_MAX {
			g_seams[g_seam_n] = Seam{loc.procedure, loc.line, g_ctx_row, g_ctx_member}
		}
		g_seam_n += 1
	}
	g_fault_n += 1
	return g_fault_at != 0 && g_fault_n == g_fault_at
}

fault_reset :: proc(at: int) {
	g_fault_at = at
	g_fault_n = 0
}

own :: proc(k: Kind, o: Id) -> Id {
	if o != nil {
		g_acquired[k] += 1
	}
	return o
}

release :: proc(k: Kind, o: Id) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
		g_released[k] += 1
	}
}

retain :: proc(k: Kind, o: Id) -> Id {
	if o == nil {
		return nil
	}
	intrinsics.objc_send(Id, o, "retain")
	g_acquired[k] += 1
	return o
}

class_id :: proc(name: cstring) -> Id {
	return (Id)(ObjC.objc_lookUpClass(name))
}

// ---- strings -------------------------------------------------------------------------

// A +1 NSString copied from the caller's bytes (never a no-copy borrow), or nil.
ns_string :: proc(s: string) -> Id {
	if fault() {
		return nil
	}
	raw := intrinsics.objc_send(Id, class_id("NSString"), "alloc")
	if raw == nil {
		return nil
	}
	obj: Id
	if len(s) == 0 {
		obj = intrinsics.objc_send(Id, raw, "init")
	} else {
		obj = intrinsics.objc_send(Id, raw, "initWithBytes:length:encoding:", rawptr(raw_data(s)), NS.UInteger(len(s)), NS.UInteger(UTF8_ENCODING))
	}
	return own(.String, obj)
}

// ---- images -------------------------------------------------------------------------

// Builds one bitmap representation from caller RGBA bytes: AppKit-owned storage, rows
// copied at the native stride, point size set. Returns +1 or nil. The caller validated the
// member. Seams: before acquisition, and after a successful init (layout and data).
make_rep :: proc(ic: st.Icon, space: Id, points: Size) -> Id {
	if fault() {
		return nil
	}
	w, h := int(ic.width), int(ic.height)
	raw := intrinsics.objc_send(Id, class_id("NSBitmapImageRep"), "alloc")
	if raw == nil {
		return nil
	}
	rep := own(
		.Rep,
		intrinsics.objc_send(
			Id,
			raw,
			"initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bitmapFormat:bytesPerRow:bitsPerPixel:",
			rawptr(nil),
			NS.Integer(w),
			NS.Integer(h),
			NS.Integer(8),
			NS.Integer(4),
			bool(true),
			bool(false),
			space,
			NS.UInteger(ALPHA_NONPREMULTIPLIED),
			NS.Integer(0),
			NS.Integer(0),
		),
	)
	if rep == nil {
		return nil
	}
	if fault() { // layout and data seam: initialized, not yet filled
		release(.Rep, rep)
		return nil
	}
	data := intrinsics.objc_send([^]u8, rep, "bitmapData")
	planar := intrinsics.objc_send(bool, rep, "isPlanar")
	spp := intrinsics.objc_send(NS.Integer, rep, "samplesPerPixel")
	bps := intrinsics.objc_send(NS.Integer, rep, "bitsPerSample")
	bpp := intrinsics.objc_send(NS.Integer, rep, "bitsPerPixel")
	alpha := intrinsics.objc_send(bool, rep, "hasAlpha")
	format := intrinsics.objc_send(NS.UInteger, rep, "bitmapFormat")
	wide := int(intrinsics.objc_send(NS.Integer, rep, "pixelsWide"))
	high := int(intrinsics.objc_send(NS.Integer, rep, "pixelsHigh"))
	stride := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerRow"))
	plane := int(intrinsics.objc_send(NS.Integer, rep, "bytesPerPlane"))
	row_bytes := w * 4
	// Positive stride and plane, stride >= packed row, stride <= plane / height (so no
	// stride product can exceed the plane) and a representable pointer span.
	layout_ok := data != nil && !planar && spp == 4 && bps == 8 && bpp == 32 && alpha && format & 1 == 0 && format & ALPHA_NONPREMULTIPLIED != 0 && wide == w && high == h && stride > 0 && plane > 0 && stride >= row_bytes && h > 0 && stride <= plane / h && uintptr(data) <= max(uintptr) - uintptr(plane)
	if !layout_ok {
		release(.Rep, rep)
		return nil
	}
	for y in 0 ..< h {
		mem.copy(rawptr(&data[y * stride]), rawptr(&ic.pixels[y * row_bytes]), row_bytes)
	}
	intrinsics.objc_send(nil, rep, "setSize:", points)
	return rep
}

// Assembles one NSImage of the given point size holding a representation per member, in
// order, and sets the template flag explicitly. Returns +1 or nil; a failure after the
// image exists releases it together with any representation already added. The image
// witness attaches outside the fault seams so seam counts do not depend on witnesses.
assemble_image :: proc(members: []st.Icon, template: bool, space: Id) -> Id {
	if fault() {
		return nil
	}
	points := Size{f64(members[0].width) / members[0].scale, f64(members[0].height) / members[0].scale}
	raw := intrinsics.objc_send(Id, class_id("NSImage"), "alloc")
	if raw == nil {
		return nil
	}
	img := own(.Image, intrinsics.objc_send(Id, raw, "initWithSize:", points))
	if img == nil {
		return nil
	}
	attach_witness(img, .Image)
	defer g_ctx_member = -1
	for m, k in members {
		g_ctx_member = k
		rep := make_rep(m, space, points)
		if rep == nil {
			release(.Image, img)
			return nil
		}
		intrinsics.objc_send(nil, img, "addRepresentation:", rep)
		release(.Rep, rep)
	}
	intrinsics.objc_send(nil, img, "setTemplate:", template)
	return img
}

// Legacy single-resolution image (one representation at the icon's scale).
make_image :: proc(ic: st.Icon, space: Id) -> Id {
	members := [1]st.Icon{ic}
	return assemble_image(members[:], ic.template, space)
}

// Two representations of one NSImage: the 1x member then its exact 2x sibling.
make_pair_image :: proc(p: st.Image_Pair, space: Id) -> Id {
	members := [2]st.Icon{p.one, p.two}
	return assemble_image(members[:], p.one.template, space)
}

// ---- native graphs --------------------------------------------------------------------

// Everything one committed revision owns. All references are +1 and released exactly
// once by `graph_destroy`. The row table is parallel to the state routes.
Host :: enum u8 {
	None, // vacant or not yet acquired; owns no host
	Registered, // creating bar and item are owned; the item's button is borrowed
	Detached, // one standalone, unpublished NSButton is owned; no bar, no item
}

Graph :: struct {
	host:    Host,
	button:  Id, // detached host only, +1 until retirement
	bar:     Id,
	item:    Id,
	empty:   Id,
	title:   Id, // temporaries: released when the operation ends, never retained here
	tip:     Id,
	space:   Id, // temporary: calibrated color-space name for the bitmap representations
	image:   Id, // the button's NSImage (legacy or strip pair), +1 until retirement
	target:  Id,
	menu:    Id,
	nrows:   int,
	rows:    [st.MAX_ROWS]Id,
	has_img: bool,
	has_ttl: bool,
	panel:   Id, // +1, lives across popover revisions
	effect:  Id, // borrowed from panel
	content: Id, // +1, owned by this revision
	buttons: [st.MAX_ROWS]Id, // +1 per command, parallel to rows
	height:  f64,
	clicks:  bool,
	mask:    NS.UInteger,
	masked, labelled: bool,
}

@(private = "package")
g_registry: st.Registry
@(private = "package")
g_graphs: [st.MAX_SLOTS]Graph
@(private = "package")
g_target_class: NS.Class

// Releases the temporaries a build keeps only until commit.
graph_release_temps :: proc(g: ^Graph) {
	release(.String, g.title)
	release(.String, g.tip)
	release(.String, g.space)
	g.title, g.tip, g.space = nil, nil, nil
}

// Disconnects action then target on every row, drops the table references, then the
// menu, target, image and empty string. Does not touch the status item.
graph_release_parts :: proc(g: ^Graph) {
	popover_retire(g)
	for i in 0 ..< g.nrows {
		if r := g.rows[i]; r != nil {
			intrinsics.objc_send(nil, r, "setAction:", NS.SEL(nil))
			intrinsics.objc_send(nil, r, "setTarget:", Id(nil))
		}
	}
	for i in 0 ..< g.nrows {
		release(.Menu_Item, g.rows[i])
		g.rows[i] = nil
	}
	g.nrows = 0
	release(.Menu, g.menu)
	release(.Target, g.target)
	release(.Image, g.image)
	release(.String, g.empty)
	graph_release_temps(g)
	g.menu, g.target, g.image, g.empty = nil, nil, nil, nil
}

// Removes the status item from the creating bar exactly once and releases both.
graph_remove_item :: proc(g: ^Graph) {
	if g.item != nil {
		if b := intrinsics.objc_send(Id, g.item, "button"); b != nil {
			restore_button(g, b)
			intrinsics.objc_send(nil, b, "setImage:", Id(nil)) // drop AppKit's reference
		}
		intrinsics.objc_send(nil, g.item, "setMenu:", Id(nil))
		if g.bar != nil {
			intrinsics.objc_send(nil, g.bar, "removeStatusItem:", g.item)
			g_status_removed += 1
		}
		release(.Status_Item, g.item)
		g.item = nil
	}
	release(.Status_Bar, g.bar)
	g.bar = nil
}

// Unlinks menu and image from the standalone button, then releases it. Never touches a
// status bar or item.
graph_remove_button :: proc(g: ^Graph) {
	if g.button != nil {
		restore_button(g, g.button)
		intrinsics.objc_send(nil, g.button, "setMenu:", Id(nil))
		intrinsics.objc_send(nil, g.button, "setImage:", Id(nil))
		release(.Button, g.button)
		g.button = nil
	}
}

graph_destroy :: proc(g: ^Graph) {
	switch g.host {
	case .Detached:
		graph_remove_button(g)
	case .Registered:
		graph_remove_item(g)
	case .None:
		// Construction failed before acquiring a host.
	}
	graph_release_parts(g)
}

// Acquires the registered host: the system bar, then an item and its button. Registered
// attach only. Returns the borrowed button or nil; partial acquisitions stay on `g`.
acquire_registered :: proc(g: ^Graph) -> Id {
	if fault() {return nil}
	g_bar_lookups += 1
	bar := retain(.Status_Bar, intrinsics.objc_send(Id, class_id("NSStatusBar"), "systemStatusBar"))
	g.bar = bar
	if bar != nil && !fault() { // status item seam, separate from the status bar seam
		g_item_attempts += 1
		item := intrinsics.objc_send(Id, bar, "statusItemWithLength:", f64(VARIABLE_LENGTH))
		if item != nil {
			g_status_registered += 1
			if out := g_status_registered - g_status_removed; out > g_status_peak {
				g_status_peak = out
			}
			g.item = retain(.Status_Item, item)
		}
	}
	if g.item != nil && !fault() {
		return intrinsics.objc_send(Id, g.item, "button")
	}
	return nil
}

// Acquires the detached host: one standalone NSButton with a frame, no window, no
// superview. Never reaches the system bar.
acquire_detached :: proc(g: ^Graph) -> Id {
	if fault() {
		return nil
	}
	raw := intrinsics.objc_send(Id, class_id("NSButton"), "alloc")
	if raw == nil {
		return nil
	}
	frame := NS.Rect{{0, 0}, {22, 22}}
	g.button = own(.Button, intrinsics.objc_send(Id, raw, "initWithFrame:", frame))
	attach_witness(g.button, .Button) // outside the fault seams, like the image and menu witnesses
	return g.button
}

// ---- target class ---------------------------------------------------------------------

token_slot :: proc "contextless" (obj: rawptr) -> ^st.Token {
	if obj == nil {
		return nil
	}
	cls := object_getClass(obj)
	if cls == nil || cls != g_target_class {
		return nil
	}
	iv := class_getInstanceVariable(cls, TOKEN_IVAR)
	if iv == nil {
		return nil
	}
	off := ivar_getOffset(iv)
	if off < 0 || uint(off) + size_of(st.Token) > class_getInstanceSize(cls) {
		return nil
	}
	return (^st.Token)(rawptr(uintptr(obj) + uintptr(off)))
}

// The registered action. Rejects off-main calls before any state access.
imp_action :: proc "c" (self: ^NS.Object, _: NS.SEL, sender: ^NS.Object) {
	if !on_main() {
		return
	}
	context = runtime.default_context()
	action_received(self, sender)
}

// Bounded identity lookup and queue decision. Never messages the sender or runs client code.
action_received :: proc(self: Id, sender: Id) -> st.Send_Outcome {
	r := &g_registry
	if st.enter(r, .Action) != .Ok {
		g_outcomes[.Busy] += 1
		return .Busy
	}
	defer st.leave(r, .Action)
	tok: st.Token
	recv_ok := false
	row := -1
	if p := token_slot(self); p != nil {
		tok = p^
		if tok.slot < st.MAX_SLOTS {
			g := &g_graphs[tok.slot]
			if g.target == self && self != nil {
				recv_ok = true
				if sender != nil {
					for i in 0 ..< g.nrows {
						if g.rows[i] == sender {
							row = i
							break
						}
					}
				}
			}
		}
	} else {
		tok.slot = st.MAX_SLOTS // malformed receiver: judged after the busy preflight
	}
	out := st.send_entered(r, tok, recv_ok, row)
	if tok.slot == st.MAX_SLOTS {
		out = .Foreign
	}
	g_outcomes[out] += 1
	return out
}

imp_dealloc :: proc "c" (self: ^NS.Object, _: NS.SEL) {
	context = runtime.default_context()
	g_dealloc[.Target] += 1
	sup := ObjC.objc_super {
		receiver    = cast(ObjC.id)self,
		super_class = intrinsics.objc_find_class("NSObject"),
	}
	send := cast(proc "c" (_: ^ObjC.objc_super, _: ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, ObjC.sel_registerName("dealloc"))
}

// Witness objects (tests): associated to a native object so its deallocation is counted.
imp_witness_dealloc :: proc "c" (self: ^NS.Object, _: NS.SEL) {
	context = runtime.default_context()
	if iv := class_getInstanceVariable(object_getClass(self), TOKEN_IVAR); iv != nil {
		off := ivar_getOffset(iv)
		k := (^u64)(rawptr(uintptr(self) + uintptr(off)))^
		if k < u64(len(Kind)) {
			g_dealloc[Kind(k)] += 1
		}
	}
	sup := ObjC.objc_super {
		receiver    = cast(ObjC.id)self,
		super_class = intrinsics.objc_find_class("NSObject"),
	}
	send := cast(proc "c" (_: ^ObjC.objc_super, _: ObjC.SEL))ObjC.objc_msgSendSuper
	send(&sup, ObjC.sel_registerName("dealloc"))
}

native_superclass_matches :: proc(c, super: NS.Class) -> bool {
	return class_getSuperclass(c) == super
}

native_method_matches :: proc(c: NS.Class, sel: NS.SEL, want: rawptr) -> bool {
	m := class_getInstanceMethod(c, sel)
	return m != nil && method_getImplementation(m) == want
}

// Registers a private NSObject subclass once; fails closed on a name collision or any
// layout mismatch. The pair is disposed when it was never registered.
build_class :: proc(name: cstring, ivar_size: uint, action: bool) -> NS.Class {
	if ObjC.objc_lookUpClass(name) != nil {
		return nil
	}
	super := intrinsics.objc_find_class("NSObject")
	c := ObjC.objc_allocateClassPair(super, name, 0)
	if c == nil {
		return nil
	}
	ok := class_addIvar(c, TOKEN_IVAR, ivar_size, 3, "^v")
	if action {
		ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("menuAction:"), auto_cast imp_action, "v@:@")) && ok
		ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("togglePopover:"), auto_cast imp_toggle_popover, "v@:@")) && ok
		ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("popoverAction:"), auto_cast imp_popover_action, "v@:@")) && ok
		ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("dealloc"), auto_cast imp_dealloc, "v@:")) && ok
	} else {
		ok = bool(ObjC.class_addMethod(c, ObjC.sel_registerName("dealloc"), auto_cast imp_witness_dealloc, "v@:")) && ok
	}
	if !ok || !native_superclass_matches(c, super) || class_getInstanceVariable(c, TOKEN_IVAR) == nil {
		ObjC.objc_disposeClassPair(c)
		return nil
	}
	want: rawptr
	sel: NS.SEL
	if action {
		want = rawptr(imp_action)
		sel = ObjC.sel_registerName("menuAction:")
	} else {
		want = rawptr(imp_witness_dealloc)
		sel = ObjC.sel_registerName("dealloc")
	}
	if !native_method_matches(c, sel, want) ||
	   (action && (!native_method_matches(c, ObjC.sel_registerName("togglePopover:"), rawptr(imp_toggle_popover)) ||
	               !native_method_matches(c, ObjC.sel_registerName("popoverAction:"), rawptr(imp_popover_action)))) {
		ObjC.objc_disposeClassPair(c)
		return nil
	}
	ObjC.objc_registerClassPair(c)
	iv := class_getInstanceVariable(c, TOKEN_IVAR)
	if iv == nil || ivar_getOffset(iv) < 0 || uint(ivar_getOffset(iv)) + ivar_size > class_getInstanceSize(c) {
		return nil // registered but unusable: never used, name stays reserved
	}
	return c
}

ensure_target_class :: proc() -> bool {
	if g_target_class != nil {
		return true
	}
	if !appkit_linked() {
		return false
	}
	g_target_class = build_class(TARGET_CLASS_NAME, size_of(st.Token), true)
	return g_target_class != nil
}

@(private = "package")
g_witness_class: NS.Class

ensure_witness_class :: proc() -> bool {
	if g_witness_class != nil {
		return true
	}
	g_witness_class = build_class(WITNESS_CLASS_NAME, size_of(u64), false)
	return g_witness_class != nil
}

witness_key: u8

// Associates a counting witness with `obj` (menu, image); the local reference is dropped.
attach_witness :: proc(obj: Id, k: Kind) {
	if !g_witness_on || obj == nil || !ensure_witness_class() {
		return
	}
	raw := intrinsics.objc_send(Id, (Id)(g_witness_class), "alloc")
	w := intrinsics.objc_send(Id, raw, "init")
	if w == nil {
		return
	}
	iv := class_getInstanceVariable(g_witness_class, TOKEN_IVAR)
	if iv == nil {
		intrinsics.objc_send(nil, w, "release")
		return
	}
	(^u64)(rawptr(uintptr(w) + uintptr(ivar_getOffset(iv))))^ = u64(k)
	objc_setAssociatedObject(rawptr(obj), &witness_key, rawptr(w), 1) // OBJC_ASSOCIATION_RETAIN_NONATOMIC
	intrinsics.objc_send(nil, w, "release")
}

make_target :: proc(tok: st.Token) -> Id {
	if fault() || !ensure_target_class() {
		return nil
	}
	raw := intrinsics.objc_send(Id, (Id)(g_target_class), "alloc")
	t := own(.Target, intrinsics.objc_send(Id, raw, "init"))
	if t == nil {
		return nil
	}
	if p := token_slot(t); p != nil {
		p^ = tok
	} else {
		release(.Target, t)
		return nil
	}
	return t
}

// ---- menu ---------------------------------------------------------------------------------

make_row :: proc(g: ^Graph, f: st.Flat, sel: NS.SEL) -> Id {
	if fault() {
		return nil
	}
	if f.kind == .Separator {
		sep := intrinsics.objc_send(Id, class_id("NSMenuItem"), "separatorItem")
		return own(.Menu_Item, retain_plain(sep))
	}
	title := ns_string(f.title)
	if title == nil {
		return nil
	}
	defer release(.String, title)
	raw := intrinsics.objc_send(Id, class_id("NSMenuItem"), "alloc")
	item := own(.Menu_Item, intrinsics.objc_send(Id, raw, "initWithTitle:action:keyEquivalent:", title, sel, g.empty))
	return item
}

// Takes +1 ownership of a +0 result (counted by the caller's `own`).
retain_plain :: proc(o: Id) -> Id {
	if o == nil {
		return nil
	}
	intrinsics.objc_send(Id, o, "retain")
	return o
}

// Builds the menu, target and row table of one revision into `g` (not yet installed).
// On false the caller destroys the partial graph.
build_menu :: proc(g: ^Graph, plan: ^st.Plan, tok: st.Token) -> bool {
	if plan.n == 0 {
		return true
	}
	g.target = make_target(tok)
	if g.target == nil {
		return false
	}
	if fault() {
		return false
	}
	raw := intrinsics.objc_send(Id, class_id("NSMenu"), "alloc")
	g.menu = own(.Menu, intrinsics.objc_send(Id, raw, "initWithTitle:", g.empty))
	if g.menu == nil {
		return false
	}
	attach_witness(g.menu, .Menu)
	intrinsics.objc_send(nil, g.menu, "setAutoenablesItems:", bool(false))
	sel := ObjC.sel_registerName("menuAction:")
	defer g_ctx_row = -1
	for i in 0 ..< plan.n {
		g_ctx_row = i
		f := plan.rows[i]
		item := make_row(g, f, sel)
		if item == nil {
			return false
		}
		g.rows[i] = item
		g.nrows = i + 1
		if f.kind == .Action {
			intrinsics.objc_send(nil, item, "setTarget:", g.target)
			intrinsics.objc_send(nil, item, "setEnabled:", bool(f.enabled))
			intrinsics.objc_send(nil, item, "setState:", NS.Integer(1 if f.checked else 0))
			if !st.pair_absent(f.images) {
				img := make_pair_image(f.images, g.space)
				if img == nil {
					return false // the registered row is released by the graph cleanup
				}
				intrinsics.objc_send(nil, item, "setImage:", img)
				release(.Image, img) // the item retains its own reference
			}
		}
		intrinsics.objc_send(nil, g.menu, "addItem:", item)
	}
	return true
}

// Builds every fallible object of a revision off the live graph.
build_graph :: proc(g: ^Graph, spec: st.Spec, plan: ^st.Plan, tok: st.Token, has_panel := false) -> bool {
	g.empty = ns_string("")
	if g.empty == nil {
		return false
	}
	g.has_ttl = len(spec.title) > 0
	if g.has_ttl {
		g.title = ns_string(spec.title)
		if g.title == nil {
			return false
		}
	}
	if len(spec.tooltip) > 0 {
		g.tip = ns_string(spec.tooltip)
		if g.tip == nil {
			return false
		}
	}
	legacy := !st.icon_absent(spec.icon)
	strip := !st.pair_absent(spec.images)
	need_space := legacy || strip
	for i in 0 ..< plan.n {
		if plan.rows[i].kind == .Action && !st.pair_absent(plan.rows[i].images) {
			need_space = true
			break
		}
	}
	if need_space {
		g.space = ns_string("NSCalibratedRGBColorSpace")
		if g.space == nil {
			return false
		}
	}
	if legacy {
		g.image = make_image(spec.icon, g.space)
	} else if strip {
		g.image = make_pair_image(spec.images, g.space)
	}
	if (legacy || strip) && g.image == nil {
		return false
	}
	g.has_img = g.image != nil
	if !build_menu(g, plan, tok) { return false }
	g.clicks = plan.popover || plan.primary != 0
	if !plan.popover { return true }
	g.height = st.panel_height(plan)
	g_ctx_row = -1
	return (has_panel || popover_build_panel(g)) && popover_build_content(g, plan)
}

// Installs prepared fields with void setters. No allocation or recoverable branch.
install_graph :: proc(menu_owner: Id, button: Id, g: ^Graph) {
	intrinsics.objc_send(nil, button, "setTitle:", g.title if g.title != nil else g.empty)
	intrinsics.objc_send(nil, button, "setToolTip:", g.tip)
	intrinsics.objc_send(nil, button, "setImage:", g.image)
	intrinsics.objc_send(nil, button, "setImageScaling:", NS.UInteger(IMAGE_SCALE_NONE))
	pos := IMAGE_NONE
	if g.has_img {
		pos = IMAGE_LEFT if g.has_ttl else IMAGE_ONLY
	}
	intrinsics.objc_send(nil, button, "setImagePosition:", NS.Integer(pos))
	if g.clicks {
		intrinsics.objc_send(nil, menu_owner, "setMenu:", Id(nil))
		intrinsics.objc_send(nil, button, "setTarget:", g.target)
		intrinsics.objc_send(nil, button, "setAction:", ObjC.sel_registerName("togglePopover:"))
		if !g.masked {
			g.mask = intrinsics.objc_send(NS.UInteger, button, "sendActionOn:", NS.UInteger((1<<2)|(1<<4)))
			g.masked = true
		}
		g.labelled = true
	} else {
		restore_button(g, button)
		intrinsics.objc_send(nil, menu_owner, "setMenu:", g.menu)
	}
	if g.labelled {
		intrinsics.objc_send(nil, button, "setAccessibilityLabel:", graph_label(g))
	}
}

// lifetime: g and its host own the installed button through this restoration.
restore_button :: proc(g: ^Graph, button: Id) {
	if g.masked {
		intrinsics.objc_send(nil, button, "setAction:", NS.SEL(nil))
		intrinsics.objc_send(nil, button, "setTarget:", Id(nil))
		_ = intrinsics.objc_send(NS.UInteger, button, "sendActionOn:", g.mask)
		g.masked = false
	}
}

// The native object that owns the installed menu: the item (registered) or the standalone
// button (detached).
menu_owner :: proc(g: ^Graph) -> Id {
	switch g.host {
	case .Registered:
		return g.item
	case .Detached:
		return g.button
	case .None:
	}
	return nil
}

// NSApp when it exists. Never creates the shared application.
existing_app :: proc() -> Id {
	p := dlsym(rawptr(~uintptr(1)), "NSApp") // RTLD_DEFAULT
	if p == nil {
		return nil
	}
	return (^Id)(p)^
}

when ODIN_TEST {
	// Exercises only the installed action belonging to this live publication.
	test_perform_action_native :: proc(h: Handle, id: u64) -> bool {
		if !on_main() || st.busy(&g_registry, .Action) || id == 0 {
			return false
		}
		s := st.slot_of(&g_registry, h)
		if s == nil { return false }
		g := &g_graphs[h.slot]
		idx := -1
		for i in 0 ..< s.nroutes {
			r := s.routes[i]
			if r.kind == .Action && r.id == id && r.enabled { idx = i; break }
		}
		owner := menu_owner(g)
		if idx < 0 || owner == nil || g.menu == nil || g.target == nil ||
		   g.nrows != s.nroutes || g.rows[idx] == nil { return false }
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		if intrinsics.objc_send(Id, owner, "menu") != (nil if g.clicks else g.menu) ||
		   int(intrinsics.objc_send(NS.Integer, g.menu, "numberOfItems")) != g.nrows ||
		   intrinsics.objc_send(Id, g.menu, "itemAtIndex:", NS.Integer(idx)) != g.rows[idx] { return false }
		row := g.rows[idx]
		tok := token_slot(g.target)
		if tok == nil || tok^ != (st.Token{h.slot, h.lifetime, s.revision}) ||
		   !intrinsics.objc_send(bool, row, "isEnabled") ||
		   intrinsics.objc_send(Id, row, "target") != g.target ||
		   intrinsics.objc_send(NS.SEL, row, "action") != ObjC.sel_registerName("menuAction:") { return false }
		count, revision := s.count, s.revision
		intrinsics.objc_send(nil, g.menu, "performActionForItemAtIndex:", NS.Integer(idx))
		s = st.slot_of(&g_registry, h)
		return s != nil && s.revision == revision && s.count == count + 1 &&
		       s.fifo[(s.head + s.count - 1) % st.MAX_EVENTS] == id
	}
}
