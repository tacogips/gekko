package gekko_text

// Thin replay-only bridge over the symlinked production `text/index.odin`.
// Exposes the package-private header check and single-comparison cursor step
// without modifying `package gekko_text`'s exported ABI.

Step :: Sweep_Step

check_header :: proc(table: ^Index_Table, native: []int) -> (count: int, err: Error) {
	return caret_sweep_check_header(table, native)
}

compare_step :: proc(units: []int, cursor: int, prev: int, u: int) -> Step {
	return caret_sweep_compare(units, cursor, prev, u)
}
