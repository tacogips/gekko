#+build darwin
package rest_gekko_prewarm

import "base:intrinsics"
import "core:fmt"
import "core:os"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import "core:time"
import fs "../../../dialogs/file_sheet"

Id :: ^NS.Object

hidden_and_inactive :: proc(app: ^AK.Application) -> bool {
	// lifetime: AppKit owns the windows returned by the application under this pool.
	windows := intrinsics.objc_send(Id, app, "windows")
	count := intrinsics.objc_send(NS.UInteger, windows, "count")
	for i in 0..<count {
		win := intrinsics.objc_send(Id, windows, "objectAtIndex:", i)
		if intrinsics.objc_send(bool, win, "isVisible") {
			fmt.eprintln("a window was visible")
			return false
		}
	}
	ws := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSWorkspace")), "sharedWorkspace")
	front := intrinsics.objc_send(Id, ws, "frontmostApplication")
	active := intrinsics.objc_send(bool, app, "isActive")
	front_pid := intrinsics.objc_send(i32, front, "processIdentifier")
	if active || front_pid == i32(os.get_pid()) {
		fmt.eprintln("the prewarm process became active or frontmost")
		return false
	}
	return true
}

run :: proc() -> bool {
	NS.scoped_autoreleasepool()
	app := AK.Application.sharedApplication()
	if app == nil {
		fmt.eprintln("AppKit did not create the shared application")
		return false
	}
	prohibited :: NS.Integer(2)
	intrinsics.objc_send(bool, app, "setActivationPolicy:", prohibited)
	policy := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	if policy != prohibited {
		fmt.eprintln("activation policy did not become Prohibited:", policy)
		return false
	}
	if !hidden_and_inactive(app) {return false}
	start := time.tick_now()
	reason, ok := fs.prewarm()
	first := time.tick_since(start)
	if !ok {
		fmt.eprintln("prewarm:", reason)
		return false
	}
	defer fs.discard_prewarmed()
	start = time.tick_now()
	_, ok = fs.prewarm()
	next := time.tick_since(start)
	if !ok || !hidden_and_inactive(app) {return false}
	fs.discard_prewarmed()
	if !hidden_and_inactive(app) {return false}
	fmt.println("PREWARM OK", first, next)
	return true
}

main :: proc() {
	if !run() {os.exit(1)}
}
