#+feature dynamic-literals
#+test
package accessibility

import "core:testing"
import "core:os"
import "core:fmt"
import "core:strings"
import q "../vendor/raven/quint-odin"

@(test)
press_two_generations :: proc(t: ^testing.T) {
 for current in 1..=2 {
  for target in 1..=2 {
   for li in 0..=1 {
    live := li == 1
    for en in 0..=1 {
     enabled := en == 1
     expected := live && enabled && current == target
     actual := press_allowed(live, current == target, enabled, u64(target), u64(current), 0)
     testing.expect(t, actual == expected)
     queue: Press_Queue
     if actual { testing.expect(t, enqueue_press(&queue, {42, u64(target)})) }
     event, present := dequeue_press(&queue)
     testing.expect(t, present == expected)
     if present { testing.expect(t, event.id == 42 && event.generation == u64(target)) }
    }
   }
  }
 }
}

// A press at the last available slot succeeds; the next press must not
// overwrite an earlier event, and draining one slot admits exactly one more.
@(test)
press_queue_last_slot :: proc(t: ^testing.T) {
 queue: Press_Queue
 for i in 0..<15 {
  testing.expect(t, press_allowed(true, true, true, 1, 1, queue.count))
  testing.expect(t, enqueue_press(&queue, {u64(i + 1), 1}))
 }
 testing.expect(t, press_allowed(true, true, true, 1, 1, queue.count))
 testing.expect(t, enqueue_press(&queue, {16, 1}))
 testing.expect(t, !press_allowed(true, true, true, 1, 1, queue.count))
 testing.expect(t, !enqueue_press(&queue, {17, 1}))
 first, ok := dequeue_press(&queue)
 testing.expect(t, ok && first.id == 1)
 testing.expect(t, press_allowed(true, true, true, 1, 1, queue.count))
 testing.expect(t, enqueue_press(&queue, {17, 1}))
 for i in 2..=17 {
  event, present := dequeue_press(&queue)
  testing.expect(t, present && event.id == u64(i) && event.generation == 1)
 }
 _, present := dequeue_press(&queue)
 testing.expect(t, !present)
}

Replay_State :: struct {
 queue: Press_Queue,
 generation: i64,
 live, enabled, accepted: bool,
 emitted_id, emitted_generation: i64,
 saw_disabled, saw_stale, saw_last_slot, saw_full: bool,
}

replay_init :: proc(s: ^Replay_State, row: q.Row) -> bool {
 s^ = {generation = 1, live = true, enabled = true}
 return true
}
replay_publish :: proc(s: ^Replay_State, row: q.Row) -> bool {
 enabled, ok := row["isEnabled"].(bool)
 if !ok || s.generation != 1 {return false}
 s.generation = 2
 s.live = true
 s.enabled = enabled
 s.accepted = false
 s.emitted_id = 0
 s.emitted_generation = 0
 return true
}
replay_invalidate :: proc(s: ^Replay_State, row: q.Row) -> bool {
 s.live = false
 s.accepted = false
 s.emitted_id = 0
 s.emitted_generation = 0
 return true
}
replay_fill :: proc(s: ^Replay_State, row: q.Row) -> bool {
 if s.queue.count != 0 {return false}
 for _ in 0..<15 {
  if !enqueue_press(&s.queue, {42, u64(s.generation)}) {return false}
 }
 s.accepted = false
 s.emitted_id = 0
 s.emitted_generation = 0
 return true
}
replay_press :: proc(s: ^Replay_State, row: q.Row) -> bool {
 target, ok := q.integer(row["target"])
 if !ok || target < 1 || target > 2 {return false}
 if s.live && !s.enabled && target == s.generation {s.saw_disabled = true}
 if s.live && target != s.generation {s.saw_stale = true}
 if s.live && s.enabled && target == s.generation && s.queue.count == 15 {s.saw_last_slot = true}
 if s.live && s.enabled && target == s.generation && s.queue.count == 16 {s.saw_full = true}
 s.accepted = submit_press(&s.queue, s.live, target == s.generation, s.enabled, 42, u64(target), u64(s.generation))
 s.emitted_id = 0
 s.emitted_generation = 0
 if s.accepted {
  snapshot := s.queue
  event: Press
  present := false
  for snapshot.count > 0 {event, present = dequeue_press(&snapshot)}
  if !present {return false}
  s.emitted_id = i64(event.id)
  s.emitted_generation = i64(event.generation)
 }
 return true
}
replay_matches :: proc(s: ^Replay_State, row: q.Row) -> bool {
 generation, g := q.integer(row["generation"])
 queued, qok := q.integer(row["queued"])
 id, i := q.integer(row["emittedId"])
 emitted_generation, eg := q.integer(row["emittedGeneration"])
 live, l := row["live"].(bool)
 enabled, e := row["isEnabled"].(bool)
 accepted, a := row["accepted"].(bool)
 target, t := q.integer(row["target"])
 op, o := row["op"].(string)
 if !(g && qok && i && eg && l && e && a && t && o) {return false}
 if op != "press" && target != 0 {return false}
 return generation == s.generation && queued == i64(s.queue.count) && id == s.emitted_id && emitted_generation == s.emitted_generation && live == s.live && enabled == s.enabled && accepted == s.accepted
}

@(test)
press_raven_replay :: proc(t: ^testing.T) {
 dir := os.get_env_alloc("PRESS_REPLAY_DIR", context.allocator)
 defer delete(dir)
 if dir == "" {return} // Ordinary unit tests do not generate model traces.
 entries, err := os.read_directory_by_path(dir, -1, context.allocator)
 defer os.file_info_slice_delete(entries, context.allocator)
 if err != nil {testing.expect(t, false); return}
 model := q.Model(Replay_State){selector = "op", actions = {"init" = replay_init, "publish" = replay_publish, "invalidate" = replay_invalidate, "fill" = replay_fill, "press" = replay_press}, matches = replay_matches}
 defer delete(model.actions)
 count := 0
 disabled, stale, last_slot, full := false, false, false, false
 for entry in entries {
  if !strings.has_suffix(entry.name, ".itf.json") {continue}
  path := fmt.tprintf("%s/%s", dir, entry.name)
  bytes, read_err := os.read_entire_file(path, context.allocator)
  if read_err != nil {testing.expect(t, false); return}
  trace: q.Trace
  parse_err := q.parse_trace(&trace, bytes, context.allocator)
  delete(bytes)
  if parse_err != nil {testing.expect(t, false); return}
  q.destroy_trace(&trace)
  state: Replay_State
  if !q.replay(model, &state, path) {testing.expect(t, false); return}
  disabled = disabled || state.saw_disabled
  stale = stale || state.saw_stale
  last_slot = last_slot || state.saw_last_slot
  full = full || state.saw_full
  count += 1
 }
 testing.expect(t, count == 256 && disabled && stale && last_slot && full)
 if count == 256 && disabled && stale && last_slot && full {
  fmt.println("press replay succeeded: 256 traces and all coverage cases")
 }
}
