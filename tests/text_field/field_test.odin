#+build darwin
package text_field_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import text "../../text"
import tf "../../text_field"
import events "../command_keys/events"

@(test)
japanese_conversion_is_one_step :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r))
	defer close_field(t, &r, &f)

	mark(&r, "に")
	mark(&r, "にほん")
	type(&r, "日本")
	testing.expect_value(t, tf.text(&f), "日本")
	testing.expect_value(t, caret(&f), 6)
	testing.expect_value(t, selected_range(&r), NS._NSRange{2, 0})
	testing.expect_value(t, r.committed, 1)
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&f), "")
	action(&r, "redo:")
	testing.expect_value(t, tf.text(&f), "日本")
}

@(test)
emoji_moves_and_deletes_whole :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "a👨\u200d👩\u200d👧b")
	defer close_field(t, &r, &f)

	testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.None)
	command(&r, "moveRight:")
	command(&r, "moveRight:")
	testing.expectf(t, caret(&f) == 19, "emoji caret: %d", caret(&f))
	testing.expect_value(t, selected_range(&r), NS._NSRange{9, 0})
	command(&r, "deleteBackward:")
	testing.expectf(t, tf.text(&f) == "ab", "emoji delete: %q", tf.text(&f))
	testing.expect_value(t, caret(&f), 1)
}

@(test)
flags_and_accents_are_single_stops :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f, g: tf.Field
	open(t, &r, &f, config(&r), "🇯🇵🇺🇸")
	defer close_field(t, &r, &f)
	command(&r, "deleteBackward:")
	testing.expect_value(t, tf.text(&f), "🇯🇵")
	testing.expect_value(t, len(tf.text(&f)), 8)

	open(t, &r, &g, config(&r), "e\u0301")
	defer close_field(t, &r, &g)
	command(&r, "deleteBackward:")
	testing.expect_value(t, tf.text(&g), "")
}

@(test)
words_follow_appkit :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f, g: tf.Field
	open(t, &r, &f, config(&r), "hello, world  foo")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.None)
	for want in ([]int{5, 12, 17}) {
		command(&r, "moveWordRight:")
		testing.expect_value(t, caret(&f), want)
	}
	for want in ([]int{14, 7, 0}) {
		command(&r, "moveWordLeft:")
		testing.expect_value(t, caret(&f), want)
	}
	command(&r, "moveWordRight:")
	command(&r, "deleteWordBackward:")
	testing.expect_value(t, tf.text(&f), ", world  foo")

	// Segmentation is AppKit's; every stop must be a caret stop and advance.
	japanese := "日本語を入力する"
	open(t, &r, &g, config(&r), japanese)
	defer close_field(t, &r, &g)
	testing.expect_value(t, tf.select(&g, 0, 0), tf.Error.None)
	previous := 0
	for i := 0; i < 16 && caret(&g) < len(japanese); i += 1 {
		command(&r, "moveWordRight:")
		testing.expect(t, caret(&g) > previous, "word movement advances")
		testing.expect(t, caret(&g) % 3 == 0, "word stop inside a character")
		previous = caret(&g)
	}
	testing.expect_value(t, caret(&g), len(japanese))
}

@(test)
crlf_is_one_stop :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, true), "a\r\nb")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.select(&f, 1, 1), tf.Error.None)
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 3)
	command(&r, "deleteBackward:")
	testing.expect_value(t, tf.text(&f), "ab")
}

@(test)
breaks_become_spaces :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f, g: tf.Field
	c := config(&r)
	c.line_breaks = .Space
	open(t, &r, &f, c)
	defer close_field(t, &r, &f)
	payload := "😀\n\v\f\r\u0085\u2028\u2029本"
	mark(&r, payload, {9, 1})
	testing.expect_value(t, tf.text(&f), "😀       本")
	anchor, at := tf.selection(&f)
	testing.expect_value(t, anchor, 11)
	testing.expect_value(t, at, 14)

	open(t, &r, &g, config(&r))
	defer close_field(t, &r, &g)
	before := tf.revision(&g)
	mark(&r, payload)
	type(&r, payload)
	testing.expect_value(t, tf.text(&g), "")
	testing.expect_value(t, tf.revision(&g), before)
	testing.expect_value(t, r.refused, 2)
	testing.expect_value(t, r.refusals[0], tf.Refusal.Line_Break)
}

@(test)
limit_refuses_whole :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f, g: tf.Field
	open(t, &r, &f, config(&r, false, 8), "abcdef")
	defer close_field(t, &r, &f)
	before := tf.revision(&f)
	type(&r, "漢")
	testing.expect_value(t, tf.text(&f), "abcdef")
	testing.expect_value(t, tf.revision(&f), before)
	testing.expect_value(t, r.refused, 1)
	testing.expect_value(t, r.refusals[0], tf.Refusal.Too_Long)

	open(t, &r, &g, config(&r, false, 8), "abcdefghij")
	defer close_field(t, &r, &g)
	command(&r, "deleteBackward:")
	testing.expect_value(t, tf.text(&g), "abcdefghi")
	type(&r, "xy")
	testing.expect_value(t, tf.text(&g), "abcdefghi")
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&g), "abcdefghij")
}

@(test)
refused_commit_ends_composition :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, false, 6), "abc")
	defer close_field(t, &r, &f)
	mark(&r, "に")
	type(&r, "にほ")
	testing.expect_value(t, tf.text(&f), "abc")
	_, _, has := tf.marked(&f)
	testing.expect(t, !has, "the composition ended")
	testing.expect_value(t, r.discards, 1)
	testing.expect_value(t, r.refused, 1)
	testing.expect_value(t, r.refusals[0], tf.Refusal.Too_Long)
}

@(test)
split_surrogate_is_refused :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "a😀b")
	defer close_field(t, &r, &f)
	type(&r, "x", {2, 0})
	testing.expect_value(t, tf.text(&f), "a😀b")
	testing.expect_value(t, r.refused, 1)
	testing.expect_value(t, r.refusals[0], tf.Refusal.Invalid_Range)
}

@(test)
commands_and_text_keep_order :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "ab")
	defer close_field(t, &r, &f)
	key(&r, proc(r: ^Rig) {
		command(r, "deleteBackward:")
		type(r, "x")
		command(r, "moveLeft:")
		type(r, "y")
	})
	testing.expect_value(t, tf.text(&f), "ayx")
	testing.expect_value(t, r.settled, 1)
}

@(test)
undo_steps :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f, g: tf.Field
	open(t, &r, &f, config(&r))
	defer close_field(t, &r, &f)
	for s in ([]string{"a", "b", " ", "c"}) {
		type(&r, s)
	}
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&f), "ab ")
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&f), "")

	open(t, &r, &g, config(&r))
	defer close_field(t, &r, &g)
	type(&r, "a")
	command(&r, "moveLeft:")
	command(&r, "moveRight:")
	type(&r, "b")
	action(&r, "undo:")
	testing.expectf(t, tf.text(&g) == "a", "undo after a selection change: %q", tf.text(&g))
}

@(test)
selection_shrinks :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "abc")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.select(&f, 1, 1), tf.Error.None)
	command(&r, "moveRightAndModifySelection:")
	command(&r, "moveRightAndModifySelection:")
	command(&r, "moveLeftAndModifySelection:")
	anchor, at := tf.selection(&f)
	testing.expect_value(t, anchor, 1)
	testing.expect_value(t, at, 2)
	// Extending backwards keeps the anchor.
	command(&r, "moveLeftAndModifySelection:")
	command(&r, "moveLeftAndModifySelection:")
	anchor, at = tf.selection(&f)
	testing.expect_value(t, anchor, 1)
	testing.expect_value(t, at, 0)
}

@(private)
late_insert :: proc(r: ^Rig) {
	type(r, "に")
}

@(test)
swap_resolves_once :: proc(t: ^testing.T) {
	for how in ([]tf.Resolve{.Commit, .Cancel}) {
		r: Rig
		rig_init(t, &r)
		a, b: tf.Field
		testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
		open(t, &r, &a, config(&r))
		mark(&r, "に")
		r.on_discard = late_insert
		done, err := tf.slot_show(&r.slot, &b, how)
		testing.expect(t, done && err == .None, "swap")
		testing.expectf(t, r.discards == 1, "discard count: %d", r.discards)
		testing.expect_value(t, tf.text(&a), "に" if how == .Commit else "")
		testing.expect_value(t, tf.text(&b), "")
		r.on_discard = nil
		close_field(t, &r, &b)
		close_field(t, &r, &a)
		rig_destroy(t, &r)
	}
}

@(test)
swap_inside_a_key_waits :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	a, b: tf.Field
	testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
	h := hooks(&r)
	r.user = &b
	h.command = proc(user: rawptr, c: ime.Edit_Command, k: ime.Key_State) -> bool {
		r := (^Rig)(user)
		if c.op != .Newline {
			return false
		}
		done, err := tf.slot_show(&r.slot, (^tf.Field)(r.user))
		assert(!done && err == .None)
		return true
	}
	testing.expect_value(t, tf.init(&a, config(&r), h, ""), tf.Error.None)
	_, err := tf.slot_show(&r.slot, &a)
	testing.expect_value(t, err, tf.Error.None)
	key(&r, proc(r: ^Rig) {
		command(r, "insertNewline:")
		type(r, "x")
	})
	testing.expect_value(t, tf.text(&a), "x")
	testing.expect_value(t, tf.text(&b), "")
	testing.expect(t, tf.slot_active(&r.slot) == &b, "the view is bound to B")
	close_field(t, &r, &b)
	close_field(t, &r, &a)
}

@(test)
blur_policy :: proc(t: ^testing.T) {
	for how in ([]tf.Resolve{.Commit, .Cancel}) {
		r: Rig
		rig_init(t, &r)
		f: tf.Field
		open(t, &r, &f, config(&r), "a")
		mark(&r, "に")
		r.on_discard = late_insert
		done, err := tf.slot_blur(&r.slot, how)
		testing.expect(t, done && err == .None, "blur")
		testing.expect(t, tf.slot_active(&r.slot) == &f, "still attached")
		want := "aに" if how == .Commit else "a"
		testing.expectf(t, tf.text(&f) == want, "late insert after blur: %q", tf.text(&f))
		testing.expect_value(t, r.discards, 1)
		r.on_discard = nil
		close_field(t, &r, &f)
		rig_destroy(t, &r)
	}
}

@(test)
escape_cancels_and_its_key_is_consumed :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	h := hooks(&r)
	r.user = nil
	h.command = proc(user: rawptr, c: ime.Edit_Command, k: ime.Key_State) -> bool {
		(^Rig)(user).user = user // any command that reaches the host
		return false
	}
	testing.expect_value(t, tf.init(&f, config(&r), h, "a"), tf.Error.None)
	tf.slot_show(&r.slot, &f)
	defer close_field(t, &r, &f)
	mark(&r, "に")
	command(&r, "moveLeft:")
	testing.expect_value(t, tf.text(&f), "aに")
	testing.expect(t, r.user == nil, "commands while marked are not shown to the host")
	command(&r, "cancelOperation:")
	testing.expect_value(t, tf.text(&f), "a")
	mark(&r, "に")
	key(&r, proc(r: ^Rig) {
		type(r, "に")
		command(r, "insertNewline:")
	})
	testing.expect_value(t, tf.text(&f), "aに")
	testing.expect(t, r.user == nil, "Return that ended a composition is consumed")
}

@(test)
failed_swap_changes_nothing :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	a, b: tf.Field
	open(t, &r, &a, config(&r), "a")
	testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
	mark(&r, "に")

	other := make_view()
	defer intrinsics.objc_send(nil, other, "release")
	slot: tf.Slot
	testing.expect_value(t, tf.slot_init(&slot, other), tf.Error.None)
	_, err := tf.slot_show(&slot, &a)
	testing.expect_value(t, err, tf.Error.Busy)

	session: ime.Session
	testing.expect_value(t, ime.session_init(&session, "", 0, 0, {}, nil), ime.Error.None)
	testing.expect_value(t, ime.attach(other, &session), ime.Attach_Error.None)
	_, err = tf.slot_show(&slot, &b)
	testing.expect_value(t, err, tf.Error.View_In_Use)
	testing.expect(t, ime.bound_session(other) == &session, "the foreign binding stays")
	testing.expect_value(t, ime.detach(other), ime.Error.None)
	testing.expect_value(t, ime.session_destroy(&session), ime.Error.None)
	testing.expect_value(t, tf.slot_destroy(&slot), tf.Error.None)

	lo, hi, has := tf.marked(&a)
	testing.expect(t, has && lo == 1 && hi == 4, "the mark is unchanged")
	testing.expect_value(t, tf.text(&a), "aに")
	testing.expect(t, tf.slot_active(&r.slot) == &a)
	testing.expect_value(t, r.discards, 0)
	close_field(t, &r, &a)
	close_field(t, &r, &b)
}

@(test)
cancel_restores_a_backward_selection :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "abcd")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.select(&f, 3, 1), tf.Error.None)
	mark(&r, "に")
	command(&r, "cancelOperation:")
	anchor, at := tf.selection(&f)
	testing.expect_value(t, tf.text(&f), "abcd")
	testing.expect_value(t, anchor, 3)
	testing.expect_value(t, at, 1)
	// Undo restores the direction too.
	type(&r, "x")
	action(&r, "undo:")
	anchor, at = tf.selection(&f)
	testing.expect_value(t, anchor, 3)
	testing.expect_value(t, at, 1)
}

@(test)
public_calls_validate_and_refuse :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	bad := config(&r)
	bad.resolve = .Unset
	testing.expect_value(t, tf.init(&f, bad, {}, ""), tf.Error.Bad_Config)
	bad = config(&r)
	bad.undo_bytes = bad.limit
	testing.expect_value(t, tf.init(&f, bad, {}, ""), tf.Error.Bad_Config)
	testing.expect_value(t, tf.init(&f, config(&r, false, tf.MAX_SINGLE_BYTES + 1), {}, ""), tf.Error.Bad_Config)
	testing.expect_value(t, tf.init(&f, config(&r), {}, "a\x00"), tf.Error.Invalid_Text)

	h := hooks(&r)
	h.validate = proc(user: rawptr, value: string) -> bool {return len(value) == 0 || value[0] != '!'}
	testing.expect_value(t, tf.init(&f, config(&r, false, 16), h, "abc"), tf.Error.None)
	_, err := tf.slot_show(&r.slot, &f)
	testing.expect_value(t, err, tf.Error.None)
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.insert(&f, "d"), tf.Error.None)
	testing.expect_value(t, tf.insert(&f, "a\x00"), tf.Error.Invalid_Text)
	testing.expect_value(t, tf.insert(&f, "0123456789abcdef"), tf.Error.Too_Long)
	testing.expect_value(t, tf.set_text(&f, "!no", 0, 0), tf.Error.None) // the host's own text is not validated
	testing.expect_value(t, tf.set_text(&f, "xy", 2, 0), tf.Error.None)
	testing.expect_value(t, len(f.history.undo), 0)
	testing.expect_value(t, tf.select(&f, 0, 9), tf.Error.Invalid_Range)
	testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.None)
	testing.expect_value(t, tf.insert(&f, "!"), tf.Error.Invalid_Text)
	testing.expect_value(t, tf.text(&f), "xy")

	testing.expect_value(t, tf.select(&f, 2, 2), tf.Error.None)
	mark(&r, "に")
	testing.expect_value(t, tf.committed(&f), "xy")
	testing.expect_value(t, tf.insert(&f, "z"), tf.Error.Composing)
	testing.expect_value(t, tf.set_text(&f, "z", 0, 0), tf.Error.Composing)
	testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.Composing)
	testing.expect_value(t, tf.resolve(&f, .Unset), tf.Error.None)
	testing.expect_value(t, tf.committed(&f), "xyに")
}

// ---- geometry ---------------------------------------------------------------

@(private)
spec :: proc(h: f64 = 18, w: f64 = 200) -> tf.Layout_Spec {
	return {box = {10, 20, w, h}, size = 13, line_height = 18}
}

@(private)
near :: proc(a, b: f64) -> bool {
	return abs(a - b) < 0.01
}

@(test)
candidate_rect_on_screen :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r))
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec()), tf.Error.None)
	rect, _ := first_rect(&r, {0, 0})
	testing.expectf(t, near(f64(rect.origin.x), 110) && near(f64(rect.origin.y), 282) && near(f64(rect.size.width), 1) && near(f64(rect.size.height), 18), "candidate rect: %v", rect)
}

@(test)
candidate_rect_before_paint :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r))
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec()), tf.Error.None)
	mark(&r, "か")
	line: text.Line
	testing.expect_value(t, text.line_init(&line, "か", "", 13), text.Error.None)
	defer text.line_destroy(&line)
	rect, actual := first_rect(&r, {0, 1})
	testing.expectf(t, near(f64(rect.size.width), line.metrics.advance), "candidate width: %v want %v", rect.size.width, line.metrics.advance)
	testing.expect_value(t, actual, NS._NSRange{0, 1})
}

@(test)
second_row_rect :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, true), "a\nb")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(54)), tf.Error.None)
	rect, actual := first_rect(&r, {2, 1})
	testing.expectf(t, near(f64(rect.origin.y), 264), "second row: %v", rect)
	testing.expect_value(t, actual, NS._NSRange{2, 1})
	point := NS.Point{rect.origin.x + 0.25, rect.origin.y + rect.size.height / 2}
	testing.expect_value(t, intrinsics.objc_send(NS.UInteger, r.view, "characterIndexForPoint:", point), NS.UInteger(2))
	// A range that starts on the break covers it.
	_, actual = first_rect(&r, {1, 2})
	testing.expect_value(t, actual, NS._NSRange{1, 1})
}

@(test)
wrapped_range_ends_at_the_row :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	value := "aaaa bbbb cccc dddd"
	open(t, &r, &f, config(&r, true), value)
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(90, 50)), tf.Error.None)
	rows := tf.rows(&f)
	testing.expect(t, len(rows) > 1, "the text wraps")
	if len(rows) > 1 {
		testing.expect_value(t, value[rows[0].lo:rows[0].hi], "aaaa ")
		_, actual := first_rect(&r, {0, uint(len(value))})
		testing.expect_value(t, actual, NS._NSRange{0, NS.UInteger(rows[0].hi)})
	}
}

@(test)
long_multiline_wraps_in_pieces :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	long: [2000]u8
	for &b, i in long {
		b = ' ' if i % 7 == 6 else 'x'
	}
	open(t, &r, &f, config(&r, true, tf.MAX_MULTI_BYTES), string(long[:]))
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(90, 2000)), tf.Error.None)
	rows := tf.rows(&f)
	testing.expect(t, len(rows) > 1 && rows[0].hi > 128, "a row may exceed one shaped piece")
	at := 0
	for row in rows {
		testing.expect_value(t, row.lo, at)
		testing.expect(t, row.width <= 2000 + 40, "row fits")
		at = row.hi
	}
	testing.expect_value(t, at, len(long))
}

@(test)
caret_and_hit_agree :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	value := "hello world 日本語のテキスト 👨\u200d👩\u200d👧 e\u0301 abc\n\nend of text"
	open(t, &r, &f, config(&r, true), value)
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(54, 80)), tf.Error.None)
	testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.None)
	stops := 0
	for {
		rect, ok := tf.caret_rect(&f)
		testing.expect(t, ok, "caret rect")
		at, hok := tf.hit(&f, rect.x, rect.y + rect.h / 2)
		testing.expectf(t, hok && at == caret(&f), "hit %d != caret %d", at, caret(&f))
		stops += 1
		before := caret(&f)
		command(&r, "moveRight:")
		if caret(&f) == before {
			break
		}
	}
	testing.expect(t, stops > 30, "walked the text")
	testing.expect_value(t, caret(&f), len(value))
	// Up and Down keep the column; Up on the first row goes to the start.
	command(&r, "moveUp:")
	command(&r, "moveDown:")
	testing.expect_value(t, caret(&f), len(value))
	for _ in 0 ..< 40 {
		command(&r, "moveUp:")
	}
	testing.expect_value(t, caret(&f), 0)
}

@(test)
single_line_scrolls_and_spans :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "abcdefghijklmnopqrstuvwxyz")
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(18, 60)), tf.Error.None)
	rect, _ := tf.caret_rect(&f)
	testing.expect(t, near(rect.x, 10 + 60 - 2), "the caret leaves two points at the right")
	x := tf.rows(&f)[0].x
	command(&r, "moveLeft:")
	testing.expect_value(t, tf.rows(&f)[0].x, x)
	out: [4]ime.Rect
	testing.expect_value(t, tf.span_rects(&f, 0, 3, out[:]), 1)
	testing.expect(t, out[0].w > 0)
	testing.expect(t, tf.scroll(&f, -1000, 0), "scroll to the start")
	testing.expect_value(t, tf.rows(&f)[0].x, 10.0)
	testing.expect(t, tf.press(&f, 10, 29, false) && caret(&f) == 0, "press")
	testing.expect(t, tf.drag(&f, 60, 29) && caret(&f) > 0, "drag")
	tf.release(&f)
}

// ---- clipboard, allocation, lifetime ----------------------------------------

@(test)
cut_needs_the_clipboard :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, false, 8), "abc")
	defer close_field(t, &r, &f)
	action(&r, "selectAll:")
	r.fail_write = true
	action(&r, "cut:")
	testing.expect_value(t, tf.text(&f), "abc")
	testing.expect_value(t, r.refusals[0], tf.Refusal.Clipboard_Write)
	put_board(&r, "0123456789")
	action(&r, "paste:")
	testing.expect_value(t, tf.text(&f), "abc")
	testing.expect_value(t, r.refusals[1], tf.Refusal.Too_Long)
	r.fail_write = false
	action(&r, "cut:")
	testing.expect_value(t, tf.text(&f), "")
	action(&r, "paste:")
	testing.expect_value(t, tf.text(&f), "abc")
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&f), "")
	// While marked the edit actions are refused.
	mark(&r, "に")
	action(&r, "paste:")
	testing.expect_value(t, tf.text(&f), "に")
	testing.expect_value(t, r.refusals[2], tf.Refusal.Composing)
}

@(test)
key_equivalents_use_the_shortcuts :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "abc")
	defer close_field(t, &r, &f)
	testing.expect(t, bool(intrinsics.objc_send(NS.BOOL, r.window, "makeFirstResponder:", r.view)), "first responder")
	NS.scoped_autoreleasepool()
	testing.expect(t, equivalent(&r, "a", 0) && equivalent(&r, "c", 8), "select all and copy are handled")
	testing.expect_value(t, string(r.board[:r.board_len]), "abc")
	testing.expect(t, !equivalent(&r, "q", 12), "an unknown equivalent goes to the superclass")
	testing.expect_value(t, r.settled, 3)
}

@(test)
shortcuts_read_the_command_character :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "")
	defer close_field(t, &r, &f)
	testing.expect(t, bool(intrinsics.objc_send(NS.BOOL, r.window, "makeFirstResponder:", r.view)), "first responder")
	NS.scoped_autoreleasepool()
	type(&r, "x")
	testing.expect(t, equivalent_on(&r, "つ", "z", 6), "kana undo is handled")
	testing.expect_value(t, tf.text(&f), "")
	testing.expect(t, equivalent_on(&r, "っ", "Z", 6, events.COMMAND | events.SHIFT), "kana redo is handled")
	testing.expect_value(t, tf.text(&f), "x")
	put_board(&r, "ZZ")
	testing.expect(t, equivalent_on(&r, "ひ", "v", 9), "kana paste is handled")
	testing.expect_value(t, tf.text(&f), "xZZ")
	// The plain letter is a shortcut, the Command letter is not.
	testing.expect(t, !equivalent_on(&r, "v", "k", 9), "the plain letter decided")
	testing.expect_value(t, tf.text(&f), "xZZ")
}

@(test)
key_equivalents_obey_permit :: proc(t: ^testing.T) {
	SHIFT_COMMAND :: events.COMMAND | events.SHIFT
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	h := hooks(&r)
	h.permit = proc(user: rawptr) -> bool {
		r := (^Rig)(user)
		r.permits += 1
		return !r.deny
	}
	testing.expect_value(t, tf.init(&f, config(&r), h, "abc"), tf.Error.None)
	done, err := tf.slot_show(&r.slot, &f)
	testing.expect(t, done && err == .None, "show the field")
	defer close_field(t, &r, &f)
	testing.expect(t, bool(intrinsics.objc_send(NS.BOOL, r.window, "makeFirstResponder:", r.view)), "first responder")
	NS.scoped_autoreleasepool()

	type(&r, "d")
	type(&r, " ")
	type(&r, "x")
	action(&r, "undo:") // one step back, so an undo and a redo entry are waiting
	testing.expect_value(t, tf.text(&f), "abcd ")
	testing.expect_value(t, tf.select(&f, 0, 2), tf.Error.None)
	put_board(&r, "ZZ")
	revision, changes, refused := tf.revision(&f), r.changes, r.refused

	r.deny = true
	Case :: struct {chars: string, code: u16, flags: u64}
	for c in ([]Case{{"v", 9, 1 << 20}, {"x", 7, 1 << 20}, {"z", 6, 1 << 20}, {"z", 6, SHIFT_COMMAND}, {"c", 8, 1 << 20}, {"a", 0, 1 << 20}}) {
		r.permits = 0
		settled := r.settled
		testing.expectf(t, !equivalent(&r, c.chars, c.code, c.flags), "a denied shortcut was handled: %s", c.chars)
		testing.expect_value(t, r.permits, 1)
		testing.expect_value(t, r.settled, settled + 1)
		anchor, caret := tf.selection(&f)
		testing.expect(t, tf.text(&f) == "abcd " && anchor == 0 && caret == 2, "a denied shortcut changed the field")
	}
	testing.expect_value(t, string(r.board[:r.board_len]), "ZZ")
	testing.expect(t, tf.revision(&f) == revision && r.changes == changes && r.refused == refused, "no change or refusal is reported")

	r.deny = false
	testing.expect(t, equivalent(&r, "z", 6, SHIFT_COMMAND), "a permitted redo is handled")
	testing.expect_value(t, tf.text(&f), "abcd x")
	testing.expect(t, equivalent(&r, "z", 6), "a permitted undo is handled")
	testing.expect_value(t, tf.text(&f), "abcd ")
	testing.expect(t, equivalent(&r, "v", 9), "a permitted paste is handled")
	testing.expect_value(t, tf.text(&f), "abcd ZZ")

	// The input method may call back while the host ends its composition.
	testing.expect_value(t, tf.set_text(&f, "a", 1, 1), tf.Error.None)
	mark(&r, "に")
	r.on_discard = proc(r: ^Rig) {
		r.deny = equivalent(r, "v", 9)
	}
	done, err = tf.slot_blur(&r.slot, .Cancel)
	r.on_discard = nil
	testing.expect(t, done && err == .None && r.discards == 1, "blur")
	testing.expectf(t, !r.deny && tf.text(&f) == "a", "late paste during blur: %q", tf.text(&f))
}

// ---- allocation failure -----------------------------------------------------

Fault :: struct {
	inner:        runtime.Allocator,
	armed, fired: bool,
	countdown:    int,
}

@(private)
fault_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.armed && size > 0 {
			if f.countdown == 0 {
				f.fired = true
				f.armed = false
				return nil, .Out_Of_Memory
			}
			f.countdown -= 1
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
Shot :: struct {
	text:                 [64]u8,
	n, anchor, caret:     int,
	lo, hi:               int,
	marked:               bool,
	revision:             u64,
	undo, redo, rows:     int,
}

@(private)
shoot :: proc(f: ^tf.Field) -> (s: Shot) {
	s.n = copy(s.text[:], tf.text(f))
	s.anchor, s.caret = tf.selection(f)
	s.lo, s.hi, s.marked = tf.marked(f)
	s.revision = tf.revision(f)
	s.undo, s.redo = len(f.history.undo), len(f.history.redo)
	s.rows = len(f.view.rows)
	return
}

@(private)
Fault_Case :: enum {
	Insert,
	Commit,
	Undo,
	Layout,
	Show,
}

@(test)
allocation_failure_is_atomic :: proc(t: ^testing.T) {
	for which in Fault_Case {
		for n := 0; ; n += 1 {
			r: Rig
			rig_init(t, &r)
			fault := Fault{inner = context.allocator}
			allocator := mem.Allocator{fault_proc, &fault}
			f: tf.Field
			original: Shot
			testing.expect_value(t, tf.init(&f, config(&r, true), hooks(&r), "one\ntwo", allocator), tf.Error.None)
			if which != .Show {
				tf.slot_show(&r.slot, &f)
				type(&r, "x")
				testing.expect_value(t, tf.layout(&f, spec(54)), tf.Error.None)
				if which == .Commit {
					original = shoot(&f)
					mark(&r, "に")
				}
			}
			before := shoot(&f)
			refreshed := r.invalidations
			fault.countdown = n
			fault.armed = true
			switch which {
			case .Insert:
				type(&r, "yz")
			case .Commit:
				type(&r, "日本")
			case .Undo:
				tf.perform(&f, {.Undo, false})
			case .Layout:
				tf.layout(&f, spec(90, 40))
			case .Show:
				tf.slot_show(&r.slot, &f)
			}
			fault.armed = false
			if fault.fired {
				if which == .Commit {
					testing.expectf(t, !shoot(&f).marked && r.discards == 1, "allocation %d ends the composition and reports it", n)
					value := tf.text(&f)
					testing.expect(t, value == string(before.text[:before.n]) || value == string(original.text[:original.n]))
				} else {
					testing.expectf(t, shoot(&f) == before, "%v: allocation %d changed state", which, n)
				}
				if which == .Layout {
					testing.expectf(t, r.invalidations == refreshed, "failed layout %d refreshed coordinates", n)
				}
			}
			close_field(t, &r, &f)
			rig_destroy(t, &r)
			if !fault.fired || n > 200 {
				testing.expectf(t, n <= 200, "%v never succeeded", which)
				// Showing a field allocates nothing; every other case must have failed once.
				testing.expectf(t, (n > 0) == (which != .Show), "%v: %d injected failures", which, n)
				break
			}
		}
	}
}

@(test)
destroy_is_refused_in_use :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	f: tf.Field
	Data :: struct {
		f:                  ^tf.Field,
		r:                  ^Rig,
		in_hook, released:  int,
	}
	d := Data{f = &f, r = &r}
	h := tf.Hooks {
		user = &d,
		changed = proc(user: rawptr, c: tf.Change) {
			d := (^Data)(user)
			if tf.destroy(d.f) == .Busy && tf.slot_destroy(&d.r.slot) == .Busy {
				d.in_hook += 1
			}
		},
		settled = proc(user: rawptr) {
			d := (^Data)(user)
			done, err := tf.slot_show(&d.r.slot, nil)
			if done && err == .None && tf.destroy(d.f) == .None && tf.slot_destroy(&d.r.slot) == .None {
				d.released += 1
			}
		},
	}
	testing.expect_value(t, tf.init(&f, config(&r), h, ""), tf.Error.None)
	tf.slot_show(&r.slot, &f)
	type(&r, "a")
	testing.expect_value(t, d.in_hook, 1)
	testing.expect_value(t, d.released, 1)
	rig_destroy(t, &r)
}

@(private)
Clipboard_Reentry :: struct {
 field: ^tf.Field,
 result, selection_result: tf.Error,
 copied: [16]u8,
 copied_len: int,
 fail: bool,
}

@(test)
clipboard_write_blocks_reentrant_mutation :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 f: tf.Field
 p := Clipboard_Reentry{field = &f}
 c := config(&r)
 c.clipboard = tf.Clipboard{user = &p, write = proc(user: rawptr, value: string) -> bool {
  p := (^Clipboard_Reentry)(user)
  p.copied_len = copy(p.copied[:], value)
  p.result = tf.set_text(p.field, "XYZ", 0, 0)
  p.selection_result = tf.select(p.field, 0, 0)
  return !p.fail
 }}
 open(t, &r, &f, c, "abc")
 defer close_field(t, &r, &f)
 testing.expect_value(t, tf.select(&f, 0, 1), tf.Error.None)
 action(&r, "copy:")
 testing.expect_value(t, p.result, tf.Error.Busy)
 testing.expect_value(t, p.selection_result, tf.Error.Busy)
 testing.expect_value(t, string(p.copied[:p.copied_len]), "a")
 testing.expect_value(t, tf.text(&f), "abc")
 if tf.text(&f) != "abc" {tf.set_text(&f, "abc", 0, 1)}
 p.fail = true
 action(&r, "cut:")
 testing.expect(t, r.refused > 0)
 if r.refused > 0 {testing.expect_value(t, r.refusals[r.refused-1], tf.Refusal.Clipboard_Write)}
 testing.expect_value(t, tf.text(&f), "abc")
 p.fail = false
 action(&r, "cut:")
 testing.expect_value(t, p.result, tf.Error.Busy)
 testing.expect_value(t, p.selection_result, tf.Error.Busy)
 testing.expect_value(t, tf.text(&f), "bc")
 action(&r, "undo:")
 testing.expect_value(t, tf.text(&f), "abc")
}

@(private)
Swap_Reservation_Probe :: struct {
 target: ^tf.Field,
 other: ^tf.Slot,
 armed, destroy_target: bool,
 result: tf.Error,
 calls: int,
}

@(test)
swap_reserves_incoming_field :: proc(t: ^testing.T) {
 for deferred in ([]bool{false, true}) {
  for destroy_target in ([]bool{false, true}) {
   r: Rig
   rig_init(t, &r)
   other_view := make_view()
   other: tf.Slot
   testing.expect_value(t, tf.slot_init(&other, other_view), tf.Error.None)
   a, b: tf.Field
   testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
   p := Swap_Reservation_Probe{target = &b, other = &other, destroy_target = destroy_target}
   r.user = &p
   h := hooks(&r)
   h.validate = proc(user: rawptr, value: string) -> bool {
    p := (^Swap_Reservation_Probe)((^Rig)(user).user)
    if p.armed {
     p.calls += 1
     if p.destroy_target {p.result = tf.destroy(p.target)} else {_, p.result = tf.slot_show(p.other, p.target)}
    }
    return true
   }
   testing.expect_value(t, tf.init(&a, config(&r), h, ""), tf.Error.None)
   _, initial := tf.slot_show(&r.slot, &a)
   testing.expect_value(t, initial, tf.Error.None)
   mark(&r, "に")
   before := r.changes
   p.armed = true
   if deferred {
    key(&r, proc(r: ^Rig) {
     p := (^Swap_Reservation_Probe)(r.user)
     done, err := tf.slot_show(&r.slot, p.target, .Commit)
     assert(!done && err == .None)
    })
   } else {
    tf.slot_show(&r.slot, &b, .Commit)
   }
   p.armed = false
   testing.expect_value(t, p.calls, 1)
   testing.expect_value(t, p.result, tf.Error.Busy)
   testing.expect_value(t, r.discards, 1)
   testing.expect_value(t, r.changes - before, 1)
   testing.expect(t, tf.slot_active(&r.slot) == &b)
   testing.expect(t, tf.slot_active(&other) == nil)
   if tf.slot_active(&other) != nil {tf.slot_show(&other, nil, .Cancel)}
   if tf.slot_active(&r.slot) != nil {tf.slot_show(&r.slot, nil, .Cancel)}
   tf.destroy(&a)
   tf.destroy(&b)
   testing.expect_value(t, tf.slot_destroy(&other), tf.Error.None)
   intrinsics.objc_send(nil, other_view, "release")
   rig_destroy(t, &r)
  }
 }
}

@(private)
Deferred_Fault_Swap :: struct {target: ^tf.Field}

@(test)
unmark_allocation_preserves_composition :: proc(t: ^testing.T) {
 for mode in 0..<6 {
  r: Rig
  rig_init(t, &r)
  fault := Fault{inner = context.allocator}
  allocator := mem.Allocator{fault_proc, &fault}
  a, b: tf.Field
  testing.expect_value(t, tf.init(&a, config(&r), hooks(&r), "", allocator), tf.Error.None)
  testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
  tf.slot_show(&r.slot, &a)
  mark(&r, "に")
  before := shoot(&a)
  before_changes, before_discard, before_refused := r.changes, r.discards, r.refused
  fault.armed = true
  err: tf.Error
  switch mode {
  case 0: err = tf.resolve(&a, .Commit)
  case 1: _, err = tf.slot_show(&r.slot, &b, .Commit)
  case 2:
   p := Deferred_Fault_Swap{target = &b}
   r.user = &p
   key(&r, proc(r: ^Rig) {p := (^Deferred_Fault_Swap)(r.user); tf.slot_show(&r.slot, p.target, .Commit)})
  case 3: _, err = tf.slot_blur(&r.slot, .Commit)
  case 4: intrinsics.objc_send(nil, r.view, "unmarkText")
  case 5: key(&r, proc(r: ^Rig) {done, e := tf.slot_blur(&r.slot, .Commit); assert(!done && e == .None)})
  }
  fault.armed = false
  testing.expect(t, fault.fired)
  if mode != 2 && mode != 4 && mode != 5 {testing.expect_value(t, err, tf.Error.Allocation)}
  testing.expect(t, shoot(&a) == before)
  testing.expect(t, tf.slot_active(&r.slot) == &a)
  testing.expect(t, ime.bound_session(r.view) == &a.session)
  if mode == 2 {
   other_view := make_view()
   other: tf.Slot
   testing.expect_value(t, tf.slot_init(&other, other_view), tf.Error.None)
   done, e := tf.slot_show(&other, &b)
   testing.expect(t, done && e == .None)
   tf.slot_show(&other, nil, .Cancel)
   tf.slot_destroy(&other)
   intrinsics.objc_send(nil, other_view, "release")
  }
  testing.expect_value(t, r.changes, before_changes)
  testing.expect_value(t, r.discards, before_discard)
  testing.expect_value(t, r.refused - before_refused, 1)
  if r.refused > before_refused {testing.expect_value(t, r.refusals[before_refused], tf.Refusal.Allocation)}
  _, _, marked := tf.marked(&a)
  if tf.slot_active(&r.slot) == &a && marked {
   testing.expect_value(t, tf.resolve(&a, .Commit), tf.Error.None)
   action(&r, "undo:")
   testing.expect_value(t, tf.text(&a), "")
  }
  if tf.slot_active(&r.slot) != nil {tf.slot_show(&r.slot, nil, .Cancel)}
  tf.destroy(&a)
  tf.destroy(&b)
  rig_destroy(t, &r)
 }
}

@(test)
visual_line_reflow_failure_is_atomic :: proc(t: ^testing.T) {
 for op in ([]ime.Edit_Op{.Line_Start, .Line_End, .Delete_To_Line_Start, .Delete_To_Line_End}) {
  r: Rig
  rig_init(t, &r)
  fault := Fault{inner = context.allocator}
  allocator := mem.Allocator{fault_proc, &fault}
  f: tf.Field
  value := "one two three four five six seven eight nine ten"
  testing.expect_value(t, tf.init(&f, config(&r, true), hooks(&r), value, allocator), tf.Error.None)
  tf.slot_show(&r.slot, &f)
  tf.select(&f, 5, 5)
  fault.countdown, fault.armed = 1000, true
  tf.perform(&f, {.Line_Start, false})
  fault.armed = false
  stops_allocations := 1000 - fault.countdown
  testing.expect(t, stops_allocations > 0)
  testing.expect_value(t, caret(&f), 0) // no layout: paragraph fallback
  testing.expect_value(t, tf.layout(&f, spec(54, 80)), tf.Error.None)
  rows := tf.rows(&f)
  testing.expect(t, len(rows) >= 3)
  if len(rows) >= 3 {
   row := rows[1]
   at := row.lo + 1
   testing.expect(t, at < row.hi)
   tf.set_text(&f, value, at, at) // invalidate the stored rows without changing the bytes
   before := shoot(&f)
   before_rev := f.view.built_rev
   before_refused := r.refused
   fault.fired, fault.countdown, fault.armed = false, stops_allocations, true
   tf.perform(&f, {op, false})
   fault.armed = false
   testing.expect(t, fault.fired)
   testing.expect_value(t, f.view.built_rev, before_rev)
   testing.expect(t, shoot(&f) == before)
   testing.expect_value(t, r.refused - before_refused, 1)
   if r.refused > before_refused {testing.expect_value(t, r.refusals[before_refused], tf.Refusal.Allocation)}
   tf.perform(&f, {op, false})
   #partial switch op {
   case .Line_Start: testing.expect_value(t, caret(&f), row.lo)
   case .Line_End: testing.expect_value(t, caret(&f), row.hi)
   case .Delete_To_Line_Start:
    actual := tf.text(&f)
    testing.expect(t, len(actual) == len(value) - (at - row.lo) && actual[:row.lo] == value[:row.lo] && actual[row.lo:] == value[at:])
   case .Delete_To_Line_End:
    actual := tf.text(&f)
    testing.expect(t, len(actual) == len(value) - (row.hi - at) && actual[:at] == value[:at] && actual[at:] == value[row.hi:])
   case:
   }
  }
  close_field(t, &r, &f)
  rig_destroy(t, &r)
 }
}

@(private)
Detached_Change_Probe :: struct {field: ^tf.Field, armed: bool, calls: int, result: tf.Error}

@(test)
swap_change_hook_can_destroy_detached_field :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 a, b: tf.Field
 p := Detached_Change_Probe{field = &a}
 h := hooks(&r)
 h.user = &p
 h.changed = proc(user: rawptr, c: tf.Change) {
  p := (^Detached_Change_Probe)(user)
  if p.armed {p.calls += 1; p.result = tf.destroy(p.field)}
 }
 testing.expect_value(t, tf.init(&a, config(&r), h, ""), tf.Error.None)
 testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
 tf.slot_show(&r.slot, &a)
 mark(&r, "に")
 p.armed = true
 done, err := tf.slot_show(&r.slot, &b, .Commit)
 testing.expect(t, done && err == .None)
 testing.expect_value(t, p.calls, 1)
 testing.expect_value(t, p.result, tf.Error.None)
 close_field(t, &r, &b)
 tf.destroy(&a)
}

@(private)
block_incoming_attach :: proc(r: ^Rig) {
 f := (^tf.Field)(r.user)
 f.session.busy += 1
}

@(test)
failed_attach_reports_resolved_change :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 a, b: tf.Field
 testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
 open(t, &r, &a, config(&r))
 mark(&r, "に")
 before := r.changes
 r.user = &b
 r.on_discard = block_incoming_attach
 done, err := tf.slot_show(&r.slot, &b, .Commit)
 r.on_discard = nil
 b.session.busy -= 1
 testing.expect(t, !done && err != .None)
 testing.expect(t, tf.slot_active(&r.slot) == &a)
 testing.expect(t, ime.bound_session(r.view) == &a.session)
 testing.expect_value(t, r.changes - before, 1)
 testing.expect_value(t, tf.text(&a), "に")
 testing.expect_value(t, tf.destroy(&b), tf.Error.None)
 close_field(t, &r, &a)
}

@(private)
Blur_Order_Probe :: struct {target: ^tf.Field, armed: bool, calls: int, pending: bool}

@(test)
deferred_blur_preserves_new_field_typing_group :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 a, b: tf.Field
 p := Blur_Order_Probe{target = &b}
 r.user = &p
 h := hooks(&r)
 h.changed = proc(user: rawptr, c: tf.Change) {
  r := (^Rig)(user)
  p := (^Blur_Order_Probe)(r.user)
  if p.armed {
   p.armed = false
   p.calls += 1
   tf.slot_show(&r.slot, p.target, .Commit)
   type(r, "x")
  }
 }
 testing.expect_value(t, tf.init(&a, config(&r), h, ""), tf.Error.None)
 testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
 tf.slot_show(&r.slot, &a)
 mark(&r, "に")
 p.armed = true
 key(&r, proc(r: ^Rig) {
  p := (^Blur_Order_Probe)(r.user)
  done, err := tf.slot_blur(&r.slot, .Commit)
  p.pending = !done && err == .None
 })
 testing.expect(t, p.pending)
 testing.expect_value(t, p.calls, 1)
 testing.expect_value(t, r.discards, 1)
 type(&r, "y")
 testing.expect_value(t, tf.text(&b), "xy")
 action(&r, "undo:")
 testing.expect_value(t, tf.text(&b), "")
 close_field(t, &r, &b)
 testing.expect_value(t, tf.destroy(&a), tf.Error.None)
}

@(private)
View_Reservation_Probe :: struct {other: ^tf.Slot, field, target: ^tf.Field, result: tf.Error, attach_result: ime.Attach_Error}

@(test)
swap_reserves_view_during_discard :: proc(t: ^testing.T) {
 for deferred in ([]bool{false, true}) {
  r: Rig
  rig_init(t, &r)
  other: tf.Slot
  testing.expect_value(t, tf.slot_init(&other, r.view), tf.Error.None)
  a, b, c: tf.Field
  open(t, &r, &a, config(&r))
  testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
  testing.expect_value(t, tf.init(&c, config(&r), hooks(&r), ""), tf.Error.None)
  mark(&r, "に")
  before := r.changes
  p := View_Reservation_Probe{other = &other, field = &c, target = &b}
  r.user = &p
  r.on_discard = proc(r: ^Rig) {
   p := (^View_Reservation_Probe)(r.user)
   _, p.result = tf.slot_show(p.other, p.field)
   type(r, "late")
  }
  if deferred {
   key(&r, proc(r: ^Rig) {
    p := (^View_Reservation_Probe)(r.user)
    done, err := tf.slot_show(&r.slot, p.target, .Commit)
    assert(!done && err == .None)
   })
  } else {
   tf.slot_show(&r.slot, &b, .Commit)
  }
  r.on_discard = nil
  testing.expect(t, p.result != .None)
  testing.expect_value(t, r.discards, 1)
  testing.expect_value(t, r.changes - before, 1)
  testing.expect(t, tf.slot_active(&r.slot) == &b && ime.bound_session(r.view) == &b.session)
  testing.expect(t, tf.slot_active(&other) == nil)
  testing.expect_value(t, tf.text(&c), "")
  if tf.slot_active(&other) != nil {tf.slot_show(&other, nil, .Cancel)}
  if tf.slot_active(&r.slot) != nil {tf.slot_show(&r.slot, nil, .Cancel)}
  done, reuse_error := tf.slot_show(&other, &c)
  testing.expect(t, done && reuse_error == .None && ime.bound_session(r.view) == &c.session)
  tf.slot_show(&other, nil, .Cancel)
  tf.destroy(&a)
  tf.destroy(&b)
  tf.destroy(&c)
  tf.slot_destroy(&other)
  rig_destroy(t, &r)
 }
}

@(test)
foreign_binding_survives_failed_swap_restoration :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 a, b, c: tf.Field
 open(t, &r, &a, config(&r))
 testing.expect_value(t, tf.init(&b, config(&r), hooks(&r), ""), tf.Error.None)
 testing.expect_value(t, tf.init(&c, config(&r), hooks(&r), ""), tf.Error.None)
 mark(&r, "に")
 before := r.changes
 p := View_Reservation_Probe{field = &c}
 r.user = &p
 r.on_discard = proc(r: ^Rig) {
  p := (^View_Reservation_Probe)(r.user)
  p.attach_result = ime.attach(r.view, &p.field.session)
 }
 done, err := tf.slot_show(&r.slot, &b, .Commit)
 r.on_discard = nil
 testing.expect(t, !done && err != .None)
 testing.expect_value(t, p.attach_result, ime.Attach_Error.None)
 testing.expect(t, tf.slot_active(&r.slot) == nil && ime.bound_session(r.view) == &c.session)
 testing.expect_value(t, r.changes - before, 1)
 testing.expect_value(t, ime.detach(r.view), ime.Error.None)
 testing.expect_value(t, tf.destroy(&a), tf.Error.None)
 testing.expect_value(t, tf.destroy(&b), tf.Error.None)
 testing.expect_value(t, tf.destroy(&c), tf.Error.None)
}

@(private)
Blur_Callback_Probe :: struct {armed, remove: bool, calls: int, show_error, destroy_error: tf.Error}

@(test)
blur_callback_can_clear_slot_or_type :: proc(t: ^testing.T) {
 for remove in ([]bool{false, true}) {
  r: Rig
  rig_init(t, &r)
  a: tf.Field
  p := Blur_Callback_Probe{remove = remove}
  r.user = &p
  h := hooks(&r)
  h.changed = proc(user: rawptr, c: tf.Change) {
   r := (^Rig)(user)
   p := (^Blur_Callback_Probe)(r.user)
   if p.armed {
    p.armed = false
    p.calls += 1
    if p.remove {
     _, p.show_error = tf.slot_show(&r.slot, nil, .Commit)
     p.destroy_error = tf.slot_destroy(&r.slot)
    } else {
     type(r, "x")
    }
   }
  }
  testing.expect_value(t, tf.init(&a, config(&r), h, ""), tf.Error.None)
  tf.slot_show(&r.slot, &a)
  mark(&r, "に")
  p.armed = true
  if remove {
   key(&r, proc(r: ^Rig) {done, err := tf.slot_blur(&r.slot, .Commit); assert(!done && err == .None)})
   testing.expect_value(t, p.show_error, tf.Error.None)
   testing.expect_value(t, p.destroy_error, tf.Error.None)
   testing.expect(t, ime.bound_session(r.view) == nil)
  } else {
   done, err := tf.slot_blur(&r.slot, .Commit)
   testing.expect(t, done && err == .None)
   type(&r, "y")
   action(&r, "undo:")
   testing.expect_value(t, tf.text(&a), "に")
   tf.slot_show(&r.slot, nil, .Cancel)
  }
  testing.expect_value(t, p.calls, 1)
  testing.expect_value(t, r.discards, 1)
  testing.expect_value(t, tf.destroy(&a), tf.Error.None)
  rig_destroy(t, &r)
 }
}

@(test)
unmark_validator_veto_cancels_composition :: proc(t: ^testing.T) {
 r: Rig
 rig_init(t, &r)
 defer rig_destroy(t, &r)
 a: tf.Field
 h := hooks(&r)
 h.validate = proc(user: rawptr, value: string) -> bool {return !(^Rig)(user).deny}
 testing.expect_value(t, tf.init(&a, config(&r), h, "abc"), tf.Error.None)
 tf.slot_show(&r.slot, &a)
 tf.select(&a, 2, 1)
 mark(&r, "に")
 r.deny = true
 before := r.refused
 intrinsics.objc_send(nil, r.view, "unmarkText")
 r.deny = false
 testing.expect_value(t, r.refused - before, 1)
 if r.refused > before {testing.expect_value(t, r.refusals[before], tf.Refusal.Rejected)}
 testing.expect_value(t, r.discards, 1)
 testing.expect_value(t, tf.text(&a), "abc")
 anchor, caret := tf.selection(&a)
 testing.expect(t, anchor == 2 && caret == 1)
 _, _, has := tf.marked(&a)
 testing.expect(t, !has)
 close_field(t, &r, &a)
}

// ---- cluster endpoints --------------------------------------------------------

@(test)
interior_endpoints_are_refused :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	Case :: struct {value: string, inside, end: int, multiline: bool}
	for c in ([]Case{{"か\u3099", 3, 6, false}, {"\r\n", 1, 2, true}}) {
		f: tf.Field
		open(t, &r, &f, config(&r, c.multiline), c.value)
		testing.expect_value(t, tf.select(&f, 0, c.end), tf.Error.None)
		for pair in ([][2]int{{c.inside, c.inside}, {0, c.inside}, {c.inside, 0}, {c.end, c.inside}, {c.inside, c.end}}) {
			testing.expect_value(t, tf.select(&f, pair[0], pair[1]), tf.Error.Invalid_Range)
			testing.expect_value(t, tf.set_text(&f, c.value, pair[0], pair[1]), tf.Error.Invalid_Range)
			anchor, at := tf.selection(&f)
			testing.expect_value(t, anchor, 0)
			testing.expect_value(t, at, c.end)
		}
		close_field(t, &r, &f)
	}
}

@(test)
joined_clusters_keep_the_caret_outside :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	for native in ([]bool{false, true}) {
		f: tf.Field
		open(t, &r, &f, config(&r), "\u3099")
		testing.expect_value(t, tf.select(&f, 0, 0), tf.Error.None)
		if native {type(&r, "か")} else {testing.expect_value(t, tf.insert(&f, "か"), tf.Error.None)}
		testing.expect_value(t, caret(&f), 6)
		action(&r, "undo:")
		testing.expect_value(t, tf.text(&f), "\u3099")
		action(&r, "redo:")
		testing.expect_value(t, tf.text(&f), "か\u3099")
		testing.expect_value(t, caret(&f), 6)
		command(&r, "deleteBackward:")
		testing.expect_value(t, tf.text(&f), "")
		action(&r, "undo:")
		testing.expect_value(t, tf.text(&f), "か\u3099")
		testing.expect_value(t, caret(&f), 6)
		action(&r, "redo:")
		testing.expect_value(t, tf.text(&f), "")
		close_field(t, &r, &f)
	}
	// A committed composition joins the same way.
	g: tf.Field
	open(t, &r, &g, config(&r), "\u3099")
	testing.expect_value(t, tf.select(&g, 0, 0), tf.Error.None)
	mark(&r, "か")
	testing.expect_value(t, caret(&g), 3) // the input method's own scalar range
	testing.expect_value(t, tf.resolve(&g, .Commit), tf.Error.None)
	testing.expect_value(t, caret(&g), 6)
	close_field(t, &r, &g)
	h: tf.Field
	open(t, &r, &h, config(&r, true), "\n")
	testing.expect_value(t, tf.select(&h, 0, 0), tf.Error.None)
	type(&r, "\r")
	testing.expect_value(t, caret(&h), 2)
	close_field(t, &r, &h)
}

@(test)
cluster_checks_survive_allocation_failure :: proc(t: ^testing.T) {
	for reset in ([]bool{false, true}) {
		for n := 0; ; n += 1 {
			r: Rig
			rig_init(t, &r)
			fault := Fault{inner = context.allocator}
			f: tf.Field
			testing.expect_value(t, tf.init(&f, config(&r), hooks(&r), "か\u3099", mem.Allocator{fault_proc, &fault}), tf.Error.None)
			before := shoot(&f)
			fault.countdown, fault.armed = n, true
			e := tf.set_text(&f, "ab", 1, 1) if reset else tf.select(&f, 0, 0)
			fault.armed = false
			if fault.fired {
				testing.expect_value(t, e, tf.Error.Allocation)
				testing.expectf(t, shoot(&f) == before, "reset %v: allocation %d changed state", reset, n)
			} else {
				testing.expect_value(t, e, tf.Error.None)
				testing.expectf(t, n > 0, "reset %v: nothing was checked", reset)
			}
			testing.expect_value(t, tf.destroy(&f), tf.Error.None)
			rig_destroy(t, &r)
			if !fault.fired || n > 100 {break}
		}
	}
}

// ---- a validator may not move the slot ------------------------------------------

@(private)
Validator_Swap :: struct {
	a, b:   tf.Field,
	action: int, // 0 show b, 1 show a, 2 show nil, 3 blur
	armed:  bool,
	calls:  int,
	done:   bool,
	err:    tf.Error,
	queue:  bool,
	veto:   bool,
}

@(test)
validator_cannot_move_the_slot :: proc(t: ^testing.T) {
	for action in 0 ..< 4 {
		for variant in 0 ..< 4 {
			queue, veto := variant & 1 != 0, variant & 2 != 0
			r: Rig
			rig_init(t, &r)
			p := Validator_Swap{action = action, queue = queue, veto = veto}
			r.user = &p
			h := hooks(&r)
			h.validate = proc(user: rawptr, value: string) -> bool {
				r := (^Rig)(user)
				p := (^Validator_Swap)(r.user)
				if p.armed {
					p.calls += 1
					switch p.action {
					case 0: p.done, p.err = tf.slot_show(&r.slot, &p.b, .Commit)
					case 1: p.done, p.err = tf.slot_show(&r.slot, &p.a, .Commit)
					case 2: p.done, p.err = tf.slot_show(&r.slot, nil, .Commit)
					case 3: p.done, p.err = tf.slot_blur(&r.slot, .Commit)
					}
					return !p.veto
				}
				return true
			}
			testing.expect_value(t, tf.init(&p.a, config(&r), h, ""), tf.Error.None)
			testing.expect_value(t, tf.init(&p.b, config(&r), hooks(&r), ""), tf.Error.None)
			tf.slot_show(&r.slot, &p.a)
			refused, changes, settled := r.refused, r.changes, r.settled
			key(&r, proc(r: ^Rig) {
				p := (^Validator_Swap)(r.user)
				if p.queue {
					done, err := tf.slot_show(&r.slot, &p.b, .Commit)
					assert(!done && err == .None)
				}
				p.armed = true
				type(r, "x")
				p.armed = false
			})
			testing.expect_value(t, p.calls, 1)
			testing.expectf(t, !p.done && p.err == .Busy, "action %d queued %v veto %v: %v %v", action, queue, veto, p.done, p.err)
			testing.expect(t, tf.slot_active(&r.slot) == (&p.b if queue else &p.a), "binding after unwind")
			testing.expect_value(t, tf.text(&p.a), "" if veto else "x")
			if veto {
				lost := r.refused != refused + 1 || r.refusals[refused] != .Rejected
				testing.expectf(t, !lost, "veto refusal lost or changed: action %d queued %v: %d %v", action, queue, r.refused - refused, r.refusals[refused])
				testing.expectf(t, r.changes == changes, "a vetoed insert notified a change: action %d queued %v", action, queue)
				testing.expectf(t, r.settled == settled + 1, "settlements: action %d queued %v: %d", action, queue, r.settled - settled)
			}
			tf.slot_show(&r.slot, nil, .Cancel)
			testing.expect_value(t, tf.destroy(&p.a), tf.Error.None)
			testing.expect_value(t, tf.destroy(&p.b), tf.Error.None)
			rig_destroy(t, &r)
		}
	}
}

// ---- candidate geometry follows the spec ----------------------------------------

@(test)
spec_changes_refresh_candidate_coordinates :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "abc")
	base := tf.Layout_Spec{box = {10, 20, 200, 60}, size = 13, line_height = 16}
	refreshes :: proc(t: ^testing.T, r: ^Rig, f: ^tf.Field, s: tf.Layout_Spec) -> int {
		before := r.invalidations
		testing.expect_value(t, tf.layout(f, s), tf.Error.None)
		return r.invalidations - before
	}
	testing.expect(t, refreshes(t, &r, &f, base) > 0, "first layout")
	testing.expect_value(t, refreshes(t, &r, &f, base), 0)
	taller, bigger, family := base, base, base
	taller.line_height = 24
	bigger.line_height, bigger.size = 24, 15
	family.line_height, family.size, family.family = 24, 15, "Menlo"
	for s, i in ([]tf.Layout_Spec{taller, bigger, family}) {
		testing.expectf(t, refreshes(t, &r, &f, s) > 0, "change %d", i)
		testing.expect_value(t, refreshes(t, &r, &f, s), 0)
	}
	bad := base
	bad.size = 0
	before := r.invalidations
	testing.expect_value(t, tf.layout(&f, bad), tf.Error.Layout)
	testing.expect_value(t, r.invalidations, before)
	close_field(t, &r, &f)
	g: tf.Field
	testing.expect_value(t, tf.init(&g, config(&r), hooks(&r), "abc"), tf.Error.None)
	testing.expect_value(t, refreshes(t, &r, &g, base), 0)
	testing.expect_value(t, refreshes(t, &r, &g, taller), 0)
	testing.expect_value(t, tf.destroy(&g), tf.Error.None)
}

// The wrapping and movement costs are counted by the field itself: run this package with
// -define:TEXT_FIELD_COUNT_WORK=true (text_field/check.py does).
@(test)
wrapping_probes_rows_logarithmically :: proc(t: ^testing.T) {
	when tf.TEXT_FIELD_COUNT_WORK {
		for want in ([2][2]int{{4096, 105_000}, {8192, 228_000}}) {
			n, bound := want[0], want[1]
			value := strings.repeat("a", n, context.temp_allocator)
			r: Rig
			rig_init(t, &r)
			defer rig_destroy(t, &r)
			f: tf.Field
			open(t, &r, &f, config(&r, true, n), value)
			defer close_field(t, &r, &f)
			// Narrower than one glyph: every row is one oversized glyph.
			tf.work_reset()
			testing.expect_value(t, tf.layout(&f, spec(54, 1)), tf.Error.None)
			got := tf.work_read().stop_comparisons
			log.infof("%d glyphs: %d stop comparisons", n, got)
			testing.expectf(t, got < bound, "%d glyphs: %d comparisons, want fewer than %d", n, got, bound)
			testing.expectf(t, got > 0, "%d glyphs: the counter did not count", n)
			rows := tf.rows(&f)
			testing.expect_value(t, len(rows), n)
			bad := 0
			for row, i in rows {
				bad += 1 if row.lo != i || row.hi != i + 1 else 0
			}
			testing.expect_value(t, bad, 0)
		}
	} else {
		testing.expect(t, false, "needs -define:TEXT_FIELD_COUNT_WORK=true")
	}
}

@(private)
row_offsets :: proc(t: ^testing.T, value: string, width: f64) -> string {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, true), value)
	defer close_field(t, &r, &f)
	testing.expect_value(t, tf.layout(&f, spec(54, width)), tf.Error.None)
	b := strings.builder_make(context.temp_allocator)
	for row in tf.rows(&f) {
		fmt.sbprintf(&b, "%d-%d,", row.lo, row.hi)
	}
	return strings.to_string(b)
}

// Offsets recorded from the linear searches this replaced.
@(test)
wrapping_keeps_its_row_offsets :: proc(t: ^testing.T) {
	crlf := "alpha beta\r\ngamma delta epsilon\r\n\r\nzeta"
	kana := "こんにちは世界かなカナひらがなカタカナ　ひらがな テキスト"
	spaces := "a  b   c    d     e      f       gg        hhh"
	cluster := strings.concatenate(
		{"xy ", "a", strings.repeat("\u0301", 100, context.temp_allocator), "bc a", strings.repeat("\u0301", 70, context.temp_allocator), "tail words here"},
		context.temp_allocator,
	)
	long := strings.repeat("wrap me around the box ", 20, context.temp_allocator)
	cases := [?]struct {
		name, value: string,
		width:       f64,
		want:        string,
	} {
		{"crlf", crlf, 54, "0-6,6-10,12-18,18-24,24-31,33-33,35-39,"},
		{"kana", kana, 54, "0-12,12-24,24-36,36-48,48-60,60-73,73-85,"},
		{"spaces", spaces, 30, "0-6,6-12,12-18,18-25,25-33,33-38,38-43,43-46,"},
		{"cluster", cluster, 40, "0-3,3-207,207-353,353-358,358-363,"},
		{"long", long, 200, "0-28,28-54,54-84,84-115,115-143,143-169,169-199,199-230,230-258,258-284,284-314,314-345,345-373,373-399,399-429,429-460,"},
	}
	for c in cases {
		got := row_offsets(t, c.value, c.width)
		testing.expectf(t, got == c.want, "%s: %s", c.name, got)
	}
}

// Moves the caret `moves` characters right from the start. `value` has one caret stop per rune.
@(private)
walk_right :: proc(t: ^testing.T, r: ^Rig, f: ^tf.Field, moves: int, loc := #caller_location) {
	value := tf.text(f)
	at, bad := 0, 0
	for _ in 0 ..< moves {
		_, w := utf8.decode_rune_in_string(value[at:])
		at += w
		command(r, "moveRight:")
		anchor, c := tf.selection(f)
		bad += 1 if anchor != at || c != at else 0
	}
	testing.expectf(t, bad == 0, "%d of %d moves left the stop sequence", bad, moves, loc = loc)
}

@(test)
arrow_keys_reuse_the_logical_stops :: proc(t: ^testing.T) {
	when tf.TEXT_FIELD_COUNT_WORK {
		r: Rig
		rig_init(t, &r)
		defer rig_destroy(t, &r)
		f: tf.Field
		value := strings.repeat("é漢a bc ", 30, context.temp_allocator)
		open(t, &r, &f, config(&r), value)
		defer close_field(t, &r, &f)

		counted :: proc(t: ^testing.T, r: ^Rig, f: ^tf.Field, what: string, loc := #caller_location) {
			testing.expect_value(t, tf.select(f, 0, 0), tf.Error.None, loc = loc)
			tf.work_reset()
			walk_right(t, r, f, 100, loc)
			got := tf.work_read()
			log.infof("%s: %d stop builds, %d paragraph_bounds calls", what, got.stop_builds, got.paragraph_calls)
			testing.expectf(t, got.stop_builds == 1, "%s: %d stop builds", what, got.stop_builds, loc = loc)
			testing.expectf(t, got.paragraph_calls == 0, "%s: %d paragraph_bounds calls", what, got.paragraph_calls, loc = loc)
		}

		counted(t, &r, &f, "cold")
		type(&r, "é")
		counted(t, &r, &f, "after an edit")
		testing.expect_value(t, tf.set_text(&f, strings.repeat("漢é x", 40, context.temp_allocator), 0, 0), tf.Error.None)
		counted(t, &r, &f, "after a reset")
		mark(&r, "に")
		tf.work_reset()
		command(&r, "moveRight:") // the composition owns the key
		testing.expect_value(t, tf.work_read().stop_builds, 0)
		type(&r, "日本")
		counted(t, &r, &f, "after a composition")
		action(&r, "undo:")
		counted(t, &r, &f, "after undo")
		action(&r, "redo:")
		counted(t, &r, &f, "after redo")

		// Unchanged text: moving left is all hits too.
		tf.work_reset()
		before := caret(&f)
		command(&r, "moveLeft:")
		testing.expect(t, caret(&f) < before)
		testing.expect_value(t, tf.work_read().stop_builds, 0)
		// Commands that need the paragraph still find it.
		tf.work_reset()
		command(&r, "moveToEndOfParagraph:")
		testing.expect_value(t, caret(&f), len(tf.text(&f)))
		testing.expect_value(t, tf.work_read().paragraph_calls, 1)
		testing.expect_value(t, tf.work_read().stop_builds, 0)
	} else {
		testing.expect(t, false, "needs -define:TEXT_FIELD_COUNT_WORK=true")
	}
}

@(test)
a_failed_stop_build_is_retried :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	fault := Fault{inner = context.allocator}
	f: tf.Field
	testing.expect_value(t, tf.init(&f, config(&r), hooks(&r), "abcdefgh", mem.Allocator{fault_proc, &fault}), tf.Error.None)
	tf.slot_show(&r.slot, &f)
	defer close_field(t, &r, &f)
	tf.select(&f, 0, 0)
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 1)
	// Offsets cached for the old text would put the caret inside the new emoji.
	testing.expect_value(t, tf.set_text(&f, "😀é😀", 0, 0), tf.Error.None)
	refused := r.refused
	fault.countdown, fault.armed = 0, true
	command(&r, "moveRight:")
	fault.armed = false
	testing.expect(t, fault.fired)
	testing.expect_value(t, caret(&f), 0)
	testing.expect_value(t, r.refused - refused, 1)
	if r.refused > refused {
		testing.expect_value(t, r.refusals[refused], tf.Refusal.Allocation)
	}
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 4)
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 6)
}

@(private)
Stop_Reentry :: struct {
	f:                     ^tf.Field,
	nest, replace:         bool,
	validated, refused_in: int,
}

@(test)
hooks_may_move_and_replace_while_stops_are_cached :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	probe := Stop_Reentry{f = &f}
	h := tf.Hooks {
		user = &probe,
		validate = proc(user: rawptr, value: string) -> bool {
			p := (^Stop_Reentry)(user)
			p.validated += 1
			p.refused_in += 0 if tf.perform(p.f, {.Right, false}) else 1
			return true
		},
		changed = proc(user: rawptr, c: tf.Change) {
			p := (^Stop_Reentry)(user)
			if p.nest && c.kind == .Selection {
				p.nest = false
				tf.perform(p.f, {.Right, false})
			}
			if p.replace && c.kind == .Commit {
				p.replace = false
				tf.set_text(p.f, "漢字かな", 0, 0) // replaces the cache under the outer command
				tf.perform(p.f, {.Right, false})
			}
		},
	}
	testing.expect_value(t, tf.init(&f, config(&r), h, "abcdef"), tf.Error.None)
	tf.slot_show(&r.slot, &f)
	defer close_field(t, &r, &f)
	tf.select(&f, 0, 0)
	probe.nest = true
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 2)
	type(&r, "x")
	testing.expect(t, probe.validated > 0)
	testing.expect_value(t, probe.refused_in, probe.validated)
	probe.replace = true
	command(&r, "deleteBackward:")
	testing.expect_value(t, tf.text(&f), "漢字かな")
	testing.expect_value(t, caret(&f), 3)
	command(&r, "moveRight:")
	testing.expect_value(t, caret(&f), 6)
}

@(private)
insert_delete_pairs :: proc(t: ^testing.T, f: ^tf.Field, pairs: int, value: string) {
	for _ in 0 ..< pairs {
		testing.expect_value(t, tf.insert(f, value), tf.Error.None)
		testing.expect_value(t, tf.select(f, 0, len(value)), tf.Error.None)
		testing.expect_value(t, tf.insert(f, ""), tf.Error.None)
	}
}

// Evicting a whole history moves only the one surviving record.
@(test)
undo_eviction_compacts_once :: proc(t: ^testing.T) {
	when tf.TEXT_FIELD_COUNT_WORK {
		LIMIT :: 4096
		r: Rig
		rig_init(t, &r)
		defer rig_destroy(t, &r)
		f: tf.Field
		open(t, &r, &f, config(&r, false, LIMIT))
		defer close_field(t, &r, &f)
		insert_delete_pairs(t, &f, 2048, "a")
		for _ in 0 ..< LIMIT {
			testing.expect_value(t, tf.insert(&f, "a"), tf.Error.None)
		}
		old := strings.repeat("a", LIMIT, context.temp_allocator)
		new_value := strings.repeat("b", LIMIT, context.temp_allocator)
		testing.expect_value(t, tf.select(&f, 0, LIMIT), tf.Error.None)
		tf.work_reset()
		testing.expect_value(t, tf.insert(&f, new_value), tf.Error.None)
		got := tf.work_read().undo_moves
		log.infof("full replacement: %d undo records moved", got)
		testing.expect_value(t, got, 1)

		action(&r, "undo:")
		testing.expect_value(t, tf.text(&f), old)
		action(&r, "undo:") // everything older was evicted
		testing.expect_value(t, tf.text(&f), old)
		action(&r, "redo:")
		testing.expect_value(t, tf.text(&f), new_value)
	} else {
		testing.expect(t, false, "needs -define:TEXT_FIELD_COUNT_WORK=true")
	}
}

// A partial eviction keeps the newest entries whole and in order, also with joined typing.
@(test)
undo_partial_eviction_keeps_the_newest :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r, false, 4)) // 8 undo bytes
	defer close_field(t, &r, &f)
	insert_delete_pairs(t, &f, 4, "a") // 8 one-byte records
	for s in ([]string{"x", "y", "z"}) {
		testing.expect_value(t, tf.insert(&f, s), tf.Error.None)
	}
	testing.expect_value(t, tf.text(&f), "xyz")
	for want in ([]string{"xy", "x", "", "a", "", "a", "", "a"}) {
		action(&r, "undo:")
		testing.expect_value(t, tf.text(&f), want)
	}
	action(&r, "undo:")
	testing.expect_value(t, tf.text(&f), "a") // the oldest three records were evicted
	for want in ([]string{"", "a", "", "a", "", "x", "xy", "xyz"}) {
		action(&r, "redo:")
		testing.expect_value(t, tf.text(&f), want)
	}
	// Joined typing grows the top record and evicts older ones.
	testing.expect_value(t, tf.select(&f, 2, 3), tf.Error.None)
	testing.expect_value(t, tf.insert(&f, ""), tf.Error.None)
	type(&r, "q")
	type(&r, "r") // joins the record of "q" and grows it past the budget
	testing.expect_value(t, tf.text(&f), "xyqr")
	for want in ([]string{"xy", "xyz", "xy", "x", "", "a", "", ""}) {
		action(&r, "undo:")
		testing.expect_value(t, tf.text(&f), want)
	}
}

// A fitting paragraph is shaped once: the line that was measured is the row.
@(test)
fitting_rows_are_shaped_once :: proc(t: ^testing.T) {
	when tf.TEXT_FIELD_COUNT_WORK {
		r: Rig
		rig_init(t, &r)
		defer rig_destroy(t, &r)
		f: tf.Field
		value := strings.concatenate({strings.repeat("ab\n", 99, context.temp_allocator), "ab"}, context.temp_allocator)
		open(t, &r, &f, config(&r, true), value)
		defer close_field(t, &r, &f)
		tf.work_reset()
		testing.expect_value(t, tf.layout(&f, spec(54, 200)), tf.Error.None)
		got := tf.work_read().row_shapes
		log.infof("100 fitting paragraphs: %d line initializations", got)
		testing.expect_value(t, got, 100)
		testing.expect_value(t, len(tf.rows(&f)), 100)
	} else {
		testing.expect(t, false, "needs -define:TEXT_FIELD_COUNT_WORK=true")
	}
}

// Every row has the width and caret positions of a line shaped from its bytes alone.
@(test)
rows_match_lines_shaped_alone :: proc(t: ^testing.T) {
	cluster := strings.concatenate(
		{"xy ", "a", strings.repeat("\u0301", 100, context.temp_allocator), "bc tail words here"},
		context.temp_allocator,
	)
	values := [?]string {
		"alpha beta\r\ngamma delta epsilon\r\n\r\nzeta",
		"こんにちは世界かなカナひらがなカタカナ　ひらがな テキスト",
		"\n\nshort\nfits\n",
		cluster,
		strings.repeat("wrap me around the box ", 20, context.temp_allocator),
	}
	for value in values {
		for width in ([2]f64{40, 200}) {
			r: Rig
			rig_init(t, &r)
			defer rig_destroy(t, &r)
			f: tf.Field
			open(t, &r, &f, config(&r, true), value)
			defer close_field(t, &r, &f)
			testing.expect_value(t, tf.layout(&f, spec(54, width)), tf.Error.None)
			rows := tf.rows(&f)
			for row in rows {
				line: text.Line
				testing.expect_value(t, text.line_init(&line, value[row.lo:row.hi], "", spec().size), text.Error.None)
				defer text.line_destroy(&line)
				testing.expect_value(t, row.width, text.line_metrics(&line).advance)
				for stop in text.line_stops(&line) {
					if stop.byte_offset == 0 || stop.byte_offset == row.hi - row.lo {
						continue // a boundary caret may belong to the neighbouring row
					}
					testing.expect_value(t, tf.select(&f, row.lo + stop.byte_offset, row.lo + stop.byte_offset), tf.Error.None)
					rect, ok := tf.caret_rect(&f)
					testing.expectf(t, ok && near(rect.x, row.x + stop.primary), "%q width %v byte %d: %v", value[row.lo:row.hi], width, stop.byte_offset, rect)
				}
				rows = tf.rows(&f)
			}
		}
	}
}

// The spans diff_span finds for these edits are the vectors proved in text_field/History.lean.
// Each must be a whole number of scalars, or undo and redo cannot address it.
@(test)
undo_spans_match_the_model :: proc(t: ^testing.T) {
	Case :: struct {
		name:              string,
		before, value:     string,
		lo, hi:            int, // selection replaced by value
		after:             string,
		at:                int,
		removed, inserted: string,
	}
	cases := [?]Case {
		{"shared lead byte", "é", "ê", 0, 2, "ê", 0, "é", "ê"},
		{"shared trailing byte", "é", "©", 0, 2, "©", 0, "é", "©"},
		{"three bytes", "€x", "₭", 0, 3, "₭x", 0, "€", "₭"},
		{"unequal, shared trailing byte", "é", "x©", 0, 2, "x©", 0, "é", "x©"},
		{"unequal, shared lead byte", "é", "êx", 0, 2, "êx", 0, "é", "êx"},
		{"repeated prefix", "aaa", "a", 0, 0, "aaaa", 3, "", "a"},
		{"repeated prefix, shorter", "abab", "", 0, 2, "ab", 2, "ab", ""},
	}
	for c in cases {
		r: Rig
		rig_init(t, &r)
		defer rig_destroy(t, &r)
		f: tf.Field
		open(t, &r, &f, config(&r), c.before)
		defer close_field(t, &r, &f)
		testing.expectf(t, tf.select(&f, c.lo, c.hi) == .None, "%s: select", c.name)
		testing.expectf(t, tf.insert(&f, c.value) == .None, "%s: insert", c.name)
		testing.expectf(t, tf.text(&f) == c.after, "%s: text %q", c.name, tf.text(&f))
		if !testing.expectf(t, len(f.history.undo) == 1, "%s: %d entries", c.name, len(f.history.undo)) {continue}
		e := f.history.undo[0]
		testing.expectf(t, e.at == c.at && string(e.removed) == c.removed && string(e.inserted) == c.inserted,
			"%s: entry at %d removed %q inserted %q", c.name, e.at, string(e.removed), string(e.inserted))
		action(&r, "undo:")
		testing.expectf(t, tf.text(&f) == c.before, "%s: undo gave %q", c.name, tf.text(&f))
		action(&r, "redo:")
		testing.expectf(t, tf.text(&f) == c.after, "%s: redo gave %q", c.name, tf.text(&f))
		testing.expectf(t, r.refused == 0, "%s: %d refusals", c.name, r.refused)
	}
}

@(test)
weight_respecifies_layout :: proc(t: ^testing.T) {
	r: Rig
	rig_init(t, &r)
	defer rig_destroy(t, &r)
	f: tf.Field
	open(t, &r, &f, config(&r), "MMMMM Gekko")
	defer close_field(t,&r,&f)
	s := tf.Layout_Spec{box = {0,0,300,80}, size = 32, line_height = 40}
	if !testing.expect_value(t, tf.layout(&f,s), tf.Error.None) {return}
	if !testing.expect(t,len(tf.rows(&f)) == 1) {return}
	regular := tf.rows(&f)[0].width
	before := r.invalidations
	s.weight = .Bold
	if !testing.expect_value(t, tf.layout(&f,s), tf.Error.None) {return}
	if !testing.expect(t,len(tf.rows(&f)) == 1) {return}
	testing.expect(t, tf.rows(&f)[0].width > regular && r.invalidations > before, "weight alone must reshape the layout")
	before = r.invalidations
	testing.expect_value(t, tf.layout(&f,s), tf.Error.None)
	testing.expect_value(t, r.invalidations, before)
	s.weight = text.Weight(255)
	testing.expect_value(t, tf.layout(&f,s), tf.Error.Layout)
}
