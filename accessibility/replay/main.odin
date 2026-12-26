#+feature dynamic-literals
// Replays tests/accessibility/Press.qnt traces against the production press
// decision and queue. Usage: replay RANDOM_DIR DIRECTED_DIR
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../press"
import q "../../vendor/raven/quint-odin"

Replay_State :: struct {
 queue: press.Queue,
 generation, next_id: i64,
 attached, live, enabled, accepted, identity: bool,
 target, emitted_id, emitted_generation: i64,
 op: string, // a literal of the model, never freed
 saw_disabled, saw_stale, saw_last_slot, saw_full: bool,
 saw_impostor, saw_wrap, saw_drained, saw_debt: bool,
}

// The model's wrapping press ids.
following :: proc(id: i64) -> i64 {return id % 17 + 1}

clear_step :: proc(s: ^Replay_State, op: string) {
 s.op = op
 s.target = 0
 s.identity = true
 s.accepted = false
 s.emitted_id = 0
 s.emitted_generation = 0
}

replay_init :: proc(s: ^Replay_State, row: q.Row) -> bool {
 s^ = {generation = 1, next_id = 1, attached = true, live = true, enabled = true}
 clear_step(s, "init")
 return true
}
replay_publish :: proc(s: ^Replay_State, row: q.Row) -> bool {
 enabled, ok := row["isEnabled"].(bool)
 if !ok || !s.attached || s.generation != 1 {return false}
 clear_step(s, "publish")
 s.generation = 2
 s.live = true
 s.enabled = enabled
 return true
}
replay_invalidate :: proc(s: ^Replay_State, row: q.Row) -> bool {
 if !s.attached {return false}
 clear_step(s, "invalidate")
 s.live = false
 return true
}
replay_detach :: proc(s: ^Replay_State, row: q.Row) -> bool {
 if !s.attached {return false}
 clear_step(s, "detach")
 s.saw_debt = s.saw_debt || s.queue.count > 0
 s.queue = {} // the owner of the queue resets it on detach, as accessibility.detach does
 s.attached = false
 s.live = false
 return true
}
replay_fill :: proc(s: ^Replay_State, row: q.Row) -> bool {
 if !s.attached || s.queue.count != 0 {return false}
 clear_step(s, "fill")
 for _ in 0..<15 {
  if !press.enqueue(&s.queue, {u64(s.next_id), u64(s.generation)}) {return false}
  s.next_id = following(s.next_id)
 }
 return true
}
replay_poll :: proc(s: ^Replay_State, row: q.Row) -> bool {
 clear_step(s, "poll")
 event, ok := press.dequeue(&s.queue)
 if !ok {return false}
 s.emitted_id = i64(event.id)
 s.emitted_generation = i64(event.generation)
 s.saw_drained = s.saw_drained || s.queue.count == 0
 return true
}
replay_press :: proc(s: ^Replay_State, row: q.Row) -> bool {
 target, ok := q.integer(row["target"])
 identity, ik := row["identity"].(bool)
 if !ok || !ik || target < 1 || target > 2 {return false}
 clear_step(s, "press")
 s.target = target
 s.identity = identity
 same := target == s.generation
 if s.live && !s.enabled && same {s.saw_disabled = true}
 if s.live && !same {s.saw_stale = true}
 if s.live && s.enabled && same && identity && s.queue.count == 15 {s.saw_last_slot = true}
 if s.live && s.enabled && same && identity && s.queue.count == 16 {s.saw_full = true}
 if s.live && s.enabled && same && !identity && s.queue.count < 16 {s.saw_impostor = true}
 s.accepted = press.submit(&s.queue, s.live, identity, s.enabled, u64(s.next_id), u64(target), u64(s.generation))
 if s.accepted {
  s.next_id = following(s.next_id)
  s.saw_wrap = s.saw_wrap || s.queue.head + s.queue.count > press.CAPACITY
  snapshot := s.queue
  event: press.Press
  present := false
  for snapshot.count > 0 {event, present = press.dequeue(&snapshot)}
  if !present {return false}
  s.emitted_id = i64(event.id)
  s.emitted_generation = i64(event.generation)
 }
 return true
}

// The whole queue, head to tail, against the model's list.
queue_matches :: proc(s: ^Replay_State, row: q.Row) -> bool {
 expected, ok := row["queue"].(json.Array)
 if !ok {
  fmt.eprintln("press replay: malformed queue")
  return false
 }
 if len(expected) != s.queue.count {
  fmt.eprintfln("press replay: queue length: model %d, production %d", len(expected), s.queue.count)
  return false
 }
 snapshot := s.queue
 for item, i in expected {
  entry, is_entry := item.(q.Row)
  if !is_entry {return false}
  id, a := q.integer(entry["id"])
  generation, b := q.integer(entry["gen"])
  event, present := press.dequeue(&snapshot)
  if !a || !b || !present || i64(event.id) != id || i64(event.generation) != generation {
   fmt.eprintfln("press replay: queue position %d: model %d/%d, production %d/%d", i, id, generation, event.id, event.generation)
   return false
  }
 }
 return true
}

replay_matches :: proc(s: ^Replay_State, row: q.Row) -> bool {
 generation, g := q.integer(row["generation"])
 next_id, n := q.integer(row["nextId"])
 id, i := q.integer(row["emittedId"])
 emitted_generation, eg := q.integer(row["emittedGeneration"])
 attached, at := row["attached"].(bool)
 live, l := row["live"].(bool)
 enabled, e := row["isEnabled"].(bool)
 accepted, a := row["accepted"].(bool)
 identity, c := row["identity"].(bool)
 target, t := q.integer(row["target"])
 op, o := row["op"].(string)
 if !(g && n && i && eg && at && l && e && a && c && t && o) {return false}
 return op == s.op && generation == s.generation && next_id == s.next_id && id == s.emitted_id && emitted_generation == s.emitted_generation && attached == s.attached && live == s.live && enabled == s.enabled && accepted == s.accepted && identity == s.identity && target == s.target && queue_matches(s, row)
}

// Replays every trace of one directory and ORs the coverage of all of them.
replay_directory :: proc(model: q.Model(Replay_State), dir: string, seen: ^Replay_State) -> int {
 entries, err := os.read_directory_by_path(dir, -1, context.allocator)
 defer os.file_info_slice_delete(entries, context.allocator)
 if err != nil {fmt.eprintfln("press replay: cannot read %s", dir); os.exit(1)}
 count := 0
 for entry in entries {
  if !strings.has_suffix(entry.name, ".itf.json") {continue}
  path := fmt.tprintf("%s/%s", dir, entry.name)
  bytes, read_err := os.read_entire_file(path, context.allocator)
  if read_err != nil {fmt.eprintfln("press replay: cannot read %s", path); os.exit(1)}
  trace: q.Trace
  parse_err := q.parse_trace(&trace, bytes, context.allocator)
  delete(bytes)
  if parse_err != nil {fmt.eprintfln("press replay: cannot parse %s", path); os.exit(1)}
  q.destroy_trace(&trace)
  state: Replay_State
  if !q.replay(model, &state, path) {os.exit(1)}
  seen.saw_disabled |= state.saw_disabled
  seen.saw_stale |= state.saw_stale
  seen.saw_last_slot |= state.saw_last_slot
  seen.saw_full |= state.saw_full
  seen.saw_impostor |= state.saw_impostor
  seen.saw_wrap |= state.saw_wrap
  seen.saw_drained |= state.saw_drained
  seen.saw_debt |= state.saw_debt
  count += 1
 }
 return count
}

main :: proc() {
 if len(os.args) != 3 {
  fmt.eprintln("usage: replay RANDOM_DIR DIRECTED_DIR")
  os.exit(2)
 }
 model := q.Model(Replay_State){selector = "op", actions = {"init" = replay_init, "publish" = replay_publish, "invalidate" = replay_invalidate, "detach" = replay_detach, "fill" = replay_fill, "press" = replay_press, "poll" = replay_poll}, matches = replay_matches}
 defer delete(model.actions)
 random, directed: Replay_State
 count := replay_directory(model, os.args[1], &random)
 if !(count == 256 && random.saw_disabled && random.saw_stale && random.saw_last_slot && random.saw_full) {
  fmt.eprintfln("press replay failed: %d traces, disabled=%v stale=%v last_slot=%v full=%v", count, random.saw_disabled, random.saw_stale, random.saw_last_slot, random.saw_full)
  os.exit(1)
 }
 witnesses := replay_directory(model, os.args[2], &directed)
 if !(witnesses == 3 && directed.saw_impostor && directed.saw_wrap && directed.saw_drained && directed.saw_debt) {
  fmt.eprintfln("press replay failed: %d witnesses, impostor=%v wrap=%v drained=%v detach_debt=%v", witnesses, directed.saw_impostor, directed.saw_wrap, directed.saw_drained, directed.saw_debt)
  os.exit(1)
 }
 fmt.println("press replay succeeded: 256 traces, 3 witnesses and all coverage cases")
}
