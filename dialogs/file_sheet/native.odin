#+build darwin
#+private
package file_sheet

// AppKit side of the file sheet: the production Presenter, the only code that sends
// Objective-C messages for it. Every procedure runs on the main thread under the host in
// file_sheet.odin. No AppKit object, selector or response code leaves this package. A test
// build (hooks.odin) may replace the whole Presenter with a controlled one.

import "base:intrinsics"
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

Id :: ^NS.Object

UTF8_ENCODING :: 4

// The seam between the host's decisions and AppKit. Every field has a production
// implementation below; every handle is an opaque native reference owned as documented.
Presenter_Impl :: struct {
	app_ready:     proc() -> bool,
	window:        proc(number: int) -> rawptr, // the live parent for a window number (borrowed), or nil
	has_sheet:     proc(window: rawptr) -> bool, // the parent already shows a sheet
	observe:       proc(window: rawptr, id: u64) -> rawptr, // +1 close observer token, or nil
	unobserve:     proc(token: rawptr), // remove and release the token
	panel_new:     proc() -> rawptr, // +1 panel, or nil
	panel_setup:   proc(panel: rawptr, title, message, prompt: string, extensions: []string) -> bool,
	block_new:     proc(id: u64) -> rawptr, // +1 completion block capturing the id by value, or nil
	begin_sheet:   proc(panel, window, block: rawptr), // start without activation; AppKit copies the block
	end_sheet:     proc(owner: int, panel: rawptr), // end the matching attached sheet, if any
	release_panel: proc(panel: rawptr),
	release_block: proc(block: rawptr),
	urls:          proc(panel: rawptr) -> rawptr, // the selected URL list (borrowed to the pool)
	url_count:     proc(urls: rawptr) -> int,
	url_at:        proc(urls: rawptr, index: int) -> rawptr,
	url_is_file:   proc(url: rawptr) -> bool,
	url_path:      proc(url: rawptr) -> cstring, // the filesystem representation (borrowed to the pool)
}

@(private)
g_presenter := production_presenter()

production_presenter :: proc "contextless" () -> Presenter_Impl {
	return Presenter_Impl {
		app_ready = n_app_ready,
		window = n_window,
		has_sheet = n_has_sheet,
		observe = n_observe,
		unobserve = n_unobserve,
		panel_new = n_panel_new,
		panel_setup = n_panel_setup,
		block_new = n_block_new,
		begin_sheet = n_begin_sheet,
		end_sheet = n_end_sheet,
		release_panel = n_release,
		release_block = n_release_block,
		urls = n_urls,
		url_count = n_url_count,
		url_at = n_url_at,
		url_is_file = n_url_is_file,
		url_path = n_url_path,
	}
}

on_main :: proc "contextless" () -> bool {
	return pthread_main_np() == 1
}

class_id :: proc(name: cstring) -> Id {
	return (Id)(ObjC.objc_lookUpClass(name))
}

// NSApp when it exists. Never creates the shared application.
existing_app :: proc() -> Id {
	if NSApplicationMain == nil {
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

n_app_ready :: proc() -> bool {
	return existing_app() != nil
}

n_window :: proc(number: int) -> rawptr {
	app := existing_app()
	if app == nil || number <= 0 {
		return nil
	}
	return rawptr(intrinsics.objc_send(Id, app, "windowWithWindowNumber:", NS.Integer(number)))
}

n_has_sheet :: proc(window: rawptr) -> bool {
	return intrinsics.objc_send(Id, (Id)(window), "attachedSheet") != nil
}

n_observe :: proc(window: rawptr, id: u64) -> rawptr {
	center := intrinsics.objc_send(Id, class_id("NSNotificationCenter"), "defaultCenter")
	name := ns_string("NSWindowWillCloseNotification")
	block := NS.Block_createLocalWithParam(rawptr(uintptr(id)), close_block)
	if center == nil || name == nil || block == nil {
		release_obj(name)
		if block != nil {
			block->release()
		}
		return nil
	}
	token := intrinsics.objc_send(Id, center, "addObserverForName:object:queue:usingBlock:", name, (Id)(window), rawptr(nil), block)
	release_obj(name)
	block->release() // the center holds its own copy
	if token != nil {
		intrinsics.objc_send(Id, token, "retain")
	}
	return rawptr(token)
}

n_close_block_new :: proc(id: u64) -> rawptr {
	return rawptr(NS.Block_createLocalWithParam(rawptr(uintptr(id)), close_block))
}

n_unobserve :: proc(token: rawptr) {
	center := intrinsics.objc_send(Id, class_id("NSNotificationCenter"), "defaultCenter")
	if center != nil {
		intrinsics.objc_send(nil, center, "removeObserver:", (Id)(token))
	}
	release_obj((Id)(token))
}

n_panel_new :: proc() -> rawptr {
	panel := intrinsics.objc_send(Id, class_id("NSOpenPanel"), "openPanel") // autoreleased
	if panel == nil {
		return nil
	}
	intrinsics.objc_send(Id, panel, "retain")
	return rawptr(panel)
}

// One file, no directories, no packages as folders, no creation. Empty optional texts are
// not set. An extension list is applied whole or the call fails: never a wider filter.
n_panel_setup :: proc(panel: rawptr, title, message, prompt: string, extensions: []string) -> bool {
	p := (Id)(panel)
	intrinsics.objc_send(nil, p, "setCanChooseFiles:", bool(true))
	intrinsics.objc_send(nil, p, "setCanChooseDirectories:", bool(false))
	intrinsics.objc_send(nil, p, "setAllowsMultipleSelection:", bool(false))
	intrinsics.objc_send(nil, p, "setTreatsFilePackagesAsDirectories:", bool(false))
	intrinsics.objc_send(nil, p, "setCanCreateDirectories:", bool(false))
	if len(extensions) > 0 {
		raw := intrinsics.objc_send(Id, class_id("NSMutableArray"), "alloc")
		list := intrinsics.objc_send(Id, raw, "init") if raw != nil else nil
		if list == nil {
			return false
		}
		defer release_obj(list)
		for e in extensions {
			s := ns_string(e)
			if s == nil {
				return false
			}
			intrinsics.objc_send(nil, list, "addObject:", s)
			release_obj(s)
		}
		intrinsics.objc_send(nil, p, "setAllowedFileTypes:", list)
	}
	if len(title) > 0 {
		s := ns_string(title)
		if s == nil {
			return false
		}
		intrinsics.objc_send(nil, p, "setTitle:", s)
		release_obj(s)
	}
	if len(message) > 0 {
		s := ns_string(message)
		if s == nil {
			return false
		}
		intrinsics.objc_send(nil, p, "setMessage:", s)
		release_obj(s)
	}
	if len(prompt) > 0 {
		s := ns_string(prompt)
		if s == nil {
			return false
		}
		intrinsics.objc_send(nil, p, "setPrompt:", s)
		release_obj(s)
	}
	return true
}

n_block_new :: proc(id: u64) -> rawptr {
	return rawptr(NS.Block_createLocalWithParam(rawptr(uintptr(id)), sheet_block))
}

n_begin_sheet :: proc(panel, window, block: rawptr) {
	intrinsics.objc_send(nil, (Id)(panel), "beginSheetModalForWindow:completionHandler:", (Id)(window), (^NS.Block)(block))
}

// Only the matching attached sheet of the live parent is ended.
n_end_sheet :: proc(owner: int, panel: rawptr) {
	w := (Id)(n_window(owner))
	if w == nil || panel == nil {
		return
	}
	if rawptr(intrinsics.objc_send(Id, w, "attachedSheet")) != panel {
		return
	}
	intrinsics.objc_send(nil, w, "endSheet:returnCode:", (Id)(panel), NS.Integer(MODAL_CANCEL))
}

n_release :: proc(object: rawptr) {
	release_obj((Id)(object))
}

n_release_block :: proc(block: rawptr) {
	if block != nil {
		(^NS.Block)(block)->release()
	}
}

n_urls :: proc(panel: rawptr) -> rawptr {
	return rawptr(intrinsics.objc_send(Id, (Id)(panel), "URLs"))
}

n_url_count :: proc(urls: rawptr) -> int {
	return int(intrinsics.objc_send(NS.UInteger, (Id)(urls), "count"))
}

n_url_at :: proc(urls: rawptr, index: int) -> rawptr {
	return rawptr(intrinsics.objc_send(Id, (Id)(urls), "objectAtIndex:", NS.UInteger(index)))
}

n_url_is_file :: proc(url: rawptr) -> bool {
	return bool(intrinsics.objc_send(bool, (Id)(url), "isFileURL"))
}

n_url_path :: proc(url: rawptr) -> cstring {
	return intrinsics.objc_send(cstring, (Id)(url), "fileSystemRepresentation")
}
