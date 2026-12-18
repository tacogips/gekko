package gekko_window_fixture_policy

// Value-only decision package for the native backing-scale fixture.
//
// This package is the single production implementation shared by the
// Darwin adapter in window/fixture, the Quint replay in
// window/fixture/replay and the Lean differential vectors in
// window/fixture/vectors. It imports no AppKit, Metal or window code.
//
// Two contracts live here:
//   - The Lean predicates (axis/fresh/ready/restored) over exact integer
//     observations, mirroring proofs/Fixture.lean.
//   - The Quint transition of scale.qnt, generalized from the model's
//     fixed original scale 1 and 3x2 points to per-transaction
//     orig_scale/width/height stored in State. With the zero state
//     (orig 1, 3x2) the transition is step-for-step the Quint model.

import "core:math"

// ---- Lean scalar contract ---------------------------------------------------

Sample :: struct {
	target:    u64,
	backing:   u64,
	width:     u64,
	height:    u64,
	px:        u64,
	py:        u64,
	base_rev:  u64,
	rev:       u64,
	changed:   bool,
	floor_seq: u64,
	seq:       u64,
	presented: bool,
	coherent:  bool,
}

Saved :: struct {
	backing: u64,
	width:   u64,
	height:  u64,
}

// Exact per-axis equality with the Lean bound. The product is checked so a
// huge scale cannot wrap into a false equality; in Nat a product above
// max(u64) can never equal a u64 pixel count.
axis :: proc(n, pixels, scale: u64) -> bool {
	if n == 0 || n > 8192 {
		return false
	}
	if scale != 0 && n > max(u64) / scale {
		return false
	}
	return pixels == n * scale
}

fresh :: proc(s: Sample) -> bool {
	return(
		s.base_rev > 0 &&
		s.base_rev <= s.rev &&
		(!s.changed || s.base_rev < s.rev) &&
		s.floor_seq < s.seq
	)
}

ready :: proc(s: Sample) -> bool {
	return(
		(s.target == 1 || s.target == 2) &&
		s.backing == s.target &&
		axis(s.width, s.px, s.target) &&
		axis(s.height, s.py, s.target) &&
		fresh(s) &&
		s.presented &&
		s.coherent
	)
}

restored :: proc(b: Saved, s: Sample, frame_eq: bool) -> bool {
	return ready(s) && frame_eq && s.target == b.backing && s.width == b.width && s.height == b.height
}

// ---- f64 decoding -------------------------------------------------------------

finite_f64 :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

signed_zero :: proc(v: f64) -> bool {
	return v == 0 && (transmute(u64)v & (u64(1) << 63)) != 0
}

// Integral point axis in 1..8192. Rejects NaN, infinities, signed zero,
// negatives, fractions and out-of-range values before any conversion.
decode_points :: proc(v: f64) -> (u64, bool) {
	if !finite_f64(v) || signed_zero(v) || v < 1 || v > 8192 || v != math.trunc(v) {
		return 0, false
	}
	return u64(v), true
}

decode_pixels_f64 :: proc(v: f64) -> (u64, bool) {
	if !finite_f64(v) || signed_zero(v) || v < 1 || v > 16384 || v != math.trunc(v) {
		return 0, false
	}
	return u64(v), true
}

decode_pixels_u64 :: proc(v: u64) -> (u64, bool) {
	if v == 0 || v > 16384 {
		return 0, false
	}
	return v, true
}

decode_scale :: proc(v: f64) -> (u64, bool) {
	if v == 1 {
		return 1, true
	}
	if v == 2 {
		return 2, true
	}
	return 0, false
}

// Desktop-coordinate origin component: finite, not -0.0, bounded. Negative
// origins are valid for displays left of or below the primary display.
decode_coord :: proc(v: f64) -> bool {
	return finite_f64(v) && !signed_zero(v) && v >= -1_000_000 && v <= 1_000_000
}

// Positive finite extent (screen frame sizes may be non-integral).
decode_extent :: proc(v: f64, bound: f64) -> bool {
	return finite_f64(v) && !signed_zero(v) && v > 0 && v <= bound
}

// ---- rectangles (pure f64 geometry over decoded values) -----------------------

Rect :: struct {
	x, y, w, h: f64,
}

rect_finite :: proc(r: Rect) -> bool {
	return(
		finite_f64(r.x) && finite_f64(r.y) && finite_f64(r.w) && finite_f64(r.h) &&
		!signed_zero(r.x) && !signed_zero(r.y) && !signed_zero(r.w) && !signed_zero(r.h) &&
		abs(r.x) <= 1_000_000 && abs(r.y) <= 1_000_000 &&
		r.w > 0 && r.h > 0 && r.w <= 1_000_000 && r.h <= 1_000_000
	)
}

rect_equal :: proc(a, b: Rect) -> bool {
	return a.x == b.x && a.y == b.y && a.w == b.w && a.h == b.h
}

// Positive-area intersection. Touching edges do not intersect.
rects_intersect :: proc(a, b: Rect) -> bool {
	return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
}

rect_contains :: proc(outer, inner: Rect) -> bool {
	return(
		inner.x >= outer.x &&
		inner.y >= outer.y &&
		inner.x + inner.w <= outer.x + outer.w &&
		inner.y + inner.h <= outer.y + outer.h
	)
}

// Frame of the given size centered in visible, at an integral origin.
// The caller must require rect_contains(visible, result).
centered_frame :: proc(visible: Rect, w, h: f64) -> Rect {
	return Rect {
		x = math.floor(visible.x + (visible.w - w) / 2),
		y = math.floor(visible.y + (visible.h - h) / 2),
		w = w,
		h = h,
	}
}

Screen_Info :: struct {
	id:           i64,
	backing:      i64,
	backing_ok:   bool,
	visible:      Rect,
	frame:        Rect,
}

// First screen (in enumeration order) whose decoded backing equals want,
// whose visibleFrame contains the integral centered frame, and with which
// the target frame intersects no other screen. Shared edges with a
// neighbouring screen are not intersections; overlap with any other
// screen's frame (including a mirrored twin) rejects the candidate.
choose_screen :: proc(screens: []Screen_Info, want: i64, win_w, win_h: f64) -> (int, Rect, bool) {
	for s, i in screens {
		if !s.backing_ok || s.backing != want {
			continue
		}
		if !rect_finite(s.visible) || !rect_finite(s.frame) {
			continue
		}
		target := centered_frame(s.visible, win_w, win_h)
		if !rect_finite(target) || !rect_contains(s.visible, target) {
			continue
		}
		conflict := false
		for o, j in screens {
			if j == i {
				continue
			}
			if rect_finite(o.frame) && rects_intersect(target, o.frame) {
				conflict = true
				break
			}
		}
		if conflict {
			continue
		}
		return i, target, true
	}
	return -1, {}, false
}

// Index of the unique screen whose frame fully contains frame, or -1 when
// the frame spans screens, sits on none, or is contained by several
// (mirrored) screens.
containing_screen :: proc(screens: []Screen_Info, frame: Rect) -> int {
	found := -1
	for s, i in screens {
		if !rect_finite(s.frame) {
			continue
		}
		if rect_contains(s.frame, frame) {
			if found != -1 {
				return -1
			}
			found = i
		}
	}
	return found
}

// ---- Quint transition -----------------------------------------------------------

Phase :: enum i64 {
	Idle,
	Seeking,
	Held,
	Restoring,
	Verified,
	Failed,
}

Status :: enum i64 {
	Idle,
	Invalid,
	Pending,
	Restoring,
	Retry,
	Ready,
	Restored,
	Phase,
	Closed,
	Restore_Failed,
}

Cause :: enum i64 {
	None,
	Unavailable,
	Setup,
	Cancel,
	Complete,
	Timeout,
	Fault,
	Close,
	Restore_Failed,
}

// Effect codes are the ordered adapter obligations of scale.qnt:
// 0 none, 1 redraw, 2 move then redraw, 3 restore then redraw,
// 4 release, 5 best-effort undo and release.
Effect :: enum i64 {
	None,
	Redraw,
	Move_Redraw,
	Restore_Redraw,
	Release,
	Undo_Release,
}

Op :: enum i64 {
	Init,
	Begin,
	Sample,
	Cancel,
	Close,
	Finish,
	Fault,
	Timeout,
	New,
}

Tuple :: struct {
	backing: u64,
	width:   u64,
	height:  u64,
	px:      u64,
	py:      u64,
}

State :: struct {
	phase:       Phase,
	target:      i64,
	orig_scale:  i64,
	width:       i64,
	height:      i64,
	base_rev:    u64,
	last_rev:    u64,
	last_scale:  i64,
	last_tuple:  Tuple,
	tuple_valid: bool,
	floor_seq:   u32,
	changed:     bool,
	left:        i64,
	moved:       bool,
	cause:       Cause,
}

// The Quint zero state: original 1x, 3 by 2 points, revision/sequence 1.
zero_state :: proc() -> State {
	return State {
		phase = .Idle,
		target = 1,
		orig_scale = 1,
		width = 3,
		height = 2,
		base_rev = 1,
		last_rev = 1,
		last_scale = 1,
		last_tuple = Tuple{backing = 1, width = 3, height = 2, px = 3, py = 2},
		tuple_valid = true,
		floor_seq = 1,
		changed = false,
		left = 0,
		moved = false,
		cause = .None,
	}
}

Act :: struct {
	op:        Op,
	want:      i64,
	available: bool, // a display of the requested scale can serve the move
	applied:   bool, // setup result after any attempted move
	backing:   i64,
	px:        i64,
	py:        i64,
	rev:       u64,
	seq:       u32,
	shown:     bool, // settled GPU + presented witness for this sample
	coherent:  bool, // native tuple/placement/identity consistency
	original:  bool, // exact saved native state (restore leg only)
}

Result :: struct {
	state:  State,
	status: Status,
	effect: Effect,
}

result :: proc(x: State, st: Status, fx: Effect) -> Result {
	return Result{state = x, status = st, effect = fx}
}

rollback :: proc(x: State, why: Cause) -> Result {
	next := x
	next.phase = .Restoring
	next.cause = why
	next.target = x.orig_scale
	next.left = 3
	next.base_rev = x.last_rev
	next.changed = x.last_scale != x.orig_scale
	return result(next, .Restoring, .Restore_Redraw if x.moved else .Redraw)
}

abort_run :: proc(x: State, st: Status) -> Result {
	next := x
	next.phase = .Failed
	next.left = 0
	return result(next, st, .Undo_Release if x.moved else .Release)
}

observe :: proc(x: State, a: Act) -> Result {
	// Delegate to the Lean predicates (single source of truth): build
	// the scalar Sample from the pre-sample high-water marks, folding
	// the lastRev/lastScale equality check and the non-negative bounds
	// into coherence, then let ready/restored decide. Mutating axis,
	// fresh or restored therefore changes production behavior.
	bounds_ok := a.backing >= 0 && a.px >= 0 && a.py >= 0 && x.width >= 0 && x.height >= 0 && x.target >= 0
	coherent :=
		a.coherent &&
		bounds_ok &&
		a.rev >= x.last_rev &&
		(a.rev > x.last_rev || a.backing == x.last_scale)
	sample := Sample {
		target = u64(x.target) if x.target >= 0 else 0,
		backing = u64(a.backing) if a.backing >= 0 else 0,
		width = u64(x.width) if x.width >= 0 else 0,
		height = u64(x.height) if x.height >= 0 else 0,
		px = u64(a.px) if a.px >= 0 else 0,
		py = u64(a.py) if a.py >= 0 else 0,
		base_rev = x.base_rev,
		rev = a.rev,
		changed = x.changed,
		floor_seq = u64(x.floor_seq),
		seq = u64(a.seq),
		presented = a.shown,
		coherent = coherent,
	}
	valid := restored(Saved{backing = u64(x.orig_scale), width = u64(x.width), height = u64(x.height)}, sample, a.original) if x.phase == .Restoring else ready(sample)
	seen := x
	if a.seq > seen.floor_seq {
		seen.floor_seq = a.seq
	}
	if a.rev > x.last_rev {
		seen.last_scale = a.backing
		seen.last_rev = a.rev
		seen.last_tuple = Tuple {
			backing = u64(a.backing) if a.backing >= 0 else 0,
			width = u64(x.width),
			height = u64(x.height),
			px = u64(a.px) if a.px >= 0 else 0,
			py = u64(a.py) if a.py >= 0 else 0,
		}
		seen.tuple_valid = a.backing >= 0 && a.px >= 0 && a.py >= 0
	}
	if valid {
		if x.phase == .Restoring {
			next := seen
			next.phase = .Verified
			next.left = 0
			return result(next, .Restored, .Release)
		}
		next := seen
		next.phase = .Held
		next.left = 0
		return result(next, .Ready, .None)
	}
	if x.left > 1 {
		next := seen
		next.left = x.left - 1
		return result(next, .Retry, .Redraw)
	}
	if x.phase == .Restoring {
		return abort_run(seen, .Restore_Failed)
	}
	return rollback(seen, .Timeout)
}

transition :: proc(x: State, a: Act) -> Result {
	if i64(x.phase) >= i64(Phase.Verified) && a.op == .New {
		return result(zero_state(), .Idle, .None)
	}
	if x.phase == .Idle && a.op == .Begin {
		seek := x
		seek.phase = .Seeking
		seek.target = a.want
		seek.changed = a.want != x.orig_scale
		seek.moved = a.want != x.orig_scale
		seek.left = 3
		if a.want != 1 && a.want != 2 {
			return result(x, .Invalid, .None)
		}
		if seek.moved && !a.available {
			return rollback(x, .Unavailable)
		}
		if !a.applied {
			return rollback(seek, .Setup)
		}
		return result(seek, .Pending, .Move_Redraw if seek.moved else .Redraw)
	}
	if x.phase == .Idle || i64(x.phase) >= i64(Phase.Verified) {
		return result(x, .Phase, .None)
	}
	if a.op == .Close {
		return abort_run(x, .Closed)
	}
	if a.op == .Fault || a.op == .Timeout {
		if x.phase == .Restoring {
			return abort_run(x, .Restore_Failed)
		}
		return rollback(x, .Fault if a.op == .Fault else .Timeout)
	}
	if a.op == .Cancel && x.phase != .Restoring {
		return rollback(x, .Cancel)
	}
	if a.op == .Finish && x.phase == .Held {
		return rollback(x, .Complete)
	}
	if a.op == .Sample && (x.phase == .Seeking || x.phase == .Restoring) {
		return observe(x, a)
	}
	return result(x, .Phase, .None)
}

// Raise the high-water marks from a published tuple and a submitted
// count without weakening them. False on regression below last_rev or on
// a different tuple at equal revision; the state is then unchanged in
// the rejected component (floor_seq still rises only on success paths
// chosen by the caller after checking the return).
refresh_fence :: proc(s: ^State, rev: u64, tuple: Tuple, seq: u32) -> bool {
	if s == nil {
		return false
	}
	if rev < s.last_rev {
		return false
	}
	if rev == s.last_rev && s.tuple_valid && tuple != s.last_tuple {
		return false
	}
	if rev > s.last_rev {
		s.last_rev = rev
		s.last_tuple = tuple
		s.tuple_valid = true
		s.last_scale = i64(tuple.backing)
	}
	if seq > s.floor_seq {
		s.floor_seq = seq
	}
	return true
}

// Names matching the Quint string values, for replay diagnostics.
phase_name :: proc(p: Phase) -> string {
	switch p {
	case .Idle: return "idle"
	case .Seeking: return "seeking"
	case .Held: return "held"
	case .Restoring: return "restoring"
	case .Verified: return "verified"
	case .Failed: return "failed"
	}
	return "?"
}


status_name :: proc(s: Status) -> string {
	switch s {
	case .Idle: return "idle"
	case .Invalid: return "invalid"
	case .Pending: return "pending"
	case .Restoring: return "restoring"
	case .Retry: return "retry"
	case .Ready: return "ready"
	case .Restored: return "restored"
	case .Phase: return "phase"
	case .Closed: return "closed"
	case .Restore_Failed: return "restore_failed"
	}
	return "?"
}

cause_name :: proc(c: Cause) -> string {
	switch c {
	case .None: return "none"
	case .Unavailable: return "unavailable"
	case .Setup: return "setup"
	case .Cancel: return "cancel"
	case .Complete: return "complete"
	case .Timeout: return "timeout"
	case .Fault: return "fault"
	case .Close: return "closed"
	case .Restore_Failed: return "restore_failed"
	}
	return "?"
}

op_name :: proc(o: Op) -> string {
	switch o {
	case .Init: return "init"
	case .Begin: return "begin"
	case .Sample: return "sample"
	case .Cancel: return "cancel"
	case .Close: return "close"
	case .Finish: return "finish"
	case .Fault: return "fault"
	case .Timeout: return "timeout"
	case .New: return "new"
	}
	return "?"
}

parse_op :: proc(s: string) -> (Op, bool) {
	switch s {
	case "init": return .Init, true
	case "begin": return .Begin, true
	case "sample": return .Sample, true
	case "cancel": return .Cancel, true
	case "close": return .Close, true
	case "finish": return .Finish, true
	case "fault": return .Fault, true
	case "timeout": return .Timeout, true
	case "new": return .New, true
	}
	return .Init, false
}

parse_cause :: proc(s: string) -> (Cause, bool) {
	switch s {
	case "none": return .None, true
	case "unavailable": return .Unavailable, true
	case "setup": return .Setup, true
	case "cancel": return .Cancel, true
	case "complete": return .Complete, true
	case "timeout": return .Timeout, true
	case "fault": return .Fault, true
	case "closed": return .Close, true
	case "restore_failed": return .Restore_Failed, true
	}
	return .None, false
}

parse_status :: proc(s: string) -> (Status, bool) {
	switch s {
	case "idle": return .Idle, true
	case "invalid": return .Invalid, true
	case "pending": return .Pending, true
	case "restoring": return .Restoring, true
	case "retry": return .Retry, true
	case "ready": return .Ready, true
	case "restored": return .Restored, true
	case "phase": return .Phase, true
	case "closed": return .Closed, true
	case "restore_failed": return .Restore_Failed, true
	}
	return .Idle, false
}
