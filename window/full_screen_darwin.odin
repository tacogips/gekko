#+build darwin
#+private
package window

// AppKit side of full screen (decisions: full_screen.odin). Main thread only.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

STYLE_RESIZABLE :: NS.UInteger(1 << 3)
STYLE_FULL_SCREEN :: NS.UInteger(1 << 14)
BEHAVIOR_PRIMARY :: NS.UInteger(1 << 7)
BEHAVIOR_AUXILIARY :: NS.UInteger(1 << 8)
BEHAVIOR_NONE :: NS.UInteger(1 << 9)

// The first four take a notification, the last two the window itself.
FULL_SCREEN_SELECTORS := [Full_Screen_Event]cstring {
	.Will_Enter   = "windowWillEnterFullScreen:",
	.Did_Enter    = "windowDidEnterFullScreen:",
	.Will_Leave   = "windowWillExitFullScreen:",
	.Did_Leave    = "windowDidExitFullScreen:",
	.Enter_Failed = "windowDidFailToEnterFullScreen:",
	.Leave_Failed = "windowDidFailToExitFullScreen:",
}

ak_full_screen :: proc(b: ^Backend, w: ^Window) -> Full_Screen_Facts {
	// lifetime: the session owns the native window until detach and release.
	win := w.native_state.window
	if win == nil {
		return {}
	}
	style := intrinsics.objc_send(NS.UInteger, win, "styleMask")
	behavior := intrinsics.objc_send(NS.UInteger, win, "collectionBehavior")
	return {
		full = style & STYLE_FULL_SCREEN != 0,
		can = style & STYLE_RESIZABLE != 0 && behavior & (BEHAVIOR_NONE | BEHAVIOR_AUXILIARY) == 0 &&
		intrinsics.objc_send(bool, win, "isVisible") && !intrinsics.objc_send(bool, win, "isMiniaturized"),
	}
}

// AppKit documents toggleFullScreen: only for a window with the Primary behavior. It is added
// at the first request, so a window that never asks keeps its behavior.
ak_toggle_full_screen :: proc(b: ^Backend, w: ^Window) {
	// lifetime: the session owns the native window until detach and release.
	win := w.native_state.window
	if win == nil {
		return
	}
	NS.scoped_autoreleasepool()
	behavior := intrinsics.objc_send(NS.UInteger, win, "collectionBehavior")
	if behavior & (BEHAVIOR_PRIMARY | BEHAVIOR_AUXILIARY | BEHAVIOR_NONE) == 0 {
		intrinsics.objc_send(nil, win, "setCollectionBehavior:", behavior | BEHAVIOR_PRIMARY)
		// A synchronous delegate call can stop the session or settle this request.
		if w.stopped || !w.full.sent do return
	}
	intrinsics.objc_send(nil, win, "toggleFullScreen:", (^NS.Object)(nil))
}

imp_full_screen :: proc "c" (self: ^NS.Object, cmd: NS.SEL, sender: ^NS.Object) {
	context = runtime.default_context()
	// lifetime: the session owns its delegate and clears its slot before release.
	w := delegate_window(self)
	if w == nil || sender == nil {
		return
	}
	NS.scoped_autoreleasepool()
	for name, e in FULL_SCREEN_SELECTORS {
		if ObjC.sel_registerName(name) != cmd {
			continue
		}
		mine := rawptr(sender) == rawptr(w.native_state.window) if e >= .Enter_Failed else note_is_window(w, (^NS.Notification)(sender))
		if mine {
			window_full_screen_event(w, e)
		}
		return
	}
}
