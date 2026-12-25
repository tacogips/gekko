package accessibility

import "press"

// Press records the identity and publication generation accepted by a press.
Press :: press.Press

// The decision and queue live in the press package, which a model replay can
// drive without AppKit. These private names keep them out of the public API.
@(private) Press_Queue :: press.Queue
@(private)
press_allowed :: proc(attached, current_identity, enabled: bool, element_generation, current_generation: u64, queued: int) -> bool {
	return press.allowed(attached, current_identity, enabled, element_generation, current_generation, queued)
}
@(private) enqueue_press :: proc(queue: ^Press_Queue, event: Press) -> bool {return press.enqueue(queue, event)}
@(private) dequeue_press :: proc(queue: ^Press_Queue) -> (Press, bool) {return press.dequeue(queue)}
@(private)
submit_press :: proc(queue: ^Press_Queue, attached, current_identity, enabled: bool, id, element_generation, current_generation: u64) -> bool {
	return press.submit(queue, attached, current_identity, enabled, id, element_generation, current_generation)
}
