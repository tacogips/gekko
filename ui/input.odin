package ui

// Pointer capture, cancellation, focus and effect delivery.
// See design.md "Input transitions". Capture C and focus F are independent.
// Every procedure returns effects by value; nothing allocates per event.

Effect_Kind :: enum u8 {
	None   = 0,
	Down   = 1,
	Move   = 2,
	Up     = 3,
	Cancel = 4,
	Focus  = 5,
	Blur   = 6,
}

Effect :: struct {
	kind:       Effect_Kind,
	id:         ID,
	point:      Point, // meaningful only when positional
	positional: bool, // Down, Move and Up carry the event point
}

EFFECTS_MAX :: 3

// Ordered, fixed capacity. The worst case is Blur(old), Focus(new), Down(H).
Effects :: struct {
	items: [EFFECTS_MAX]Effect,
	count: int,
}

@(private)
push_effect :: proc(fx: ^Effects, e: Effect) {
	// Three slots bound every transition below (Blur, Focus, Down at most).
	assert(fx.count < EFFECTS_MAX, "effect overflow")
	fx.items[fx.count] = e
	fx.count += 1
}

// ---- state transitions (all on the committed scene) -----------------------

@(private)
focus_change :: proc(w: ^Window, fx: ^Effects, next: ID) {
	if w.focus == next {
		return
	}
	if w.focus != NO_ID {
		push_effect(fx, Effect{kind = .Blur, id = w.focus})
	}
	if next != NO_ID {
		push_effect(fx, Effect{kind = .Focus, id = next})
	}
	w.focus = next
}

@(private)
op_down :: proc(w: ^Window, p: Point) -> (fx: Effects) {
	if w.capture != NO_ID || !point_finite(p) {
		return // duplicate press or nonfinite: ignored entirely
	}
	h := window_pick(w, p)
	next := h.id if (h.kind == .Target && h.focusable) else NO_ID
	focus_change(w, &fx, next)
	if h.kind == .Target {
		push_effect(&fx, Effect{kind = .Down, id = h.id, point = p, positional = true})
		w.capture = h.id
	}
	return
}

@(private)
op_move :: proc(w: ^Window, p: Point) -> (fx: Effects) {
	if !point_finite(p) {
		return
	}
	target := w.capture
	if target == NO_ID {
		target = window_pick(w, p).id
	}
	if target != NO_ID {
		push_effect(&fx, Effect{kind = .Move, id = target, point = p, positional = true})
	}
	return
}

@(private)
op_up :: proc(w: ^Window, p: Point) -> (fx: Effects) {
	if w.capture == NO_ID {
		return // orphan Up
	}
	owner := w.capture
	w.capture = NO_ID
	if point_finite(p) {
		push_effect(&fx, Effect{kind = .Up, id = owner, point = p, positional = true})
	} else {
		// A nonfinite release must not leave the capture stuck.
		push_effect(&fx, Effect{kind = .Cancel, id = owner})
	}
	return
}

@(private)
op_cancel :: proc(w: ^Window) -> (fx: Effects) {
	if w.capture != NO_ID {
		push_effect(&fx, Effect{kind = .Cancel, id = w.capture})
		w.capture = NO_ID
	}
	return
}

@(private)
op_request_focus :: proc(w: ^Window, id: ID) -> (fx: Effects) {
	if id != NO_ID {
		c, found := find_target(window_commands(w), id)
		if !found || !c.focusable {
			return
		}
	}
	focus_change(w, &fx, id)
	return
}

@(private)
op_deactivate :: proc(w: ^Window) -> (fx: Effects) {
	fx = op_cancel(w)
	focus_change(w, &fx, NO_ID)
	w.active = false
	return
}

// Publishes the staged frame. Failure leaves committed commands and input
// unchanged and discards staging.
@(private)
op_commit :: proc(w: ^Window) -> (fx: Effects, err: Frame_Error) {
	if !w.initialized {
		return {}, .Not_Initialized
	}
	if !w.building {
		return {}, .Not_Building
	}
	err = w.build_error
	if err == .None && len(staging(w).clips) != 1 {
		err = .Unbalanced_Clips
	}
	if err != .None {
		abort_frame(w)
		return {}, err
	}
	w.committed = 1 - w.committed
	w.building = false
	w.sealed = false
	w.build_error = .None
	// Reconcile IDs once. Removal effects name the old IDs.
	commands := window_commands(w)
	if w.capture != NO_ID {
		if _, found := find_target(commands, w.capture); !found {
			push_effect(&fx, Effect{kind = .Cancel, id = w.capture})
			w.capture = NO_ID
		}
	}
	if w.focus != NO_ID {
		if c, found := find_target(commands, w.focus); !found || !c.focusable {
			push_effect(&fx, Effect{kind = .Blur, id = w.focus})
			w.focus = NO_ID
		}
	}
	return fx, .None
}

@(private)
perform :: proc(w: ^Window, op: Pending) -> Effects {
	if !w.initialized || w.close_after {
		return {}
	}
	switch op.kind {
	case .Deactivate:
		return op_deactivate(w)
	case .Activate:
		w.active = true
		return {}
	case .Close:
		fx := op_deactivate(w)
		w.close_after = true
		w.pending_count = 0
		return fx
	case .Commit:
		fx, err := op_commit(w)
		w.deferred_error = err
		return fx
	case .Down, .Move, .Up, .Cancel, .Request_Focus:
		if !w.active {
			return {} // the adapter suppresses input until reactivated
		}
		switch op.kind {
		case .Down: return op_down(w, op.point)
		case .Move: return op_move(w, op.point)
		case .Up: return op_up(w, op.point)
		case .Cancel: return op_cancel(w)
		case .Request_Focus: return op_request_focus(w, op.id)
		case .Deactivate, .Activate, .Commit, .Close: // handled above
		}
	}
	return {}
}

// Runs now, or waits in the fixed queue when called from an effect sink.
@(private)
submit :: proc(w: ^Window, op: Pending) -> Effects {
	if w.delivering {
		enqueue(w, op)
		return {}
	}
	return perform(w, op)
}

// Queues a reentrant change. Returns false when it was not accepted: the
// window is closing (later changes are moot) or the fixed queue is full
// (counted in pending_dropped).
@(private)
enqueue :: proc(w: ^Window, op: Pending) -> bool {
	if w.close_requested {
		return false
	}
	if w.pending_count >= PENDING_CAP {
		w.pending_dropped += 1
		return false
	}
	w.pending[w.pending_count] = op
	w.pending_count += 1
	return true
}

// ---- public input API -----------------------------------------------------

input_down :: proc(w: ^Window, p: Point) -> Effects {return submit(w, Pending{kind = .Down, point = p})}
input_move :: proc(w: ^Window, p: Point) -> Effects {return submit(w, Pending{kind = .Move, point = p})}
input_up :: proc(w: ^Window, p: Point) -> Effects {return submit(w, Pending{kind = .Up, point = p})}
input_cancel :: proc(w: ^Window) -> Effects {return submit(w, Pending{kind = .Cancel})}
request_focus :: proc(w: ^Window, id: ID) -> Effects {return submit(w, Pending{kind = .Request_Focus, id = id})}

// Cancel first, then blur; clears both and suppresses input until activate.
deactivate :: proc(w: ^Window) -> Effects {return submit(w, Pending{kind = .Deactivate})}

// Lifts that suppression. From an effect sink it waits in the same queue, so it cannot
// overtake a deactivation requested before it.
activate :: proc(w: ^Window) {
	if w.initialized {
		_ = submit(w, Pending{kind = .Activate})
	}
}

// Publishes the staged frame on the main thread. During effect delivery the
// publication is deferred and (.Deferred) is returned; the eventual result is
// kept in Window.deferred_error. The accepted build is sealed until then: further
// builder calls and a second commit return .Not_Building, and abort_frame cancels it.
commit_frame :: proc(w: ^Window) -> (Effects, Frame_Error) {
	if w.initialized && closing(w) {
		if w.building {
			abort_frame(w) // nothing will publish once close is under way
		}
		return {}, .Not_Initialized
	}
	if w.initialized && w.delivering {
		if !w.building || w.sealed {
			return {}, .Not_Building
		}
		if !enqueue(w, Pending{kind = .Commit}) {
			// Report the failure and discard staging; committed state is untouched.
			abort_frame(w)
			w.deferred_error = .Queue_Full
			return {}, .Queue_Full
		}
		w.sealed = true
		return {}, .Deferred
	}
	return op_commit(w)
}

// ---- delivery and close ---------------------------------------------------

Sink :: #type proc(user: rawptr, w: ^Window, e: Effect)

// Delivers effects synchronously, in order, after the mutation that produced
// them. The client routing table must stay intact until this returns, because
// removal effects name IDs that are no longer live. Changes requested from the
// sink are queued and run (and delivered) afterwards, in order.
deliver :: proc(w: ^Window, fx: Effects, sink: Sink, user: rawptr) {
	if !w.initialized || w.delivering {
		return
	}
	w.delivering = true
	current := fx
	for {
		if sink != nil {
			for i in 0 ..< current.count {
				sink(user, w, current.items[i])
			}
		}
		op: Pending
		if w.pending_count > 0 {
			op = w.pending[0]
			for i in 1 ..< w.pending_count {
				w.pending[i - 1] = w.pending[i]
			}
			w.pending_count -= 1
		} else if w.close_requested && !w.close_after {
			op = Pending{kind = .Close} // runs after every earlier queued change
		} else {
			break
		}
		w.delivering = false
		current = perform(w, op)
		w.delivering = true
	}
	w.delivering = false
	if w.close_after {
		release_buffers(w)
	}
}

// Window close: deactivate, deliver effects, then release client-visible state
// and delete both buffers' arrays with the owning allocator. The owner is
// zeroed afterwards, so later calls fail closed.
window_close :: proc(w: ^Window, sink: Sink = nil, user: rawptr = nil) {
	if !w.initialized || w.close_after {
		return
	}
	if w.delivering {
		w.close_requested = true // a flag, not a queue slot: saturation cannot drop it
		return
	}
	fx := perform(w, Pending{kind = .Close})
	deliver(w, fx, sink, user)
}
