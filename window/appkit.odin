#+build darwin
package window

// AppKit + MetalKit backend: the registered view and delegate classes, the native
// resource slots, the application loop and the public `run` entry. Main thread only.
// Typed C entry points restore an Odin context before touching runtime services.

import "base:intrinsics"
import "core:sync"
import bd "backdrop"
import gm "../metal"
import AK "vendor:darwin/AppKit"
import CA "vendor:darwin/QuartzCore"
import MTK "vendor:darwin/MetalKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

foreign import objc_lib "system:objc"

foreign import backdrop_libc "system:c"

@(private = "package", default_calling_convention = "c")
foreign backdrop_libc {
	@(link_name = "free")
	bd_free :: proc(p: rawptr) ---
}

@(private = "package", default_calling_convention = "c")
foreign objc_lib {
	class_copyProtocolList :: proc(cls: NS.Class, count: ^u32) -> [^]rawptr ---
	class_getSuperclass :: proc(cls: NS.Class) -> NS.Class ---
	class_addIvar :: proc(cls: NS.Class, name: cstring, size: uint, alignment: u8, types: cstring) -> bool ---
	class_getInstanceVariable :: proc(cls: NS.Class, name: cstring) -> rawptr ---
	class_getInstanceSize :: proc(cls: NS.Class) -> uint ---
	class_getInstanceMethod :: proc(cls: NS.Class, sel: NS.SEL) -> rawptr ---
	class_conformsToProtocol :: proc(cls: NS.Class, protocol: rawptr) -> bool ---
	class_addProtocol :: proc(cls: NS.Class, protocol: rawptr) -> bool ---
	method_getImplementation :: proc(m: rawptr) -> rawptr ---
	ivar_getOffset :: proc(iv: rawptr) -> int ---
	objc_getProtocol :: proc(name: cstring) -> rawptr ---
	object_getClass :: proc(obj: rawptr) -> NS.Class ---
}

VIEW_IVAR: cstring : "gekko_window"
DELEGATE_IVAR: cstring : "gekko_window"
HEALTH_INTERVAL :: 0.1 // seconds
RETRY_TICKS :: 3 // health ticks between bounded drawable-miss retries

// Per-run native state, embedded in Window so its address is stable.
Native_State :: struct {
	renderer:        gm.Renderer,
	window:          ^AK.Window,
	view:            ^MTK.View,
	root:            ^NS.Object, // wrapper content root for transmitting plans, +1 token 3
	effect:          ^NS.Object, // NSVisualEffectView for the blurred plan, +1 token 4
	cls:             NS.Class,
	// Appearance installation bookkeeping (Darwin backend).
	plan_surface:    bd.Surface, // ownership-plan surface, kept across a live downgrade
	candidate:       Appearance, // verified privately, published only at .Delegates completion
	tokens:          [7]bd.Token, // acquired prefix stack, newest last
	n_tokens:        int,
	layer_id:        rawptr, // borrowed MTK layer identity while valid
	vis_seeded:      bool,
	vis_cached:      bool,
	in_appearance:   bool, // reentrancy guard for appearance rechecks
	native_close_issued: bool,
	window_delegate: ^NS.Object,
	tracking:        ^AK.TrackingArea,
	view_delegate:   MTK.OdinViewDelegate, // stable until detached
	view_delegate_set: bool,
	gpu_block:       ^NS.Block,
	timer:           ^NS.Timer,
	timer_block:     ^NS.Block,
	wake_event:      ^AK.Event,
	clock_link:      ^NS.Object, // +1 while the frame clock runs
	quit_attached:   bool, // this window installed the application delegate
	bound:           bool, // view and delegate backlinks are live
	focus:           Focus_State,
	retry_ticks:     int,
	// One frame cycle (main thread only).
	cmd:             ^MTL.CommandBuffer,
	drawable:        ^CA.MetalDrawable,
	// Synthetic-event bookkeeping for the smoke demo.
	synthetic:       rawptr, // the NSEvent being delivered by this library, nil otherwise
	event_number:    int,
	// Unattended mode only (main thread). See unattended_darwin.odin.
	u_service_active: bool, // the unattended service hook is on the stack
	u_pending:       bool, // coalesced display request awaiting a loop turn
	u_path:          Present_Path, // selected once per run
	u_misses:        int,
	u_target:        ^MTL.Texture, // owned offscreen target, released at the View slot after the drain barrier
	u_last:          Frame_Outcome, // outcome of the last delegate draw
	u_delegate_calls: int,
	u_direct_draws:  int, // turns that had to call the draw delegate directly
	synthetic_button: int,
	synthetic_pinch: bool, // targeted dispatch has no NSEvent
	cursor_area: ^AK.TrackingArea, // lifetime: session owns +1 until ak_detach
}

// ---- public controls ----------------------------------------------------------

// Main-thread controls. Close only signals stop.
request_display :: proc(w: ^Window) {
	window_request_display(w)
}

// Requests a transient skip for the active draw callback on the main thread.
// Must be called inside this window's draw hook before reserving completion-dependent
// resources, attaching completion handlers, creating an encoder or encoding GPU work.
// Returns true when accepted (including repeats in the same draw); a true draw return
// then abandons the acquired frame once, retains dirty and waits for a later
// request_display(w) without busy looping or incrementing submission counters.
// Rejects nil, inactive, stopped and wrong-callback calls with false and no mutation.
defer_frame :: proc(w: ^Window) -> bool {
	return window_defer_frame(w)
}

// Bring a live window back from the Dock and restore keyboard input to
// its content view. Call on the main thread outside window callbacks.
// Ordinary refocus orders the window forward and restores its first responder.
request_focus :: proc(w: ^Window) -> bool {
	if !bool(NS.Thread.isMainThreadStatic()) || w == nil || !deliverable(w) ||
	   w.config.nonactivating || w.config.unattended || w.depth != 0 || w.in_draw || w.b == nil || w.b.front == nil { return false }
	return w.b.front(w.b,w) && !w.stopped
}

// Set the title of a borrowed window on the main thread, including when unordered.
// AppKit may display synchronously. Call only when the host state is no longer busy.
// lifetime: the session or native caller owns the window through this call.
set_title :: proc(native: Native, title: string) -> bool {
	if native.window == nil || !bool(NS.Thread.isMainThreadStatic()) || len(title) > MAX_TITLE_BYTES {
		return false
	}
	// Copy the bytes so the window can keep the title after the caller reuses its buffer.
	// lifetime: this call owns the initialized string until release.
	value := NS.String.alloc()->initWithBytes(raw_data(title), NS.UInteger(len(title)), NS.UTF8StringEncoding)
	if value == nil {
		return false
	}
	defer value->release()
	native.window->setTitle(value)
	return true
}

// Make the borrowed content view first responder on the main thread without
// ordering, activating or deminiaturizing the window. Safe inside window hooks
// and in unattended mode. True means AppKit accepted and the view has focus.
// lifetime: the session or native caller owns both handles through this call.
focus_content :: proc(native: Native) -> bool {
	if native.window == nil || native.view == nil || !bool(NS.Thread.isMainThreadStatic()) {
		return false
	}
	return bool(native.window->makeFirstResponder(native.view)) &&
	       rawptr(native.window->firstResponder()) == rawptr(native.view)
}

// Borrow one host block until disposition. Metal copies it only on commit,
// before the window's own completion barrier. The host owns the block and
// keeps its callback data alive until abandonment or completion.
on_frame_completion :: proc(w: ^Window, block: ^NS.Block) -> bool {
	if w == nil || block == nil || !deliverable(w) || !w.in_draw ||
	   w.draw_depth <= 0 || w.depth != w.draw_depth || w.frame_completion != nil {return false}
	w.frame_completion = block
	return true
}

request_close :: proc(w: ^Window) {
	window_request_close(w)
}

native_view :: proc(w: ^Window) -> ^MTK.View {
	return w.native_state.view
}

native_window :: proc(w: ^Window) -> ^AK.Window {
	return w.native_state.window
}

// Returns a copy of the recorded focus on the main thread. A nil window has no focus.
focus_state :: proc(w: ^Window) -> Focus_State {
	if w == nil {return {}}
	return w.native_state.focus
}

// On the main thread, tell whether the window itself lost key. An inactive focus
// hook while the window is still key means another responder took focus, so the
// host should keep marked text. Only a loss of key can abandon the mark.
key_lost :: proc "contextless" (w: ^Window) -> bool {
	return w != nil && !w.native_state.focus.key
}

// Records focus on the main thread for windowless host tests. Delivers no focus
// hook and requests no display.
focus_seed :: proc(w: ^Window, key, responder: bool) {
	if w != nil {_, _ = focus_update(&w.native_state.focus, key, responder)}
}

// Returns the live native window's configured minimum content size in logical points.
// ok is false without a live native window (not yet created, closed or a fake backend).
content_min_size :: proc(w: ^Window) -> (width, height: f64, ok: bool) {
	if w == nil || w.native_state.window == nil {
		return 0, 0, false
	}
	sz := w.native_state.window->contentMinSize()
	return f64(sz.width), f64(sz.height), true
}

// The live native window's numeric window number, as a borrowed value for an immediate
// main-thread call (for example to attach a native single-file chooser sheet; see the
// README). Never cache it across events and
// never use it as an identity: the number is meaningful only while the window is open.
// ok is false without a live native window (not yet created, closed or a fake backend).
native_window_number :: proc(w: ^Window) -> (number: int, ok: bool) {
	if w == nil || w.native_state.window == nil {
		return 0, false
	}
	n := intrinsics.objc_send(NS.Integer, w.native_state.window, "windowNumber")
	if n <= 0 {
		return 0, false
	}
	return int(n), true
}

gpu_snapshot :: proc(w: ^Window) -> Gpu_Snapshot {
	return gpu_stats_snapshot(&w.gpu)
}

current_metrics :: proc(w: ^Window) -> (Metrics, bool) {
	return w.metrics, w.metrics_valid
}

// ---- run ----------------------------------------------------------------------

@(private = "file")
g_run_active: u32

// The process-wide guard shared by `run` and `run_resident`. A true claim must be paired
// with one release; a false claim owns nothing.
@(private = "package")
run_claim :: proc() -> bool {
	_, ok := sync.atomic_compare_exchange_strong(&g_run_active, 0, 1)
	return ok
}

@(private = "package")
run_release :: proc() {
	sync.atomic_store(&g_run_active, 0)
}

// Blocking session: one window, one application loop. Rejects nested runs, a running
// external loop and off-main calls before acquisition. Sequential runs are supported.
run :: proc(config: Config, hooks: Hooks, user: rawptr) -> Result {
	if !run_claim() {
		return Result{failure = .Nested_Run}
	}
	defer run_release()

	if (config.capture_drawable || config.nonactivating) && config.backend != nil ||
	   config.nonactivating && config.activate {
		return Result{failure = .Bad_Config}
	}
	if config.unattended {
		// Validated before any backend selection or AppKit access.
		if unattended_config_failure(config, config.backend != nil) != .None {
			return Result{failure = .Bad_Config}
		}
		return run_unattended(config, hooks, user)
	}
	cfg := config
	if cfg.backend == nil {
		cfg.backend = &appkit_backend
	}
	if cfg.backend == &appkit_backend {
		return run_appkit(cfg, hooks, user)
	}
	return run_session(cfg, hooks, user)
}

// Shared by `run` and windowless tests (which pass a fake backend).
run_session :: proc(config: Config, hooks: Hooks, user: rawptr) -> Result {
	w := new(Window)
	defer free(w)
	if !window_begin(w, config, hooks, user, config.backend) {
		return window_result(w)
	}
	window_run_session(w)
	return window_result(w)
}

// Production wrapper: outer autorelease pool drained last.
run_appkit :: proc(config: Config, hooks: Hooks, user: rawptr) -> Result {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	cfg := config
	if cfg.nonactivating {
		backend := appkit_backend
		backend.preflight = ak_nonactivating_preflight
		cfg.backend = &backend
		return run_session(cfg, hooks, user)
	}
	return run_session(cfg, hooks, user)
}
