#+build darwin
#+private
package window

// Native source of the frame clock: the CADisplayLink that NSWindow makes for itself. AppKit
// moves it to the display the window is on. The link retains the window delegate until it is
// invalidated; the delegate's session slot and the link identity reject late senders.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

FRAME_TICK_SEL: cstring : "gekkoFrameTick:"

ak_frame_clock :: proc(b: ^Backend, w: ^Window, on: bool) -> bool {
	ns := &w.native_state
	if !on {
		if link := ns.clock_link; link != nil {
			ns.clock_link = nil
			intrinsics.objc_send(nil, link, "invalidate")
			link->release()
		}
		return true
	}
	make_sel := ObjC.sel_registerName("displayLinkWithTarget:selector:")
	if ns.window == nil || ns.window_delegate == nil || !intrinsics.objc_send(bool, ns.window, "respondsToSelector:", make_sel) {
		return false
	}
	NS.scoped_autoreleasepool()
	link := intrinsics.objc_send(^NS.Object, ns.window, "displayLinkWithTarget:selector:", ns.window_delegate, ObjC.sel_registerName(FRAME_TICK_SEL))
	if link == nil {
		return false
	}
	link->retain()
	ns.clock_link = link
	loop := intrinsics.objc_send(^NS.Object, (^NS.Object)(intrinsics.objc_find_class("NSRunLoop")), "mainRunLoop")
	// The exported constant, not an equal string: the link ignores other string objects without
	// an error. Common modes: ticks continue during live resize, scrolling and sheets.
	intrinsics.objc_send(nil, link, "addToRunLoop:forMode:", loop, NS.RunLoopCommonModes)
	return true
}

imp_frame_tick :: proc "c" (self: ^NS.Object, _: NS.SEL, link: ^NS.Object) {
	context = runtime.default_context()
	w := delegate_window(self)
	if w == nil || link == nil || w.native_state.clock_link != link {
		return
	}
	NS.scoped_autoreleasepool()
	shown := intrinsics.objc_send(f64, link, "targetTimestamp")
	interval := shown - intrinsics.objc_send(f64, link, "timestamp")
	if !finite(shown) || !finite(interval) || abs(shown) > 1e12 || abs(interval) > 1e6 {
		return
	}
	window_frame_tick(w, i64(shown * 1e6), i64(interval * 1e6))
}
