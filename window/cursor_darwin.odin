#+build darwin
package window

import "base:runtime"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"

// lifetime: the window owns the view and tracking area until detach.
@(private)
ak_cursor :: proc(b: ^Backend, w: ^Window, shape: Cursor) -> bool {
	when WINDOW_HIDDEN_PRESENTATION {return false}
	ns := &w.native_state
	if !bool(NS.Thread.isMainThreadStatic()) || w.config.unattended || !ns.bound || ns.view == nil ||
	   (shape != .Arrow && (ns.synthetic != nil || ns.synthetic_pinch)) {
		return false
	}
	NS.scoped_autoreleasepool()
	// lifetime: NSCursor supplies borrowed system cursors used within this call.
	cursor: ^AK.Cursor
	switch shape {
	case .Arrow:             cursor = AK.Cursor.arrowCursor()
	case .Text:              cursor = AK.Cursor.IBeamCursor()
	case .Pointing_Hand:     cursor = AK.Cursor.pointingHandCursor()
	case .Resize_Horizontal: cursor = AK.Cursor.resizeLeftRightCursor()
	case .Resize_Vertical:   cursor = AK.Cursor.resizeUpDownCursor()
	case .Open_Hand:         cursor = AK.Cursor.openHandCursor()
	case .Closed_Hand:       cursor = AK.Cursor.closedHandCursor()
	}
	if cursor == nil {return false}
	if shape != .Arrow && ns.cursor_area == nil {
		raw := AK.TrackingArea.alloc()
		if raw == nil do return false
		area := raw->initWithRect(
			ns.view->bounds(), {.CursorUpdate, .ActiveInKeyWindow, .InVisibleRect}, ns.view, nil,
		)
		if area != nil {
			ns.cursor_area = area
			ns.view->addTrackingArea(area)
		}
	}
	cursor->set()
	return true
}

@(private)
ak_cursor_unwatch :: proc(w: ^Window) {
	// lifetime: the session owns the tracking area's +1; the view also retains it while attached.
	ns := &w.native_state
	area := ns.cursor_area
	if area == nil {return}
	ns.cursor_area = nil
	if ns.view != nil {ns.view->removeTrackingArea(area)}
	area->release()
}

// lifetime: the AppKit callback borrows self and event; the binding borrows the session.
@(private)
imp_cursor_update :: proc "c" (self: ^MTK.View, sel: NS.SEL, event: ^AK.Event) {
	context = runtime.default_context()
	w := bound_window(self)
	if w == nil || event == nil || !deliverable(w) {return}
	NS.scoped_autoreleasepool()
	if w.native_state.cursor_area == nil {
		super_event(self, sel, event)
		return
	}
	window_cursor_sync(w, true)
}
