#+build darwin
package gekko_ime

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"

foreign import carbon "system:Carbon.framework"
foreign import core_foundation "system:CoreFoundation.framework"

@(private = "file", default_calling_convention = "c")
foreign carbon {
	kTISPropertyUnicodeKeyLayoutData: rawptr
	TISCopyCurrentASCIICapableKeyboardLayoutInputSource :: proc() -> rawptr ---
	TISGetInputSourceProperty :: proc(source, key: rawptr) -> rawptr ---
	LMGetKbdType :: proc() -> u8 ---
	UCKeyTranslate :: proc(layout: rawptr, code, action: u16, modifiers, keyboard, options: u32, dead: ^u32, capacity: uint, count: ^uint, out: [^]u16) -> i32 ---
}
@(private = "file", default_calling_convention = "c")
foreign core_foundation {
	CFDataGetBytePtr :: proc(data: rawptr) -> rawptr ---
	CFRelease :: proc(object: rawptr) ---
}

@(private = "file")
SHIFT_FLAG :: NS.UInteger(1) << 17
@(private = "file")
KEY_DOWN_ACTION :: u16(0) // kUCKeyActionDown
@(private = "file")
NO_DEAD_KEYS :: u32(1) // kUCKeyTranslateNoDeadKeysMask
@(private = "file")
SHIFT_STATE :: u32(2) // shiftKey >> 8

// The character this key gives in the layout macOS uses for ASCII input, with the event's
// Shift and in its case. For keys that are commands without Command held, such as Vim's.
// See "ASCII keys" in ime/design.md.
// The caller owns the borrowed event for the call. Call on the main thread.
ascii_key :: proc(event: rawptr) -> (key: rune, ok: bool) {
	if event == nil do return
	o := (^NS.Object)(event)
	if !intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSEvent")) do return
	// AppKit raises for any other type.
	type := intrinsics.objc_send(NS.UInteger, o, "type")
	if type != NS_KEY_DOWN && type != NS_KEY_UP do return
	source := TISCopyCurrentASCIICapableKeyboardLayoutInputSource()
	if source == nil do return
	defer CFRelease(source)
	data := TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) // borrowed from source
	if data == nil do return
	shift := intrinsics.objc_send(NS.UInteger, o, "modifierFlags") & SHIFT_FLAG != 0
	return layout_key(CFDataGetBytePtr(data), intrinsics.objc_send(u16, o, "keyCode"), shift, u32(LMGetKbdType()))
}

// One printable character of `layout`, a UCKeyboardLayout borrowed for the call. ascii_key uses it
// with the layout for ASCII input; with a layout of your own, nothing is selected or changed.
layout_key :: proc(layout: rawptr, code: u16, shift: bool, keyboard: u32) -> (key: rune, ok: bool) {
	if layout == nil || code > 127 do return
	dead: u32
	units: [4]u16
	count: uint
	status := UCKeyTranslate(layout, code, KEY_DOWN_ACTION, SHIFT_STATE if shift else 0, keyboard,
		NO_DEAD_KEYS, &dead, len(units), &count, raw_data(units[:]))
	if status != 0 || count != 1 do return
	unit := rune(units[0])
	switch unit {
	case 0 ..< 0x20, 0x7F ..< 0xA0, 0xD800 ..< 0xE000, 0xF700 ..= 0xF8FF: return
	}
	return unit, true
}
