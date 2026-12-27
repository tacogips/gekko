#+build darwin
package fixture

// Test-only opt-in fixture placing a live Gekko window on a real display
// of the requested backing scale, holding it for external capture, and
// restoring the exact original frame before handing control back.
//
// The consumer supplies a stable zeroed Fixture per transaction (never
// copied while bound), forwards the draw hook to observe_draw at the end
// of a successful draw, polls on main-loop turns (or installs the tick
// helper), calls finish at Ready, and always calls close in Hooks.close.
// All decisions go through the value-only policy package; this file owns
// native effects, lifetimes and deadlines. See implementation.md.

import "base:runtime"
import "core:time"
import win "../"
import NS "core:sys/darwin/Foundation"
import pol "policy"

@(private)
LEG_BUDGET :: 5 * time.Second
@(private)
HOLD_BUDGET :: 10 * time.Second
@(private)
TICK_INTERVAL :: 0.02
@(private)
MAX_SCREENS :: 16

Status :: enum u8 {
	None,
	Invalid,
	Unsupported,
	Owner,
	Thread,
	Busy,
	Phase,
	Pending,
	Ready,
	Retry,
	Restoring,
	Restored,
	Restore_Failed,
	Closed,
}

Cleanup :: enum u8 {
	None,
	Pending,
	Restored,
	Restore_Failed,
	Closed_Unverified,
}

Source :: enum u8 {
	None,
	Display,
}

Report :: struct {
	phase:           pol.Phase,
	status:          Status,
	cause:           pol.Cause,
	cleanup:         Cleanup,
	requested_scale: i64,
	source:          Source,
	active:          bool,
	generation:      u64,
	moved:           bool,
	captured_valid:  bool,
	verified:        bool,
	screen_id:       i64,
	screen_valid:    bool,
	backing:         i64,
	backing_valid:   bool,
	width:           i64,
	height:          i64,
	points_valid:    bool,
	pixel_w:         i64,
	pixel_h:         i64,
	pixels_valid:    bool,
	revision:        u64,
	revision_valid:  bool,
	sequence:        u32,
	sequence_valid:  bool,
	presented_time:  f64,
	presented_valid: bool,
	gpu:             win.Gpu_Snapshot,
	gpu_valid:       bool,
	begin_diag:      i64,
	sample_diag:     i64,
}

@(private)
Obs :: struct {
	screen_id:       i64,
	screen_ok:       bool,
	backing:         i64,
	backing_ok:      bool,
	width:           i64,
	height:          i64,
	points_ok:       bool,
	pixel_w:         i64,
	pixel_h:         i64,
	pixels_ok:       bool,
	revision:        u64,
	revision_ok:     bool,
	seq:             u32,
	seq_ok:          bool,
	presented:       f64,
	presented_ok:    bool,
	gpu:             win.Gpu_Snapshot,
	gpu_ok:          bool,
}

// Package-private adapter operations seam. A nil field means the
// production Darwin operation. Tests install fake operations (with
// ops_user as their world) to drive the full lifecycle without a real
// window: ordered native-effect recording, retain/release balance,
// injectable main-thread verdict and controllable monotonic time.
// Production code never installs fakes.
@(private)
Ops :: struct {
	is_main:         proc(user: rawptr) -> bool,
	now:             proc(user: rawptr) -> time.Time,
	since:           proc(user: rawptr, t: time.Time) -> time.Duration,
	metrics:         proc(user: rawptr, w: ^win.Window) -> (win.Metrics, bool),
	gpu:             proc(user: rawptr, w: ^win.Window) -> win.Gpu_Snapshot,
	snap:            proc(user: rawptr, w: ^win.Window, key: Id) -> Native_Snap,
	screens:         proc(user: rawptr, key: Id, out: []pol.Screen_Info) -> int,
	backing:         proc(user: rawptr, w: ^win.Window) -> NS.Size,
	set_frame:       proc(user: rawptr, w: ^win.Window, frame: pol.Rect),
	request_display: proc(user: rawptr, w: ^win.Window),
	drawable:        proc(user: rawptr, w: ^win.Window) -> Id,
	attach_texture:  proc(user: rawptr, frame: win.Frame) -> Id,
	drawable_texture: proc(user: rawptr, d: Id) -> Id,
	texture_extent:  proc(user: rawptr, tex: Id) -> (u64, u64, bool),
	presented:       proc(user: rawptr, d: Id) -> f64,
	presented_ok:    proc(user: rawptr, d: Id) -> bool,
	retain:          proc(user: rawptr, o: Id),
	release:         proc(user: rawptr, o: Id),
	invalidate:      proc(user: rawptr, o: Id),
	make_key:        proc(user: rawptr) -> Id,
}

Fixture :: struct {
	self:             ^Fixture,
	window_ptr:       ^win.Window,
	token:            rawptr,
	generation:       u64,
	active:           bool,
	terminal:         bool,
	busy:             bool,
	state:            pol.State,
	requested:        i64,
	source:           Source,
	orig_scale:       i64,
	orig_w:           i64,
	orig_h:           i64,
	orig_px:          i64,
	orig_py:          i64,
	orig_frame:       pol.Rect,
	orig_screen:      i64,
	orig_screen_ok:   bool,
	target_screen:    i64,
	target_frame:     pol.Rect,
	expected_screen:  i64,
	expected_frame:   pol.Rect,
	moved_attempted:  bool,
	autoresize:       NS.UInteger,
	auto_resize:      bool, // saved MTKView.autoResizeDrawable state
	candidate:        Id,
	candidate_seq:    u32,
	candidate_tuple:  pol.Tuple,
	candidate_rev:    u64,
	candidate_leg:    u64,
	leg_counter:      u64,
	begin_diag:       i64,
	sample_diag:      i64,
	draw_invalidated: bool,
	restore_fault:    bool,
	// Witnessed candidate identity kept by value after the drawable
	// is released promptly at Ready (see apply_result).
	held_seq:         u32,
	held_tuple:       pol.Tuple,
	held_rev:         u64,
	held_leg:         u64,
	held_presented:   f64,
	held_valid:       bool,
	ready_report:     Report,
	ready_valid:      bool,
	ready_at:         time.Time,
	leg_at:           time.Time,
	last_report:      Report,
	key_string:       Id,
	tick_window:      ^win.Window,
	timer:            Id,
	timer_block:      Id,
	tick_cb:          proc(user: rawptr, rep: Report),
	tick_user:        rawptr,
	ops:              Ops,
	ops_user:         rawptr,
}

// ---- adapter seam dispatch (nil field = production Darwin op) ------------

@(private)
f_main :: proc(f: ^Fixture) -> bool {
	if f != nil && f.ops.is_main != nil {
		return f.ops.is_main(f.ops_user)
	}
	return main_thread()
}

@(private)
f_now :: proc(f: ^Fixture) -> time.Time {
	if f != nil && f.ops.now != nil {
		return f.ops.now(f.ops_user)
	}
	return time.now()
}

@(private)
f_since :: proc(f: ^Fixture, t: time.Time) -> time.Duration {
	if f != nil && f.ops.since != nil {
		return f.ops.since(f.ops_user, t)
	}
	return time.since(t)
}

@(private)
f_metrics :: proc(f: ^Fixture, w: ^win.Window) -> (win.Metrics, bool) {
	if f != nil && f.ops.metrics != nil {
		return f.ops.metrics(f.ops_user, w)
	}
	return win.current_metrics(w)
}

@(private)
f_gpu :: proc(f: ^Fixture, w: ^win.Window) -> win.Gpu_Snapshot {
	if f != nil && f.ops.gpu != nil {
		return f.ops.gpu(f.ops_user, w)
	}
	return win.gpu_snapshot(w)
}

@(private)
f_snap :: proc(f: ^Fixture, w: ^win.Window) -> Native_Snap {
	key: Id = nil
	if f != nil {
		key = f.key_string
		if f.ops.snap != nil {
			return f.ops.snap(f.ops_user, w, key)
		}
	}
	return snapshot_native(w, key)
}

@(private)
f_screens :: proc(f: ^Fixture, out: []pol.Screen_Info) -> int {
	key: Id = nil
	if f != nil {
		key = f.key_string
		if f.ops.screens != nil {
			return f.ops.screens(f.ops_user, key, out)
		}
	}
	return collect_screens(key, out)
}

@(private)
f_backing :: proc(f: ^Fixture, w: ^win.Window) -> NS.Size {
	if f != nil && f.ops.backing != nil {
		return f.ops.backing(f.ops_user, w)
	}
	return backing_size(w)
}

@(private)
f_set_frame :: proc(f: ^Fixture, w: ^win.Window, frame: pol.Rect) {
	if f != nil && f.ops.set_frame != nil {
		f.ops.set_frame(f.ops_user, w, frame)
		return
	}
	set_frame(w, frame)
}

@(private)
f_request :: proc(f: ^Fixture, w: ^win.Window) {
	if f != nil && f.ops.request_display != nil {
		f.ops.request_display(f.ops_user, w)
		return
	}
	win.request_display(w)
}

@(private)
f_drawable :: proc(f: ^Fixture, w: ^win.Window) -> Id {
	if f != nil && f.ops.drawable != nil {
		return f.ops.drawable(f.ops_user, w)
	}
	return current_drawable(w)
}

@(private)
f_presented :: proc(f: ^Fixture, d: Id) -> f64 {
	if f != nil && f.ops.presented != nil {
		return f.ops.presented(f.ops_user, d)
	}
	return presented_time(d)
}

@(private)
f_presented_ok :: proc(f: ^Fixture, d: Id) -> bool {
	if f != nil && f.ops.presented_ok != nil {
		return f.ops.presented_ok(f.ops_user, d)
	}
	return presented_time_supported(d)
}

@(private)
f_retain :: proc(f: ^Fixture, o: Id) {
	if f != nil && f.ops.retain != nil {
		f.ops.retain(f.ops_user, o)
		return
	}
	retain_id(o)
}

@(private)
f_release_op :: proc(f: ^Fixture, o: Id) {
	if f != nil && f.ops.release != nil {
		f.ops.release(f.ops_user, o)
		return
	}
	release_id(o)
}

@(private)
f_make_key :: proc(f: ^Fixture) -> Id {
	if f != nil && f.ops.make_key != nil {
		return f.ops.make_key(f.ops_user)
	}
	return make_key_string()
}

@(private)
release_candidate :: proc(f: ^Fixture) {
	if f.candidate != nil {
		f_release_op(f, f.candidate)
		f.candidate = nil
		f.candidate_seq = 0
		f.candidate_tuple = {}
		f.candidate_rev = 0
		f.candidate_leg = 0
	}
}

// Release only the retained drawable, preserving seq/tuple/rev/leg
// witness fields (apply_result copies them to held_* first at Ready).
@(private)
release_candidate_id :: proc(f: ^Fixture) {
	if f.candidate != nil {
		f_release_op(f, f.candidate)
		f.candidate = nil
	}
}

@(private)
release_key :: proc(f: ^Fixture) {
	if f.key_string != nil {
		f_release_op(f, f.key_string)
		f.key_string = nil
	}
}

@(private)
stop_tick :: proc(f: ^Fixture) {
	if f.timer != nil {
		if f.ops.invalidate != nil {
			f.ops.invalidate(f.ops_user, f.timer)
		} else {
			intrinsics_send_invalidate(f.timer)
		}
		f_release_op(f, f.timer)
		f.timer = nil
	}
	if f.timer_block != nil {
		f_release_op(f, f.timer_block)
		f.timer_block = nil
	}
	f.tick_cb = nil
	f.tick_user = nil
	f.tick_window = nil
}

@(private)
intrinsics_send_invalidate :: proc(o: Id) {
	// Separate proc so stop_tick reads as the timer teardown pairing.
	send_invalidate(o)
}

@(private)
reject :: proc(f: ^Fixture, st: Status) -> Report {
	if f == nil {
		return Report{status = st}
	}
	rep := f.last_report
	rep.status = st
	rep.active = f.active
	rep.generation = f.generation
	return rep
}

@(private)
map_status :: proc(s: pol.Status) -> Status {
	switch s {
	case .Idle: return .None
	case .Invalid: return .Invalid
	case .Pending: return .Pending
	case .Restoring: return .Restoring
	case .Retry: return .Retry
	case .Ready: return .Ready
	case .Restored: return .Restored
	case .Phase: return .Phase
	case .Closed: return .Closed
	case .Restore_Failed: return .Restore_Failed
	}
	return .None
}

@(private)
build_report :: proc(f: ^Fixture, st: Status, obs: Obs) -> Report {
	rep: Report
	rep.phase = f.state.phase
	rep.status = st
	rep.cause = f.state.cause
	switch st {
	case .Restoring:
		rep.cleanup = .Pending
	case .Restored:
		rep.cleanup = .Restored
		rep.verified = true
	case .Restore_Failed:
		rep.cleanup = .Restore_Failed
	case .Closed:
		rep.cleanup = .Closed_Unverified
	case .None, .Invalid, .Unsupported, .Owner, .Thread, .Busy, .Phase, .Pending, .Retry, .Ready:
	}
	rep.requested_scale = f.requested
	rep.source = f.source
	rep.active = f.active
	rep.generation = f.generation
	rep.moved = f.moved_attempted
	rep.captured_valid = st == .Ready && f.ready_valid
	rep.screen_id = obs.screen_id
	rep.screen_valid = obs.screen_ok
	rep.backing = obs.backing
	rep.backing_valid = obs.backing_ok
	rep.width = obs.width
	rep.height = obs.height
	rep.points_valid = obs.points_ok
	rep.pixel_w = obs.pixel_w
	rep.pixel_h = obs.pixel_h
	rep.pixels_valid = obs.pixels_ok
	rep.revision = obs.revision
	rep.revision_valid = obs.revision_ok
	rep.sequence = obs.seq
	rep.sequence_valid = obs.seq_ok
	rep.presented_time = obs.presented
	rep.presented_valid = obs.presented_ok
	rep.gpu = obs.gpu
	rep.gpu_valid = obs.gpu_ok
	rep.begin_diag = f.begin_diag
	rep.sample_diag = f.sample_diag
	return rep
}

// Shared gate for mutating calls. Returns a rejection report and false
// when the call must have no effects. Terminal fixtures are handled by
// each caller before the token check via `terminal` fast paths.
@(private)
gate :: proc(f: ^Fixture, w: ^win.Window) -> (Report, bool) {
	if f == nil || w == nil {
		return reject(f, .Owner), false
	}
	if !f_main(f) {
		return reject(f, .Thread), false
	}
	if f.busy {
		return reject(f, .Busy), false
	}
	if f.self != nil && f.self != f {
		return reject(f, .Owner), false
	}
	if f.active && rawptr(w) != f.token {
		return reject(f, .Owner), false
	}
	return {}, true
}

@(private)
reset_txn :: proc(f: ^Fixture) {
	release_candidate(f)
	f.state = {}
	f.requested = 0
	f.source = .None
	f.orig_scale = 0
	f.orig_w = 0
	f.orig_h = 0
	f.orig_px = 0
	f.orig_py = 0
	f.orig_frame = {}
	f.orig_screen = 0
	f.orig_screen_ok = false
	f.target_screen = 0
	f.target_frame = {}
	f.expected_screen = 0
	f.expected_frame = {}
	f.moved_attempted = false
	f.autoresize = 0
	f.auto_resize = false
	f.leg_counter = 0
	f.begin_diag = 0
	f.sample_diag = 0
	f.draw_invalidated = false
	f.restore_fault = false
	f.held_seq = 0
	f.held_tuple = {}
	f.held_rev = 0
	f.held_leg = 0
	f.held_presented = 0
	f.held_valid = false
	f.ready_report = {}
	f.ready_valid = false
	f.ready_at = {}
	f.leg_at = {}
	f.active = false
	f.terminal = false
	f.token = nil
	f.window_ptr = nil
}

// Raise fences from the published tuple and submitted count before a
// rollback transition. False when the published tuple conflicts with the
// high-water tuple at equal revision, regresses, or cannot decode; the
// caller still drives its rollback/fault transition (fail closed), but a
// saturated sequence fence is reported through the return value.
@(private)
refresh_from_published :: proc(f: ^Fixture, w: ^win.Window) -> bool {
	snap := f_gpu(f, w)
	if snap.submitted > f.state.floor_seq {
		f.state.floor_seq = snap.submitted
	}
	if f.state.floor_seq == max(u32) {
		return false
	}
	m, ok := f_metrics(f, w)
	if !ok {
		return false
	}
	pw, ok1 := pol.decode_points(m.width)
	ph, ok2 := pol.decode_points(m.height)
	sc, ok3 := pol.decode_scale(m.scale)
	if !ok1 || !ok2 || !ok3 || m.pixel_w <= 0 || m.pixel_h <= 0 {
		return false
	}
	px, ok4 := pol.decode_pixels_u64(u64(m.pixel_w))
	py, ok5 := pol.decode_pixels_u64(u64(m.pixel_h))
	if !ok4 || !ok5 {
		return false
	}
	tuple := pol.Tuple{backing = sc, width = pw, height = ph, px = px, py = py}
	return pol.refresh_fence(&f.state, m.revision, tuple, snap.submitted)
}

@(private)
terminalize :: proc(f: ^Fixture, rep_in: Report) -> Report {
	rep := rep_in
	rep.active = false
	release_candidate(f)
	release_key(f)
	f.active = false
	f.terminal = true
	f.token = nil
	f.window_ptr = nil
	f.ready_valid = false
	f.held_valid = false
	f.draw_invalidated = false
	f.restore_fault = false
	f.last_report = rep
	return rep
}

// Apply a policy result: update stored state, execute the effect's
// native obligation (redraw / restore move / undo), and build the
// report. A Move_Redraw effect needs no native move here because begin
// performs the move (responsibility saved first) and readback before
// constructing its Act; see implementation.md.
@(private)
apply_result :: proc(f: ^Fixture, w: ^win.Window, res: pol.Result, obs: Obs) -> Report {
	old_phase := f.state.phase
	f.state = res.state
	if (res.state.phase == .Seeking || res.state.phase == .Restoring) && old_phase != res.state.phase {
		f.leg_at = f_now(f)
		f.leg_counter += 1
		release_candidate(f)
		f.held_valid = false
		if res.state.phase == .Restoring {
			f.expected_screen = f.orig_screen
			f.expected_frame = f.orig_frame
		}
	}
	if res.state.phase == .Held {
		f.ready_at = f_now(f)
		// Preserve the witnessed identity by value and release the
		// drawable promptly: Ready evidence is already recorded, and
		// the held seq/presentation checks use held_* from here on.
		f.held_seq = f.candidate_seq
		f.held_tuple = f.candidate_tuple
		f.held_rev = f.candidate_rev
		f.held_leg = f.candidate_leg
		f.held_presented = obs.presented
		f.held_valid = f.candidate != nil || f.held_seq != 0
		release_candidate_id(f)
	}
	// A resolved sample consumed by the transition (Retry keeps the
	// phase; exhaustion/rollback changes it above) must release its
	// candidate immediately, or the next poll re-evaluates the stale
	// sequence and burns the remaining attempts before any new draw.
	if res.status == .Retry {
		release_candidate_id(f)
	}
	switch res.effect {
	case .None:
	case .Redraw:
		f_request(f, w)
	case .Move_Redraw:
		f_request(f, w)
	case .Restore_Redraw:
		if f.moved_attempted {
			f_set_frame(f, w, f.orig_frame)
			rb := f_snap(f, w)
			if rb.win_ptr == nil || !rb.screen_ok || rb.screen_id != f.orig_screen || !pol.rect_equal(rb.frame, f.orig_frame) {
				f.restore_fault = true
			}
		}
		f_request(f, w)
	case .Release:
		// Map the policy status: an unmoved abort (Restore_Failed,
		// Closed) must never be fabricated into a verified restore.
		rep := build_report(f, map_status(res.status), obs)
		rep.active = true
		return terminalize(f, rep)
	case .Undo_Release:
		if f.moved_attempted {
			snap := f_snap(f, w)
			if snap.win_ptr != nil && snap.hierarchy_ok {
				f_set_frame(f, w, f.orig_frame)
			}
		}
		rep := build_report(f, map_status(res.status), obs)
		rep.active = true
		return terminalize(f, rep)
	}
	rep := build_report(f, map_status(res.status), obs)
	if res.state.phase == .Held {
		f.ready_report = rep
		f.ready_valid = true
		rep.captured_valid = true
		f.ready_report.captured_valid = true
	}
	f.last_report = rep
	return rep
}

// ---- native sampling -----------------------------------------------------------

@(private)
decode_published :: proc(m: win.Metrics) -> (pol.Tuple, bool) {
	pw, ok1 := pol.decode_points(m.width)
	ph, ok2 := pol.decode_points(m.height)
	sc, ok3 := pol.decode_scale(m.scale)
	if !ok1 || !ok2 || !ok3 || m.pixel_w <= 0 || m.pixel_h <= 0 {
		return {}, false
	}
	px, ok4 := pol.decode_pixels_u64(u64(m.pixel_w))
	py, ok5 := pol.decode_pixels_u64(u64(m.pixel_h))
	if !ok4 || !ok5 {
		return {}, false
	}
	return pol.Tuple{backing = sc, width = pw, height = ph, px = px, py = py}, true
}

@(private)
obs_from_published :: proc(f: ^Fixture, w: ^win.Window, m: win.Metrics, pub_ok: bool) -> Obs {
	obs: Obs
	obs.gpu = f_gpu(f, w)
	obs.gpu_ok = true
	obs.revision = m.revision
	obs.revision_ok = pub_ok
	if pub_ok {
		tuple, _ := decode_published(m)
		obs.backing = i64(tuple.backing)
		obs.backing_ok = true
		obs.width = i64(tuple.width)
		obs.height = i64(tuple.height)
		obs.points_ok = true
		obs.pixel_w = i64(tuple.px)
		obs.pixel_h = i64(tuple.py)
		obs.pixels_ok = true
	} else {
		obs.backing = f.state.last_scale
	}
	return obs
}

@(private)
screen_by_id :: proc(screens: []pol.Screen_Info, id: i64) -> (pol.Screen_Info, bool) {
	for s in screens {
		if s.id == id {
			return s, true
		}
	}
	return {}, false
}

// Which native sizes agree with a published tuple. A size that does not
// decode agrees with nothing. Value-only: the caller reads the snapshot and
// the backing-converted size, and words its own diagnostics.
@(private)
Geometry_Match :: struct {
	scale:    bool,
	bounds:   bool,
	drawable: bool,
	backing:  bool,
}

@(private)
match_geometry :: proc(snap: Native_Snap, backing: NS.Size, tuple: pol.Tuple) -> Geometry_Match {
	scale, scale_ok := pol.decode_scale(snap.backing)
	bw, bw_ok := pol.decode_points(snap.bounds.w)
	bh, bh_ok := pol.decode_points(snap.bounds.h)
	dw, dw_ok := pol.decode_pixels_f64(snap.drawable_w)
	dh, dh_ok := pol.decode_pixels_f64(snap.drawable_h)
	bsw, bsw_ok := pol.decode_pixels_f64(f64(backing.width))
	bsh, bsh_ok := pol.decode_pixels_f64(f64(backing.height))
	return Geometry_Match {
		scale = scale_ok && scale == tuple.backing,
		bounds = bw_ok && bh_ok && bw == tuple.width && bh == tuple.height,
		drawable = dw_ok && dh_ok && dw == tuple.px && dh == tuple.py,
		backing = bsw_ok && bsh_ok && bsw == tuple.px && bsh == tuple.py,
	}
}

// Full coherence resample for a resolved candidate. Returns the
// observation, coherence against the pre-transition high-water marks,
// original-state equality, and whether the expected screen is missing
// (a fault, distinct from an incoherent sample).
@(private)
Sample_Outcome :: struct {
	obs:          Obs,
	coherent:     bool,
	original:     bool,
	screen_gone:  bool,
	published_ok: bool,
}

@(private)
resolve_sample :: proc(f: ^Fixture, w: ^win.Window) -> Sample_Outcome {
	f.sample_diag = 0
	out: Sample_Outcome
	m, pub_ok := f_metrics(f, w)
	out.published_ok = pub_ok
	tuple: pol.Tuple
	dec_ok := false
	if pub_ok {
		tuple, dec_ok = decode_published(m)
	}
	obs := obs_from_published(f, w, m, pub_ok && dec_ok)
	// Identity: the retained candidate, or the by-value held witness
	// after the drawable was released promptly at Ready.
	id_seq := f.candidate_seq
	id_tuple := f.candidate_tuple
	id_rev := f.candidate_rev
	id_leg := f.candidate_leg
	has_id := f.candidate != nil
	if !has_id && f.held_valid {
		id_seq = f.held_seq
		id_tuple = f.held_tuple
		id_rev = f.held_rev
		id_leg = f.held_leg
		has_id = true
	}
	obs.seq = id_seq
	obs.seq_ok = has_id
	if f.candidate != nil {
		pt := f_presented(f, f.candidate)
		obs.presented = pt
		obs.presented_ok = pol.finite_f64(pt) && pt > 0
	} else if f.held_valid {
		obs.presented = f.held_presented
		obs.presented_ok = pol.finite_f64(f.held_presented) && f.held_presented > 0
	}
	snap := f_snap(f, w)
	obs.screen_id = snap.screen_id
	obs.screen_ok = snap.screen_ok
	out.obs = obs
	screens_buf: [MAX_SCREENS]pol.Screen_Info
	n_screens := f_screens(f, screens_buf[:])
	screens_truncated := n_screens > MAX_SCREENS
	expected, exp_ok := screen_by_id(screens_buf[:min(n_screens, MAX_SCREENS)], f.expected_screen)
	if !screens_truncated && !exp_ok {
		f.sample_diag |= 2048
		out.screen_gone = true
		return out
	}

	// Coherence is the design's tuple/revision/placement/identity match.
	// Occlusion is not a coherence condition (a covered window still
	// presents its drawable; visibility means isVisible), and placement
	// equality against expected_frame already encodes visibleFrame
	// containment for a chosen target while permitting an original
	// frame that legitimately extends under the Dock or menu bar.
	// sample_diag records each failed sub-check as a bit for reports.
	f.sample_diag = 0
	coherent := pub_ok && dec_ok && has_id && id_leg == f.leg_counter && !screens_truncated
	coherent = coherent && tuple == id_tuple && m.revision == id_rev
	f.sample_diag |= 0 if coherent else 1
	if screens_truncated {
		f.sample_diag |= 4096
	}
	// Unchanged original point dimensions and exact axis consistency.
	ok_dims := dec_ok && f.orig_w > 0 && f.orig_h > 0 &&
		tuple.width == u64(f.orig_w) && tuple.height == u64(f.orig_h) &&
		pol.axis(tuple.width, tuple.px, tuple.backing) &&
		pol.axis(tuple.height, tuple.py, tuple.backing) &&
		pol.rect_finite(snap.frame)
	coherent = coherent && ok_dims
	f.sample_diag |= 0 if ok_dims else 8192
	geo := match_geometry(snap, f_backing(f, w), tuple)
	ok2 := dec_ok && geo.scale
	coherent = coherent && ok2
	f.sample_diag |= 0 if ok2 else 2
	ok4 := dec_ok && geo.bounds
	coherent = coherent && ok4
	f.sample_diag |= 0 if ok4 else 4
	ok8 := dec_ok && geo.drawable
	coherent = coherent && ok8
	f.sample_diag |= 0 if ok8 else 8
	ok16 := dec_ok && geo.backing
	coherent = coherent && ok16
	f.sample_diag |= 0 if ok16 else 16
	ok32 := snap.hierarchy_ok && snap.visible && !snap.mini && !snap.fullscreen
	coherent = coherent && ok32
	f.sample_diag |= 0 if ok32 else 32
	ok64 := snap.autoresize == f.autoresize && snap.auto_ok && snap.auto_resize && snap.auto_resize == f.auto_resize
	coherent = coherent && ok64
	f.sample_diag |= 0 if ok64 else 64
	ok128 := snap.screen_ok && exp_ok && snap.screen_id == f.expected_screen &&
		expected.backing_ok && dec_ok && expected.backing == i64(tuple.backing)
	coherent = coherent && ok128
	f.sample_diag |= 0 if ok128 else 128
	ok256 := pol.rect_equal(snap.frame, f.expected_frame)
	coherent = coherent && ok256
	f.sample_diag |= 0 if ok256 else 256
	ok512 := obs.gpu.failed == 0
	coherent = coherent && ok512
	f.sample_diag |= 0 if ok512 else 512
	if m.revision < f.state.last_rev {
		coherent = false
		f.sample_diag |= 1024
	}
	if m.revision == f.state.last_rev && f.state.tuple_valid && dec_ok && tuple != f.state.last_tuple {
		coherent = false
		f.sample_diag |= 1024
	}
	out.coherent = coherent
	orig_tuple := pol.Tuple{backing = u64(f.orig_scale), width = u64(f.orig_w), height = u64(f.orig_h), px = u64(f.orig_px), py = u64(f.orig_py)}
	out.original = dec_ok && tuple == orig_tuple && pol.rect_equal(snap.frame, f.orig_frame) &&
		snap.screen_ok && snap.screen_id == f.orig_screen && snap.autoresize == f.autoresize &&
		snap.hierarchy_ok && snap.visible && !snap.mini && !snap.fullscreen &&
		snap.auto_ok && snap.auto_resize && snap.auto_resize == f.auto_resize
	return out
}

@(private)
pending_report :: proc(f: ^Fixture, w: ^win.Window) -> Report {
	m, pub_ok := f_metrics(f, w)
	dec_ok := false
	if pub_ok {
		_, dec_ok = decode_published(m)
	}
	obs := obs_from_published(f, w, m, pub_ok && dec_ok)
	if f.candidate != nil {
		obs.seq = f.candidate_seq
		obs.seq_ok = true
		pt := f_presented(f, f.candidate)
		obs.presented = pt
		obs.presented_ok = pol.finite_f64(pt) && pt > 0
	}
	st: Status = .Pending if f.state.phase == .Seeking else .Restoring
	rep := build_report(f, st, obs)
	f.last_report = rep
	return rep
}

@(private)
drive_fault :: proc(f: ^Fixture, w: ^win.Window, cause: pol.Cause) -> Report {
	// Refresh fences first; a failure (conflicting tuple at equal
	// revision, regression, saturated sequence) still drives the
	// fault transition below, which rolls back or aborts/restore-fails
	// fail-closed rather than being silently ignored.
	_ = refresh_from_published(f, w)
	obs: Obs
	obs.gpu = f_gpu(f, w)
	obs.gpu_ok = true
	act := pol.Act{op = .Fault if cause == .Fault else .Timeout}
	res := pol.transition(f.state, act)
	return apply_result(f, w, res, obs)
}

// ---- public contract ---------------------------------------------------------

// Report for a begin that fails validation before a lease opens. Pure:
// it changes nothing on the fixture (no reset, no generation consumed,
// no retained key, prior terminal report preserved) and describes only
// the failed attempt: requested scale, diagnostic branch and the
// observations gathered so far.
@(private)
begin_fail :: proc(f: ^Fixture, st: Status, diag: i64, obs: Obs, scale: int) -> Report {
	rep: Report
	rep.status = st
	rep.requested_scale = i64(scale)
	rep.generation = f.generation
	rep.begin_diag = diag
	rep.screen_id = obs.screen_id
	rep.screen_valid = obs.screen_ok
	rep.backing = obs.backing
	rep.backing_valid = obs.backing_ok
	rep.width = obs.width
	rep.height = obs.height
	rep.points_valid = obs.points_ok
	rep.pixel_w = obs.pixel_w
	rep.pixel_h = obs.pixel_h
	rep.pixels_valid = obs.pixels_ok
	rep.revision = obs.revision
	rep.revision_valid = obs.revision_ok
	rep.sequence = obs.seq
	rep.sequence_valid = obs.seq_ok
	rep.presented_time = obs.presented
	rep.presented_valid = obs.presented_ok
	rep.gpu = obs.gpu
	rep.gpu_valid = obs.gpu_ok
	return rep
}

// Begin a transaction for the requested scale (1 or 2). Validates before
// changing anything; Invalid/Unsupported/Pending open no lease.
begin :: proc(f: ^Fixture, w: ^win.Window, scale: int) -> Report {
	if rep, ok := gate(f, w); !ok {
		return rep
	}
	if f.active {
		return reject(f, .Phase)
	}
	// Validate before changing anything: an invalid scale or an
	// exhausted generation must not reset the transaction, destroy a
	// prior terminal report, consume a generation, or retain the key.
	if scale != 1 && scale != 2 {
		rep := reject(f, .Invalid)
		rep.requested_scale = i64(scale)
		return rep
	}
	if f.generation == max(u64) {
		rep := reject(f, .Invalid)
		rep.requested_scale = i64(scale)
		return rep
	}
	f.busy = true
	defer f.busy = false
	// All validation below reads into locals only (diagnostics in
	// `diag`); nothing about the fixture changes — no reset, no
	// generation consumed, no retained key — until every check has
	// passed and the lease is opened. Pre-lease snapshot/screen reads
	// use whatever key is already retained (or a balanced temporary
	// inside screen_number when none is).
	diag: i64 = 0
	m, pub_ok := f_metrics(f, w)
	obs0: Obs
	obs0.gpu = f_gpu(f, w)
	obs0.gpu_ok = true
	if !pub_ok || m.revision == 0 {
		obs0.revision = m.revision
		return begin_fail(f, .Pending, 0, obs0, scale)
	}
	tuple, dec_ok := decode_published(m)
	obs := obs_from_published(f, w, m, dec_ok)
	if !dec_ok {
		// Distinguish an unsupported environment scale from bad numbers.
		obs.backing = 0
		st: Status = .Unsupported
		if !pol.finite_f64(m.scale) || m.scale <= 0 || !pol.finite_f64(m.width) || !pol.finite_f64(m.height) {
			st = .Invalid
		}
		return begin_fail(f, st, 200, obs, scale)
	}
	// Exact axis consistency of the published tuple itself, and the
	// changed-revision overflow fence: a changed leg at max revision
	// can never strictly advance, so it fails closed with no lease.
	if !pol.axis(tuple.width, tuple.px, tuple.backing) || !pol.axis(tuple.height, tuple.py, tuple.backing) {
		return begin_fail(f, .Unsupported, 210, obs, scale)
	}
	if i64(scale) != i64(tuple.backing) && m.revision == max(u64) {
		return begin_fail(f, .Invalid, 220, obs, scale)
	}
	orig_scale := i64(tuple.backing)
	snap := f_snap(f, w)
	if snap.win_ptr == nil || !snap.screen_ok || !pol.rect_finite(snap.frame) ||
		!pol.decode_extent(snap.frame.w, 200000) || !pol.decode_extent(snap.frame.h, 200000) {
		diag = 100
		if snap.win_ptr == nil {diag += 1}
		if !snap.screen_ok {diag += 2}
		if !pol.rect_finite(snap.frame) {diag += 4}
		if !pol.decode_extent(snap.frame.w, 200000) || !pol.decode_extent(snap.frame.h, 200000) {diag += 8}
		obs.screen_id = snap.screen_id
		obs.screen_ok = snap.screen_ok
		return begin_fail(f, .Unsupported, diag, obs, scale)
	}
	// Occlusion alone never rejects: visibility means isVisible. A
	// covered or freshly fronted window can report a clear Visible
	// occlusion bit while still presenting correctly; the bit is
	// recorded in begin_diag (32) for diagnostics only.
	if snap.occluded {diag += 32}
	// The bounds, drawable and backing-converted sizes must match the
	// published tuple exactly.
	geo := match_geometry(snap, f_backing(f, w), tuple)
	// Automatic sizing state must be queryable and enabled: a manually
	// scaled view (autoResizeDrawable=false) is rejected before any
	// lease opens, even if its sizes currently agree, because moving
	// displays would not resize its drawable. The enabled value is
	// then required unchanged on every leg.
	if !geo.scale || !geo.bounds || !geo.drawable || !geo.backing ||
		!snap.hierarchy_ok || !snap.visible || snap.mini || snap.fullscreen ||
		!snap.auto_ok || !snap.auto_resize {
		if !geo.scale {diag += 1}
		if !geo.bounds {diag += 2}
		if !geo.drawable {diag += 4}
		if !snap.hierarchy_ok {diag += 8}
		if !snap.visible {diag += 16}
		if snap.mini {diag += 64}
		if snap.fullscreen {diag += 128}
		if !geo.backing {diag += 256}
		if !snap.auto_ok {diag += 512}
		if !snap.auto_resize {diag += 1024}
		obs.screen_id = snap.screen_id
		obs.screen_ok = snap.screen_ok
		return begin_fail(f, .Unsupported, diag, obs, scale)
	}
	screens_buf: [MAX_SCREENS]pol.Screen_Info
	n_screens := f_screens(f, screens_buf[:])
	if n_screens == 0 || n_screens > MAX_SCREENS {
		obs.screen_id = snap.screen_id
		obs.screen_ok = snap.screen_ok
		return begin_fail(f, .Unsupported, 300, obs, scale)
	}
	screens := screens_buf[:n_screens]
	containing := pol.containing_screen(screens, snap.frame)
	if containing < 0 || screens[containing].id != snap.screen_id {
		obs.screen_id = snap.screen_id
		obs.screen_ok = snap.screen_ok
		return begin_fail(f, .Unsupported, 400, obs, scale)
	}
	curr := screens[containing]
	if !curr.backing_ok || curr.backing != orig_scale {
		obs.screen_id = snap.screen_id
		obs.screen_ok = snap.screen_ok
		return begin_fail(f, .Unsupported, 500, obs, scale)
	}
	gpu_snap := f_gpu(f, w)
	obs.gpu = gpu_snap
	obs.gpu_ok = true
	obs.screen_id = snap.screen_id
	obs.screen_ok = true
	if !gpu_snap.settled || gpu_snap.failed > 0 {
		return begin_fail(f, .Pending, diag, obs, scale)
	}
	if gpu_snap.submitted == max(u32) {
		return begin_fail(f, .Invalid, diag, obs, scale)
	}
	// Validation succeeded: only now reset the transaction, consume a
	// generation, retain the screen-number key for the lease, and
	// snapshot the original state.
	reset_txn(f)
	f.self = f
	f.window_ptr = w
	f.token = rawptr(w)
	f.requested = i64(scale)
	f.begin_diag = diag
	f.generation += 1
	if f.key_string == nil {
		f.key_string = f_make_key(f)
	}
	// Open the lease and snapshot the original state.
	f.active = true
	f.orig_scale = orig_scale
	f.orig_w = i64(tuple.width)
	f.orig_h = i64(tuple.height)
	f.orig_px = i64(tuple.px)
	f.orig_py = i64(tuple.py)
	f.orig_frame = snap.frame
	f.orig_screen = snap.screen_id
	f.orig_screen_ok = true
	f.autoresize = snap.autoresize
	f.auto_resize = snap.auto_resize
	f.state = pol.State {
		phase = .Idle,
		target = orig_scale,
		orig_scale = orig_scale,
		width = f.orig_w,
		height = f.orig_h,
		base_rev = m.revision,
		last_rev = m.revision,
		last_scale = orig_scale,
		last_tuple = tuple,
		tuple_valid = true,
		floor_seq = gpu_snap.submitted,
		changed = false,
		left = 0,
		moved = false,
		cause = .None,
	}
	f.expected_screen = snap.screen_id
	f.expected_frame = snap.frame
	f.target_screen = snap.screen_id
	f.target_frame = snap.frame
	want := i64(scale)
	available := true
	applied := true
	f.source = .Display
	if curr.backing != want {
		idx, tframe, found := pol.choose_screen(screens, want, snap.frame.w, snap.frame.h)
		if !found {
			available = false
			f.source = .None
		} else {
			f.target_screen = screens[idx].id
			f.target_frame = tframe
			f.expected_screen = f.target_screen
			f.expected_frame = tframe
			obs.screen_id = f.target_screen
			// Rollback responsibility is recorded before the setter.
			f.moved_attempted = true
			f_set_frame(f, w, tframe)
			rb := f_snap(f, w)
			applied = rb.win_ptr != nil && rb.screen_ok && rb.screen_id == f.target_screen && pol.rect_equal(rb.frame, tframe)
			if !applied {
				// Partial setup: take fresh publication/sequence
				// fences before undo/rollback, never the original
				// pre-move counters.
				_ = refresh_from_published(f, w)
			}
		}
	}
	act := pol.Act{op = .Begin, want = want, available = available, applied = applied}
	res := pol.transition(f.state, act)
	return apply_result(f, w, res, obs)
}

// Observe the end of a successful draw. Captures at most one retained
// candidate drawable for the current leg; never moves the window. A
// draw during Held only latches invalidation (see design review note 1).
observe_draw :: proc(f: ^Fixture, w: ^win.Window, frame: win.Frame) -> Report {
	if rep, ok := gate(f, w); !ok {
		return rep
	}
	if f.terminal {
		return f.last_report
	}
	if !f.active {
		return reject(f, .Phase)
	}
	f.busy = true
	defer f.busy = false
	if f.state.phase == .Held {
		f.draw_invalidated = true
		f.ready_valid = false
		f.ready_report.captured_valid = false
		rep := f.ready_report
		rep.captured_valid = false
		return rep
	}
	if f.state.phase != .Seeking && f.state.phase != .Restoring {
		return reject(f, .Phase)
	}
	d := f_drawable(f, w)
	if d == nil {
		release_candidate(f)
		return pending_report(f, w)
	}
	// The newly captured drawable must be initially unpresented and
	// presentation evidence must be queryable; otherwise fail closed
	// (never retain it as a candidate).
	if !f_presented_ok(f, d) {
		release_candidate(f)
		return pending_report(f, w)
	}
	pt0 := f_presented(f, d)
	if !pol.finite_f64(pt0) || pt0 != 0 {
		release_candidate(f)
		return pending_report(f, w)
	}
	tex: Id = nil
	att: Id = nil
	if f.ops.drawable_texture != nil {
		tex = f.ops.drawable_texture(f.ops_user, d)
	} else {
		tex = drawable_texture(d)
	}
	if f.ops.attach_texture != nil {
		att = f.ops.attach_texture(f.ops_user, frame)
	} else {
		att = attachment_texture(frame.pass)
	}
	tw: u64 = 0
	th: u64 = 0
	tok := false
	if f.ops.texture_extent != nil {
		tw, th, tok = f.ops.texture_extent(f.ops_user, tex)
	} else {
		tw, th, tok = texture_extent(tex)
	}
	var_fw: u64 = 0
	var_fh: u64 = 0
	fw_ok := false
	if frame.metrics.pixel_w > 0 && frame.metrics.pixel_h > 0 {
		fw_ok1 := false
		fw_ok2 := false
		var_fw, fw_ok1 = pol.decode_pixels_u64(u64(frame.metrics.pixel_w))
		var_fh, fw_ok2 = pol.decode_pixels_u64(u64(frame.metrics.pixel_h))
		fw_ok = fw_ok1 && fw_ok2
	}
	pw, pw_ok := pol.decode_points(frame.metrics.width)
	ph, ph_ok := pol.decode_points(frame.metrics.height)
	sc, sc_ok := pol.decode_scale(frame.metrics.scale)
	if att == nil || tex == nil || att != tex || !tok || !fw_ok || !pw_ok || !ph_ok || !sc_ok || tw != var_fw || th != var_fh {
		release_candidate(f)
		return pending_report(f, w)
	}
	f_retain(f, d)
	release_candidate(f)
	f.candidate = d
	f.candidate_seq = frame.sequence
	f.candidate_tuple = pol.Tuple{backing = sc, width = pw, height = ph, px = var_fw, py = var_fh}
	f.candidate_rev = frame.metrics.revision
	f.candidate_leg = f.leg_counter
	return pending_report(f, w)
}

@(private)
held_still_valid :: proc(f: ^Fixture, w: ^win.Window) -> (Obs, bool) {
	// The drawable was released at Ready; the by-value held witness
	// (seq, tuple, revision, leg, presented time) carries the check.
	if f.draw_invalidated || !f.held_valid || f.held_leg != f.leg_counter {
		return {}, false
	}
	if f_since(f, f.ready_at) > HOLD_BUDGET {
		return {}, false
	}
	if !pol.finite_f64(f.held_presented) || f.held_presented <= 0 {
		return {}, false
	}
	snap := f_gpu(f, w)
	if !snap.settled || snap.failed > 0 || snap.submitted != f.held_seq {
		return {}, false
	}
	out := resolve_sample(f, w)
	return out.obs, out.coherent && !out.screen_gone
}

// Advance the transaction on a main-loop turn outside drawing.
poll :: proc(f: ^Fixture, w: ^win.Window) -> Report {
	if rep, ok := gate(f, w); !ok {
		return rep
	}
	if f.terminal {
		return f.last_report
	}
	if !f.active {
		return reject(f, .Phase)
	}
	f.busy = true
	defer f.busy = false
	if f.state.phase == .Held {
		obs, valid := held_still_valid(f, w)
		if valid {
			rep := f.ready_report
			rep.presented_time = obs.presented
			rep.presented_valid = obs.presented_ok
			rep.gpu = obs.gpu
			rep.gpu_valid = obs.gpu_ok
			rep.screen_id = obs.screen_id
			rep.screen_valid = obs.screen_ok
			f.last_report = rep
			return rep
		}
		f.draw_invalidated = false
		return drive_fault(f, w, .Fault)
	}
	if f.state.phase != .Seeking && f.state.phase != .Restoring {
		return reject(f, .Phase)
	}
	if f_since(f, f.leg_at) > LEG_BUDGET {
		return drive_fault(f, w, .Timeout)
	}
	if f.restore_fault {
		f.restore_fault = false
		return drive_fault(f, w, .Fault)
	}
	gpu_snap := f_gpu(f, w)
	if gpu_snap.failed > 0 {
		return drive_fault(f, w, .Fault)
	}
	if f.candidate == nil {
		return pending_report(f, w)
	}
	if f.candidate_leg != f.leg_counter {
		release_candidate(f)
		return pending_report(f, w)
	}
	if gpu_snap.submitted > f.candidate_seq {
		release_candidate(f)
		f_request(f, w)
		return pending_report(f, w)
	}
	pres := f_presented(f, f.candidate)
	if !pol.finite_f64(pres) || pres <= 0 {
		return pending_report(f, w)
	}
	if !gpu_snap.settled || gpu_snap.submitted != f.candidate_seq {
		return pending_report(f, w)
	}
	out := resolve_sample(f, w)
	if out.screen_gone {
		return drive_fault(f, w, .Fault)
	}
	act := pol.Act {
		op = .Sample,
		backing = out.obs.backing,
		px = out.obs.pixel_w if out.obs.pixels_ok else 0,
		py = out.obs.pixel_h if out.obs.pixels_ok else 0,
		rev = out.obs.revision,
		seq = f.candidate_seq,
		shown = true,
		coherent = out.coherent,
		original = out.original,
	}
	res := pol.transition(f.state, act)
	return apply_result(f, w, res, out.obs)
}

// Accept the held capture after revalidation and start restoration.
finish :: proc(f: ^Fixture, w: ^win.Window) -> Report {
	if rep, ok := gate(f, w); !ok {
		return rep
	}
	if f.terminal {
		return f.last_report
	}
	if !f.active {
		return reject(f, .Phase)
	}
	f.busy = true
	defer f.busy = false
	if f.state.phase != .Held {
		return reject(f, .Phase)
	}
	if _, valid := held_still_valid(f, w); !valid {
		f.draw_invalidated = false
		return drive_fault(f, w, .Fault)
	}
	if !refresh_from_published(f, w) {
		return drive_fault(f, w, .Fault)
	}
	act := pol.Act{op = .Finish}
	res := pol.transition(f.state, act)
	obs: Obs
	obs.gpu = f_gpu(f, w)
	obs.gpu_ok = true
	return apply_result(f, w, res, obs)
}

// Abandon capture and start rollback. Rejected in Restoring, where it
// cannot reset the restore deadline.
cancel :: proc(f: ^Fixture, w: ^win.Window) -> Report {
	if rep, ok := gate(f, w); !ok {
		return rep
	}
	if f.terminal {
		return f.last_report
	}
	if !f.active {
		return reject(f, .Phase)
	}
	f.busy = true
	defer f.busy = false
	if f.state.phase != .Seeking && f.state.phase != .Held {
		return reject(f, .Phase)
	}
	f.draw_invalidated = false
	if !refresh_from_published(f, w) {
		// Fence refresh failed (conflict/regression/saturation):
		// fail closed through the fault rollback, not a plain cancel.
		return drive_fault(f, w, .Fault)
	}
	act := pol.Act{op = .Cancel}
	res := pol.transition(f.state, act)
	obs: Obs
	obs.gpu = f_gpu(f, w)
	obs.gpu_ok = true
	return apply_result(f, w, res, obs)
}

// Terminate the lease in Hooks.close. Idempotent and safe when begin
// never opened a lease or a terminal state was already reached.
close :: proc(f: ^Fixture, w: ^win.Window) -> Report {
	if f == nil {
		return Report{status = .Closed, cleanup = .Closed_Unverified}
	}
	if !f_main(f) {
		return reject(f, .Thread)
	}
	if f.busy {
		return reject(f, .Busy)
	}
	if f.self != nil && f.self != f {
		return reject(f, .Owner)
	}
	if f.terminal {
		stop_tick(f)
		return f.last_report
	}
	if !f.active {
		stop_tick(f)
		release_key(f)
		rep := f.last_report
		if rep.status == .None {
			rep.status = .Closed
			rep.cleanup = .Closed_Unverified
			rep.cause = .Close
			f.last_report = rep
		}
		return rep
	}
	if w == nil || rawptr(w) != f.token {
		return reject(f, .Owner)
	}
	f.busy = true
	defer f.busy = false
	obs: Obs
	obs.gpu = f_gpu(f, w)
	obs.gpu_ok = true
	// Drive the policy Close transition first (phase becomes Failed
	// for an in-flight lease), then invalidate the lease and stop
	// the tick before any native undo touch.
	res := pol.transition(f.state, pol.Act{op = .Close})
	if res.state.phase == .Failed {
		f.state = res.state
	}
	cause := f.state.cause
	if cause == .None {
		cause = .Close
		f.state.cause = .Close
	}
	moved := f.moved_attempted
	orig_frame := f.orig_frame
	release_candidate(f)
	f.held_valid = false
	stop_tick(f)
	f.active = false
	f.terminal = true
	f.token = nil
	f.window_ptr = nil
	// Best-effort synchronous undo only on a still-attached live window.
	if moved {
		snap := f_snap(f, w)
		if snap.win_ptr != nil && snap.hierarchy_ok {
			f_set_frame(f, w, orig_frame)
		}
	}
	rep := build_report(f, .Closed, obs)
	rep.cause = cause
	rep.active = false
	rep.verified = false
	release_key(f)
	f.last_report = rep
	return rep
}

// ---- tick helper -----------------------------------------------------------------
//
// install_tick(f, w, cb, user) installs a retained 20 ms main-runloop
// timer on the fixture. The callback user_data is f itself and the
// trampoline only polls while the timer identity still matches; cb (if
// non-nil) is invoked on the main thread after each poll with the poll
// report. Pair with close(f, w), which invalidates the timer, then
// releases the timer and its block. Installing twice is idempotent.
// Creation failure before begin owns no move and returns false.

@(private)
tick_trampoline :: proc "c" (user_data: rawptr, timer: ^NS.Timer) {
	context = runtime.default_context()
	f := (^Fixture)(user_data)
	if f == nil || timer == nil || f.timer != to_id(rawptr(timer)) {
		return
	}
	w := f.tick_window
	if w == nil {
		return
	}
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	rep := poll(f, w)
	if f.tick_cb != nil {
		cb := f.tick_cb
		cb(f.tick_user, rep)
	}
}

install_tick :: proc(f: ^Fixture, w: ^win.Window, cb: proc(user: rawptr, rep: Report), user: rawptr) -> bool {
	if f == nil || w == nil || !f_main(f) || f.busy {
		return false
	}
	if f.self != nil && f.self != f {
		return false
	}
	// An active lease is bound to its window; a tick for any other
	// window (or a different already-bound tick window) is refused.
	if f.active && rawptr(w) != f.token {
		return false
	}
	if f.timer != nil && f.tick_window != nil && f.tick_window != w {
		return false
	}
	f.self = f
	f.window_ptr = w
	f.tick_window = w
	if f.timer != nil {
		f.tick_cb = cb
		f.tick_user = user
		return true
	}
	block := NS.Block_createLocalWithParam(f, tick_trampoline)
	if block == nil {
		return false
	}
	timer := NS.Timer.scheduledTimerWithTimeInterval_repeats_block(TICK_INTERVAL, true, auto_cast block)
	if timer == nil {
		block->release()
		return false
	}
	timer->retain()
	f.timer = to_id(rawptr(timer))
	f.timer_block = to_id(rawptr(block))
	f.tick_cb = cb
	f.tick_user = user
	return true
}
