#+build darwin
package window

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"

ak_visibility :: proc(b: ^Backend, w: ^Window) -> Visibility {
	win := w.native_state.window
	if win == nil {
		return .Visible
	}
	if !intrinsics.objc_send(bool, win, "isVisible") || intrinsics.objc_send(bool, win, "isMiniaturized") {
		return .Hidden
	}
	return .Visible if u64(intrinsics.objc_send(NS.UInteger, win, "occlusionState")) & 2 != 0 else .Covered
}
