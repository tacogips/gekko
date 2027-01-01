#+build darwin
package screen_diagnostics

import "base:intrinsics"
import "core:fmt"
import NS "core:sys/darwin/Foundation"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import AK "vendor:darwin/AppKit"

screen_locked :: proc() -> bool {
	session := CG.SessionCopyCurrentDictionary()
	if session == nil {return false}
	defer CF.Release(session)
	key := NS.String.stringWithUTF8String("CGSSessionScreenIsLocked")
	value := (^NS.Number)(CF.DictionaryGetValue(session, key))
	return value != nil && value->boolValue()
}

// lifetime: the consumer owns win until this report returns.
report_cover :: proc(win: ^AK.Window, locked: bool) {
	fmt.printfln("screen locked=%v main display asleep=%v", locked, CG.DisplayIsAsleep(CG.MainDisplayID()))
	if win == nil {
		fmt.println("on-screen windows above: no native window")
		return
	}
	number := win->windowNumber()
	if number <= 0 || u64(number) > u64(max(u32)) {
		fmt.printfln("on-screen windows above: test window number unavailable (%d)", number)
		return
	}
	windows := CG.WindowListCopyWindowInfo(.OnScreenAboveWindow, CG.WindowID(number))
	if windows == nil {
		fmt.println("on-screen windows above: unavailable")
		return
	}
	defer CF.Release(windows)
	fmt.printfln("on-screen windows above: %d", CF.ArrayGetCount(windows))
	for i in 0 ..< CF.ArrayGetCount(windows) {
		row := CF.DictionaryRef(CF.ArrayGetValueAtIndex(windows, i))
		owner := CF.DictionaryGetValue(row, CG.WindowOwnerName)
		layer := (^NS.Number)(CF.DictionaryGetValue(row, CG.WindowLayer))
		bounds := CF.DictionaryRef(CF.DictionaryGetValue(row, CG.WindowBounds))
		rect: CG.Rect
		has_bounds := bounds != nil && bool(CG.RectMakeWithDictionaryRepresentation(bounds, &rect))
		fmt.printfln("owner=%q layer=%v bounds=%v available=%v",
		             window_owner(owner), layer->intValue() if layer != nil else -1, rect, has_bounds)
	}
}

// lifetime: the retained window info array owns the dictionary and its owner name.
@(private)
window_owner :: proc(value: rawptr) -> string {
	if value == nil {return ""}
	return string(intrinsics.objc_send(cstring, (^NS.Object)(value), "UTF8String"))
}
