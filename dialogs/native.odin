#+build darwin
#+private
package dialogs

// AppKit backend: one NSAlert or NSOpenPanel per admitted call, presented app-modally on
// the main thread. Everything native is created, used and released inside one call; no
// native reference, selector or response code leaves this package. Every procedure here
// runs under the admission guard of the facade (see dialogs.odin).

import "base:intrinsics"
import "base:runtime"
import st "state"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

foreign import system_lib "system:System.framework"
foreign import appkit_lib "system:AppKit.framework"

@(private = "file", default_calling_convention = "c")
foreign system_lib {
	pthread_main_np :: proc() -> i32 ---
	dlsym :: proc(handle: rawptr, name: cstring) -> rawptr ---
}

@(private = "file", default_calling_convention = "c")
foreign appkit_lib {
	NSApplicationMain :: proc(argc: i32, argv: [^]cstring) -> i32 ---
}

// Referencing an AppKit symbol keeps the framework linked for the class lookups below.
appkit_linked :: proc() -> bool {
	return NSApplicationMain != nil
}

Id :: ^NS.Object

POLICY_ACCESSORY :: 1
POLICY_PROHIBITED :: 2
UTF8_ENCODING :: 4
ALERT_FIRST_BUTTON :: 1000 // NSAlertFirstButtonReturn
MODAL_OK :: 1 // NSModalResponseOK
MODAL_CANCEL :: 0 // NSModalResponseCancel
ALERT_STYLE_INFORMATIONAL :: 1

on_main :: proc "contextless" () -> bool {
	return pthread_main_np() == 1
}

class_id :: proc(name: cstring) -> Id {
	return (Id)(ObjC.objc_lookUpClass(name))
}

// NSApp when it exists. Never creates the shared application.
existing_app :: proc() -> Id {
	if !appkit_linked() {
		return nil
	}
	p := dlsym(rawptr(~uintptr(1)), "NSApp") // RTLD_DEFAULT
	if p == nil {
		return nil
	}
	return (^Id)(p)^
}

release_obj :: proc(o: Id) {
	if o != nil {
		intrinsics.objc_send(nil, o, "release")
	}
}

// A +1 NSString copied from the caller's bytes (never a no-copy borrow), or nil.
ns_string :: proc(s: string) -> Id {
	raw := intrinsics.objc_send(Id, class_id("NSString"), "alloc")
	if raw == nil {
		return nil
	}
	if len(s) == 0 {
		return intrinsics.objc_send(Id, raw, "init")
	}
	return intrinsics.objc_send(Id, raw, "initWithBytes:length:encoding:", rawptr(raw_data(s)), NS.UInteger(len(s)), NS.UInteger(UTF8_ENCODING))
}

// ---- admission checks beyond the arguments ------------------------------------------

// A usable application, an activation policy that can show windows, no other modal session.
ready_for_modal :: proc(app: Id) -> bool {
	if app == nil {
		return false
	}
	if int(intrinsics.objc_send(NS.Integer, app, "activationPolicy")) == POLICY_PROHIBITED {
		return false
	}
	return intrinsics.objc_send(Id, app, "modalWindow") == nil
}

// ---- focus -------------------------------------------------------------------------------

Focus :: struct {
	was_active: bool,
	key:        Id, // retained prior key window, or nil
}

// Records the prior focus and requests activation for an inactive accessory app.
focus_enter :: proc(app: Id) -> Focus {
	f := Focus {
		was_active = intrinsics.objc_send(bool, app, "isActive"),
	}
	if k := intrinsics.objc_send(Id, app, "keyWindow"); k != nil {
		intrinsics.objc_send(Id, k, "retain")
		f.key = k
	}
	accessory := intrinsics.objc_send(NS.Integer, app, "activationPolicy") == POLICY_ACCESSORY
	if st.wants_activation(accessory, f.was_active) {
		intrinsics.objc_send(nil, app, "activateIgnoringOtherApps:", bool(true))
	}
	return f
}

// Restores the prior key window or activation unless focus moved in the meantime.
focus_leave :: proc(app: Id, f: ^Focus) {
	cur := intrinsics.objc_send(Id, app, "keyWindow")
	if f.key != nil {
		if cur == nil && intrinsics.objc_send(bool, f.key, "isVisible") && intrinsics.objc_send(bool, f.key, "canBecomeKeyWindow") {
			intrinsics.objc_send(nil, f.key, "makeKeyWindow")
		}
		release_obj(f.key)
		f.key = nil
	}
	// Activation is deliberately not undone: an asynchronous deactivate races the next
	// presentation's activation, leaving its modal window neither key nor active.
}

// ---- choose ------------------------------------------------------------------------------

fin :: proc(token: u64, o: st.Outcome, index := -1) {
	st.finish(&g_machine, token, o, index, false)
}

// Presents the alert and completes the admission exactly once.
native_choose :: proc(token: u64, title, message: string, labels: []string) {
	app := existing_app()
	if !ready_for_modal(app) {
		fin(token, .Unavailable)
		return
	}
	raw := intrinsics.objc_send(Id, class_id("NSAlert"), "alloc")
	alert := intrinsics.objc_send(Id, raw, "init") if raw != nil else nil
	if alert == nil {
		fin(token, .Unavailable)
		return
	}
	defer release_obj(alert)
	ts, ms := ns_string(title), ns_string(message)
	defer release_obj(ts)
	defer release_obj(ms)
	if ts == nil || ms == nil {
		fin(token, .Unavailable)
		return
	}
	intrinsics.objc_send(nil, alert, "setMessageText:", ts)
	intrinsics.objc_send(nil, alert, "setInformativeText:", ms)
	intrinsics.objc_send(nil, alert, "setAlertStyle:", NS.UInteger(ALERT_STYLE_INFORMATIONAL))
	last := len(labels) - 1
	for l, i in labels {
		ls := ns_string(l)
		if ls == nil {
			fin(token, .Unavailable)
			return
		}
		btn := intrinsics.objc_send(Id, alert, "addButtonWithTitle:", ls)
		release_obj(ls)
		if btn == nil {
			fin(token, .Unavailable)
			return
		}
		// Return activates the first button; Escape belongs to the caller's last one only.
		key := ""
		if i == 0 {
			key = "\r"
		} else if i == last {
			key = "\x1b"
		}
		ks := ns_string(key)
		if ks == nil {
			fin(token, .Unavailable)
			return
		}
		intrinsics.objc_send(nil, btn, "setKeyEquivalent:", ks)
		release_obj(ks)
	}
	focus := focus_enter(app)
	fixture_begin(.Alert, alert)
	response := intrinsics.objc_send(NS.Integer, alert, "runModal")
	fixture_end()
	focus_leave(app, &focus)
	o, idx := st.choice_outcome(len(labels), int(response) - ALERT_FIRST_BUTTON)
	fin(token, o, idx)
}

// ---- open file ------------------------------------------------------------------------

// The local, existing, regular-file test of one selected URL. Returns the NSString path
// as an Odin string view. When `buf` is given the bytes are copied into it right away
// (rejecting a path that does not fit), so the view never depends on the lifetime of the
// NSString's transient UTF-8 buffer across the later metadata calls.
validate_url :: proc(url: Id, buf: []u8 = nil) -> (path: string, ok: bool) {
	if url == nil || !intrinsics.objc_send(bool, url, "isFileURL") {
		return "", false
	}
	host := intrinsics.objc_send(Id, url, "host")
	host_s := ""
	if host != nil {
		host_s = string(intrinsics.objc_send(cstring, host, "UTF8String"))
	}
	if !st.valid_authority(host_s, host != nil) {
		return "", false
	}
	ns_path := intrinsics.objc_send(Id, url, "path")
	if ns_path == nil {
		return "", false
	}
	p := string(intrinsics.objc_send(cstring, ns_path, "UTF8String"))
	if len(p) == 0 || p[0] != '/' {
		return "", false
	}
	if buf != nil {
		if len(p) > len(buf) {
			return "", false
		}
		copy(buf, p)
		p = string(buf[:len(p)])
	}
	// Metadata only: the resolved target must be an existing regular file.
	resolved := intrinsics.objc_send(Id, url, "URLByResolvingSymlinksInPath")
	if resolved == nil {
		return "", false
	}
	key := ns_string("NSURLIsRegularFileKey")
	if key == nil {
		return "", false
	}
	defer release_obj(key)
	value: Id
	got := intrinsics.objc_send(bool, resolved, "getResourceValue:forKey:error:", &value, key, rawptr(nil))
	if !got || value == nil || !intrinsics.objc_send(bool, value, "boolValue") {
		return "", false
	}
	return p, true
}

// Selects, validates and copies the path, then completes the admission exactly once.
native_open :: proc(token: u64, title, prompt: string, allocator: runtime.Allocator, out: ^string) {
	app := existing_app()
	if !ready_for_modal(app) {
		fin(token, .Unavailable)
		return
	}
	panel := intrinsics.objc_send(Id, class_id("NSOpenPanel"), "openPanel") // autoreleased
	ts, ps := ns_string(title), ns_string(prompt)
	defer release_obj(ts)
	defer release_obj(ps)
	if panel == nil || ts == nil || ps == nil {
		fin(token, .Unavailable)
		return
	}
	intrinsics.objc_send(nil, panel, "setTitle:", ts)
	intrinsics.objc_send(nil, panel, "setPrompt:", ps)
	intrinsics.objc_send(nil, panel, "setCanChooseFiles:", bool(true))
	intrinsics.objc_send(nil, panel, "setCanChooseDirectories:", bool(false))
	intrinsics.objc_send(nil, panel, "setAllowsMultipleSelection:", bool(false))
	intrinsics.objc_send(nil, panel, "setTreatsFilePackagesAsDirectories:", bool(false))
	intrinsics.objc_send(nil, panel, "setCanCreateDirectories:", bool(false))
	focus := focus_enter(app)
	fixture_begin(.Panel, panel)
	response := intrinsics.objc_send(NS.Integer, panel, "runModal")
	fixture_end()
	focus_leave(app, &focus)
	if int(response) == MODAL_CANCEL {
		fin(token, .Cancelled)
		return
	}
	if int(response) != MODAL_OK {
		fin(token, .Unavailable)
		return
	}
	urls := selected_urls(panel)
	if urls == nil || int(intrinsics.objc_send(NS.UInteger, urls, "count")) != 1 {
		fin(token, .Unavailable)
		return
	}
	url := intrinsics.objc_send(Id, urls, "objectAtIndex:", NS.UInteger(0))
	stable: [4096]u8
	path, ok := validate_url(url, stable[:])
	if !ok {
		fin(token, .Unavailable)
		return
	}
	// The owned copy is complete before success is committed.
	buf, err := make([]u8, len(path), allocator)
	if err != nil || len(buf) != len(path) {
		fin(token, .Allocation)
		return
	}
	copy(buf, path)
	out^ = string(buf)
	st.finish(&g_machine, token, .Accepted, -1, true)
}
