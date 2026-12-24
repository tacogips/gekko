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

// The view must be free or bound to this slot's field.
@(private)
view_available :: proc(s: ^Slot) -> bool {
	bound := ime.bound_session(s.view)
	return bound == nil || (s.active != nil && bound == &s.active.session)
}

// Resolve, detach, discard, attach, then report. `how` is never Unset when there is
// an outgoing field.
@(private)
slot_swap :: proc(s: ^Slot, f: ^Field, how: Resolve) -> Error {
	s.busy = true
	defer s.busy = false
	old := s.active
	change: Change
	changed, was_composing := false, false
	if old != nil {
		was_composing = composing(old)
		old.in_use += 1
		defer old.in_use -= 1
		c, ch, err := resolve_quiet(old, how)
		if err != .None {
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
				ime.attach(s.view, &old.session)
			}
			return .Wrong_View if e == .Not_Installed || e == .Bad_View else .View_In_Use
		}
		f.slot = s
	}
	s.active = f
	if old != nil {
		old.slot = nil
	}
	ime.invalidate_coordinates(s.view)
	s.busy = false // the outgoing hook may swap again
	if changed && old.hooks.changed != nil {
		old.hooks.changed(old.hooks.user, change) // may destroy the outgoing field
	}
	return .None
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
		if target != nil {
			target.slot = nil
		}
		if view_available(s) && slot_swap(s, target, how) != .None && target != nil {
			target.slot = nil
		}
	case .Blur:
		history_seal(&s.active.history)
		resolve_now(s.active, how)
	case .None:
	}
}

// Shows `f` on the view; nil frees the view. done is false while the request waits
// for the current native message to return.
slot_show :: proc(s: ^Slot, f: ^Field, how: Resolve = .Unset) -> (done: bool, err: Error) {
	if s == nil || s.view == nil {
		return false, .Not_Ready
	}
	if s.busy {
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
	history_seal(&f.history)
	if e := resolve_now(f, resolution); e != .None {
		return false, error_of(e)
	}
	return true, .None
}
