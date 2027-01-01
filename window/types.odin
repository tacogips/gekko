#+build darwin
package window

// Reusable AppKit + MetalKit window session for Gekko hosts (macOS only).
// See window/design.md. This package owns the native shell: the window, the MTKView,
// the Metal renderer, GPU completion accounting, display on demand and input
// conversion. It never owns documents, selection, composition or layout.
//
// Dependencies: backdrop, ../metal and toolchain bindings.

import "base:runtime"
import "core:time"
import bd "backdrop"
import gm "../metal"
import AK "vendor:darwin/AppKit"
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

DRAIN_DEADLINE_NS :: i64(5_000_000_000)
DIAG_CAPACITY :: 256
MAX_RESAMPLES :: 3

// ---- configuration ---------------------------------------------------------

Key_Mode :: enum u8 {
	// The library adds acceptsFirstResponder and keyDown: to the view class.
	Normal,
	// The installer owns both selectors (ime.install). The library omits them.
	Text_Client,
}

// Optional process-lifetime installer called on a fresh, unregistered subclass before
// registration. It must not touch instance state. False rejects the pair.
Class_Installer :: proc(cls: NS.Class) -> bool

// Composited-background value types, owned by the portable backdrop
// package and re-exported here by alias.
Surface :: bd.Surface
Backdrop_Request :: bd.Backdrop_Request
Backdrop_Fallback :: bd.Backdrop_Fallback
Appearance :: bd.Appearance

Config :: struct {
	nonactivating: bool, // show without activating the application; preserve Regular
	capture_drawable: bool, // opt in to drawable capture for ordinary AppKit runs
	title:     string, // borrowed through run
	width:     f64, // initial content size in logical points; finite and positive
	height:    f64,
	activate:  bool, // ordinary runs request activation once per process, on a running turn
	utility_panel: bool, // nonactivating key panel; incompatible with activate or nonactivating
	key_mode:  Key_Mode,
	installer: Class_Installer, // required when key_mode is .Text_Client; its identity keys the class cache
	backend:   ^Backend, // nil selects AppKit. Tests inject a fake.
	appearance: Backdrop_Request, // zero value keeps the opaque window unchanged
	// Opt-in background render mode for automation of real native applications. The window
	// is created but never ordered, fronted, made key or shown; the application stays an
	// Accessory singleton and never activates; no application loop runs and no event is
	// posted or tracked. The session runs its own main-thread loop and paints through the
	// real MTKView, Metal queue and the normal draw hooks. Incompatible with activate,
	// nonactivating, utility_panel, capture_drawable, appearance, a caller backend,
	// run_retained and run_resident (Bad_Config). See window/unattended.odin.
	unattended: bool,
	// Off by default. Records a failed final fence at renderer release as .Gpu, so the Result of the
	// run reports it. An earlier failure and its diagnostic are kept.
	report_release_failure: bool,
	// Optional minimum content size in logical points; 0 leaves the axis unconstrained.
	// Finite, non-negative, and at most width/height when set.
	min_width:  f64,
	min_height: f64,
}

Native :: struct {
	window: ^AK.Window, // borrowed, valid from init through close
	view:   ^MTK.View,
}

// ---- events ----------------------------------------------------------------

Modifier :: enum u8 {
	Caps_Lock,
	Shift,
	Control,
	Option,
	Command,
	Numeric_Pad,
	Help,
	Function,
}
Modifiers :: bit_set[Modifier; u8]

Pointer_Kind :: enum u8 {
	Enter,
	Leave,
	Move, // hover, no button
	Down, // primary button
	Drag, // primary button held
	Up,
}

// Logical points, top-left origin, y down. Never scaled by the backing factor.
Pointer :: struct {
	kind:        Pointer_Kind,
	x, y:        f64,
	click_count: int, // Down and Up only
	modifiers:   Modifiers,
	flags:       u64, // native modifier flags
}

Scroll :: struct {
	x, y:           f64,
	dx, dy:         f64, // scrollingDeltaX/Y, unchanged (not flipped)
	precise:        bool, // pixels; otherwise lines
	phase:          u64, // native NSEventPhase bits
	momentum_phase: u64,
	modifiers:      Modifiers,
	flags:          u64,
}

Key_Kind :: enum u8 {
	Down,
	Up,
	Flags_Changed,
}

Key :: struct {
	kind:      Key_Kind,
	key_code:  u16, // hardware position; use ime.command_key(event) for Command letters
	flags:     u64,
	modifiers: Modifiers,
	is_repeat: bool, // Down only
	event:     ^AK.Event, // call scoped; nil in windowless tests
}

// Published together. Backing scale is independent of logical size.
Metrics :: struct {
	width, height:   f64, // logical points
	scale:           f64,
	pixel_w:         int, // actual drawable pixels
	pixel_h:         int,
	revision:        u64,
}

Frame :: struct {
	renderer:       ^gm.Renderer, // borrowed
	command_buffer: ^MTL.CommandBuffer, // borrowed; never enqueue, present, commit or release
	pass:           ^MTL.RenderPassDescriptor,
	metrics:        Metrics,
	sequence:       u32, // the submission number this frame will have if committed
}

Reason :: enum u8 {
	None,
	Requested, // request_close
	Native_Closed, // the user or code closed the window
	Failure,
	Replaced,
}

Hooks :: struct {
	init:   proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool,
	resize: proc(w: ^Window, user: rawptr, metrics: Metrics),
	// Optional, read-only hit test in top-left logical points. Return true
	// only for targets that accept the activating click. Default is false.
	first_mouse: proc(w: ^Window, user: rawptr, x,y: f64) -> bool,
	pointer: proc(w: ^Window, user: rawptr, event: Pointer),
	scroll: proc(w: ^Window, user: rawptr, event: Scroll),
	key:    proc(w: ^Window, user: rawptr, event: Key) -> bool,
	focus:  proc(w: ^Window, user: rawptr, active: bool),
	draw:   proc(w: ^Window, user: rawptr, frame: Frame) -> bool,
	// Once per draw, after commit or abandonment, before dispatch returns.
	// An abandoned sequence can recur. This is not GPU completion.
	// run_retained uses its required retirement disposition instead.
	disposition: proc(user: rawptr, sequence: u32, committed: bool),
	// Once after init entry, after input detaches and callbacks return, before
	// any GPU drain wait. May cancel host work. Keep user, renderer and
	// submitted resources alive for close and the normal retirement contract.
	quiesce: proc(user: rawptr, reason: Reason),
	close:  proc(w: ^Window, user: rawptr, native: Native, reason: Reason),
	// Optional, used only by window.run with Config.unattended; ignored by every other
	// mode. At most once per loop turn on the main thread at dispatch depth zero, outside
	// draws and dispositions, after a successful init and before stop. Never called
	// synchronously from request_display, request_close or a draw, and never after stop,
	// init failure or GPU failure. May poll gpu_snapshot, reconcile client work and call
	// request_display or request_close, then must return promptly. Polling alone never
	// renews the stall budget.
	unattended_service: proc(w: ^Window, user: rawptr),
	// Optional. Asked before the user closes this window or quits the application. Called on
	// the main thread while Live, never after stop. Nil keeps AppKit's behavior.
	close_request: proc(w: ^Window, user: rawptr, request: Close_Request) -> Close_Answer,
	visibility: proc(w: ^Window, user: rawptr, visibility: Visibility),
	// Optional. One call per display frame after frame_clock_start, only while the window is
	// Visible, never after stop, pause or close. True asks for the next frame, false stops.
	frame_tick: proc(w: ^Window, user: rawptr, tick: Frame_Tick) -> bool,
	// Optional. The system's reduce-motion setting changed. Read it with reduced_motion.
	reduce_motion: proc(w: ^Window, user: rawptr, reduced: bool),
	// Optional. Reports changes and failures on the main thread outside other hooks, before stop.
	full_screen: proc(w: ^Window, user: rawptr, change: Full_Screen_Change),
	pinch:  proc(w: ^Window, user: rawptr, event: Pinch),
	button: proc(w: ^Window, user: rawptr, event: Button_Event),
}

// ---- failure and result ----------------------------------------------------

Failure :: enum u8 {
	None,
	Bad_Config,
	Not_Main_Thread,
	Nested_Run,
	Renderer,
	Block,
	Class,
	Window,
	View,
	Delegate,
	Tracking,
	Timer,
	Wake,
	Init_Rejected,
	Front,
	Metrics,
	Draw_Rejected,
	Frame_Contract,
	Command_Buffer,
	Submission,
	Gpu,
	Drain_Timeout,
	Loop_Exited,
	Allocation,
	Stalled, // unattended mode: five seconds without a commit
}

Gpu_Snapshot :: struct {
	submitted: u32,
	finished:  u32,
	completed: u32,
	failed:    u32,
	settled:   bool, // finished = submitted = completed, failed = 0, no submission during the sample
}

Result :: struct {
	failure:  Failure, // first failure
	reason:   Reason,
	gpu:      Gpu_Snapshot,
	diag:     [DIAG_CAPACITY]u8, // owned bounded bytes
	diag_len: int,
	appearance: Appearance, // last verified snapshot; invalid if installation never committed
}

result_ok :: proc(r: Result) -> bool {
	return r.failure == .None && r.gpu.finished == r.gpu.submitted && r.gpu.failed == 0
}

result_diag :: proc(r: ^Result) -> string {
	return string(r.diag[:r.diag_len])
}

// ---- lifecycle vocabulary --------------------------------------------------

Phase :: enum u8 {
	New,
	Starting,
	Live,
	Stopping,
	Draining,
	Closed,
}

// Resource slots in acquisition order: `window_acquire_next` and the resident decision read it
// from this declaration. Released in reverse order.
Slot :: enum u8 {
	Renderer, // gm.Renderer
	Block, // GPU completion block
	View, // window and MTKView
	Delegates, // window delegate, view delegate and tracking area
	Timer, // health timer and its block
}
Slots :: bit_set[Slot; u8]
SLOTS_ALL :: Slots{.Renderer, .Block, .View, .Delegates, .Timer}

Frame_Decision :: enum u8 {
	Draw,
	Skip, // transient: dirty retained, retried later
	Fail, // contract violation
}

// Host-initiated frame deferral state, separate from `deferred_display` coalescing.
Frame_Deferral :: enum u8 {
	None, // ordinary drawing enabled
	Requested, // active draw hook requested a transient skip for this acquired frame
	Waiting, // dirty work exists, but drawing waits for the next request_display
}

// Native operations. The AppKit backend is production; the fake used by tests and
// replay implements the same procedures and records an ordered ledger.
Backend :: struct {
	policy:      proc(b: ^Backend) -> Policy,
	set_policy:  proc(b: ^Backend, policy: Policy),
	app_state:   proc(b: ^Backend) -> (running, active: bool),
	activate:    proc(b: ^Backend),
	activation:  ^Activation, // lifetime: owned by the process or the fake backend

	data:         rawptr,
	fake:         bool, // set by fake_backend; a copy of that backend keeps it
	preflight:    proc(b: ^Backend) -> Failure, // main thread, no running loop; before acquisition
	acquire:      proc(b: ^Backend, w: ^Window, slot: Slot) -> bool,
	release:      proc(b: ^Backend, w: ^Window, slot: Slot),
	quiesce:      proc(b: ^Backend, w: ^Window), // pause and detach delivery, invalidate timers
	detach:       proc(b: ^Backend, w: ^Window), // delegates off, tracking removed, backlinks cleared
	close_native: proc(b: ^Backend, w: ^Window), // close a still open window with callbacks disabled
	prepare_loop: proc(b: ^Backend, w: ^Window) -> bool, // builds the wake event
	front:        proc(b: ^Backend, w: ^Window) -> bool,
	sample:       proc(b: ^Backend, w: ^Window) -> (Metrics, bool),
	display:      proc(b: ^Backend, w: ^Window), // setNeedsDisplay
	run_loop:     proc(b: ^Backend, w: ^Window), // blocks until the loop returns
	drain_returned: proc(b: ^Backend, w: ^Window), // optional ownership-boundary fixture
	loop_stop:    proc(b: ^Backend, w: ^Window),
	loop_wake:    proc(b: ^Backend, w: ^Window) -> bool,
	native:       proc(b: ^Backend, w: ^Window) -> Native,
	renderer:     proc(b: ^Backend, w: ^Window) -> ^gm.Renderer,
	frame_begin:  proc(b: ^Backend, w: ^Window, f: ^Frame) -> Frame_Decision,
	frame_attach: proc(b: ^Backend, w: ^Window) -> bool, // recheck status and present
	frame_commit: proc(b: ^Backend, w: ^Window),
	frame_abandon: proc(b: ^Backend, w: ^Window),
	// Optional owner-side display refresh used only by the resident driver, outside every
	// callback. Nil means nothing to do.
	update:       proc(b: ^Backend, w: ^Window),
	// Close requests (close_request.odin). All three are required when Hooks.close_request is
	// set, and unused otherwise: a sheet or application-modal window is up; close the native
	// window without asking; terminate the application.
	modal_busy:   proc(b: ^Backend, w: ^Window) -> bool,
	close_now:    proc(b: ^Backend, w: ^Window),
	terminate:    proc(b: ^Backend, w: ^Window),
	visibility:   proc(b: ^Backend, w: ^Window) -> Visibility,
	// Makes (true) or removes (false) the native frame source. Required with visibility when
	// Hooks.frame_tick is set. False: no source could be made.
	frame_clock:  proc(b: ^Backend, w: ^Window, on: bool) -> bool,
	reduce_motion: proc(b: ^Backend, w: ^Window) -> bool, // required when Hooks.reduce_motion is set
	cursor: proc(b: ^Backend, w: ^Window, shape: Cursor) -> bool, // optional; true if applied
	full_screen: proc(b: ^Backend, w: ^Window) -> Full_Screen_Facts,
	toggle_full_screen: proc(b: ^Backend, w: ^Window),
}

// Per-run state. Must stay at a stable address from the first acquisition through
// cleanup. Only `run` (or a test) creates it; hosts see it as an opaque handle.
Window :: struct {
	config:        Config,
	capture:       Capture_State,
	hooks:         Hooks,
	user:          rawptr,
	b:             ^Backend,
	ctx:           runtime.Context, // saved main-thread context used for host calls
	phase:         Phase,
	failure:       Failure,
	reason:        Reason,
	diag:          [DIAG_CAPACITY]u8,
	diag_len:      int,
	// Ledger.
	acquired:      Slots,
	released:      Slots,
	double_release: int,
	init_entered:  bool,
	init_ok:       bool,
	close_calls:   int,
	// Loop.
	loop_active:   bool,
	drain_tick: time.Tick,
	drain_pump_armed: bool, // true only while the owned drain loop is running
	loop_ever:     bool,
	wake_ready:    bool,
	wake_count:    int,
	stop_count:    int,
	native_closed: bool,
	stopped:       bool,
	// Dispatch.
	callbacks:        bool,
	depth:            int,
	draw_depth:       int, // nonzero only while call_draw is on the stack
	in_draw:          bool,
	in_resize:        bool,
	startup_frame_guard: bool, // true while a startup callout (front, sample, initial resize) is on the stack
	startup_invalidations: u32, // wrapping count of recorded geometry invalidations; read only by window_go_live
	dirty:            bool,
	deferred_display: bool,
	frame_deferral:   Frame_Deferral,
	frame_completion: ^NS.Block, // borrowed only until this draw is classified
	// Metrics.
	metrics:       Metrics,
	metrics_valid: bool,
	metrics_stale: bool,
	resample:      bool,
	revision:      u64,
	// GPU accounting: written by Metal completion threads. Address must stay stable.
	gpu:           Gpu_Stats,
	drain_timed_out: bool,
	next_seq:      u32,
	// Appearance snapshots. `appearance` is the live value visible to
	// hooks through current_appearance; `last_appearance` is the last
	// verified value preserved for window_result. Both reset in
	// window_begin and publish together at .Delegates completion.
	appearance:      Appearance,
	last_appearance: Appearance,
	native_state:  Native_State,
	side:          Side_State,
	text_subviews: bool,
	replace:       Replace_State,
	resident:      bool,
	is_retained:      bool, // legacy `window_cleanup` refuses retained sessions
	stop_tick:        time.Tick, // monotonic origin captured at the first stop
	stop_tick_set:    bool,
	close:            Close_State, // unanswered close request (close_request.odin)
	vis:           Visibility_State,
	clock:         Clock_State,
	motion:        Motion_State,
	cursor:        Cursor_State,
	full:          Full_Screen_State,
}
