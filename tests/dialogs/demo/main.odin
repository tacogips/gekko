package main

// Direct external consumer of the dialogs package: a status-only host (accessory
// application, no window) prompting through public calls only. Interactive mode asks one
// question and, when the first choice is taken, one file; `--smoke` exercises only the
// rejection paths and never presents a dialog, so checks can run it unattended.

import "core:fmt"
import "core:os"
import dlg "../../../dialogs"
import si "../../../status_item"

// Returns the process exit code.
interactive :: proc() -> int {
	labels := [3]string{"Import a file", "Skip import", "Cancel"}
	index, res := dlg.choose("Gekko import", "Choose how to continue.", labels[:])
	switch res {
	case .Accepted:
		// Only an Accepted result carries a usable index.
		fmt.println("choice:", labels[index])
		if index != 0 {
			return 0
		}
	case .Cancelled:
		fmt.println("cancelled")
		return 0
	case .Invalid, .Unavailable, .Allocation:
		fmt.eprintln("choose:", res)
		return 1
	}
	path, ores := dlg.open_file("Select a file", "Import")
	switch ores {
	case .Accepted:
		defer delete(path) // owned copy, released once with the allocator it was made with
		fmt.println("file:", path)
	case .Cancelled:
		fmt.println("no file selected")
	case .Invalid, .Unavailable, .Allocation:
		fmt.eprintln("open_file:", ores)
		return 1
	}
	return 0
}

smoke :: proc() -> int {
	one := [1]string{"only"}
	i, r := dlg.choose("title", "message", one[:])
	if r != .Invalid || i != -1 {
		fmt.eprintln("SMOKE one label:", r, i)
		return 1
	}
	two := [2]string{"ok", ""}
	i, r = dlg.choose("title", "message", two[:])
	if r != .Invalid || i != -1 {
		fmt.eprintln("SMOKE empty label:", r, i)
		return 1
	}
	p, pr := dlg.open_file("", "prompt")
	if pr != .Invalid || p != "" {
		fmt.eprintln("SMOKE empty title:", pr)
		return 1
	}
	fmt.println("SMOKE OK")
	return 0
}

main :: proc() {
	// The host starts the accessory application once; dialogs need no window.
	if res := si.begin_accessory(); res != .Ok {
		fmt.eprintln("begin_accessory:", res)
		os.exit(1)
	}
	if len(os.args) > 1 && os.args[1] == "--smoke" {
		os.exit(smoke())
	}
	os.exit(interactive())
}
