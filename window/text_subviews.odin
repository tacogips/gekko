#+build darwin
package window

// Allow descendants of the native content view to receive pointer and keyboard input.
allow_text_subviews :: proc(w: ^Window, on: bool) -> bool {
	if !side_native_main() || w == nil do return false
	if w.phase != .Live && !(w.phase == .Starting && w.init_entered && w.depth > 0) do return false
	w.text_subviews = on
	return true
}
