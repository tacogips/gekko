#+build darwin
#+private
package window

// Test-only presentation for the resident consumer (tests/resident_window). Built only with
// -define:WINDOW_HIDDEN_PRESENTATION=true; in every other build `ak_front` and `ak_update` are
// unchanged. The window, view, delegates, timer, renderer, resident driver and native close are
// the production ones. What differs: the window is never ordered, made key or activated, and
// because AppKit draws no unordered view by itself, the owner update draws it.

import "base:intrinsics"

WINDOW_HIDDEN_PRESENTATION :: #config(WINDOW_HIDDEN_PRESENTATION, false)

ak_front_hidden :: proc(w: ^Window) -> bool {
	ns := &w.native_state
	if !bd_front_recheck(w) {
		return false
	}
	window_seed_visibility(w, bd_sample_visible(w))
	if w.stopped {
		return true
	}
	if !bool(ns.window->makeFirstResponder(ns.view)) {
		return w.stopped
	}
	if !w.stopped {
		focus_sync(w)
	}
	return true
}

// One real draw of a dirty view through MTKView and the normal draw delegate. A frame that
// cannot get a drawable stays dirty and is retried by the next owner update.
ak_hidden_draw :: proc(w: ^Window) {
	ns := &w.native_state
	if ns.view == nil || !dirty_draw_eligible(w) || w.in_draw || callback_active(w) {
		return
	}
	calls := ns.u_delegate_calls
	intrinsics.objc_send(nil, ns.view, "draw")
	if ns.u_delegate_calls == calls && !w.stopped && ns.bound {
		ak_draw_in_view(&ns.view_delegate, ns.view)
	}
}
