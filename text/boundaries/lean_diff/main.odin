#+build darwin
package main

// Runs real gekko_text.index_table_init + caret_stop_units on the five
// Gekko.Text.Caret.vectors inputs (including the synthetic [0,2,3] native omission
// for "abc") and independently runs public gekko_text.caret_boundaries on each
// input with real Core Foundation segmentation. check.py evaluates Caret.lean
// directly with Lean and compares every row and length.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import text "../.."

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
	omitted := [3]int{0, 2, 3}
	cases := [5]Case {
		{text = ""},
		{text = "a😀b"},
		{text = "e\u0301x"},
		{text = "🇯🇵🇺🇸"},
		{text = "abc", custom_native = omitted[:]},
	}

	for c, idx in cases {
		tab: text.Index_Table
		if err := text.index_table_init(&tab, c.text, alloc); err != .None {
			fmt.eprintfln("index_table_init case %d failed: %v", idx, err)
			os.exit(1)
		}
		native := c.custom_native if len(c.custom_native) > 0 else tab.units
		units, uerr := text.caret_stop_units(c.text, &tab, native, alloc)
		if uerr != .None {
			text.index_table_destroy(&tab)
			fmt.eprintfln("caret_stop_units case %d failed: %v", idx, uerr)
			os.exit(1)
		}
		fmt.printfln("FILTER %d %s", idx, format_units(units))
		delete(units, alloc)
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
