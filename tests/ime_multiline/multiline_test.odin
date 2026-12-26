#+test
package ime_multiline_test

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:testing"
import ime "../../ime"
import text "../../text"

@(test)
multiline_prefixes :: proc(t: ^testing.T) {
 s := "日\n\v\f\r\n\u0085\u2028\u2029😀\x00�"
 bytes := [?]int{0, 3, 4, 5, 6, 7, 8, 10, 13, 16, 20, 21, 24}
 units := [?]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13}
 tab: text.Index_Table
 err := text.index_table_init_multiline(&tab, s)
 if !testing.expect_value(t, err, text.Error.None) {return}
 defer text.index_table_destroy(&tab)
 testing.expect_value(t, len(tab.bytes), len(bytes))
 testing.expect_value(t, len(tab.units), len(units))
 for b, i in bytes {
  testing.expect_value(t, tab.bytes[i], b)
  testing.expect_value(t, tab.units[i], units[i])
  testing.expect_value(t, text.table_byte_to_utf16(&tab, b), units[i])
  testing.expect_value(t, text.table_utf16_to_byte(&tab, units[i]), b)
 }
 testing.expect_value(t, text.table_utf16_to_byte(&tab, 10), 16)
}

@(test)
validation_and_default_policy :: proc(t: ^testing.T) {
 breaks := [?]string{"\n", "\v", "\f", "\r", "\u0085", "\u2028", "\u2029", "\r\n"}
 for b in breaks {
  tab: text.Index_Table
  testing.expect_value(t, text.index_table_init(&tab, b), text.Error.Hard_Break)
  testing.expect_value(t, text.index_table_init_multiline(&tab, b), text.Error.None)
  text.index_table_destroy(&tab)
  line: text.Line
  testing.expect_value(t, text.line_init(&line, b, "", 14), text.Error.Hard_Break)
  s: ime.Session
  testing.expect_value(t, ime.session_init(&s, b, 0, 0, {}, nil), ime.Error.Hard_Break)
  testing.expect_value(t, ime.session_init(&s, "", 0, 0, {}, nil), ime.Error.None)
  testing.expect_value(t, ime.session_reset(&s, b, 0, 0), ime.Error.Hard_Break)
  testing.expect_value(t, ime.mark_text(&s, b, ime.MISSING, ime.MISSING), ime.Error.Hard_Break)
  testing.expect_value(t, ime.insert_text(&s, b, ime.MISSING), ime.Error.Hard_Break)
  testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 }
 for invalid in ([?]string{"\xc0\x80", "\xe2\x82", "\xed\xa0\x80", "\xf4\x90\x80\x80"}) {
  tab: text.Index_Table
  testing.expect_value(t, text.index_table_init_multiline(&tab, invalid), text.Error.Invalid_UTF8)
  s: ime.Session
  testing.expect_value(t, ime.session_init_with_options(&s, invalid, 0, 0, {}, nil, {multiline = true}), ime.Error.Invalid_UTF8)
 }
 big := make([]u8, text.MAX_TEXT_BYTES + 1)
 defer delete(big)
 tab: text.Index_Table
 testing.expect_value(t, text.index_table_init_multiline(&tab, string(big)), text.Error.Too_Large)
 s: ime.Session
 testing.expect_value(t, ime.session_init_with_options(&s, "", 0, 0, {}, nil, {multiline = true}), ime.Error.None)
 defer ime.session_destroy(&s)
 testing.expect_value(t, ime.insert_text(&s, string(big), ime.MISSING), ime.Error.Too_Large)
 testing.expect_value(t, ime.session_read(&s).text, "")
}

Transaction_Recorder :: struct {
 t: ^testing.T,
 s: ^ime.Session,
 deny: bool,
 accepts, changes: int,
 old, proposed: ime.View,
 saved: ime.View,
 has_saved: bool,
 kind: ime.Change_Kind,
}

check_view :: proc(t: ^testing.T, got, want: ime.View) {
 testing.expect_value(t, got.text, want.text)
 testing.expect_value(t, got.sel_lo, want.sel_lo)
 testing.expect_value(t, got.sel_hi, want.sel_hi)
 testing.expect_value(t, got.has_mark, want.has_mark)
 testing.expect_value(t, got.mark_lo, want.mark_lo)
 testing.expect_value(t, got.mark_hi, want.mark_hi)
}

check_saved :: proc(r: ^Transaction_Recorder) {
 v, ok := ime.session_saved(r.s)
 testing.expect_value(r.t, ok, r.has_saved)
 if ok {check_view(r.t, v, r.saved)}
}

probe_busy :: proc(r: ^Transaction_Recorder) {
 testing.expect_value(r.t, ime.mark_text(r.s, "x", ime.MISSING, ime.MISSING), ime.Error.Busy)
 testing.expect_value(r.t, ime.insert_text(r.s, "x", ime.MISSING), ime.Error.Busy)
 testing.expect_value(r.t, ime.unmark(r.s), ime.Error.Busy)
 testing.expect_value(r.t, ime.cancel(r.s), ime.Error.Busy)
 testing.expect_value(r.t, ime.session_select(r.s, 0, 0), ime.Error.Busy)
 testing.expect_value(r.t, ime.session_reset(r.s, "", 0, 0), ime.Error.Busy)
 testing.expect_value(r.t, ime.session_destroy(r.s), ime.Error.Busy)
}

transaction_accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
 r := (^Transaction_Recorder)(user)
 r.accepts += 1
 testing.expect_value(r.t, kind, r.kind)
 check_view(r.t, old, r.old)
 check_view(r.t, proposed, r.proposed)
 check_view(r.t, ime.session_read(r.s), r.old)
 check_saved(r)
 probe_busy(r)
 return !r.deny
}

transaction_changed :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) {
 r := (^Transaction_Recorder)(user)
 r.changes += 1
 testing.expect_value(r.t, kind, r.kind)
 check_view(r.t, old, r.old)
 check_view(r.t, proposed, r.proposed)
 check_view(r.t, ime.session_read(r.s), r.proposed)
 probe_busy(r)
}

transaction_step :: proc(s: ^ime.Session, op: int) -> ime.Error {
 switch op {
 case 0: return ime.mark_text(s, "x\n", ime.MISSING, ime.MISSING)
 case 1: return ime.mark_text(s, "y", ime.MISSING, ime.MISSING)
 case 2: return ime.mark_text(s, "", ime.MISSING, ime.MISSING)
 case 3: return ime.insert_text(s, "z", ime.MISSING)
 case 4: return ime.unmark(s)
 case 5: return ime.cancel(s)
 }
 return .Bad_Input
}

@(test)
public_transaction_veto_and_retry :: proc(t: ^testing.T) {
 base := ime.View{text = "a", sel_lo = 1, sel_hi = 1}
 marked := ime.View{text = "ax\n", sel_lo = 3, sel_hi = 3, has_mark = true, mark_lo = 1, mark_hi = 3}
 for op in 0..<6 {
  s: ime.Session
  r := Transaction_Recorder{t = t, s = &s}
  testing.expect_value(t, ime.session_init_with_options(&s, "a", 1, 1, {changed = transaction_changed}, &r, {multiline = true, accept = transaction_accept}), ime.Error.None)
  r.old = base
  r.proposed = marked
  r.kind = .Mark
  if op != 0 {testing.expect_value(t, transaction_step(&s, 0), ime.Error.None)}
  r.old = base
  r.has_saved = false
  if op != 0 {r.old = marked; r.saved = base; r.has_saved = true}
  switch op {
  case 0: r.proposed = marked; r.kind = .Mark
  case 1: r.proposed = {text = "ay", sel_lo = 2, sel_hi = 2, has_mark = true, mark_lo = 1, mark_hi = 2}; r.kind = .Mark
  case 2: r.proposed = base; r.kind = .Mark
  case 3: r.proposed = {text = "az", sel_lo = 2, sel_hi = 2}; r.kind = .Commit
  case 4: r.proposed = {text = "ax\n", sel_lo = 3, sel_hi = 3}; r.kind = .Unmark
  case 5: r.proposed = base; r.kind = .Cancel
  }
  accepts, changes := r.accepts, r.changes
  r.deny = true
  testing.expect_value(t, transaction_step(&s, op), ime.Error.Rejected)
  check_view(t, ime.session_read(&s), r.old)
  check_saved(&r)
  testing.expect_value(t, r.accepts, accepts + 1)
  testing.expect_value(t, r.changes, changes)
  r.deny = false
  testing.expect_value(t, transaction_step(&s, op), ime.Error.None)
  check_view(t, ime.session_read(&s), r.proposed)
  testing.expect_value(t, r.accepts, accepts + 2)
  testing.expect_value(t, r.changes, changes + 1)
  testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 }
}

@(test)
public_idle_sync_and_identical_commit :: proc(t: ^testing.T) {
 s: ime.Session
 r := Transaction_Recorder{t = t, s = &s}
 testing.expect_value(t, ime.session_init_with_options(&s, "a", 1, 1, {changed = transaction_changed}, &r, {multiline = true, accept = transaction_accept}), ime.Error.None)
 defer ime.session_destroy(&s)
 testing.expect_value(t, ime.unmark(&s), ime.Error.None)
 testing.expect_value(t, ime.cancel(&s), ime.Error.None)
 testing.expect_value(t, ime.session_select(&s, 0, 1), ime.Error.None)
 r.old = {text = "a", sel_lo = 0, sel_hi = 1}
 r.proposed = {text = "a", sel_lo = 1, sel_hi = 1}
 r.kind = .Commit
 testing.expect_value(t, ime.insert_text(&s, "a", ime.MISSING), ime.Error.None)
 check_view(t, ime.session_read(&s), r.proposed)
 testing.expect_value(t, r.accepts, 1)
 testing.expect_value(t, r.changes, 1)
 testing.expect_value(t, ime.session_reset(&s, "b\n", 2, 2), ime.Error.None)
 testing.expect_value(t, ime.session_select(&s, 0, 0), ime.Error.None)
 check_view(t, ime.session_read(&s), {text = "b\n", sel_lo = 0, sel_hi = 0})
 testing.expect_value(t, r.accepts, 1)
 testing.expect_value(t, r.changes, 1)
}

// Lean's concrete receipts (ime/Transaction.lean, `lean --run`), kept in step by check.py.
// Columns: observer installed, decision, live text, saved text or -, delivered calls.
RECEIPTS :: #load("receipts.txt", string)

Receipt_Probe :: struct {
 deny: bool,
 calls: int,
}

@(test)
public_receipts_match_lean :: proc(t: ^testing.T) {
 rows := 0
 it := RECEIPTS
 for row in strings.split_lines_iterator(&it) {
  field := strings.split(row, " ", context.temp_allocator)
  if !testing.expect_value(t, len(field), 5) {return}
  installed, decision := field[0] == "1", field[1]
  calls, ok := strconv.parse_int(field[4])
  if !testing.expect(t, ok, row) {return}
  rows += 1

  f := Fail_Alloc{inner = context.allocator, remaining = -1}
  probe := Receipt_Probe{deny = decision == "denied"}
  hooks: ime.Hooks
  if installed {
   hooks.changed = proc(user: rawptr, kind: ime.Change_Kind, old, new: ime.View) {(^Receipt_Probe)(user).calls += 1}
  }
  options := ime.Options{multiline = true, accept = proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
   return !(^Receipt_Probe)(user).deny
  }}
  s: ime.Session
  allocator := runtime.Allocator{procedure = fail_allocator_proc, data = &f}
  if !testing.expect_value(t, ime.session_init_with_options(&s, "a", 1, 1, hooks, &probe, options, allocator), ime.Error.None) {return}
  if decision == "staging" {f.remaining = 0}
  err := ime.mark_text(&s, "x", ime.MISSING, ime.MISSING)
  f.remaining = -1
  want := ime.Error.None
  switch decision {
  case "approved":
  case "denied": want = .Rejected
  case "staging": want = .Allocation
  case: testing.expectf(t, false, "unknown decision %q", row)
  }
  testing.expectf(t, err == want, "%s: got %v want %v", row, err, want)
  testing.expectf(t, ime.session_read(&s).text == field[2], "%s: live %q", row, ime.session_read(&s).text)
  saved, has_saved := ime.session_saved(&s)
  testing.expectf(t, has_saved == (field[3] != "-"), "%s: saved present %v", row, has_saved)
  if has_saved {testing.expectf(t, saved.text == field[3], "%s: saved %q", row, saved.text)}
  testing.expectf(t, probe.calls == calls, "%s: %d calls", row, probe.calls)
  testing.expect_value(t, ime.session_destroy(&s), ime.Error.None)
 }
 testing.expect_value(t, rows, 6)
}
