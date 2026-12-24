#+build darwin
package text_field_tests

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"
import text "../../text"
import tf "../../text_field"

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
key_equivalents_obey_permit :: proc(t: ^testing.T) {
	SHIFT_COMMAND :: NS.UInteger(1 << 20 | 1 << 17)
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
	Case :: struct {chars: string, code: u16, flags: NS.UInteger}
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
			testing.expect_value(t, tf.init(&f, config(&r, true), hooks(&r), "one\ntwo", allocator), tf.Error.None)
			if which != .Show {
				tf.slot_show(&r.slot, &f)
				type(&r, "x")
				testing.expect_value(t, tf.layout(&f, spec(54)), tf.Error.None)
				if which == .Commit {
					mark(&r, "に")
				}
			}
			before := shoot(&f)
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
				testing.expectf(t, shoot(&f) == before, "%v: allocation %d changed state", which, n)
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
