#+build darwin
package gekko_text_field

// Work counters for the cost tests. Compiled out unless TEXT_FIELD_COUNT_WORK is set.
TEXT_FIELD_COUNT_WORK :: #config(TEXT_FIELD_COUNT_WORK, false)

when TEXT_FIELD_COUNT_WORK {
	Work :: struct {
		stop_comparisons: int, // offsets examined by stop_before and stop_after
		stop_builds:      int, // runs of caret_stops over a whole value
		paragraph_calls:  int, // calls of paragraph_bounds
		undo_moves:       int, // undo records shifted to close the gap left by eviction
		row_shapes:       int, // lines initialized to lay out rows
	}

	@(private, thread_local)
	work: Work

	work_reset :: proc() {
		work = {}
	}

	work_read :: proc() -> Work {
		return work
	}
}
