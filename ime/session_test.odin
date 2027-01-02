#+test
package gekko_ime

// Pure CPU tests for the composition session and the UTF-16 conversion. No Apple
// frameworks, views or events. Allocation failures are injected through a wrapping
// allocator; the test runner's tracking allocator reports leaks and bad frees.

import "base:runtime"
import "core:math"
import "core:testing"
import "../text_index"

@(private = "file")
Recorder :: struct {
	count:         int,
	kinds:         [32]Change_Kind,
	new_buf:       [256]u8,
	new_len:       int,
	old_has_mark:  bool,
	new_has_mark:  bool,
	commands:      int,
	last_sel:      rawptr,
	handled:       bool,
	// reentrancy probes (run inside the changed hook)
	session:       ^Session,
	probe_mark:    Error,
	probe_destroy: Error,
	probe_reset:   Error,
	// geometry
	rect:          Rect,
	actual_hi:     int,
	caret_ok:      bool,
	hit_off:       int,
	hit_ok:        bool,
}

@(private = "file")
rec_changed :: proc(user: rawptr, kind: Change_Kind, old, new: View) {
	r := (^Recorder)(user)
	if r.count < len(r.kinds) {
		r.kinds[r.count] = kind
	}
	r.count += 1
	r.new_len = copy(r.new_buf[:], new.text)
	r.old_has_mark = old.has_mark
	r.new_has_mark = new.has_mark
	if r.session != nil {
		r.probe_mark = mark_text(r.session, "x", MISSING, MISSING)
		r.probe_destroy = session_destroy(r.session)
		r.probe_reset = session_reset(r.session, "zzz", 0, 0)
		r.session = nil
	}
}

@(private = "file")
rec_command :: proc(user: rawptr, sel: rawptr) -> bool {
	r := (^Recorder)(user)
	r.commands += 1
	r.last_sel = sel
	return r.handled
}

@(private = "file")
rec_caret :: proc(user: rawptr, v: View, lo, hi: int) -> (Rect, int, bool) {
	r := (^Recorder)(user)
	return r.rect, r.actual_hi, r.caret_ok
}

@(private = "file")
rec_hit :: proc(user: rawptr, v: View, p: Point) -> (int, bool) {
	r := (^Recorder)(user)
	return r.hit_off, r.hit_ok
}

@(private = "file")
hooks :: proc() -> Hooks {
	return Hooks{changed = rec_changed, command = rec_command, caret = rec_caret, hit = rec_hit}
}

// Wrapping allocator that fails after `remaining` allocations (-1: never).
@(private = "file")
Fail_Alloc :: struct {
	inner:     runtime.Allocator,
	remaining: int,
}

@(private = "file")
fail_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining == 0 {
			return nil, .Out_Of_Memory
		}
		if f.remaining > 0 {
			f.remaining -= 1
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Full observable semantic state, for before/after comparison.
@(private = "file")
State :: struct {
	text:      [64]u8,
	len:       int,
	sel_lo:    int,
	sel_hi:    int,
	has_mark:  bool,
	mark_lo:   int,
	mark_hi:   int,
	has_saved: bool,
	saved:     [64]u8,
	saved_len: int,
	saved_lo:  int,
	saved_hi:  int,
	count:     int,
}

@(private = "file")
capture :: proc(s: ^Session, rec: ^Recorder) -> State {
	st: State
	v := session_read(s)
	st.len = copy(st.text[:], v.text)
	st.sel_lo, st.sel_hi = v.sel_lo, v.sel_hi
	st.has_mark, st.mark_lo, st.mark_hi = v.has_mark, v.mark_lo, v.mark_hi
	if sv, ok := session_saved(s); ok {
		st.has_saved = true
		st.saved_len = copy(st.saved[:], sv.text)
		st.saved_lo, st.saved_hi = sv.sel_lo, sv.sel_hi
	}
	st.count = rec.count
	return st
}

@(private = "file")
expect_doc :: proc(t: ^testing.T, s: ^Session, doc: string, lo, hi: int, loc := #caller_location) {
	v := session_read(s)
	testing.expect_value(t, v.text, doc, loc)
	testing.expect_value(t, v.sel_lo, lo, loc)
	testing.expect_value(t, v.sel_hi, hi, loc)
}

@(private = "file")
open :: proc(t: ^testing.T, s: ^Session, rec: ^Recorder, src: string, lo, hi: int, loc := #caller_location) {
	err := session_init(s, src, lo, hi, hooks(), rec)
	testing.expect_value(t, err, Error.None, loc)
}

// ---------------------------------------------------------------------------------

@(test)
test_japanese_preedit_commit :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)
	testing.expect_value(t, selected_range(&s), Range{1, 2})

	testing.expect_value(t, mark_text(&s, "に", MISSING, MISSING), Error.None)
	expect_doc(t, &s, "aにb", 4, 4)
	testing.expect(t, has_marked_text(&s))
	testing.expect_value(t, marked_range(&s), Range{1, 1})

	// Update with missing replacement and relative units [1,3) of the payload.
	testing.expect_value(t, mark_text(&s, "にほん", Range{1, 2}, MISSING), Error.None)
	expect_doc(t, &s, "aにほんb", 4, 10)
	testing.expect_value(t, s.mark_lo, 1)
	testing.expect_value(t, s.mark_hi, 10)
	testing.expect_value(t, selected_range(&s), Range{2, 2})
	testing.expect_value(t, marked_range(&s), Range{1, 3})
	saved, ok := session_saved(&s)
	testing.expect(t, ok)
	testing.expect_value(t, saved.text, "a😀b")
	testing.expect_value(t, saved.sel_lo, 1)
	testing.expect_value(t, saved.sel_hi, 5)

	testing.expect_value(t, insert_text(&s, "日本", MISSING), Error.None)
	expect_doc(t, &s, "a日本b", 7, 7)
	testing.expect_value(t, selected_range(&s), Range{3, 0})
	testing.expect_value(t, marked_range(&s), MISSING)
	testing.expect(t, !has_marked_text(&s))
	_, still := session_saved(&s)
	testing.expect(t, !still)
	testing.expect_value(t, rec.count, 3)
	testing.expect_value(t, rec.kinds[0], Change_Kind.Mark)
	testing.expect_value(t, rec.kinds[1], Change_Kind.Mark)
	testing.expect_value(t, rec.kinds[2], Change_Kind.Commit)
	testing.expect(t, !rec.new_has_mark)
	testing.expect(t, rec.old_has_mark)
}

@(test)
test_unmark_and_cancel_endings :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)

	// Unmark keeps visible bytes and selection.
	mark_text(&s, "にほん", Range{1, 2}, MISSING)
	testing.expect_value(t, unmark(&s), Error.None)
	expect_doc(t, &s, "aにほんb", 4, 10)
	testing.expect(t, !has_marked_text(&s))
	_, has := session_saved(&s)
	testing.expect(t, !has)
	testing.expect_value(t, rec.kinds[rec.count - 1], Change_Kind.Unmark)

	// Cancel restores bytes, table and selection of the document before the mark.
	reset_err := session_reset(&s, "a😀b", 1, 5)
	testing.expect_value(t, reset_err, Error.None)
	n := rec.count
	mark_text(&s, "に", MISSING, MISSING)
	mark_text(&s, "にほん", Range{1, 2}, MISSING)
	testing.expect_value(t, cancel(&s), Error.None)
	expect_doc(t, &s, "a😀b", 1, 5)
	testing.expect_value(t, selected_range(&s), Range{1, 2})
	testing.expect_value(t, rec.count, n + 3)
	testing.expect_value(t, rec.kinds[rec.count - 1], Change_Kind.Cancel)

	// Repeated endings are no-ops and emit nothing.
	n = rec.count
	testing.expect_value(t, unmark(&s), Error.None)
	testing.expect_value(t, cancel(&s), Error.None)
	testing.expect_value(t, rec.count, n)
}

@(test)
test_cat_dog_fixture :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)
	testing.expect_value(t, mark_text(&s, "猫", MISSING, Range{1, 2}), Error.None)
	expect_doc(t, &s, "a猫b", 4, 4)
	testing.expect_value(t, insert_text(&s, "犬", MISSING), Error.None)
	expect_doc(t, &s, "a犬b", 4, 4)
}

@(test)
test_empty_mark_and_commit :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)

	// Empty preedit deletes the target and ends the composition.
	mark_text(&s, "に", MISSING, MISSING)
	testing.expect_value(t, mark_text(&s, "", MISSING, MISSING), Error.None)
	expect_doc(t, &s, "ab", 1, 1)
	testing.expect(t, !has_marked_text(&s))
	_, has := session_saved(&s)
	testing.expect(t, !has)

	// Empty payload with an empty target still counts as an accepted mark.
	n := rec.count
	testing.expect_value(t, mark_text(&s, "", MISSING, MISSING), Error.None)
	testing.expect_value(t, rec.count, n + 1)
	expect_doc(t, &s, "ab", 1, 1)

	// Empty commit deletes the explicit target.
	testing.expect_value(t, insert_text(&s, "", Range{0, 1}), Error.None)
	expect_doc(t, &s, "b", 0, 0)
	testing.expect_value(t, insert_text(&s, "", Range{0, 0}), Error.None)
	expect_doc(t, &s, "b", 0, 0)
}

@(test)
test_retarget_and_same_text_reselection :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "abcd", 1, 3)
	defer session_destroy(&s)

	mark_text(&s, "X", MISSING, MISSING) // replaces the selection "bc"
	expect_doc(t, &s, "aXd", 2, 2)
	// Same bytes again, but a new relative selection: still accepted and notified.
	n := rec.count
	testing.expect_value(t, mark_text(&s, "X", Range{0, 1}, MISSING), Error.None)
	expect_doc(t, &s, "aXd", 1, 2)
	testing.expect_value(t, rec.count, n + 1)

	// Explicit zero-length replacement outside the mark leaves bytes in place and only
	// the new span is marked.
	testing.expect_value(t, mark_text(&s, "Y", MISSING, Range{0, 0}), Error.None)
	expect_doc(t, &s, "YaXd", 1, 1)
	testing.expect_value(t, s.mark_lo, 0)
	testing.expect_value(t, s.mark_hi, 1)
	// Disjoint replacement of the last scalar.
	testing.expect_value(t, mark_text(&s, "Z", MISSING, Range{3, 1}), Error.None)
	expect_doc(t, &s, "YaXZ", 4, 4)
	testing.expect_value(t, s.mark_lo, 3)

	// Cancel undoes the whole series, including retargeting.
	testing.expect_value(t, cancel(&s), Error.None)
	expect_doc(t, &s, "abcd", 1, 3)
}

@(test)
test_explicit_replacement_beats_mark :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "abcd", 0, 0)
	defer session_destroy(&s)
	mark_text(&s, "XY", MISSING, MISSING)
	expect_doc(t, &s, "XYabcd", 2, 2)
	testing.expect_value(t, insert_text(&s, "!", Range{5, 1}), Error.None)
	expect_doc(t, &s, "XYabc!", 6, 6)
	testing.expect(t, !has_marked_text(&s))
}

@(test)
test_emoji_combining_nul_and_replacement_char :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "xy", 1, 1)
	defer session_destroy(&s)
	// Emoji payload: relative selection over the whole pair is valid; half is not.
	testing.expect_value(t, mark_text(&s, "😀", Range{0, 2}, MISSING), Error.None)
	expect_doc(t, &s, "x😀y", 1, 5)
	testing.expect_value(t, marked_range(&s), Range{1, 2})
	st := capture(&s, &rec)
	testing.expect_value(t, mark_text(&s, "😀", Range{1, 0}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, capture(&s, &rec), st)
	testing.expect_value(t, mark_text(&s, "😀", Range{0, 1}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, capture(&s, &rec), st)
	cancel(&s)

	// Combining mark, embedded NUL and a literal U+FFFD survive byte for byte.
	testing.expect_value(t, insert_text(&s, "é", MISSING), Error.None)
	expect_doc(t, &s, "xéy", 4, 4)
	testing.expect_value(t, insert_text(&s, "\x00", Range{0, 0}), Error.None)
	expect_doc(t, &s, "\x00xéy", 1, 1)
	testing.expect_value(t, insert_text(&s, "�", MISSING), Error.None)
	expect_doc(t, &s, "\x00�xéy", 4, 4)
	testing.expect_value(t, selected_range(&s), Range{2, 0})
}

@(test)
test_invalid_ranges_reject_without_effect :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)
	before := capture(&s, &rec)

	// Unit 2 is inside the emoji.
	testing.expect_value(t, mark_text(&s, "に", MISSING, Range{2, 0}), Error.Invalid_Range)
	testing.expect_value(t, s.last, Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{1, 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{2, 1}), Error.Invalid_Range)
	// Past the end, wrapping lengths, unsigned maximum location.
	testing.expect_value(t, insert_text(&s, "に", Range{5, 0}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{4, 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{1, max(uint)}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{max(uint), 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "に", Range{max(uint), 0}), Error.Invalid_Range)
	// Relative selection past the payload end.
	testing.expect_value(t, mark_text(&s, "にほん", Range{4, 0}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, mark_text(&s, "にほん", Range{2, 2}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, capture(&s, &rec), before)
	testing.expect_value(t, rec.count, 0)

	// NSNotFound ignores the length, so {NOT_FOUND, 99} is the missing range.
	testing.expect_value(t, insert_text(&s, "X", Range{NOT_FOUND, 99}), Error.None)
	expect_doc(t, &s, "aXb", 2, 2)
	// A missing range fails; an oversized proposal clips to the document.
	_, _, ok := substring(&s, MISSING)
	testing.expect(t, !ok)
	clipped, actual, found := substring(&s, Range{0, 99})
	testing.expect(t, found && clipped == "aXb" && actual == Range{0, 3})
}

@(test)
test_malformed_and_oversized_payloads :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "ab", 1, 1)
	defer session_destroy(&s)
	before := capture(&s, &rec)
	testing.expect_value(t, mark_text(&s, "a\nb", MISSING, MISSING), Error.Hard_Break)
	testing.expect_value(t, insert_text(&s, "a b", MISSING), Error.Hard_Break)
	testing.expect_value(t, insert_text(&s, "\xff", MISSING), Error.Invalid_UTF8)
	testing.expect_value(t, mark_text(&s, "\xed\xa0\x80", MISSING, MISSING), Error.Invalid_UTF8)
	big := make([]u8, text_index.MAX_TEXT_BYTES + 1)
	defer delete(big)
	testing.expect_value(t, insert_text(&s, string(big), MISSING), Error.Too_Large)
	testing.expect_value(t, mark_text(&s, string(big), MISSING, MISSING), Error.Too_Large)
	testing.expect_value(t, capture(&s, &rec), before)

	// Bad host input at init or reset.
	var: Session
	testing.expect_value(t, session_init(&var, "a😀b", 2, 2, hooks(), &rec), Error.Invalid_Range)
	testing.expect_value(t, session_init(&var, "a\nb", 0, 0, hooks(), &rec), Error.Hard_Break)
	testing.expect_value(t, session_init(&var, "ab", 2, 1, hooks(), &rec), Error.Invalid_Range)
	testing.expect_value(t, session_init(&var, "ab", 0, 3, hooks(), &rec), Error.Invalid_Range)
	testing.expect_value(t, session_reset(&s, "a😀b", 3, 3), Error.Invalid_Range)
	expect_doc(t, &s, "ab", 1, 1)
}

@(test)
test_allocation_failure_injection :: proc(t: ^testing.T) {
	fa := Fail_Alloc{inner = context.allocator, remaining = -1}
	alloc := runtime.Allocator{procedure = fail_alloc_proc, data = &fa}
	rec: Recorder
	s: Session
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, hooks(), &rec, alloc), Error.None)
	defer session_destroy(&s)

	// First mark: fail at every staging step until it succeeds.
	succeeded := false
	for n in 0 ..< 16 {
		st := capture(&s, &rec)
		fa.remaining = n
		err := mark_text(&s, "にほん", Range{1, 2}, MISSING)
		fa.remaining = -1
		if err == .None {
			succeeded = true
			break
		}
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, capture(&s, &rec), st)
	}
	testing.expect(t, succeeded)
	expect_doc(t, &s, "aにほんb", 4, 10)

	// Update during composition: failure keeps both the live text and the rollback.
	succeeded = false
	for n in 0 ..< 16 {
		st := capture(&s, &rec)
		fa.remaining = n
		err := mark_text(&s, "日本", MISSING, MISSING)
		fa.remaining = -1
		if err == .None {
			succeeded = true
			break
		}
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, capture(&s, &rec), st)
	}
	testing.expect(t, succeeded)
	expect_doc(t, &s, "a日本b", 7, 7)

	// Commit failure steps, then rollback still intact.
	for n in 0 ..< 16 {
		st := capture(&s, &rec)
		fa.remaining = n
		err := insert_text(&s, "犬", MISSING)
		fa.remaining = -1
		if err == .None {
			break
		}
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, capture(&s, &rec), st)
	}
	expect_doc(t, &s, "a犬b", 4, 4)

	// A failed update leaves the composition and its rollback usable.
	mark_text(&s, "に", MISSING, MISSING)
	fa.remaining = 0
	testing.expect_value(t, mark_text(&s, "にほん", MISSING, MISSING), Error.Allocation)
	fa.remaining = -1
	testing.expect(t, has_marked_text(&s))
	testing.expect_value(t, cancel(&s), Error.None)
	expect_doc(t, &s, "a犬b", 4, 4)

	// Init and reset report allocation failure and leave nothing behind.
	var: Session
	fa.remaining = 0
	testing.expect_value(t, session_init(&var, "abc", 0, 0, hooks(), &rec, alloc), Error.Allocation)
	fa.remaining = -1
	testing.expect(t, !var.inited)
	fa.remaining = 1
	testing.expect_value(t, session_reset(&s, "xyz", 0, 0), Error.Allocation)
	fa.remaining = -1
	expect_doc(t, &s, "a犬b", 4, 4)
}

@(test)
test_reentrancy_and_lifetime_guards :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "ab", 1, 1)
	rec.session = &s
	testing.expect_value(t, mark_text(&s, "に", MISSING, MISSING), Error.None)
	// Inside delivery every nested edit and the destroy were refused.
	testing.expect_value(t, rec.probe_mark, Error.Busy)
	testing.expect_value(t, rec.probe_destroy, Error.Busy)
	testing.expect_value(t, rec.probe_reset, Error.Busy)
	expect_doc(t, &s, "aにb", 4, 4)
	testing.expect_value(t, rec.count, 1)

	// Host edits during composition are refused until it is resolved.
	testing.expect_value(t, session_reset(&s, "zz", 0, 0), Error.Composing)
	testing.expect_value(t, session_select(&s, 0, 0), Error.Composing)
	testing.expect_value(t, cancel(&s), Error.None)
	testing.expect_value(t, session_select(&s, 0, 2), Error.None)
	testing.expect_value(t, selected_range(&s), Range{0, 2})
	testing.expect_value(t, session_select(&s, 1, 0), Error.Invalid_Range)

	// A bound or pinned session cannot be destroyed; repeated cleanup is harmless.
	s.bound = true
	testing.expect_value(t, session_destroy(&s), Error.Busy)
	s.bound = false
	s.pins = 1
	testing.expect_value(t, session_destroy(&s), Error.Busy)
	s.pins = 0
	testing.expect_value(t, session_destroy(&s), Error.None)
	testing.expect_value(t, session_destroy(&s), Error.None)
	testing.expect_value(t, mark_text(&s, "x", MISSING, MISSING), Error.Not_Ready)
	testing.expect_value(t, selected_range(&s), MISSING)
	testing.expect_value(t, marked_range(&s), MISSING)
	testing.expect(t, !has_marked_text(&s))
}

@(private = "file")
Nest :: struct {
	s:            ^Session,
	sel:          rawptr,
	command_runs: int,
	caret_runs:   int,
	hit_runs:     int,
	nested_cmd:   bool,
	nested_cancel: bool,
	nested_rect:  bool,
	nested_hit:   uint,
	nested_mark:  Error,
	last_in_hook: Error,
	last_after_cancel, expected_after_cancel: Error,
	probe_in:     string, // "changed" | "command" | "caret" | "hit" | ""
}

@(private = "file")
nest_probe :: proc(n: ^Nest) {
	n.nested_cmd = command(n.s, n.sel, false)
	n.expected_after_cancel = Error.Busy if n.s.has_mark else n.s.last
	n.nested_cancel = command(n.s, n.sel, true)
	n.last_after_cancel = n.s.last
	_, _, n.nested_rect = first_rect(n.s, Range{0, 0})
	n.nested_hit = index_for_point(n.s, Point{1, 1})
	n.nested_mark = mark_text(n.s, "x", MISSING, MISSING)
	n.last_in_hook = n.s.last
}

@(private = "file")
nest_changed :: proc(user: rawptr, kind: Change_Kind, old, new: View) {
	n := (^Nest)(user)
	if n.probe_in == "changed" {
		n.probe_in = ""
		nest_probe(n)
	}
}

@(private = "file")
nest_command :: proc(user: rawptr, sel: rawptr) -> bool {
	n := (^Nest)(user)
	n.command_runs += 1
	if n.probe_in == "command" {
		n.probe_in = ""
		nest_probe(n)
	}
	return true
}

@(private = "file")
nest_caret :: proc(user: rawptr, v: View, lo, hi: int) -> (Rect, int, bool) {
	n := (^Nest)(user)
	n.caret_runs += 1
	if n.probe_in == "caret" {
		n.probe_in = ""
		nest_probe(n)
	}
	return Rect{0, 0, 1, 1}, lo, true
}

@(private = "file")
nest_hit :: proc(user: rawptr, v: View, p: Point) -> (int, bool) {
	n := (^Nest)(user)
	n.hit_runs += 1
	if n.probe_in == "hit" {
		n.probe_in = ""
		nest_probe(n)
	}
	return 0, true
}

@(test)
test_reentrant_queries_and_commands_are_refused :: proc(t: ^testing.T) {
	n: Nest
	s: Session
	n.s = &s
	n.sel = rawptr(uintptr(0x1000))
	h := Hooks{changed = nest_changed, command = nest_command, caret = nest_caret, hit = nest_hit}
	testing.expect_value(t, session_init(&s, "ab", 1, 1, h, &n), Error.None)
	defer session_destroy(&s)

	check :: proc(t: ^testing.T, n: ^Nest, s: ^Session, label: string, loc := #caller_location) {
		testing.expect(t, !n.nested_cmd, label, loc = loc)
		testing.expect(t, !n.nested_cancel, label, loc = loc)
		testing.expect(t, !n.nested_rect, label, loc = loc)
		testing.expect_value(t, n.probe_in, "", loc)
		testing.expect_value(t, n.last_after_cancel, n.expected_after_cancel, loc)
		testing.expect_value(t, n.nested_hit, NOT_FOUND, loc)
		testing.expect_value(t, n.nested_mark, Error.Busy, loc)
		testing.expect_value(t, n.last_in_hook, Error.Busy, loc)
		testing.expect_value(t, s.busy, 0, loc)
		// Reset so a later scenario cannot pass on stale values.
		n.nested_cmd, n.nested_cancel, n.nested_rect = true, true, true
		n.nested_hit, n.nested_mark = 12345, .None
		n.last_in_hook, n.last_after_cancel = .None, .None
	}

	// Inside command: inner command/caret/hit hooks must not run.
	n.probe_in = "command"
	testing.expect(t, command(&s, n.sel, false))
	testing.expect_value(t, n.command_runs, 1)
	testing.expect_value(t, n.caret_runs, 0)
	testing.expect_value(t, n.hit_runs, 0)
	check(t, &n, &s, "command")

	// Inside caret.
	n.probe_in = "caret"
	_, _, ok := first_rect(&s, Range{0, 0})
	testing.expect(t, ok)
	testing.expect_value(t, n.caret_runs, 1)
	testing.expect_value(t, n.command_runs, 1)
	testing.expect_value(t, n.hit_runs, 0)
	check(t, &n, &s, "caret")

	// Inside hit.
	n.probe_in = "hit"
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), uint(0))
	testing.expect_value(t, n.hit_runs, 1)
	testing.expect_value(t, n.caret_runs, 1)
	testing.expect_value(t, n.command_runs, 1)
	check(t, &n, &s, "hit")

	// Inside changed, while composing (cancel routes through cancel() and records Busy).
	n.probe_in = "changed"
	testing.expect_value(t, mark_text(&s, "に", MISSING, MISSING), Error.None)
	// Composing: the re-entered cancel records Busy itself, seen before mark_text runs.
	testing.expect_value(t, n.last_after_cancel, Error.Busy)
	check(t, &n, &s, "changed")
	testing.expect_value(t, n.command_runs, 1)
	testing.expect_value(t, n.caret_runs, 1)
	testing.expect_value(t, n.hit_runs, 1)
	// The outer operation's result is what remains recorded.
	testing.expect_value(t, s.last, Error.None)
	testing.expect(t, has_marked_text(&s))
	expect_doc(t, &s, "aにb", 4, 4)
}

@(test)
test_command_routing ::proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "ab", 1, 1)
	defer session_destroy(&s)
	sel := rawptr(uintptr(0x1000))

	rec.handled = true
	testing.expect(t, command(&s, sel, false))
	testing.expect_value(t, rec.commands, 1)
	testing.expect_value(t, rec.last_sel, sel)
	rec.handled = false
	testing.expect(t, !command(&s, sel, false))
	testing.expect(t, !command(&s, nil, false))

	// Idle cancel goes to the host; marked cancel restores and never reaches it.
	rec.commands = 0
	command(&s, sel, true)
	testing.expect_value(t, rec.commands, 1)
	mark_text(&s, "に", MISSING, MISSING)
	n := rec.count
	testing.expect(t, command(&s, sel, true))
	testing.expect_value(t, rec.commands, 1)
	testing.expect_value(t, rec.count, n + 1)
	testing.expect_value(t, rec.kinds[rec.count - 1], Change_Kind.Cancel)
	expect_doc(t, &s, "ab", 1, 1)
}

@(test)
test_substring_rect_and_hit :: proc(t: ^testing.T) {
	rec: Recorder
	s: Session
	open(t, &s, &rec, "a😀b", 1, 5)
	defer session_destroy(&s)

	str, act, ok := substring(&s, Range{1, 2})
	testing.expect(t, ok)
	testing.expect_value(t, str, "😀")
	testing.expect_value(t, act, Range{1, 2})
	_, _, ok = substring(&s, Range{1, 0}) // empty span: nil
	testing.expect(t, !ok)
	str, act, ok = substring(&s, Range{2, 1})
	testing.expect(t, ok && str == "😀" && act == Range{1, 2})

	rec.rect = Rect{10, 20, 5, 12}
	rec.actual_hi = 5
	rec.caret_ok = true
	rc, ar, rok := first_rect(&s, Range{1, 2})
	testing.expect(t, rok)
	testing.expect_value(t, rc, Rect{10, 20, 5, 12})
	testing.expect_value(t, ar, Range{1, 2})
	// An actual end beyond the request is rejected; the end caret itself is valid.
	rec.actual_hi = 6
	_, ar, rok = first_rect(&s, Range{3, 0})
	testing.expect(t, !rok)
	_, ar, rok = first_rect(&s, Range{4, 0})
	testing.expect(t, rok)
	testing.expect_value(t, ar, Range{4, 0})

	// Actual prefix: shorter but aligned and nonempty is fine; empty or split is not.
	rec.actual_hi = 1
	_, _, rok = first_rect(&s, Range{0, 4})
	testing.expect(t, rok)
	rec.actual_hi = 0
	_, _, rok = first_rect(&s, Range{0, 4})
	testing.expect(t, !rok)
	rec.actual_hi = 3
	_, _, rok = first_rect(&s, Range{0, 4})
	testing.expect(t, !rok)
	// Invalid geometry.
	rec.actual_hi = 5
	rec.rect = Rect{math.nan_f64(), 0, 1, 1}
	_, _, rok = first_rect(&s, Range{1, 2})
	testing.expect(t, !rok)
	rec.rect = Rect{0, 0, -1, 1}
	_, _, rok = first_rect(&s, Range{1, 2})
	testing.expect(t, !rok)
	rec.rect = Rect{0, math.inf_f64(1), 1, 1}
	_, _, rok = first_rect(&s, Range{1, 2})
	testing.expect(t, !rok)
	rec.rect = Rect{0, 0, 1, 1}
	rec.caret_ok = false
	_, _, rok = first_rect(&s, Range{1, 2})
	testing.expect(t, !rok)
	rec.caret_ok = true
	_, _, rok = first_rect(&s, MISSING)
	testing.expect(t, !rok)
	_, _, rok = first_rect(&s, Range{2, 0}) // inside the emoji
	testing.expect(t, !rok)

	// Hit testing.
	rec.hit_ok = true
	rec.hit_off = 5
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), uint(3))
	rec.hit_off = 3 // inside the emoji bytes
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), NOT_FOUND)
	rec.hit_off = 99
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), NOT_FOUND)
	rec.hit_off = 1
	testing.expect_value(t, index_for_point(&s, Point{math.nan_f64(), 1}), NOT_FOUND)
	rec.hit_ok = false
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), NOT_FOUND)
	s.hooks.hit = nil
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), NOT_FOUND)
	s.hooks.caret = nil
	_, _, rok = first_rect(&s, Range{1, 2})
	testing.expect(t, !rok)
}

@(test)
test_utf16_to_utf8_conversion :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, src: string, loc := #caller_location) {
		units, uerr := utf8_to_utf16(src, context.allocator)
		testing.expect_value(t, uerr, Error.None, loc)
		defer delete(units)
		out, err := utf16_to_utf8(units, context.allocator)
		testing.expect_value(t, err, Error.None, loc)
		defer delete(out)
		testing.expect_value(t, string(out), src, loc)
	}
	check(t, "")
	check(t, "abc")
	check(t, "a\x00b")
	check(t, "a😀b")
	check(t, "𠮷野")
	check(t, "�")
	check(t, "é")
	check(t, "にほん")

	lone_high := []u16{'a', 0xD83D}
	lone_low := []u16{0xDE00, 'a'}
	swapped := []u16{0xDE00, 0xD83D}
	broken := []u16{0xD83D, 'x'}
	for bad in ([][]u16{lone_high, lone_low, swapped, broken}) {
		out, err := utf16_to_utf8(bad, context.allocator)
		testing.expect_value(t, err, Error.Invalid_UTF8)
		testing.expect(t, out == nil)
	}
	empty, eerr := utf16_to_utf8(nil, context.allocator)
	testing.expect_value(t, eerr, Error.None)
	testing.expect_value(t, len(empty), 0)

	// Exact widths: the checked count equals the encoded size.
	n, nerr := utf8_len_of_utf16([]u16{'a', 0x00E9, 0x3042, 0xD83D, 0xDE00})
	testing.expect_value(t, nerr, Error.None)
	testing.expect_value(t, n, 1 + 2 + 3 + 4)
}
