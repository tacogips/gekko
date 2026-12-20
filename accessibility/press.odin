package accessibility

// press_allowed is the bounded decision shared by native press delivery and
// its replay. Identity must be checked independently of the logical ID: a
// retained element from an earlier publication must never become current again.
@(private)
press_allowed :: proc(attached, current_identity, enabled: bool, element_generation, current_generation: u64, queued: int) -> bool {
	return attached && current_identity && enabled && element_generation == current_generation && queued >= 0 && queued < 16
}

// Press records the identity and publication generation accepted by a press.
Press :: struct {
	id: u64,
	generation: u64,
}

// Press_Queue retains accepted events across publications and invalidations.
// Its owner resets it on detach.
@(private)
Press_Queue :: struct {
	items: [16]Press,
	head: int,
	count: int,
}

@(private)
enqueue_press :: proc(queue: ^Press_Queue, event: Press) -> bool {
	if queue == nil || queue.count < 0 || queue.count >= len(queue.items) {return false}
	index := (queue.head + queue.count) % len(queue.items)
	queue.items[index] = event
	queue.count += 1
	return true
}

@(private)
dequeue_press :: proc(queue: ^Press_Queue) -> (Press, bool) {
	if queue == nil || queue.count <= 0 {return {}, false}
	event := queue.items[queue.head]
	queue.head = (queue.head + 1) % len(queue.items)
	queue.count -= 1
	return event, true
}

// Materialize an accepted native press in the shared event queue.
@(private)
submit_press :: proc(queue: ^Press_Queue, attached, current_identity, enabled: bool, id, element_generation, current_generation: u64) -> bool {
 if queue == nil || !press_allowed(attached, current_identity, enabled, element_generation, current_generation, queue.count) {return false}
 return enqueue_press(queue, {id, element_generation})
}
