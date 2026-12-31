#+build darwin
package gekko_native_menu

// AppKit NSMenu builder. Main thread only.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import objc_lib "system:objc"
foreign import system_lib "system:System.framework"
foreign import appkit_lib "system:AppKit.framework"

@(private = "file", default_calling_convention = "c")
foreign objc_lib {
	class_addIvar :: proc(cls: NS.Class, name: cstring, size: uint, alignment: u8, types: cstring) -> bool ---
	class_getInstanceVariable :: proc(cls: NS.Class, name: cstring) -> rawptr ---
	ivar_getOffset :: proc(iv: rawptr) -> int ---
	object_getClass :: proc(obj: rawptr) -> NS.Class ---
	objc_setAssociatedObject :: proc(obj: rawptr, key: rawptr, value: rawptr, policy: uint) ---
}

@(private = "file", default_calling_convention = "c")
foreign system_lib {
	pthread_main_np :: proc() -> i32 ---
}

@(private = "file", default_calling_convention = "c")
foreign appkit_lib {
	NSApplicationMain :: proc(argc: i32, argv: [^]cstring) -> i32 ---
}

@(private = "file")
Id :: ^NS.Object
@(private = "file")
UTF8_ENCODING :: NS.UInteger(4)
@(private = "file")
MAX_SELECTOR_LEN :: 255
@(private = "file")
WITNESS_CLASS_NAME: cstring : "GekkoNativeMenuWitness"
@(private = "file")
WITNESS_IVAR: cstring : "gekko_menu_witness_kind"

@(private)
Object_Kind :: enum u8 {
	String,
	Menu,
	Menu_Item,
}

@(private = "file")
g_witness_class: NS.Class
@(private = "file")
g_witness_key: u8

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
appkit_linked :: proc() -> bool {
	return NSApplicationMain != nil
}

@(private = "file")
class_id :: proc(name: cstring) -> Id {
	return (Id)(ObjC.objc_lookUpClass(name))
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
		obj = intrinsics.objc_send(
			Id,
			raw,
			"initWithBytes:length:encoding:",
			rawptr(raw_data(s)),
			NS.UInteger(len(s)),
			UTF8_ENCODING,
		)
	}
	return own(.String, obj)
}

@(private = "file")
register_selector :: proc(name: string) -> (NS.SEL, bool) {
	if len(name) == 0 {
		return nil, true
	}
	if len(name) > MAX_SELECTOR_LEN || has_nul(name) {
		return nil, false
	}
	buf: [MAX_SELECTOR_LEN + 1]u8
	for i in 0 ..< len(name) {
		buf[i] = name[i]
	}
	buf[len(name)] = 0
	return ObjC.sel_registerName(cstring(&buf[0])), true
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
	objc_setAssociatedObject(rawptr(obj), &g_witness_key, rawptr(w), 1)
	intrinsics.objc_send(nil, w, "release")
}

@(private = "file")
disconnect_items :: proc(menu: Id) {
	if menu == nil {
		return
	}
	n := int(intrinsics.objc_send(NS.Integer, menu, "numberOfItems"))
	for i in 0 ..< n {
		item := intrinsics.objc_send(Id, menu, "itemAtIndex:", NS.Integer(i))
		if item != nil {
			intrinsics.objc_send(nil, item, "setAction:", NS.SEL(nil))
			intrinsics.objc_send(nil, item, "setTarget:", Id(nil))
		}
	}
}

// Builds an owned (+1) NSMenu from `rows` with `autoenablesItems = NO`.
// `target` may be nil to dispatch through the responder chain; `selector` may be empty
// when no action is attached. Main thread only.
build :: proc(rows: []Row, target: rawptr, selector: string, title := "") -> (Menu, Error) {
	if !on_main() {
		return {}, .Not_Main_Thread
	}
	if !appkit_linked() {
		return {}, .Native_Failure
	}
	sel, sel_ok := register_selector(selector)
	if !sel_ok {
		return {}, .Invalid_Argument
	}

	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	menu_title := ns_string(title)
	if menu_title == nil {
		return {}, .Native_Failure
	}
	defer release_obj(.String, menu_title)

	empty := ns_string("")
	if empty == nil {
		return {}, .Native_Failure
	}
	defer release_obj(.String, empty)

	if fault() {
		return {}, .Native_Failure
	}
	raw_menu := intrinsics.objc_send(Id, class_id("NSMenu"), "alloc")
	if raw_menu == nil {
		return {}, .Native_Failure
	}
	menu := own(.Menu, intrinsics.objc_send(Id, raw_menu, "initWithTitle:", menu_title))
	if menu == nil {
		return {}, .Native_Failure
	}
	published := false
	defer if !published {
		disconnect_items(menu)
		release_obj(.Menu, menu)
	}
	attach_witness(menu, .Menu)
	intrinsics.objc_send(nil, menu, "setAutoenablesItems:", bool(false))

	for row in rows {
		if row.separator {
			if fault() {
				return {}, .Native_Failure
			}
			sep := intrinsics.objc_send(Id, class_id("NSMenuItem"), "separatorItem")
			if sep == nil {
				return {}, .Native_Failure
			}
			attach_witness(sep, .Menu_Item)
			intrinsics.objc_send(nil, menu, "addItem:", sep)
			continue
		}
		row_title := ns_string(row.title)
		if row_title == nil {
			return {}, .Native_Failure
		}
		defer release_obj(.String, row_title)

		key_str := empty
		owned_key := false
		if len(row.key_equivalent) > 0 {
			key_str = ns_string(row.key_equivalent)
			if key_str == nil {
				return {}, .Native_Failure
			}
			owned_key = true
		}
		defer if owned_key {
			release_obj(.String, key_str)
		}

		if fault() {
			return {}, .Native_Failure
		}
		raw_item := intrinsics.objc_send(Id, class_id("NSMenuItem"), "alloc")
		if raw_item == nil {
			return {}, .Native_Failure
		}
		item := own(
			.Menu_Item,
			intrinsics.objc_send(
				Id,
				raw_item,
				"initWithTitle:action:keyEquivalent:",
				row_title,
				sel,
				key_str,
			),
		)
		if item == nil {
			return {}, .Native_Failure
		}
		defer release_obj(.Menu_Item, item)
		attach_witness(item, .Menu_Item)

		intrinsics.objc_send(nil, item, "setTarget:", Id(target))
		intrinsics.objc_send(nil, item, "setTag:", NS.Integer(row.tag))
		intrinsics.objc_send(nil, item, "setEnabled:", bool(row.enabled))
		intrinsics.objc_send(nil, item, "setState:", NS.Integer(1 if row.checked else 0))
		intrinsics.objc_send(nil, menu, "addItem:", item)
	}

	published = true
	return Menu{handle = rawptr(menu)}, .None
}

// Transfers +1 ownership of `m` to the current Objective-C autorelease pool, clears `m`,
// and returns the autoreleased NSMenu pointer (for Objective-C methods returning NSMenu *).
autorelease :: proc(m: ^Menu) -> rawptr {
	if !on_main() || m == nil || m.handle == nil {
		return nil
	}
	menu := Id(m.handle)
	m.handle = nil
	intrinsics.objc_send(Id, menu, "autorelease")
	g_released[.Menu] += 1
	return rawptr(menu)
}

// Disconnects targets/actions from all items, releases the NSMenu and clears `m`.
// Safe on nil or empty handles. Main thread only.
destroy :: proc(m: ^Menu) {
	if !on_main() || m == nil || m.handle == nil {
		return
	}
	menu := Id(m.handle)
	m.handle = nil
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	disconnect_items(menu)
	release_obj(.Menu, menu)
}

when ODIN_TEST {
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
