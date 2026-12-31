// General NSMenu builder from plain row descriptors with a caller-supplied target and selector.
package gekko_native_menu

Row :: struct {
	title:          string,
	tag:            int,    // NSInteger tag stored on the NSMenuItem
	enabled:        bool,
	checked:        bool,
	separator:      bool,
	key_equivalent: string, // optional single-character shortcut; empty for none
}

Error :: enum u8 {
	None,
	Not_Main_Thread,
	Invalid_Argument,
	Native_Failure,
}

// Opaque handle owning a +1 NSMenu reference. Zero means empty or released.
// Never copy a live Menu; pass by pointer to `destroy` or `autorelease`.
Menu :: struct {
	handle: rawptr,
}

// Returns the borrowed NSMenu pointer, or nil if empty.
native :: proc "contextless" (m: Menu) -> rawptr {
	return m.handle
}

@(private)
has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}
