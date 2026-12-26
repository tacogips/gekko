#+test
package accessibility

import "core:testing"

@(test)
press_two_generations :: proc(t: ^testing.T) {
 for current in 1..=2 {
  for target in 1..=2 {
   for li in 0..=1 {
    live := li == 1
    for en in 0..=1 {
     enabled := en == 1
     for id in 0..=1 {
      identity := id == 1
      expected := live && enabled && identity && current == target
      actual := press_allowed(live, identity, enabled, u64(target), u64(current), 0)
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
