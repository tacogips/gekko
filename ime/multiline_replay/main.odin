#+feature dynamic-literals
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import q "../../vendor/raven/quint-odin"
import ime ".."

Snap :: struct { text: string, start, end, markStart, markEnd: int }
State :: struct { live, saved: Snap, hasSaved: bool }
// Snapshots are copied while the borrowed views are still valid.
Event :: struct { name, kind: string, old, view: Snap, session: State }
Sut :: struct { session: ime.Session, ready, veto: bool, before: State, events: [dynamic]Event, result: string }

units :: proc(s: string, end: int) -> int {
 n := 0
 for r, i in s { if i >= end { break }; n += 2 if r >= 0x10000 else 1 }
 return n
}
snapshot :: proc(v: ime.View) -> Snap {
 s := Snap{strings_clone(v.text), units(v.text, v.sel_lo), units(v.text, v.sel_hi), -1, -1}
 if v.has_mark { s.markStart = units(v.text, v.mark_lo); s.markEnd = units(v.text, v.mark_hi) }
 return s
}
strings_clone :: proc(s: string) -> string { return strings.clone(s) }
observe :: proc(s: ^Sut) -> State {
 st := State{live = snapshot(ime.session_read(&s.session)), saved = Snap{"", -1, -1, -1, -1}}
 if v, ok := ime.session_saved(&s.session); ok { st.saved = snapshot(v); st.hasSaved = true }
 return st
}
free_state :: proc(s: ^State) { delete(s.live.text); if s.hasSaved { delete(s.saved.text) } }
kind_name :: proc(kind: ime.Change_Kind) -> string {
 switch kind {
 case .Mark: return "Mark"
 case .Commit: return "Commit"
 case .Unmark: return "Unmark"
 case .Cancel: return "Cancel"
 }
 return "?"
}
record :: proc(s: ^Sut, name: string, kind: ime.Change_Kind, old, view: ime.View) {
 append(&s.events, Event{name, kind_name(kind), snapshot(old), snapshot(view), observe(s)})
}
clear_events :: proc(s: ^Sut) {
 for &e in s.events { delete(e.old.text); delete(e.view.text); free_state(&e.session) }
 clear(&s.events)
}
accept :: proc(user: rawptr, kind: ime.Change_Kind, old, proposed: ime.View) -> bool {
 s := (^Sut)(user); record(s, "accept", kind, old, proposed); return !s.veto
}
changed :: proc(user: rawptr, kind: ime.Change_Kind, old, new: ime.View) {
 record((^Sut)(user), "changed", kind, old, new)
}
init :: proc(s: ^Sut, row: q.Row) -> bool {
 if s.ready { return false }
 p, ok := q.integer(row["payload"]); v, vok := row["veto"].(bool)
 if !ok || p != 0 || !vok || v { return false }
 s.veto = false; clear_events(s)
 if ime.session_init_with_options(&s.session, "a😀b", 1, 5, ime.Hooks{changed = changed}, s, ime.Options{multiline = true, accept = accept}) != .None { return false }
 s.ready = true; s.before = observe(s); s.result = "ok"; return true
}
reset :: proc(s: ^Sut, row: q.Row) -> bool {
 if !s.ready { return false }
 p, ok := q.integer(row["payload"]); v, vok := row["veto"].(bool)
 if !ok || p != 0 || !vok || v { return false }
 free_state(&s.before); s.before = observe(s); s.veto = false; clear_events(s)
 if ime.session_reset(&s.session, "a😀b", 1, 5) != .None { return false }
 s.result = "ok"; return true
}
apply :: proc(s: ^Sut, row: q.Row) -> bool {
 if !s.ready { return false }
 op, ok := row["op"].(string); if !ok { return false }
 p, pok := q.integer(row["payload"]); veto, vok := row["veto"].(bool)
 if !pok || !vok || (op == "cancel" && p != 0) || (op != "cancel" && (p < 1 || p > 2)) { return false }
 free_state(&s.before); s.before = observe(s); s.veto = veto; clear_events(s)
 payloads := [3]string{"", "に\n本", "日\n本"}
 err: ime.Error
 switch op {
 case "mark": err = ime.mark_text(&s.session, payloads[p], ime.Range{3, 0}, ime.MISSING)
 case "commit": err = ime.insert_text(&s.session, payloads[p], ime.MISSING)
 case "cancel": err = ime.cancel(&s.session)
 case: return false
 }
 if err == .None { s.result = "ok" } else if err == .Rejected { s.result = "veto" } else { fmt.eprintln("unexpected error", err); return false }
 return true
}
check_snap :: proc(v: json.Value, s: Snap, name: string) -> bool {
 obj, ok := v.(q.Row); if !ok { fmt.eprintln("invalid snapshot", name); return false }
 text, tok := obj["text"].(string)
 // Quint preserves the backslash-n spelling in string literals. Compare the
 // model values against their exact corresponding native strings.
 expected := text
 if text == `aに\n本b` { expected = "aに\n本b" }
 if text == `a日\n本b` { expected = "a日\n本b" }
 good := tok && expected == s.text
 fields := [4]string{"start", "end", "markStart", "markEnd"}
 for field in fields {
  n, valid := q.integer(obj[field]); actual := s.start
  switch field { case "end": actual = s.end; case "markStart": actual = s.markStart; case "markEnd": actual = s.markEnd }
  if !valid || n != i64(actual) { fmt.eprintfln("%s.%s expected %v actual %d", name, field, obj[field], actual); good = false }
 }
 if !tok || expected != s.text { fmt.eprintfln("%s.text expected %v actual %s", name, obj["text"], s.text) }
 return good
}
check_state :: proc(v: json.Value, s: State, name: string) -> bool {
 obj, ok := v.(q.Row); if !ok { fmt.eprintln("invalid state", name); return false }
 a := check_snap(obj["live"], s.live, fmt.tprintf("%s.live", name))
 b := check_snap(obj["saved"], s.saved, fmt.tprintf("%s.saved", name))
 saved, valid := obj["hasSaved"].(bool)
 if !valid || saved != s.hasSaved { fmt.eprintfln("%s.hasSaved mismatch", name); return false }
 return a && b
}
check_events :: proc(v: json.Value, events: []Event) -> bool {
 expected, ok := v.(json.Array)
 if !ok || len(expected) != len(events) { fmt.eprintfln("events: expected %v, actual %d callbacks", v, len(events)); return false }
 good := true
 for e, i in expected {
  obj, valid := e.(q.Row)
  if !valid { fmt.eprintln("invalid event"); return false }
  actual := events[i]
  name, nok := obj["name"].(string)
  kind, kok := obj["kind"].(string)
  if !nok || name != actual.name || !kok || kind != actual.kind {
   fmt.eprintfln("events[%d] expected %v %v, actual %s %s", i, obj["name"], obj["kind"], actual.name, actual.kind)
   good = false
  }
  prefix := fmt.tprintf("events[%d].%s", i, actual.name)
  old_ok := check_snap(obj["old"], actual.old, fmt.tprintf("%s.old", prefix))
  view_ok := check_snap(obj["view"], actual.view, fmt.tprintf("%s.view", prefix))
  session_ok := check_state(obj["session"], actual.session, fmt.tprintf("%s.session", prefix))
  good = good && old_ok && view_ok && session_ok
 }
 return good
}
matches :: proc(s: ^Sut, row: q.Row) -> bool {
 cur := observe(s); defer free_state(&cur)
 a := check_snap(row["live"], cur.live, "live")
 b := check_snap(row["saved"], cur.saved, "saved")
 c := check_state(row["before"], s.before, "before")
 saved, valid := row["hasSaved"].(bool)
 result, rv := row["result"].(string)
 good := valid && saved == cur.hasSaved && rv && result == s.result
 if !good { fmt.eprintfln("result or hasSaved mismatch: expected %v %v; actual %s %v", row["result"], row["hasSaved"], s.result, cur.hasSaved) }
 e := check_events(row["events"], s.events[:])
 return a && b && c && good && e
}
main :: proc() {
 if len(os.args) < 2 { fmt.eprintln("usage: multiline_replay TRACE..."); os.exit(2) }
 model := q.Model(Sut){selector = "op", actions = {"init" = init, "reset" = reset, "mark" = apply, "commit" = apply, "cancel" = apply}, matches = matches}
 code := 0
 for path in os.args[1:] {
  s: Sut
  ok := q.replay(model, &s, path)
  if s.ready { free_state(&s.before); _ = ime.session_destroy(&s.session) }
  clear_events(&s)
  delete(s.events)
  if !ok { code = 1; break }
 }
 delete(model.actions)
 os.exit(code)
}
