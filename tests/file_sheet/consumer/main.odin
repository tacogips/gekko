package main

// Isolated external consumer of dialogs/file_sheet with a Gekko owner: only public calls, the
// borrowed window number from window.native_window_number, and an application-owned path
// buffer. `--smoke` runs only rejection paths: no application, no window, no sheet, no
// activation and no file access, so checks can run it unattended.
//
// The application keeps every policy: this file decides the title, the extensions and what a
// chosen path means; the package only chooses one file.

import "core:fmt"
import "core:os"
import fs "../../../dialogs/file_sheet"
import win "../../../window"

// The application's single pending request for its window (nothing else is cached).
Importer :: struct {
	request: fs.Request,
	path:    [fs.MAX_PATH]u8, // application-owned storage for the delivered path
}

// Starts the chooser on a Gekko window. The window number is sampled now and never kept.
start :: proc(imp: ^Importer, w: ^win.Window) -> bool {
	if imp.request != 0 {
		return false
	}
	number, ok := win.native_window_number(w)
	if !ok {
		return false
	}
	options := fs.Options {
		title      = "Import",
		message    = "Choose a document",
		prompt     = "Import",
		extensions = []string{"pdf", "epub", "txt"},
	}
	request, _, started := fs.begin(number, options)
	if !started {
		return false
	}
	imp.request = request
	return true
}

// Called on ordinary main-loop ticks. The returned path aliases the importer's own buffer;
// the application re-checks that it may still act before using it.
tick :: proc(imp: ^Importer) -> (path: string, chosen: bool) {
	if imp.request == 0 {
		return "", false
	}
	status, n := fs.poll(imp.request, imp.path[:])
	switch status {
	case .Pending, .Unavailable:
		return "", false
	case .Chosen:
		imp.request = 0
		return string(imp.path[:n]), true
	case .Cancelled, .Failed, .Stale:
		imp.request = 0
	}
	return "", false
}

// Revocation, close hook and teardown: cancel first, then forget the handle.
stop :: proc(imp: ^Importer) {
	fs.cancel(imp.request)
	imp.request = 0
}

smoke :: proc() -> int {
	imp: Importer
	if start(&imp, nil) || imp.request != 0 {
		fmt.eprintln("SMOKE a missing window must not start")
		return 1
	}
	if _, why, ok := fs.begin(7, fs.Options{extensions = []string{"bad."}}); ok || why != .Invalid {
		fmt.eprintln("SMOKE malformed filter:", why)
		return 1
	}
	if _, why, ok := fs.begin(7, fs.Options{}); ok || why != .Unavailable {
		fmt.eprintln("SMOKE no application:", why)
		return 1
	}
	if s, n := fs.poll(0, imp.path[:]); s != .Stale || n != 0 {
		fmt.eprintln("SMOKE null request:", s)
		return 1
	}
	if _, chosen := tick(&imp); chosen {
		fmt.eprintln("SMOKE idle tick")
		return 1
	}
	stop(&imp)
	fmt.println("SMOKE OK")
	return 0
}

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "--smoke" {
		os.exit(smoke())
	}
	fmt.println("usage: consumer --smoke (the interactive presentation is not automated)")
}
