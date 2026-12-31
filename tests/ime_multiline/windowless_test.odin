#+test
package ime_multiline_test

import "base:intrinsics"
import "core:testing"
import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import ime "../../ime"

native_string :: proc(s: string) -> ^NS.String {
 o := NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)
 (^NS.Object)(o)->autorelease()
 return o
}
native_range :: proc(loc, length: uint) -> NS._NSRange {return {NS.UInteger(loc), NS.UInteger(length)}}
check_native_range :: proc(t: ^testing.T, r: NS._NSRange, loc, length: uint) {
 testing.expect_value(t, uint(r.location), loc)
 testing.expect_value(t, uint(r.length), length)
}

// lifetime: the test owns the recorder until the native view detaches.
native_transaction_accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
 r := (^Transaction_Recorder)(user)
 if kind == .Unmark && r.kind == .Commit && r.deny {
  // The commit was vetoed. The adapter now offers to keep the preedit as plain text.
  r.kind = .Unmark
  r.deny = false
  r.proposed = r.old
  r.proposed.has_mark = false
  r.proposed.mark_lo, r.proposed.mark_hi = 0, 0
 }
 return transaction_accept(user, kind, old, proposed)
}

// lifetime: the test owns c and r; the autorelease pool owns attr.
native_mark :: proc(c: ^AK.TextInputClient, r: ^Transaction_Recorder, attr: ^NS.AttributedString, base, marked: ime.View) {
 r.old, r.proposed = base, marked
 r.has_saved = false
 r.kind = .Mark
 c->setMarkedText(NS.id(attr), native_range(2, 2), native_range(2, 2))
 testing.expect_value(r.t, r.s.last, ime.Error.None)
 check_view(r.t, ime.session_read(r.s), marked)
}

@(test)
windowless_multiline_native :: proc(t: ^testing.T) {
 NS.scoped_autoreleasepool()
 cls, err := ime.install_new_class(intrinsics.objc_find_class("NSView"), "GekkoMultilineExternalTestView")
 testing.expect_value(t, err, ime.Install_Error.None)
 if cls == nil {return}
 raw := intrinsics.objc_send(^AK.View, (^AK.View)(cls), "alloc")
 view := intrinsics.objc_send(^AK.View, raw, "initWithFrame:", NS.Rect{{0, 0}, {100, 20}})
 if view == nil {testing.fail_now(t, "view init failed")}
 defer (^NS.Object)(view)->release()
 v := rawptr(view)
 c := (^AK.TextInputClient)(v)
 missing := native_range(ime.NOT_FOUND, 0)
 s: ime.Session
 r := Transaction_Recorder{t = t, s = &s}
 testing.expect_value(t, ime.session_init_with_options(&s, "", 0, 0, {changed = transaction_changed}, &r, {multiline = true, accept = native_transaction_accept}), ime.Error.None)
 testing.expect_value(t, ime.attach(v, &s), ime.Attach_Error.None)
 testing.expect(t, intrinsics.objc_send(bool, (^NS.Object)(v), "acceptsFirstResponder"))
 r.old = {text = ""}
 r.proposed = {text = "日\n😀", sel_lo = 8, sel_hi = 8}
 r.kind = .Commit
 c->insertText(NS.id(native_string("日\n😀")), missing)
 testing.expect_value(t, s.last, ime.Error.None)
 check_view(t, ime.session_read(&s), r.proposed)
 check_native_range(t, c->selectedRange(), 4, 0)
 base := r.proposed
 marked := ime.View{text = "日\nか\n😀", sel_lo = 8, sel_hi = 12, has_mark = true, mark_lo = 4, mark_hi = 12}
 kept := ime.View{text = "日\nか\n😀", sel_lo = 8, sel_hi = 12}
 attr := NS.AttributedString.alloc()->initWithString(native_string("か\n😀"))
 if attr == nil {testing.fail_now(t, "attribute string init failed")}
 (^NS.Object)(attr)->autorelease()
 native_mark(c, &r, attr, base, marked)
 check_native_range(t, c->markedRange(), 2, 4)
 check_native_range(t, c->selectedRange(), 4, 2)
 actual := native_range(9, 9)
 sub := c->attributedSubstringForProposedRange(native_range(2, 4), &actual)
 testing.expect(t, sub != nil)
 if sub != nil {testing.expect_value(t, sub->string()->odinString(), "か\n😀")}
 check_native_range(t, actual, 2, 4)
 r.old, r.proposed = marked, kept
 r.saved, r.has_saved = base, true
 r.kind = .Unmark
 c->insertText(NS.id(native_string("x")), native_range(5, 0))
 testing.expect_value(t, s.last, ime.Error.Invalid_Range)
 check_view(t, ime.session_read(&s), kept)
 check_native_range(t, c->markedRange(), ime.NOT_FOUND, 0)
 testing.expect_value(t, r.accepts, 3)
 testing.expect_value(t, r.changes, 3)

 testing.expect_value(t, ime.session_reset(&s, base.text, base.sel_lo, base.sel_hi), ime.Error.None)
 native_mark(c, &r, attr, base, marked)
 r.old = marked
 r.saved, r.has_saved = base, true
 committed := ime.View{text = "日\n本\n🙂", sel_lo = 12, sel_hi = 12}
 r.proposed = committed
 r.kind = .Commit
 r.deny = true
 c->insertText(NS.id(native_string("本\n🙂")), missing)
 testing.expect_value(t, s.last, ime.Error.Rejected)
 check_view(t, ime.session_read(&s), kept)
 r.has_saved = false
 check_saved(&r)
 testing.expect(t, ime.bound_session(v) == &s)
 testing.expect(t, intrinsics.objc_send(bool, (^NS.Object)(v), "acceptsFirstResponder"))
 check_native_range(t, c->markedRange(), ime.NOT_FOUND, 0)
 testing.expect_value(t, r.accepts, 6)
 testing.expect_value(t, r.changes, 5)

 testing.expect_value(t, ime.session_reset(&s, base.text, base.sel_lo, base.sel_hi), ime.Error.None)
 native_mark(c, &r, attr, base, marked)
 r.old, r.proposed = marked, committed
 r.saved, r.has_saved = base, true
 r.kind = .Commit
 c->insertText(NS.id(native_string("本\n🙂")), missing)
 testing.expect_value(t, s.last, ime.Error.None)
 check_view(t, ime.session_read(&s), committed)
 check_native_range(t, c->selectedRange(), 6, 0)
 testing.expect(t, !bool(c->hasMarkedText()))
 testing.expect_value(t, r.accepts, 8)
 testing.expect_value(t, r.changes, 7)
 testing.expect_value(t, ime.detach(v), ime.Error.None)
 testing.expect(t, !intrinsics.objc_send(bool, (^NS.Object)(v), "acceptsFirstResponder"))
 testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 single: ime.Session
 testing.expect_value(t, ime.session_init(&single, "", 0, 0, {}, nil), ime.Error.None)
 testing.expect_value(t, ime.attach(v, &single), ime.Attach_Error.None)
 c->insertText(NS.id(native_string("日\n😀")), missing)
 testing.expect_value(t, single.last, ime.Error.Hard_Break)
 check_view(t, ime.session_read(&single), {text = ""})
 testing.expect_value(t, ime.detach(v), ime.Error.None)
 testing.expect_value(t, ime.session_destroy(&single), ime.Error.None)
}
