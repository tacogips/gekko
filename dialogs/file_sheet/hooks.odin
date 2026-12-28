#+build darwin
package file_sheet

// Private controlled-presenter seams for the host lifecycle tests. Everything here exists only
// when the package is built with -define:FILE_SHEET_TEST_HOOKS=true; a production build has
// none of these names (tests/file_sheet/check.py verifies the symbols are absent and that a
// consumer cannot name them without the define). The hooks replace only the AppKit Presenter;
// the host decisions, the state machine, the block ABI and the path extraction that run
// against it are the production code.

import st "state"

@(private)
TEST_HOOKS :: #config(FILE_SHEET_TEST_HOOKS, false)

// Keeps the import referenced in both configurations.
@(private)
Import_Anchor :: struct {
	phase: st.Phase,
}

when TEST_HOOKS {
	Presenter :: Presenter_Impl

	// A genuine close-observer block capturing `id` by value (+1, caller releases it), to be
	// held by a controlled presenter's observe and invoked through the block ABI.
	test_close_block :: proc(id: u64) -> rawptr {
		return n_close_block_new(id)
	}

	test_prewarmed :: proc() -> bool {
		return on_main() && g_prewarm.panel != nil
	}

	Test_Counts :: struct {
		records:   int, // requests not yet Free
		observers: int, // live close observers
		sheets:    int, // live sheets (panel and creator block ownership)
		pins:      int, // active frames
		acquired:  [2]int, // sheet, observer
		released:  [2]int,
		last:      u64, // the last issued request id
	}

	// The production AppKit presenter, to wrap or to delegate to.
	test_production :: proc() -> Presenter {
		return production_presenter()
	}

	test_install :: proc(p: Presenter) {
		g_presenter = p
	}

	test_restore :: proc() {
		g_presenter = production_presenter()
	}

	test_counts :: proc() -> Test_Counts {
		t := &g_table
		return Test_Counts {
			records = st.count_records(t),
			observers = st.count_live(t, .Observer),
			sheets = st.count_live(t, .Sheet),
			pins = st.count_pins(t),
			acquired = {t.acquired[.Sheet], t.acquired[.Observer]},
			released = {t.released[.Sheet], t.released[.Observer]},
			last = t.last,
		}
	}

	// The host's own native bookkeeping must be empty once every record is Free.
	test_native_clear :: proc() -> bool {
		for n in g_native {
			if n.panel != nil || n.block != nil || n.observer != nil {
				return false
			}
		}
		return true
	}

	// Moves the id counter, to reach exhaustion without issuing 2^64 requests.
	test_set_last_id :: proc(v: u64) {
		g_table.last = v
	}

	test_max_path :: proc() -> int {
		return st.MAX_PATH
	}
}
