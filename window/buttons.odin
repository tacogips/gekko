package window

Mouse_Button :: enum u8 {Secondary, Middle}

// The embedded pointer has kind Down, Drag or Up and uses logical points.
Button_Event :: struct {
	button:  Mouse_Button,
	pointer: Pointer,
}

@(private)
window_deliver_button :: proc(w: ^Window, event: Button_Event) -> bool {
	if w == nil || !dispatch_begin(w) {
		return false
	}
	defer dispatch_end(w)
	p := event.pointer
	if event.button > .Middle || !replace_pointer_allowed(w, p.kind, int(event.button) + 1) do return false
	window_cursor_track(w, p.kind, p.x, p.y)
	consumed := w.hooks.button != nil
	if consumed {
		context = w.ctx
		w.hooks.button(w, w.user, event)
	}
	window_cursor_sync(w)
	return consumed
}
