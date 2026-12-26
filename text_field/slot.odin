#+build darwin
package gekko_text_field

// Ownership of one native view. A view has at most one active field. A swap or blur
// asked for during a native message waits for the outermost message to return. The
// ownership rules are modelled in slot.qnt.

import ObjC "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import ime "../ime"

@(private)
Pending_Kind :: enum u8 {
	None,
	Show,
	Blur,
}

// Private fields; keep at a stable address.
Slot :: struct {
	view:    rawptr,
	active:  ^Field,
	pending: Pending_Kind,
	target:  ^Field,
	how:     Resolve,
	busy:    bool, // a swap is running
}

// Fits window.Config.installer.
install_class :: proc(cls: NS.Class) -> bool {
	return ime.install_routed(cls) == .None
}

slot_init :: proc(s: ^Slot, view: rawptr) -> Error {
	if s == nil || view == nil {
		return .Wrong_View
	}
	if s.view != nil {
		return .Busy
	}
	cls := ObjC.object_getClass((ObjC.id)(view))
	if cls == nil || ObjC.class_getInstanceVariable(cls, ime.IVAR_NAME) == nil {
		return .Wrong_View
	}
	s^ = {view = view}
	return .None
}

slot_active :: proc(s: ^Slot) -> ^Field {
	return s.active
}

slot_destroy :: proc(s: ^Slot) -> Error {
	if s == nil || s.view == nil {
		return .None
	}
	if s.active != nil || s.pending != .None || s.busy {
		return .Busy
	}
	s^ = {}
	return .None
}

@(private)
slot_clear_pending :: proc(s: ^Slot) {
	if s.target != nil && s.target != s.active {
		s.target.slot = nil
	}
	s.pending = .None
	s.target = nil
	s.how = .Unset
}

// AppKit operations run on the main thread. Stack reservations also permit
// nested swaps on distinct views without allocating during a native callback.
@(private)
View_Reservation :: struct {view: rawptr, previous: ^View_Reservation}
@(private)
view_reservations: ^View_Reservation

@(private)
view_reserved :: proc(view: rawptr) -> bool {
	for p := view_reservations; p != nil; p = p.previous {
		if p.view == view {return true}
	}
	return false
}

// The view must be free or bound to this slot's field.
@(private)
view_available :: proc(s: ^Slot) -> bool {
	if view_reserved(s.view) {return false}
	bound := ime.bound_session(s.view)
	return bound == nil || (s.active != nil && bound == &s.active.session)
}

// Resolve, detach, discard, attach, then report. `how` is never Unset when there is
// an outgoing field.
@(private)
slot_swap :: proc(s: ^Slot, f: ^Field, how: Resolve) -> Error {
	reservation := View_Reservation{view = s.view, previous = view_reservations}
	view_reservations = &reservation
	held := true
	defer if held {view_reservations = reservation.previous}
	s.busy = true
	busy := true
	defer if busy {s.busy = false}
	reserved := f != nil
	defer if reserved && f.slot == s {f.slot = nil}
	old := s.active
	change: Change
	changed, was_composing := false, false
	if old != nil {
		was_composing = composing(old)
		old.in_use += 1
		defer old.in_use -= 1
		c, ch, err := resolve_quiet(old, how)
		if err != .None {
			refuse(old, refusal_of(old, err))
			return error_of(err)
		}
		change, changed = c, ch
		history_seal(&old.history)
		if ime.detach(s.view) != .None {
			return .Busy
		}
		if was_composing {
			// The view is unbound, so a late message from the input method does nothing.
			ime.discard_marked_text(s.view)
		}
	}
	if f != nil {
		if e := ime.attach(s.view, &f.session); e != .None {
			if old != nil {
				if ime.attach(s.view, &old.session) != .None || ime.bound_session(s.view) != &old.session {
					s.active = nil
					old.slot = nil
				}
			}
			failure := Error.Wrong_View if e == .Not_Installed || e == .Bad_View else Error.View_In_Use
			if f.slot == s {f.slot = nil}
			reserved = false
			s.busy, busy = false, false
			view_reservations, held = reservation.previous, false
			if changed && old != nil && old.hooks.changed != nil {
				old.hooks.changed(old.hooks.user, change)
			}
			return failure
		}
		f.slot = s
	}
	s.active = f
	reserved = false // ownership transferred before any outgoing notification
	if old != nil {
		old.slot = nil
	}
	ime.invalidate_coordinates(s.view)
	s.busy, busy = false, false // the outgoing hook may swap again
	view_reservations, held = reservation.previous, false
	if changed && old.hooks.changed != nil {
		old.hooks.changed(old.hooks.user, change) // may destroy the outgoing field
	}
	return .None
}

// Seal before notification: a changed hook can replace or destroy the slot.
@(private)
blur_field :: proc(f: ^Field, how: Resolve) -> ime.Error {
	if !composing(f) {
		history_seal(&f.history)
		return .None
	}
	return resolve_now(f, how)
}

// Applies a pending request once the active session is no longer pinned.
@(private)
slot_apply :: proc(s: ^Slot) {
	if s.pending == .None || s.active == nil || s.active.session.pins > 0 || s.active.session.busy > 0 {
		return
	}
	kind, target, how := s.pending, s.target, s.how
	s.pending, s.target, s.how = .None, nil, .Unset
	switch kind {
	case .Show:
		if !view_available(s) {
			if target != nil && target.slot == s {target.slot = nil}
		} else {
			slot_swap(s, target, how)
		}
	case .Blur:
		blur_field(s.active, how)
	case .None:
	}
}

// Shows `f` on the view; nil frees the view. done is false while the request waits
// for the current native message to return.
slot_show :: proc(s: ^Slot, f: ^Field, how: Resolve = .Unset) -> (done: bool, err: Error) {
	if s == nil || s.view == nil {
		return false, .Not_Ready
	}
	if s.busy || (s.active != nil && s.active.validating) {
		return false, .Busy
	}
	if f != nil {
		if !f.inited {
			return false, .Not_Ready
		}
		if (f.slot != nil && f.slot != s) || (f != s.active && (f.session.busy > 0 || f.session.bound || f.validating)) {
			return false, .Busy
		}
	}
	if !view_available(s) {
		return false, .View_In_Use
	}
	if f == s.active {
		slot_clear_pending(s)
		return true, .None
	}
	old := s.active
	resolution := how
	if old != nil {
		if resolution == .Unset {
			resolution = old.config.resolve
		}
		if old.session.pins > 0 {
			if s.target != f {
				slot_clear_pending(s)
			}
			s.pending, s.target, s.how = .Show, f, resolution
			if f != nil {
				f.slot = s
			}
			return false, .None
		}
		if old.session.busy > 0 || old.validating {
			return false, .Busy
		}
	}
	slot_clear_pending(s)
	if f != nil {f.slot = s}
	if e := slot_swap(s, f, resolution); e != .None {
		return false, e
	}
	return true, .None
}

// Ends the composition and seals undo; the field stays attached.
slot_blur :: proc(s: ^Slot, how: Resolve = .Unset) -> (done: bool, err: Error) {
	if s == nil || s.view == nil {
		return false, .Not_Ready
	}
	if s.busy {
		return false, .Busy
	}
	f := s.active
	if f != nil && f.validating {
		return false, .Busy
	}
	if f == nil {
		return true, .None
	}
	resolution := f.config.resolve if how == .Unset else how
	if f.session.pins > 0 {
		if s.pending != .Show {
			s.pending, s.how = .Blur, resolution
		}
		return false, .None
	}
	if f.session.busy > 0 || f.validating {
		return false, .Busy
	}
	f.in_use += 1
	defer f.in_use -= 1
	if e := blur_field(f, resolution); e != .None {
		return false, error_of(e)
	}
	return true, .None
}
