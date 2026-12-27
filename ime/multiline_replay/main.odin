#+feature dynamic-literals
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../vendor/raven/quint-odin"
import ime ".."

Snap :: struct { text: string, start, end, markStart, markEnd: int }
State :: struct { live, saved: Snap, hasSaved: bool }
// Snapshots are copied while the borrowed views are still valid.
Event :: struct { name, kind: string, old, view: Snap, session: State }
// Snapshot texts and the event array come from alloc, so one trace can account for every one of them.
Sut :: struct { session: ime.Session, ready, veto: bool, before: State, events: [dynamic]Event, result: string,
 alloc: runtime.Allocator, // lifetime: outlives the Sut, up to the sut_close that releases everything
 failed: bool, // an allocation was refused; the row that needed it fails
}

units :: proc(s: string, end: int) -> int {
 n := 0
 for r, i in s { if i >= end { break }; n += 2 if r >= 0x10000 else 1 }
 return n
}
sut_open :: proc(s: ^Sut, alloc: runtime.Allocator) {
 s.alloc = alloc
 s.events = make([dynamic]Event, 0, 0, alloc)
}
// The clone is owned by the caller.
snapshot :: proc(v: ime.View, alloc: runtime.Allocator) -> (Snap, bool) {
 text, err := strings.clone(v.text, alloc)
 if err != nil { return {}, false }
 s := Snap{text, units(v.text, v.sel_lo), units(v.text, v.sel_hi), -1, -1}
 if v.has_mark { s.markStart = units(v.text, v.mark_lo); s.markEnd = units(v.text, v.mark_hi) }
 return s, true
}
// Either a whole state or nothing.
observe :: proc(s: ^Sut) -> (State, bool) {
 live, ok := snapshot(ime.session_read(&s.session), s.alloc)
 if !ok { return {}, false }
 st := State{live = live, saved = Snap{"", -1, -1, -1, -1}}
 if v, has := ime.session_saved(&s.session); has {
  saved, made := snapshot(v, s.alloc)
  if !made { delete(live.text, s.alloc); return {}, false }
  st.saved, st.hasSaved = saved, true
 }
 return st, true
}
free_state :: proc(s: ^State, alloc: runtime.Allocator) {
 delete(s.live.text, alloc)
 if s.hasSaved { delete(s.saved.text, alloc) }
 s^ = {}
}
kind_name :: proc(kind: ime.Change_Kind) -> string {
 switch kind {
 case .Mark: return "Mark"
 case .Commit: return "Commit"
 case .Unmark: return "Unmark"
 case .Cancel: return "Cancel"
 }
 return "?"
}
record_failed :: proc(s: ^Sut, name: string) {
 fmt.eprintfln("replay: allocation failed recording the %s callback", name)
 s.failed = true
}
// Appends a complete event or nothing. The slot is reserved before anything is cloned, so a
// built event cannot be refused.
record :: proc(s: ^Sut, name: string, kind: ime.Change_Kind, old, view: ime.View) {
 if reserve(&s.events, len(s.events) + 1) != nil { record_failed(s, name); return }
 e := Event{name = name, kind = kind_name(kind)}
 ok: bool
 if e.old, ok = snapshot(old, s.alloc); ok {
  if e.view, ok = snapshot(view, s.alloc); ok {
   if e.session, ok = observe(s); ok { append(&s.events, e); return }
   delete(e.view.text, s.alloc)
  }
  delete(e.old.text, s.alloc)
 }
 record_failed(s, name)
}
clear_events :: proc(s: ^Sut) {
 for &e in s.events { delete(e.old.text, s.alloc); delete(e.view.text, s.alloc); free_state(&e.session, s.alloc) }
 clear(&s.events)
}
// Releases the session and every allocation the Sut took from alloc.
sut_close :: proc(s: ^Sut) {
 if s.ready { free_state(&s.before, s.alloc); _ = ime.session_destroy(&s.session); s.ready = false }
 clear_events(s)
 delete(s.events)
 s.events = nil
}
// Replaces the pre-state of the row that is about to run.
observe_before :: proc(s: ^Sut) -> bool {
 free_state(&s.before, s.alloc)
 st, ok := observe(s)
 if !ok { fmt.eprintln("replay: allocation failed observing the state before the row"); s.failed = true; return false }
 s.before = st
 return true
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
 s.ready = true
 if !observe_before(s) { return false }
 s.result = "ok"; return !s.failed
}
reset :: proc(s: ^Sut, row: q.Row) -> bool {
 if !s.ready { return false }
 p, ok := q.integer(row["payload"]); v, vok := row["veto"].(bool)
 if !ok || p != 0 || !vok || v { return false }
 if !observe_before(s) { return false }
 s.veto = false; clear_events(s)
 if ime.session_reset(&s.session, "a😀b", 1, 5) != .None { return false }
 s.result = "ok"; return !s.failed
}
apply :: proc(s: ^Sut, row: q.Row) -> bool {
 if !s.ready { return false }
 op, ok := row["op"].(string); if !ok { return false }
 p, pok := q.integer(row["payload"]); veto, vok := row["veto"].(bool)
 if !pok || !vok || (op == "cancel" && p != 0) || (op != "cancel" && (p < 1 || p > 2)) { return false }
 if !observe_before(s) { return false }
 s.veto = veto; clear_events(s)
 payloads := [3]string{"", "に\n本", "日\n本"}
 err: ime.Error
 switch op {
 case "mark": err = ime.mark_text(&s.session, payloads[p], ime.Range{3, 0}, ime.MISSING)
 case "commit": err = ime.insert_text(&s.session, payloads[p], ime.MISSING)
 case "cancel": err = ime.cancel(&s.session)
 case: return false
 }
 if err == .None { s.result = "ok" } else if err == .Rejected { s.result = "veto" } else { fmt.eprintln("unexpected error", err); return false }
 return !s.failed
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
 cur, observed := observe(s)
 if !observed { fmt.eprintln("replay: allocation failed observing the current state"); return false }
 defer free_state(&cur, s.alloc)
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
// Replays one trace with its own accounting. A lost release or a bad free fails the trace even
// when every field matched.
replay_trace :: proc(model: q.Model(Sut), path: string) -> bool {
 track: mem.Tracking_Allocator
 mem.tracking_allocator_init(&track, context.allocator)
 defer mem.tracking_allocator_destroy(&track)
 s: Sut
 sut_open(&s, mem.tracking_allocator(&track))
 ok := q.replay(model, &s, path)
 sut_close(&s)
 return balanced(&track, path) && ok
}
balanced :: proc(track: ^mem.Tracking_Allocator, label: string) -> bool {
 if len(track.allocation_map) == 0 && len(track.bad_free_array) == 0 { return true }
 fmt.eprintfln("replay %s: %d leaked allocations, %d bad frees", label, len(track.allocation_map), len(track.bad_free_array))
 return false
}
main :: proc() {
 if len(os.args) < 2 { fmt.eprintln("usage: multiline_replay TRACE..."); os.exit(2) }
 model := q.Model(Sut){selector = "op", actions = {"init" = init, "reset" = reset, "mark" = apply, "commit" = apply, "cancel" = apply}, matches = matches}
 code := 0
 for path in os.args[1:] {
  if !replay_trace(model, path) { code = 1; break }
 }
 delete(model.actions)
 os.exit(code)
}
