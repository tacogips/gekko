#+build darwin
package command_key_events

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import carbon "system:Carbon.framework"
foreign import cf "system:CoreFoundation.framework"

@(default_calling_convention = "c")
foreign carbon {
	kTISPropertyInputSourceID: rawptr
	kTISPropertyUnicodeKeyLayoutData: rawptr
	TISCreateInputSourceList :: proc(filter: rawptr, all: b8) -> rawptr ---
	TISCopyCurrentKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISCopyCurrentASCIICapableKeyboardLayoutInputSource :: proc() -> rawptr ---
	LMGetKbdType :: proc() -> u8 ---
	TISGetInputSourceProperty :: proc(source, key: rawptr) -> rawptr ---
	UCKeyTranslate :: proc(layout: rawptr, code, action: u16, mods, keyboard, options: u32, dead: ^u32, cap: uint, n: ^uint, out: [^]u16) -> i32 ---
}
@(default_calling_convention = "c")
foreign cf {
	CFDataGetBytePtr :: proc(d: rawptr) -> rawptr ---
	CFRelease :: proc(d: rawptr) ---
}

SHIFT :: u64(1) << 17
CONTROL :: u64(1) << 18
OPTION :: u64(1) << 19
COMMAND :: u64(1) << 20
DOWN :: 10
UP :: 11

// What one chosen event answers.
// lifetime: the test owns Answers, its strings and the layout through event disposal.
Answers :: struct {
	type:    u64,
	flags:   u64,
	code:    u16,
	plain:   ^NS.String, // charactersIgnoringModifiers
	command: ^NS.String, // charactersByApplyingModifiers:, unless layout is set
	layout:  rawptr, // UCKeyboardLayout
	asked:   u64,
	asks:    int,
}

IVAR: cstring : "answers"

@(private)
answers :: proc "contextless" (self: ^NS.Object) -> ^Answers {
	p: rawptr
	ObjC.object_getInstanceVariable((ObjC.id)(self), IVAR, &p)
	return (^Answers)(p)
}

translate :: proc "contextless" (layout: rawptr, code: u16, flags: u64, keyboard: u32 = 40) -> ([8]u16, uint) {
	mods: u32
	if flags & COMMAND != 0 {mods |= 1}
	if flags & SHIFT != 0 {mods |= 2}
	if flags & OPTION != 0 {mods |= 8}
	if flags & CONTROL != 0 {mods |= 16}
	dead: u32
	out: [8]u16
	n: uint
	if UCKeyTranslate(layout, code, 0, mods, keyboard, 1, &dead, 8, &n, raw_data(out[:])) != 0 {n = 0}
	return out, n
}

@(private)
class :: proc() -> ObjC.Class {
	@(static) cls: ObjC.Class
	if cls != nil {return cls}
	c := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSEvent"), "GekkoChosenKeyEvent", 0)
	assert(c != nil && bool(ObjC.class_addIvar(c, IVAR, 8, 3, "^v")))
	add :: proc(c: ObjC.Class, name: cstring, imp: rawptr, types: cstring) {
		assert(bool(ObjC.class_addMethod(c, ObjC.sel_registerName(name), auto_cast imp, types)))
	}
	add(c, "type", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL) -> u64 {return answers(s).type}), "Q@:")
	add(c, "modifierFlags", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL) -> u64 {return answers(s).flags}), "Q@:")
	add(c, "keyCode", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL) -> u16 {return answers(s).code}), "S@:")
	add(c, "isARepeat", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL) -> bool {return false}), "B@:")
	// plain key: this answers the old selector, so a test can tell the two apart.
	add(c, "charactersIgnoringModifiers", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL) -> ^NS.String {return answers(s).plain}), "@@:")
	add(c, "charactersByApplyingModifiers:", rawptr(proc "c" (s: ^NS.Object, _: NS.SEL, flags: u64) -> ^NS.String {
		a := answers(s)
		a.asked = flags
		a.asks += 1
		if a.layout == nil {return a.command}
		units, n := translate(a.layout, a.code, flags)
		return intrinsics.objc_send(^NS.String, (^NS.Object)(intrinsics.objc_find_class("NSString")), "stringWithCharacters:length:", raw_data(units[:]), n)
	}), "@@:Q")
	ObjC.objc_registerClassPair(c)
	cls = c
	return cls
}

event :: proc(a: ^Answers) -> ^NS.Object {
	o := ObjC.class_createInstance(class(), 0)
	assert(o != nil)
	ObjC.object_setInstanceVariable(o, IVAR, a)
	return (^NS.Object)(o)
}
dispose :: proc(e: ^NS.Object) {ObjC.object_dispose((ObjC.id)(e))}

// Never selects the source.
// lifetime: owner retains the input source and its layout data until layout_close.
Layout :: struct {owner, data: rawptr}
layout_open :: proc(id: ^NS.String) -> (Layout, bool) {
	filter := intrinsics.objc_send(rawptr, (^NS.Object)(intrinsics.objc_find_class("NSDictionary")), "dictionaryWithObject:forKey:", id, (^NS.Object)(kTISPropertyInputSourceID))
	list := TISCreateInputSourceList(filter, true)
	if list == nil {return {}, false}
	if intrinsics.objc_send(uint, (^NS.Object)(list), "count") != 1 {CFRelease(list); return {}, false}
	src := intrinsics.objc_send(rawptr, (^NS.Object)(list), "objectAtIndex:", uint(0))
	d := TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData)
	if d == nil {CFRelease(list); return {}, false}
	return {list, CFDataGetBytePtr(d)}, true
}
layout_current :: proc() -> (Layout, bool) {return layout_of(TISCopyCurrentKeyboardLayoutInputSource())}
// The layout macOS uses for ASCII input.
layout_ascii :: proc() -> (Layout, bool) {return layout_of(TISCopyCurrentASCIICapableKeyboardLayoutInputSource())}
// lifetime: the returned Layout takes over the caller's reference to src.
@(private)
layout_of :: proc(src: rawptr) -> (Layout, bool) {
	if src == nil {return {}, false}
	d := TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData)
	if d == nil {CFRelease(src); return {}, false}
	return {src, CFDataGetBytePtr(d)}, true
}
layout_close :: proc(l: ^Layout) {
	if l.owner != nil do CFRelease(l.owner)
	l^ = {}
}
