#+build darwin
package gekko_ime

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import "core:unicode"

@(private = "file")
SHIFT :: NS.UInteger(1) << 17
@(private = "file")
COMMAND :: NS.UInteger(1) << 20

// The character the active layout gives for this key with Command held, in lower case.
// See "Command keys" in ime/design.md.
// The caller owns the borrowed event for the call. Call on the main thread.
command_key :: proc(event: rawptr) -> (key: rune, ok: bool) {
	if event == nil do return
	o := (^NS.Object)(event)
	if !intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSEvent")) do return
	// AppKit raises for any other type.
	type := intrinsics.objc_send(NS.UInteger, o, "type")
	if type != NS_KEY_DOWN && type != NS_KEY_UP do return
	NS.scoped_autoreleasepool()
	flags := intrinsics.objc_send(NS.UInteger, o, "modifierFlags")
	chars := intrinsics.objc_send(^NS.String, o, "charactersByApplyingModifiers:", COMMAND | (flags & SHIFT))
	if chars == nil || chars->length() != 1 do return
	unit := chars->characterAtIndex(0)
	if unit >= 0xD800 && unit <= 0xDFFF do return
	return unicode.to_lower(rune(unit)), true
}
