#+test
package accessibility

import "core:testing"

@(test)
press_decisions :: proc(t: ^testing.T) {
	testing.expect(t, press_allowed(true, true, true, 2, 2, 0))
	testing.expect(t, !press_allowed(true, false, true, 1, 2, 0))
	testing.expect(t, !press_allowed(true, true, true, 1, 2, 0))
	testing.expect(t, !press_allowed(true, true, false, 2, 2, 0))
	testing.expect(t, !press_allowed(false, true, true, 2, 2, 0))
	testing.expect(t, !press_allowed(true, true, true, 2, 2, 16))
	testing.expect(t, press_allowed(true, true, true, 2, 2, 15))
	testing.expect(t, !press_allowed(true, true, true, 2, 2, -1))
	// An impostor of the current generation: only identity tells it apart, and the queue
	// is left as it was.
	testing.expect(t, !press_allowed(true, false, true, 2, 2, 0))
	queue: Press_Queue
	testing.expect(t, submit_press(&queue, true, true, true, 41, 2, 2))
	testing.expect(t, !submit_press(&queue, true, false, true, 42, 2, 2))
	testing.expect_value(t, queue.count, 1)
	event, present := dequeue_press(&queue)
	testing.expect(t, present && event.id == 41 && event.generation == 2)
}

@(test)
press_queue_fifo_and_capacity :: proc(t: ^testing.T) {
	queue: Press_Queue
	for i in 0..<16 {
		testing.expect(t, enqueue_press(&queue, {u64(i), 7}))
	}
	testing.expect(t, !enqueue_press(&queue, {99, 8}))
	first, ok := dequeue_press(&queue)
	testing.expect(t, ok && first.id == 0 && first.generation == 7)
	testing.expect(t, enqueue_press(&queue, {99, 8}))
	for i in 1..<16 {
		event, present := dequeue_press(&queue)
		testing.expect(t, present && event.id == u64(i) && event.generation == 7)
	}
	last, present := dequeue_press(&queue)
	testing.expect(t, present && last.id == 99 && last.generation == 8)
	_, empty := dequeue_press(&queue)
	testing.expect(t, !empty)
}
