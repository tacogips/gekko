// Package gekko_accessibility_press holds the bounded press decision and queue
// of gekko/accessibility. It needs no AppKit, so a model replay can drive it.
package gekko_accessibility_press

CAPACITY :: 16

// Press records the identity and publication generation accepted by a press.
Press :: struct {
	id: u64,
	generation: u64,
}

// Queue retains accepted events across publications and invalidations.
// Its owner resets it on detach.
Queue :: struct {
	items: [CAPACITY]Press,
	head: int,
	count: int,
}

// allowed is the bounded decision shared by native press delivery and its
// replay. Identity must be checked independently of the logical ID: a retained
// element from an earlier publication must never become current again.
allowed :: proc(attached, current_identity, enabled: bool, element_generation, current_generation: u64, queued: int) -> bool {
	return attached && current_identity && enabled && element_generation == current_generation && queued >= 0 && queued < CAPACITY
}

enqueue :: proc(queue: ^Queue, event: Press) -> bool {
	if queue == nil || queue.count < 0 || queue.count >= len(queue.items) {return false}
	index := (queue.head + queue.count) % len(queue.items)
	queue.items[index] = event
	queue.count += 1
	return true
}

dequeue :: proc(queue: ^Queue) -> (Press, bool) {
	if queue == nil || queue.count <= 0 {return {}, false}
	event := queue.items[queue.head]
	queue.head = (queue.head + 1) % len(queue.items)
	queue.count -= 1
	return event, true
}

// submit materializes an accepted native press in the shared event queue.
submit :: proc(queue: ^Queue, attached, current_identity, enabled: bool, id, element_generation, current_generation: u64) -> bool {
	if queue == nil || !allowed(attached, current_identity, enabled, element_generation, current_generation, queue.count) {return false}
	return enqueue(queue, {id, element_generation})
}
