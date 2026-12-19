#+build darwin
package main

// Runs real gekko_text.index_table_init + caret_stop_units on the six
// Gekko.Text.Sweep.vectors inputs (empty, a😀b, e+U+0301+x, 🇯🇵🇺🇸, abc with
// synthetic [0,2,3], and 😀+U+0301 with misaligned surrogate interior [0,1,3]).
// Also exercises public gekko_text.caret_boundaries on each text input and checks
// zero leaks / zero bad frees.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import text "../.."

error_name :: proc(e: text.Error) -> string {
	switch e {
	case .None:
		return "None"
	case .Invalid_UTF8:
		return "Invalid_UTF8"
	case .Hard_Break:
		return "Hard_Break"
	case .Bad_Size:
		return "Bad_Size"
	case .Bad_Input:
		return "Bad_Input"
	case .Too_Large:
		return "Too_Large"
	case .Allocation:
		return "Allocation"
	case .Native:
		return "Native"
	case .Inconsistent_Ranges:
		return "Inconsistent_Ranges"
	case .Stale_Scale:
		return "Stale_Scale"
	case .Not_Ready:
		return "Not_Ready"
	case .Metal:
		return "Metal"
	}
	return "Unknown"
}

format_units :: proc(units: []int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for u, i in units {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, "%d", u)
	}
	return strings.to_string(b)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Case :: struct {
		text:          string,
		custom_native: []int,
	}
	abc_native := [3]int{0, 2, 3}
	sur_native := [3]int{0, 1, 3}
	cases := [6]Case {
		{text = ""},
		{text = "a😀b"},
		{text = "e\u0301x"},
		{text = "🇯🇵🇺🇸"},
		{text = "abc", custom_native = abc_native[:]},
		{text = "😀\u0301", custom_native = sur_native[:]},
	}

	for c, idx in cases {
		tab: text.Index_Table
		if err := text.index_table_init(&tab, c.text, alloc); err != .None {
			fmt.eprintfln("index_table_init case %d failed: %v", idx, err)
			os.exit(1)
		}
		native := c.custom_native if len(c.custom_native) > 0 else tab.units
		units, uerr := text.caret_stop_units(c.text, &tab, native, alloc)
		is_nil := units == nil
		fmt.printfln("SWEEP %d %s nil=%v %s", idx, error_name(uerr), is_nil, format_units(units))
		if units != nil {
			delete(units, alloc)
		}
		text.index_table_destroy(&tab)

		pub_units, perr := text.caret_boundaries(c.text, alloc)
		if perr != .None {
			fmt.eprintfln("caret_boundaries case %d failed: %v", idx, perr)
			os.exit(1)
		}
		fmt.printfln("PUBLIC %d %s", idx, format_units(pub_units))
		delete(pub_units, alloc)

		free_all(context.temp_allocator)
	}

	leaks := len(track.allocation_map)
	bad_frees := len(track.bad_free_array)
	fmt.printfln("MEM leaks=%d bad_frees=%d", leaks, bad_frees)
	if leaks != 0 || bad_frees != 0 {
		os.exit(3)
	}
}
