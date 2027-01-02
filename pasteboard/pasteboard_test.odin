#+test
#+build darwin
package pasteboard

// Pure unit tests: classifiers and the off-main-thread rejection of both operations.
// Nothing here can reach a pasteboard. `odin test` runs test procedures on worker
// threads, so the thread checks come first and return before any board lookup. Every
// AppKit exercise lives in the standalone mains under native/, consumer/ and replay/,
// which run on the real main thread against disposable boards.

import "base:runtime"
import "core:testing"
import "core:thread"
import "../text_index"

CAP :: u64(1 << 24)

@(test)
cap_is_inclusive :: proc(t: ^testing.T) {
	testing.expect(t, cap_ok(0))
	testing.expect(t, cap_ok(1))
	testing.expect(t, cap_ok(CAP - 1))
	testing.expect(t, cap_ok(CAP))
	testing.expect(t, !cap_ok(CAP + 1))
	testing.expect(t, !cap_ok(u64(max(i64))))
	testing.expect(t, !cap_ok(u64(max(i64)) + 1))
	testing.expect(t, !cap_ok(max(u64)))
}

@(test)
meta_classifier_covers_nil_types :: proc(t: ^testing.T) {
	// nil types: absent only for non-nil, confirmed-empty items.
	testing.expect_value(t, classify_meta(true, false, false, 0), Meta.Absent)
	testing.expect_value(t, classify_meta(true, false, true, 0), Meta.Failed)
	testing.expect_value(t, classify_meta(true, false, false, 1), Meta.Failed)
	testing.expect_value(t, classify_meta(true, false, true, 3), Meta.Failed)
	// non-nil types: the type's presence decides.
	testing.expect_value(t, classify_meta(false, true, true, 0), Meta.Present)
	testing.expect_value(t, classify_meta(false, false, true, 0), Meta.Absent)
	testing.expect_value(t, classify_meta(false, false, false, 5), Meta.Absent)
}

// Exhaustive check of the metadata decision against an independently written table:
// only a nil `types` with non-nil, confirmed-empty items is trusted as absence, and a
// present `types` decides by the type alone, whatever the (unqueried) item arguments say.
@(test)
meta_classifier_matches_independent_table :: proc(t: ^testing.T) {
	counts := [?]u64{0, 1, 2, CAP, max(u64)}
	for mask in 0 ..< 8 {
		types_nil := mask & 1 != 0
		has_type := mask & 2 != 0
		items_nil := mask & 4 != 0
		for n in counts {
			want: Meta
			switch {
			case types_nil && !items_nil && n == 0:
				want = .Absent
			case types_nil:
				want = .Failed
			case has_type:
				want = .Present
			case:
				want = .Absent
			}
			got := classify_meta(types_nil, has_type, items_nil, n)
			testing.expectf(t, got == want, "mask %d count %d: got %v want %v", mask, n, got, want)
		}
	}
}

@(test)
thread_result_must_be_exactly_one :: proc(t: ^testing.T) {
	testing.expect(t, thread_ok(1))
	testing.expect(t, !thread_ok(0))
	testing.expect(t, !thread_ok(-1))
	testing.expect(t, !thread_ok(2))
}

@(test)
clear_requires_every_gate :: proc(t: ^testing.T) {
	for mask in 0 ..< 64 {
		g := Write_Gate {
			main       = mask & 1 != 0,
			bounded    = mask & 2 != 0,
			valid      = mask & 4 != 0,
			board      = mask & 8 != 0,
			type_ok    = mask & 16 != 0,
			data_ready = mask & 32 != 0,
		}
		testing.expectf(t, clear_permitted(g) == (mask == 63), "mask %d", mask)
	}
}

@(test)
read_steps_classify_every_phase :: proc(t: ^testing.T) {
	testing.expect_value(t, meta_step(.Failed), Step.Native)
	testing.expect_value(t, meta_step(.Absent), Step.Absent)
	testing.expect_value(t, meta_step(.Present), Step.Go)
	testing.expect_value(t, data_step(true), Step.Native)
	testing.expect_value(t, data_step(false), Step.Go)
	testing.expect_value(t, size_step(0), Step.Empty)
	testing.expect_value(t, size_step(1), Step.Go)
	testing.expect_value(t, size_step(CAP), Step.Go)
	testing.expect_value(t, size_step(CAP + 1), Step.Too_Large)
	testing.expect_value(t, size_step(max(u64)), Step.Too_Large)
	testing.expect_value(t, bytes_step(true), Step.Native)
	testing.expect_value(t, bytes_step(false), Step.Go)
	testing.expect_value(t, alloc_pre_step(false), Step.Allocation)
	testing.expect_value(t, alloc_pre_step(true), Step.Go)
	for mask in 0 ..< 8 {
		want := Step.Go if mask == 7 else Step.Allocation
		got := alloc_post_step(mask & 1 != 0, mask & 2 != 0, mask & 4 != 0)
		testing.expectf(t, got == want, "mask %d", mask)
	}
	testing.expect_value(t, copy_step(true), Step.Go)
	testing.expect_value(t, copy_step(false), Step.Invalid_UTF8)
}

@(test)
step_errors_are_distinct :: proc(t: ^testing.T) {
	testing.expect_value(t, step_error(.Go), Error.None)
	testing.expect_value(t, step_error(.Absent), Error.None)
	testing.expect_value(t, step_error(.Empty), Error.None)
	testing.expect_value(t, step_error(.Native), Error.Native)
	testing.expect_value(t, step_error(.Too_Large), Error.Too_Large)
	testing.expect_value(t, step_error(.Allocation), Error.Allocation)
	testing.expect_value(t, step_error(.Invalid_UTF8), Error.Invalid_UTF8)
}

// The Lean model and the comparison tables number errors by declaration order.
@(test)
error_numbering_matches_the_proof_tables :: proc(t: ^testing.T) {
	testing.expect_value(t, int(Error.None), 0)
	testing.expect_value(t, int(Error.Wrong_Thread), 1)
	testing.expect_value(t, int(Error.Invalid_UTF8), 2)
	testing.expect_value(t, int(Error.Too_Large), 3)
	testing.expect_value(t, int(Error.Allocation), 4)
	testing.expect_value(t, int(Error.Native), 5)
	testing.expect_value(t, int(Step.Go), 0)
	testing.expect_value(t, int(Step.Absent), 1)
	testing.expect_value(t, int(Step.Empty), 2)
	testing.expect_value(t, int(Step.Native), 3)
	testing.expect_value(t, int(Step.Too_Large), 4)
	testing.expect_value(t, int(Step.Allocation), 5)
	testing.expect_value(t, int(Step.Invalid_UTF8), 6)
}

// write_text feeds the caller's bytes to the shared strict validator before it clears
// anything. NUL, combining sequences and astral scalars are ordinary text, and a bad byte
// after a NUL is still rejected. A zero Error means success.
@(test)
write_gate_inputs_follow_strict_utf8 :: proc(t: ^testing.T) {
	good := [?]string{"", "\x00", "a\x00b\x00", "日本語", "\U0001F600\U0010FFFF", "é", "\r\n\xEF\xBB\xBF"}
	for s in good {
		testing.expectf(t, text_index.utf8_strict_valid(s), "%q must pass the write gate", s)
		testing.expectf(t, cap_ok(u64(len(s))), "%q must be within the cap", s)
	}
	bad := [?]string{"ok\x00\xff", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe3\x81"}
	for s in bad {
		testing.expectf(t, !text_index.utf8_strict_valid(s), "%q must be rejected before any clear", s)
	}
	testing.expect_value(t, Error(0), Error.None)
}

Worker :: struct {
	invalid:      Error,
	oversized:    Error,
	valid:        Error,
	read_err:     Error,
	read_present: bool,
	read_nil:     bool,
	big:          string,
}

worker_run :: proc(w: ^Worker) {
	bad := [?]u8{0xFF}
	w.invalid = write_text(string(bad[:]))
	w.oversized = write_text(w.big)
	w.valid = write_text("ok")
	data, present, err := read_text(runtime.Allocator{})
	w.read_err = err
	w.read_present = present
	w.read_nil = data == nil
}

@(test)
worker_thread_is_rejected_before_any_other_work :: proc(t: ^testing.T) {
	big := make([]u8, int(CAP) + 1)
	defer delete(big)
	w := Worker {
		big = string(big),
	}
	th := thread.create_and_start_with_poly_data(&w, worker_run)
	testing.expect(t, th != nil)
	if th == nil {
		return
	}
	thread.join(th)
	thread.destroy(th)
	// Wrong_Thread wins over Invalid_UTF8, Too_Large and a missing allocator.
	testing.expect_value(t, w.invalid, Error.Wrong_Thread)
	testing.expect_value(t, w.oversized, Error.Wrong_Thread)
	testing.expect_value(t, w.valid, Error.Wrong_Thread)
	testing.expect_value(t, w.read_err, Error.Wrong_Thread)
	testing.expect(t, !w.read_present)
	testing.expect(t, w.read_nil)
}
