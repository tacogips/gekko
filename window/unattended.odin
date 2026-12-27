package window

// Pure decisions of the opt-in unattended render mode (Config.unattended). Nothing here
// touches AppKit or Metal. The Darwin backend (unattended_darwin.odin) calls these
// procedures for its real decisions and tests/unattended_window replays them against the
// Lean contract and the Quint model. The mode never orders, activates, focuses or posts
// events; `Turn_Effects` exists so that this stays an explicit, comparable output.

import "base:intrinsics"

// No commit for this long while the session is Live is a failure, never a clean close.
UNATTENDED_STALL_NS :: i64(5_000_000_000)
// Consecutive misses of the unordered view's own drawable before the explicit
// offscreen presentation path is selected for the rest of the run.
UNATTENDED_PROBE_MISSES :: 3

// ---- configuration ----------------------------------------------------------

// Bad_Config for every combination the mode does not support; None otherwise.
// `caller_backend` is true when the caller supplied Config.backend (run only).
// Retained and resident entry points call this with their own flag via `unattended_refused`.
unattended_config_failure :: proc(c: Config, caller_backend: bool) -> Failure {
	if !c.unattended {
		return .None
	}
	if c.activate || c.nonactivating || c.utility_panel || c.capture_drawable || caller_backend {
		return .Bad_Config
	}
	if c.appearance != (Backdrop_Request{}) {
		return .Bad_Config
	}
	return .None
}

// Retained and resident sessions never accept the mode.
unattended_refused :: proc(c: Config) -> bool {
	return c.unattended
}

// ---- application singleton ---------------------------------------------------

Singleton_Probe :: struct {
	exists:         bool, // NSApp already created
	accessory:      bool,
	active:         bool,
	running:        bool,
	key_window:     bool,
	visible_window: bool,
}

Singleton_Action :: enum u8 {
	Create, // fresh process: create and establish verified Accessory before any window
	Reuse, // an inert accessory singleton
	Reject_Config, // incompatible existing state; nothing is changed
	Reject_Nested, // a loop is running
}

unattended_singleton_decide :: proc(p: Singleton_Probe) -> Singleton_Action {
	if !p.exists {
		return .Create
	}
	if p.running {
		return .Reject_Nested
	}
	if !p.accessory || p.active || p.key_window || p.visible_window {
		return .Reject_Config
	}
	return .Reuse
}

// ---- scheduling ----------------------------------------------------------------

// Snapshot of the scheduling flags of one session loop turn.
Turn_Input :: struct {
	live:    bool, // phase Live, callbacks delivered
	stopped: bool,
	pending: bool, // a display request is waiting (the only thing display does)
	dirty:   bool,
	guarded: bool, // startup frame guard
	in_draw: bool,
	nested:  bool, // dispatch depth is nonzero
	waiting: bool, // host deferral is waiting for an explicit request
	stalled: bool, // no commit for UNATTENDED_STALL_NS
}

Turn_Action :: enum u8 {
	Exit, // not live or stopped: leave the loop
	Stall, // fail with Stalled and leave
	Draw, // consume the request through the normal view draw delegate
	Drop, // a request with no dirty work: consume it
	Idle, // sleep briefly
}

unattended_turn_decide :: proc(i: Turn_Input) -> Turn_Action {
	if i.stopped || !i.live {
		return .Exit
	}
	if i.stalled {
		return .Stall
	}
	if i.pending && !i.dirty {
		return .Drop
	}
	if i.pending && i.dirty && !i.guarded && !i.in_draw && !i.nested && !i.waiting {
		return .Draw
	}
	return .Idle
}

// ---- service opportunity ---------------------------------------------------------------

// Everything the optional Hooks.unattended_service delivery depends on, sampled on the main
// thread at the top of a loop turn. Polling, pending work, dirty state, GPU debt and a
// waiting deferral never inhibit delivery; they are not inputs.
Service_Input :: struct {
	hook:        bool, // the client supplied the hook
	enabled:     bool, // Config.unattended
	init_ok:     bool, // init returned success
	loop_active: bool, // the session loop owns the run claim
	live:        bool, // phase Live with callbacks delivered
	stopped:     bool,
	failed:      bool, // a failure is recorded
	expired:     bool, // the stall budget is exhausted
	guarded:     bool, // startup frame guard
	in_draw:     bool, // draw or disposition on the stack
	nested:      bool, // dispatch depth is nonzero
	active:      bool, // a service call is already on the stack
	gpu_error:   bool, // a GPU error diagnostic is being written or is published
}

// True only when one delivery is allowed now. Every exclusion is independent.
unattended_service_eligible :: proc(i: Service_Input) -> bool {
	return i.hook && i.enabled && i.init_ok && i.loop_active && i.live && !i.stopped && !i.failed &&
		!i.expired && !i.guarded && !i.in_draw && !i.nested && !i.active && !i.gpu_error
}

// What a turn did to the desktop. Fixed false by construction: the mode has no code path
// that orders, activates, fronts, makes key or runs the application loop.
Turn_Effects :: struct {
	front:    bool,
	activate: bool,
	order:    bool,
	run_loop: bool,
}

unattended_turn_effects :: proc(a: Turn_Action) -> Turn_Effects {
	return {}
}

unattended_stall_expired :: proc(elapsed_ns: i64) -> bool {
	return elapsed_ns > UNATTENDED_STALL_NS
}

// ---- release barrier -------------------------------------------------------------

// Cleanup (host close, native close, release of the acquired prefix) is refused unless
// the session is Draining with no active callback and no outstanding GPU debt.
// Shared by window_cleanup for every mode.
cleanup_allowed :: proc(draining, callback_active: bool, outstanding: bool) -> bool {
	return draining && !callback_active && !outstanding
}

// ---- presentation path ----------------------------------------------------------

Present_Path :: enum u8 {
	Unselected,
	Drawable, // the unordered view's real drawable, presented normally
	Offscreen, // owned device texture; no present, no display presentation claimed
}

// Next path after one probe of the view's own drawable. A path, once selected, is final.
unattended_select_path :: proc(cur: Present_Path, drawable_ok: bool, misses: ^int) -> Present_Path {
	if cur != .Unselected {
		return cur
	}
	if drawable_ok {
		misses^ = 0
		return .Drawable
	}
	misses^ += 1
	if misses^ >= UNATTENDED_PROBE_MISSES {
		return .Offscreen
	}
	return .Unselected
}

// ---- forbidden call instrumentation -----------------------------------------------

// Process-wide count of forbidden desktop-affecting calls the mode attempted
// (front, focus, activation, ordering, application loop). Always zero when correct.
g_unattended_forbidden: u32

unattended_forbidden_hit :: proc() {
	intrinsics.atomic_add(&g_unattended_forbidden, 1)
}

// Test observation only.
unattended_forbidden_count :: proc() -> u32 {
	return intrinsics.atomic_load(&g_unattended_forbidden)
}
