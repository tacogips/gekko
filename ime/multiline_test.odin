#+test
package gekko_ime

import "core:testing"

Multiline_Recorder :: struct { deny: bool, accepts, changes: int }

multiline_accept :: proc(user: rawptr, kind: Change_Kind, old, proposed: View) -> bool {
 r := (^Multiline_Recorder)(user)
 r.accepts += 1
 return !r.deny
}

multiline_changed :: proc(user: rawptr, kind: Change_Kind, old, new: View) {
 r := (^Multiline_Recorder)(user)
 r.changes += 1
}

@(test)
multiline_rejection_preserves_composition :: proc(t: ^testing.T) {
 s: Session
 r: Multiline_Recorder
 testing.expect_value(t, session_init_with_options(&s, "日\n😀", 0, 0, Hooks{changed = multiline_changed}, &r, Options{multiline = true, accept = multiline_accept}), Error.None)
 defer session_destroy(&s)
 testing.expect_value(t, mark_text(&s, "あ\n", MISSING, MISSING), Error.None)
 testing.expect_value(t, marked_range(&s), Range{0, 2})
 r.deny = true
 testing.expect_value(t, insert_text(&s, "語😀", MISSING), Error.Rejected)
 testing.expect_value(t, session_read(&s).text, "あ\n日\n😀")
 testing.expect_value(t, marked_range(&s), Range{0, 2})
 testing.expect_value(t, r.changes, 1)
 r.deny = false
 testing.expect_value(t, cancel(&s), Error.None)
 testing.expect_value(t, session_read(&s).text, "日\n😀")
 testing.expect_value(t, r.accepts, 3)
 testing.expect_value(t, r.changes, 2)
}

@(test)
multiline_denied_unmark_and_cancel :: proc(t: ^testing.T) {
 s: Session
 r: Multiline_Recorder
 testing.expect_value(t, session_init_with_options(&s, "日\n😀", 0, 0, Hooks{changed = multiline_changed}, &r, Options{multiline = true, accept = multiline_accept}), Error.None)
 defer session_destroy(&s)
 testing.expect_value(t, mark_text(&s, "あ\n", MISSING, MISSING), Error.None)
 r.deny = true
 testing.expect_value(t, unmark(&s), Error.Rejected)
 testing.expect_value(t, cancel(&s), Error.Rejected)
 testing.expect_value(t, session_read(&s).text, "あ\n日\n😀")
 testing.expect_value(t, marked_range(&s), Range{0, 2})
 testing.expect_value(t, r.changes, 1)
 r.deny = false
 testing.expect_value(t, cancel(&s), Error.None)
 testing.expect_value(t, session_read(&s).text, "日\n😀")
 testing.expect_value(t, r.accepts, 4)
 testing.expect_value(t, r.changes, 2)
}
