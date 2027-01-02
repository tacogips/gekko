#+test
package window

// Windowless tests: the fake backend replaces every native effect, so nothing here
// starts NSApplication, opens a window, posts input or needs a GPU. The registered
// class tests use disposable, uniquely named classes and never create a view.

import "base:intrinsics"
import "core:math"
import "core:sync"
import "core:testing"
import gm "../metal"
import MTK "vendor:darwin/MetalKit"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

// ---- harness ------------------------------------------------------------------

Close_In :: enum u8 {
	None,
	Init,
	Resize,
	Pointer,
	Scroll,
	Key,
	Focus,
	Draw,
}

Probe :: struct {
	inits, quiet, closes, resizes, pointers, scrolls, keys, focuses, draws: int,
	close_in:           Close_In,
	reject_init:        bool,
	draw_fails:         bool,
	consume_key:        bool,
	invalidate_in_draw: bool,
	geometry_in_draw:   bool,
	stale_at_draw:      bool,
	nested_result:      Result,
	nested_cfg:         Config,
	nested:             bool,
	last_reason:        Reason,
	quiet_window:       ^Window,
	guarded_detach:     bool,
	last_frame:         Frame,
	last_metrics:       Metrics,
	last_pointer:       Pointer,
}

maybe_close :: proc(w: ^Window, p: ^Probe, at: Close_In) {
	if p.close_in == at {
		request_close(w)
	}
}

p_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	p := (^Probe)(user)
	p.inits += 1
	if p.nested {
		p.nested_result = run(p.nested_cfg, probe_hooks(), nil)
	}
	maybe_close(w, p, .Init)
	return !p.reject_init
}

p_resize :: proc(w: ^Window, user: rawptr, m: Metrics) {
	p := (^Probe)(user)
	p.resizes += 1
	p.last_metrics = m
	maybe_close(w, p, .Resize)
}

p_pointer :: proc(w: ^Window, user: rawptr, e: Pointer) {
	p := (^Probe)(user)
	p.pointers += 1
	p.last_pointer = e
	maybe_close(w, p, .Pointer)
}

p_scroll :: proc(w: ^Window, user: rawptr, e: Scroll) {
	p := (^Probe)(user)
	p.scrolls += 1
	maybe_close(w, p, .Scroll)
}

p_key :: proc(w: ^Window, user: rawptr, e: Key) -> bool {
	p := (^Probe)(user)
	p.keys += 1
	maybe_close(w, p, .Key)
	return p.consume_key
}

p_focus :: proc(w: ^Window, user: rawptr, active: bool) {
	p := (^Probe)(user)
	p.focuses += 1
	maybe_close(w, p, .Focus)
}

p_draw :: proc(w: ^Window, user: rawptr, f: Frame) -> bool {
	p := (^Probe)(user)
	p.draws += 1
	p.last_frame = f
	p.stale_at_draw = w.metrics_stale
	if p.geometry_in_draw {
		window_geometry_changed(w)
	}
	maybe_close(w, p, .Draw)
	if p.invalidate_in_draw {
		request_display(w)
	}
	return !p.draw_fails
}

p_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	p := (^Probe)(user)
	p.closes += 1
	p.last_reason = reason
}

probe_hooks :: proc() -> Hooks {
	return Hooks {
		init = p_init,
		resize = p_resize,
		pointer = p_pointer,
		scroll = p_scroll,
		key = p_key,
		focus = p_focus,
		draw = p_draw,
		quiesce = proc(user: rawptr, reason: Reason) {
			p := (^Probe)(user)
			p.quiet += 1
			if w := p.quiet_window; w != nil {
				p.guarded_detach = w.phase == .Draining && w.depth == 1 && p.closes == 0 &&
				                   !window_unwind_begin(w) && !window_cleanup(w)
			}
		},
		close = p_close,
	}
}

test_config :: proc(f: ^Fake) -> Config {
	return Config{title = "test", width = 800, height = 600, backend = &f.b}
}

// Steps a session to Live without a loop.
go_live :: proc(w: ^Window, f: ^Fake, p: ^Probe) -> bool {
	if !window_begin(w, test_config(f), probe_hooks(), p, &f.b) {
		return false
	}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

// Finishes a stepped session: loop already ended, unwind, drain, cleanup.
finish :: proc(w: ^Window) -> bool {
	if w.phase == .Live {
		window_request_close(w)
	}
	window_unwind_begin(w)
	return window_cleanup(w)
}

release_order :: proc(f: ^Fake) -> (order: [5]Slot, n: int) {
	for e in f.ledger {
		if e.op == .Release && n < len(order) {
			order[n] = e.slot
			n += 1
		}
	}
	return
}

index_of :: proc(f: ^Fake, op: Fake_Op) -> int {
	for e, i in f.ledger {
		if e.op == op {
			return i
		}
	}
	return -1
}

last_index_of :: proc(f: ^Fake, op: Fake_Op) -> int {
	idx := -1
	for e, i in f.ledger {
		if e.op == op {
			idx = i
		}
	}
	return idx
}

script_close :: proc(w: ^Window, f: ^Fake) {
	request_close(w)
}

script_cycle_then_close :: proc(w: ^Window, f: ^Fake) {
	window_frame_cycle(w)
	request_close(w)
}

script_double_native_close :: proc(w: ^Window, f: ^Fake) {
	window_native_closed(w) // windowWillClose
	window_native_closed(w) // duplicate
}

// ---- coordinates --------------------------------------------------------------

@(test)
coordinates_flip_and_round_trip :: proc(t: ^testing.T) {
	// Nonzero origin, fractional (dyadic) values: exact.
	x, y, ok := to_top_left(110.25, 215.5, 10.25, 15.5, 400, 300)
	testing.expect(t, ok)
	testing.expect_value(t, x, 100.0)
	testing.expect_value(t, y, 100.0)
	u, v, ok2 := from_top_left(x, y, 10.25, 15.5, 400, 300)
	testing.expect(t, ok2)
	testing.expect_value(t, u, 110.25)
	testing.expect_value(t, v, 215.5)
	// Edges: the bottom of the unflipped view is y = H, the top is y = 0.
	_, top, _ := to_top_left(0, 300, 0, 0, 400, 300)
	_, bottom, _ := to_top_left(0, 0, 0, 0, 400, 300)
	testing.expect_value(t, top, 0.0)
	testing.expect_value(t, bottom, 300.0)
	testing.expect(t, contains(0, 0, 400, 300))
	testing.expect(t, !contains(400, 10, 400, 300))
	testing.expect(t, !contains(10, 300, 400, 300))
	testing.expect(t, !contains(-0.25, 10, 400, 300))
}

@(test)
coordinates_outside_drag_is_not_clamped :: proc(t: ^testing.T) {
	x, y, ok := to_top_left(-50, 700, 0, 0, 400, 300)
	testing.expect(t, ok)
	testing.expect_value(t, x, -50.0)
	testing.expect_value(t, y, -400.0)
	x2, y2, ok2 := to_top_left(900, -20, 0, 0, 400, 300)
	testing.expect(t, ok2)
	testing.expect_value(t, x2, 900.0)
	testing.expect_value(t, y2, 320.0)
}

@(test)
coordinates_reject_invalid :: proc(t: ^testing.T) {
	nan := math.nan_f64()
	inf := math.inf_f64(1)
	_, _, ok := to_top_left(nan, 0, 0, 0, 400, 300)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, inf, 0, 0, 400, 300)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, nan, 0, 400, 300)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, 0, 400, 0)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, 0, -1, 300)
	testing.expect(t, !ok)
	_, _, ok = to_top_left(0, 0, 0, 0, 400, inf)
	testing.expect(t, !ok)
	// A finite operand pair whose result overflows.
	_, _, ok = to_top_left(1.0e308, 0, -1.0e308, 0, 400, 300)
	testing.expect(t, !ok)
	_, _, ok = from_top_left(nan, 0, 0, 0, 400, 300)
	testing.expect(t, !ok)
	_, _, ok = from_top_left(0, 0, 0, 0, nan, 300)
	testing.expect(t, !ok)
	_, ok2 := narrow(1.0e300)
	testing.expect(t, !ok2)
	n, ok3 := narrow(2.5)
	testing.expect(t, ok3 && n == 2.5)
}

@(test)
coordinates_ignore_backing_scale :: proc(t: ^testing.T) {
	// The mapping has no scale parameter: the same local point gives the same logical point
	// whatever the display scale is.
	m1 := Metrics{width = 400, height = 300, scale = 1, pixel_w = 400, pixel_h = 300}
	m2 := Metrics{width = 400, height = 300, scale = 2, pixel_w = 800, pixel_h = 600}
	x1, y1, _ := to_top_left(30, 40, 0, 0, m1.width, m1.height)
	x2, y2, _ := to_top_left(30, 40, 0, 0, m2.width, m2.height)
	testing.expect_value(t, x1, x2)
	testing.expect_value(t, y1, y2)
}

@(test)
modifier_flags_map :: proc(t: ^testing.T) {
	m := modifiers_from_flags((1 << 17) | (1 << 20))
	testing.expect(t, m == {.Shift, .Command})
	testing.expect(t, modifiers_from_flags(0) == {})
	all := modifiers_from_flags(0xff << 16)
	testing.expect(t, all == {.Caps_Lock, .Shift, .Control, .Option, .Command, .Numeric_Pad, .Help, .Function})
	// Unrelated low bits never become modifiers.
	testing.expect(t, modifiers_from_flags(0xffff) == {})
}

@(test)
focus_changes_are_deduplicated :: proc(t: ^testing.T) {
	f: Focus_State
	changed, active := focus_update(&f, true, false)
	testing.expect(t, !changed && !active)
	changed, active = focus_update(&f, true, true)
	testing.expect(t, changed && active)
	changed, active = focus_update(&f, true, true)
	testing.expect(t, !changed && active)
	changed, active = focus_update(&f, false, true)
	testing.expect(t, changed && !active)
	changed, active = focus_update(&f, false, false) // repeated loss
	testing.expect(t, !changed && !active)
	changed, _ = focus_update(&f, false, true)
	testing.expect(t, !changed)
}

// ---- metrics and frame decisions ------------------------------------------------

@(test)
metrics_validity :: proc(t: ^testing.T) {
	good := Metrics{width = 100.5, height = 50, scale = 2, pixel_w = 201, pixel_h = 100}
	testing.expect(t, metrics_valid(good))
	bad := good
	bad.width = 0
	testing.expect(t, !metrics_valid(bad))
	bad = good
	bad.scale = math.nan_f64()
	testing.expect(t, !metrics_valid(bad))
	bad = good
	bad.height = math.inf_f64(1)
	testing.expect(t, !metrics_valid(bad))
	bad = good
	bad.pixel_h = 0
	testing.expect(t, !metrics_valid(bad))
	// Rounding: 100.5 x 2 = 201 exactly, but projection uses the actual pixels.
	testing.expect(t, !metrics_same(good, Metrics{width = 100.5, height = 50, scale = 2, pixel_w = 200, pixel_h = 100}))
	_, _, ok := pixel_extent(0.5, 10)
	testing.expect(t, !ok)
	pw, ph, ok2 := pixel_extent(1600.4, 1200)
	testing.expect(t, ok2 && pw == 1600 && ph == 1200)
	_, _, ok = pixel_extent(math.nan_f64(), 10)
	testing.expect(t, !ok)
}

@(test)
frame_decisions :: proc(t: ^testing.T) {
	ok := Frame_Probe {
		has_pass       = true,
		has_drawable   = true,
		has_texture    = true,
		attach_matches = true,
		tex_w          = 100,
		tex_h          = 100,
		device_ok      = true,
		format_ok      = true,
		samples_ok     = true,
		logical_ok     = true,
	}
	testing.expect_value(t, frame_decide(ok), Frame_Decision.Draw)
	p := ok
	p.has_pass = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.has_drawable = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.has_texture = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.attach_matches = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.tex_w = 0
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.stale = true
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	p = ok
	p.logical_ok = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Skip)
	// Incompatible device, format or sample count is a contract violation.
	p = ok
	p.device_ok = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Fail)
	p = ok
	p.format_ok = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Fail)
	p = ok
	p.samples_ok = false
	testing.expect_value(t, frame_decide(p), Frame_Decision.Fail)
}

// ---- GPU accounting -------------------------------------------------------------

@(test)
gpu_accounting_claims_first_diagnostic :: proc(t: ^testing.T) {
	s: Gpu_Stats
	testing.expect(t, counter_inc(&s.submitted))
	testing.expect(t, counter_inc(&s.submitted))
	snap := gpu_stats_snapshot(&s)
	testing.expect(t, !snap.settled && snap.submitted == 2)
	gpu_record(&s, false, "first")
	gpu_record(&s, true, "")
	snap = gpu_stats_snapshot(&s)
	testing.expect(t, snap.finished == 2 && snap.completed == 1 && snap.failed == 1)
	testing.expect(t, !snap.settled) // a failure never settles successfully
	buf: [DIAG_CAPACITY]u8
	n := gpu_error_text(&s, buf[:])
	testing.expect_value(t, string(buf[:n]), "first")
	// A second failure keeps the first diagnostic.
	gpu_record(&s, false, "second")
	n = gpu_error_text(&s, buf[:])
	testing.expect_value(t, string(buf[:n]), "first")
}

@(test)
gpu_snapshot_requires_all_completed :: proc(t: ^testing.T) {
	s: Gpu_Stats
	counter_inc(&s.submitted)
	testing.expect(t, gpu_outstanding(&s))
	gpu_record(&s, true, "")
	snap := gpu_stats_snapshot(&s)
	testing.expect(t, snap.settled && snap.submitted == 1 && snap.completed == 1)
	testing.expect(t, !gpu_outstanding(&s))
}

@(test)
gpu_counter_never_wraps :: proc(t: ^testing.T) {
	v: u32 = max(u32) - 1
	testing.expect(t, counter_inc(&v))
	testing.expect_value(t, v, max(u32))
	testing.expect(t, !counter_inc(&v))
	testing.expect_value(t, v, max(u32))
}

@(test)
gpu_long_diagnostic_is_bounded :: proc(t: ^testing.T) {
	s: Gpu_Stats
	long: [400]u8
	for i in 0 ..< len(long) {
		long[i] = 'x'
	}
	gpu_record(&s, false, string(long[:]))
	buf: [DIAG_CAPACITY]u8
	testing.expect_value(t, gpu_error_text(&s, buf[:]), DIAG_CAPACITY)
	small: [8]u8
	testing.expect_value(t, gpu_error_text(&s, small[:]), 8)
}

// ---- configuration and preflight -------------------------------------------------

@(test)
config_validation :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	good := test_config(&f)
	h := probe_hooks()
	testing.expect(t, config_valid(good, h))
	panel := good
	panel.utility_panel = true
	panel.activate = false
	testing.expect(t, config_valid(panel, h))
	panel.activate = true
	testing.expect(t, !config_valid(panel, h))
	panel.activate = false
	panel.nonactivating = true
	testing.expect(t, !config_valid(panel, h))
	panel.utility_panel = false
	testing.expect(t, config_valid(panel, h))

	bad := good
	bad.width = math.nan_f64()
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.height = 0
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.width = math.inf_f64(1)
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_width = -1
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_height = -1
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_width = math.nan_f64()
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_height = math.inf_f64(1)
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_width = good.width + 1
	testing.expect(t, !config_valid(bad, h))
	bad = good
	bad.min_height = good.height + 1
	testing.expect(t, !config_valid(bad, h))
	ok_min := good
	ok_min.min_width = 320
	ok_min.min_height = 240
	testing.expect(t, config_valid(ok_min, h))
	ok_min.min_width = good.width
	ok_min.min_height = good.height
	testing.expect(t, config_valid(ok_min, h))
	bad = good
	bad.key_mode = .Text_Client
	testing.expect(t, !config_valid(bad, h))
	hh := h
	hh.draw = nil
	testing.expect(t, !config_valid(good, hh))
	hh = h
	hh.init = nil // init and close are a pair
	testing.expect(t, !config_valid(good, hh))
	hh = h
	hh.close = nil
	testing.expect(t, !config_valid(good, hh))
	hh = h
	hh.init = nil
	hh.close = nil // both absent: no-op defaults
	testing.expect(t, config_valid(good, hh))

	// Nothing is acquired and no native call is made for an invalid config.
	bad = good
	bad.width = -1
	p := Probe{}
	res := run_session(bad, h, &p)
	testing.expect_value(t, res.failure, Failure.Bad_Config)
	testing.expect_value(t, len(f.ledger), 0)
	testing.expect_value(t, p.inits + p.closes, 0)
}

@(test)
preflight_failures_precede_acquisition :: proc(t: ^testing.T) {
	for pf in ([?]Failure{.Not_Main_Thread, .Nested_Run}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.preflight_fail = pf
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, pf)
		testing.expect_value(t, f.counts[.Acquire], 0)
		testing.expect_value(t, f.counts[.Release], 0)
		testing.expect_value(t, f.counts[.Run_Loop], 0)
		testing.expect_value(t, p.closes, 0)
	}
}

@(test)
nested_run_is_refused_and_flag_is_released :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.loop_script = script_close
	p := Probe{nested = true, nested_cfg = test_config(&f)}
	res := run(test_config(&f), probe_hooks(), &p)
	testing.expect(t, result_ok(res))
	testing.expect_value(t, p.nested_result.failure, Failure.Nested_Run)
	// The refused inner run acquired nothing: exactly one set of resources was used.
	testing.expect_value(t, f.counts[.Acquire], 5)
	testing.expect_value(t, f.counts[.Release], 5)
	// A later sequential run works with fresh state.
	p2 := Probe{}
	res2 := run(test_config(&f), probe_hooks(), &p2)
	testing.expect(t, result_ok(res2))
	testing.expect_value(t, p2.inits, 1)
	testing.expect_value(t, p2.closes, 1)
}

// ---- lifecycle ---------------------------------------------------------------------

@(test)
full_session_orders_acquire_and_release :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.complete_on_commit = 1
	f.loop_script = script_cycle_then_close
	p := Probe{}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect(t, result_ok(res))
	testing.expect_value(t, res.reason, Reason.Requested)
	testing.expect_value(t, res.gpu.submitted, u32(1))
	testing.expect(t, res.gpu.settled)
	testing.expect_value(t, p.inits, 1)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, p.last_reason, Reason.Requested)
	testing.expect_value(t, p.resizes, 1)
	testing.expect_value(t, p.draws, 1)
	testing.expect_value(t, f.counts[.Loop_Stop], 1)
	testing.expect_value(t, f.counts[.Loop_Wake], 1)
	testing.expect_value(t, f.counts[.Frame_Commit], 1)

	// Acquisition order, then front, then the loop.
	acquired: [5]Slot
	n := 0
	for e in f.ledger {
		if e.op == .Acquire {
			acquired[n] = e.slot
			n += 1
		}
	}
	testing.expect(t, acquired == [5]Slot{.Renderer, .Block, .View, .Delegates, .Timer})
	testing.expect(t, index_of(&f, .Front) > last_index_of(&f, .Acquire))
	testing.expect(t, index_of(&f, .Run_Loop) > index_of(&f, .Front))
	// Detach precedes every release; release order is the reverse of acquisition.
	testing.expect(t, index_of(&f, .Detach) > index_of(&f, .Run_Loop))
	testing.expect(t, index_of(&f, .Detach) < index_of(&f, .Release))
	testing.expect(t, index_of(&f, .Close_Native) < index_of(&f, .Release))
	order, rn := release_order(&f)
	testing.expect_value(t, rn, 5)
	testing.expect(t, order == [5]Slot{.Timer, .Delegates, .View, .Block, .Renderer})
}

@(test)
startup_failure_at_each_slot_releases_only_the_acquired_prefix :: proc(t: ^testing.T) {
	expected := [Slot]Failure {
		.Renderer  = .Renderer,
		.Block     = .Block,
		.View      = .View,
		.Delegates = .Delegate,
		.Timer     = .Timer,
	}
	for slot in Slot {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_acquire = true
		f.fail_slot = slot
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, expected[slot])
		testing.expect(t, !result_ok(res))
		testing.expect_value(t, f.counts[.Acquire], int(slot))
		testing.expect_value(t, f.counts[.Release], int(slot))
		testing.expect_value(t, f.counts[.Run_Loop], 0) // no run on early stop
		testing.expect_value(t, f.counts[.Loop_Stop], 0)
		testing.expect_value(t, f.counts[.Loop_Wake], 0)
		testing.expect_value(t, p.inits, 0)
		testing.expect_value(t, p.closes, 0) // no close if init was never entered
		testing.expect_value(t, f.counts[.Detach], 1)
		// The native window is closed only when the view slot was acquired.
		testing.expect_value(t, f.counts[.Close_Native], 1 if slot > .View else 0)
		order, n := release_order(&f)
		testing.expect_value(t, n, int(slot))
		for i in 0 ..< n {
			testing.expect_value(t, order[i], Slot(int(slot) - 1 - i))
		}
	}
}

@(test)
init_rejection_still_pairs_with_close :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{reject_init = true}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect_value(t, res.failure, Failure.Init_Rejected)
	testing.expect_value(t, p.inits, 1)
	testing.expect_value(t, p.closes, 1) // exactly once, including a false return
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, f.counts[.Release], 5)
	testing.expect_value(t, f.counts[.Front], 0)
}

@(test)
close_inside_init_skips_the_loop :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{close_in = .Init}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect(t, result_ok(res))
	testing.expect_value(t, res.reason, Reason.Requested)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, f.counts[.Run_Loop], 0)
	testing.expect_value(t, f.counts[.Loop_Stop], 0) // no loop, so no stop or wake
	testing.expect_value(t, f.counts[.Loop_Wake], 0)
	testing.expect_value(t, f.counts[.Release], 5)
}

@(test)
native_front_sample_and_wake_failures :: proc(t: ^testing.T) {
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_front = true
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, Failure.Front)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, f.counts[.Run_Loop], 0)
	}
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_sample = true
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, Failure.Metrics)
		testing.expect_value(t, f.counts[.Run_Loop], 0)
	}
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.metrics.pixel_w = 0 // sampled metrics must be representable and positive
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, Failure.Metrics)
	}
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_prepare = true // wake event creation is checked before run
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, Failure.Wake)
		testing.expect_value(t, f.counts[.Run_Loop], 0)
		testing.expect_value(t, f.counts[.Loop_Stop], 0)
		testing.expect_value(t, p.closes, 1)
	}
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_wake = true
		f.loop_script = script_close
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect_value(t, res.failure, Failure.Wake)
		testing.expect_value(t, f.counts[.Loop_Wake], 1)
		testing.expect_value(t, p.closes, 1)
	}
}

@(test)
unexpected_loop_exit_is_a_failure :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{} // the loop returns without any recorded stop
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect_value(t, res.failure, Failure.Loop_Exited)
	testing.expect_value(t, f.counts[.Loop_Stop], 0) // the loop had already returned
	testing.expect_value(t, f.counts[.Loop_Wake], 0)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, f.counts[.Release], 5)
}

@(test)
close_from_each_callback_stops_delivery :: proc(t: ^testing.T) {
	for at in ([?]Close_In{.Resize, .Pointer, .Scroll, .Key, .Focus, .Draw}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Probe{close_in = at}
		w: Window
		testing.expect(t, window_begin(&w, test_config(&f), probe_hooks(), &p, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		p.close_in = .None // the initial resize happens during go-live
		testing.expect(t, window_enter_init(&w))
		p.close_in = at
		testing.expect(t, window_loop_begin(&w))
		switch at {
		case .Resize:
			f.metrics.width = 700
			f.metrics.pixel_w = 1400
			testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Abandoned)
			testing.expect_value(t, p.draws, 0)
		case .Pointer:
			testing.expect(t, window_deliver_pointer(&w, Pointer{kind = .Down}))
		case .Scroll:
			testing.expect(t, window_deliver_scroll(&w, Scroll{}))
		case .Key:
			_, delivered := window_deliver_key(&w, Key{kind = .Down})
			testing.expect(t, delivered)
		case .Focus:
			testing.expect(t, window_deliver_focus(&w, true))
		case .Draw:
			testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Abandoned)
			testing.expect_value(t, f.counts[.Frame_Commit], 0) // close in draw prevents the commit
			testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0))
		case .None, .Init:
		}
		testing.expect(t, w.stopped)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		// No ordinary callback after stop, including a synthetic blur.
		before := p.pointers + p.scrolls + p.keys + p.focuses + p.draws
		testing.expect(t, !window_deliver_pointer(&w, Pointer{}))
		testing.expect(t, !window_deliver_scroll(&w, Scroll{}))
		testing.expect(t, !window_deliver_focus(&w, false))
		_, delivered2 := window_deliver_key(&w, Key{})
		testing.expect(t, !delivered2)
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle)
		testing.expect_value(t, p.pointers + p.scrolls + p.keys + p.focuses + p.draws, before)
		// A second stop is a no-op: at most one stop and one wake.
		window_request_close(&w)
		window_native_closed(&w)
		testing.expect_value(t, w.stop_count, 1)
		testing.expect_value(t, w.wake_count, 1)
		window_loop_end(&w)
		testing.expect(t, finish(&w))
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, w.failure, Failure.None)
	}
}

@(test)
duplicate_native_close_is_not_closed_twice :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.loop_script = script_double_native_close
	p := Probe{}
	res := run_session(test_config(&f), probe_hooks(), &p)
	testing.expect(t, result_ok(res))
	testing.expect_value(t, res.reason, Reason.Native_Closed)
	testing.expect_value(t, f.counts[.Loop_Stop], 1)
	testing.expect_value(t, f.counts[.Loop_Wake], 1)
	testing.expect_value(t, f.counts[.Close_Native], 0) // already closed by AppKit
	testing.expect_value(t, p.closes, 1)
}

@(test)
sequential_sessions_use_fresh_state :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.loop_script = script_close
	for _ in 0 ..< 3 {
		clear(&f.ledger)
		f.counts = {}
		p := Probe{}
		res := run_session(test_config(&f), probe_hooks(), &p)
		testing.expect(t, result_ok(res))
		testing.expect_value(t, p.inits, 1)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, f.counts[.Acquire], 5)
		testing.expect_value(t, f.counts[.Release], 5)
	}
}

@(test)
cleanup_is_idempotent_and_never_double_releases :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect(t, finish(&w))
	testing.expect(t, window_cleanup(&w))
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, f.counts[.Release], 5)
	testing.expect_value(t, w.double_release, 0)
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, w.phase, Phase.Closed)
	testing.expect(t, !w.dirty)
	// Stale input after cleanup is rejected.
	testing.expect(t, !window_deliver_pointer(&w, Pointer{}))
	request_display(&w)
	testing.expect(t, !w.dirty)
}

@(test)
cleanup_is_refused_before_drain_or_during_a_callback :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect(t, !window_cleanup(&w)) // still Live
	testing.expect(t, !window_unwind_begin(&w)) // not stopping
	window_request_close(&w)
	p.quiet_window = &w
	w.depth = 1 // a callback is still active
	testing.expect(t, !window_unwind_begin(&w))
	testing.expect_value(t, p.quiet, 0)
	w.depth = 0
	testing.expect(t, window_unwind_begin(&w))
	testing.expect_value(t, p.quiet, 1)
	testing.expect(t,p.guarded_detach)
	w.depth = 1
	testing.expect(t, !window_cleanup(&w))
	w.depth = 0
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, f.counts[.Release], 5)
}

// ---- frames ------------------------------------------------------------------------

@(test)
frame_cycle_submits_once_and_does_not_redraw_clean :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect(t, w.dirty)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(1))
	testing.expect_value(t, p.last_frame.sequence, u32(1))
	testing.expect(t, p.last_frame.metrics.pixel_w == 1600)
	testing.expect(t, !w.dirty) // consumed
	begins := f.counts[.Frame_Begin]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Idle) // never redraw clean
	testing.expect_value(t, f.counts[.Frame_Begin], begins)
	testing.expect_value(t, p.draws, 1)
	request_display(&w)
	testing.expect(t, w.dirty)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.last_frame.sequence, u32(2))
	testing.expect(t, finish(&w) == false) // two submissions are still outstanding
	fake_complete(&w, true)
	fake_complete(&w, true)
	testing.expect(t, window_cleanup(&w))
	testing.expect(t, gpu_snapshot(&w).settled)
}

@(test)
skipped_frames_retain_the_dirty_request :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	f.decision = .Skip // nil pass, drawable or texture, zero extent, stale attachment
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, w.dirty)
	testing.expect_value(t, p.draws, 0)
	testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0)) // skips never submit
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped) // retried
	f.decision = .Draw
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !w.dirty)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

@(test)
invalid_frame_metrics_skip_instead_of_drawing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	f.metrics.pixel_h = 0 // collapsed view
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, w.dirty)
	testing.expect_value(t, p.draws, 0)
	f.metrics.width = math.nan_f64()
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	f.metrics = DEFAULT_METRICS
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

@(test)
contract_violation_fails_the_run_without_submission :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	f.decision = .Fail
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
	testing.expect_value(t, w.failure, Failure.Frame_Contract)
	testing.expect(t, w.stopped)
	testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0))
	testing.expect(t, finish(&w))
	testing.expect_value(t, p.closes, 1)
}

@(test)
rejected_and_unpresentable_frames_are_abandoned :: proc(t: ^testing.T) {
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		p := Probe{draw_fails = true}
		w: Window
		testing.expect(t, go_live(&w, &f, &p))
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
		testing.expect_value(t, w.failure, Failure.Draw_Rejected)
		testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0))
		testing.expect_value(t, f.counts[.Frame_Attach], 0)
		testing.expect(t, f.counts[.Frame_Abandon] >= 1)
		testing.expect(t, finish(&w))
	}
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.fail_attach = true
		p := Probe{}
		w: Window
		testing.expect(t, go_live(&w, &f, &p))
		testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Failed)
		testing.expect_value(t, w.failure, Failure.Command_Buffer)
		testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0))
		testing.expect_value(t, f.counts[.Frame_Commit], 0)
		testing.expect(t, finish(&w))
	}
}

@(test)
equal_geometry_revalidates_only_the_sampled_frame :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	initial := p.last_metrics
	window_geometry_changed(&w)

	// Missing or invalid drawable data cannot confirm the old dimensions.
	f.decision = .Skip
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, w.dirty && w.metrics_stale)
	f.decision = .Draw
	f.metrics.pixel_w = 0
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
	testing.expect(t, w.dirty && w.metrics_stale && p.draws == 0)

	// An equal sample resolves the original notification before host draw.
	// A later notification inside that draw still requires another sample.
	f.metrics = DEFAULT_METRICS
	p.geometry_in_draw = true
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !p.stale_at_draw)
	testing.expect(t, w.dirty && w.metrics_stale)
	fake_complete(&w, true)
	p.geometry_in_draw = false
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !p.stale_at_draw && !w.metrics_stale && !w.dirty)
	testing.expect_value(t, p.resizes, 1)
	testing.expect_value(t, p.draws, 2)
	testing.expect_value(t, p.last_frame.metrics.revision, initial.revision)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

@(test)
resize_and_scale_changes_publish_before_drawing :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, p.resizes, 1) // initial valid size before the first draw
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.resizes, 1) // unchanged geometry: no duplicate callback

	// Size change.
	f.metrics = Metrics{width = 900.5, height = 600, scale = 2, pixel_w = 1801, pixel_h = 1200}
	window_geometry_changed(&w)
	testing.expect(t, w.dirty && w.metrics_stale)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.resizes, 2)
	testing.expect_value(t, p.last_metrics.pixel_w, 1801)
	testing.expect_value(t, p.last_frame.metrics.pixel_w, 1801)
	testing.expect(t, !w.metrics_stale)

	// Scale-only change (screen transition) with the same logical size.
	f.metrics.scale = 1
	f.metrics.pixel_w = 900
	f.metrics.pixel_h = 600
	window_geometry_changed(&w)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.resizes, 3)
	testing.expect_value(t, p.last_metrics.scale, 1.0)
	testing.expect_value(t, p.last_metrics.width, 900.5)
	testing.expect(t, p.last_metrics.revision > 0)

	// Actual pixels win over width x scale after rounding.
	f.metrics.pixel_w = 899
	window_geometry_changed(&w)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect_value(t, p.last_frame.metrics.pixel_w, 899)

	fake_complete(&w, true)
	fake_complete(&w, true)
	fake_complete(&w, true)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

@(test)
invalidation_inside_draw_survives_and_defers_display :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{invalidate_in_draw = true}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	displays := f.counts[.Display]
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, w.dirty) // the request made during draw was not lost
	testing.expect_value(t, f.counts[.Display], displays + 1) // deferred until dispatch returned
	p.invalidate_in_draw = false
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !w.dirty)
	fake_complete(&w, true)
	fake_complete(&w, true)
	testing.expect(t, finish(&w))
}

@(test)
pointer_events_reach_the_host_and_requests_defer_inside_dispatch :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	fake_complete(&w, true)
	for kind in Pointer_Kind {
		testing.expect(t, window_deliver_pointer(&w, Pointer{kind = kind, x = -3.5, y = 700.25, click_count = 2}))
		testing.expect_value(t, p.last_pointer.kind, kind)
		testing.expect_value(t, p.last_pointer.x, -3.5) // outside points are never discarded
		testing.expect_value(t, p.last_pointer.y, 700.25)
	}
	testing.expect_value(t, p.pointers, len(Pointer_Kind))
	// An unconsumed key reports not consumed so the caller forwards it once.
	consumed, delivered := window_deliver_key(&w, Key{kind = .Down, key_code = 12})
	testing.expect(t, delivered && !consumed)
	p.consume_key = true
	consumed, delivered = window_deliver_key(&w, Key{kind = .Flags_Changed})
	testing.expect(t, delivered && consumed)
	testing.expect(t, finish(&w))
}

// ---- GPU completion and drain ----------------------------------------------------------

@(test)
immediate_completion_during_commit_is_accounted :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	f.complete_on_commit = 1
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	snap := gpu_snapshot(&w)
	testing.expect(t, snap.settled && snap.submitted == 1 && snap.completed == 1)
	testing.expect(t, finish(&w))
}

@(test)
two_out_of_order_completions_settle_only_when_both_finish :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	request_display(&w)
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	snap := gpu_snapshot(&w)
	testing.expect(t, snap.submitted == 2 && snap.finished == 0 && !snap.settled)
	fake_complete(&w, true) // whichever finishes first: a total count cannot name a frame
	snap = gpu_snapshot(&w)
	testing.expect(t, snap.finished == 1 && !snap.settled)
	testing.expect(t, gpu_outstanding(&w.gpu))
	fake_complete(&w, true)
	snap = gpu_snapshot(&w)
	testing.expect(t, snap.finished == 2 && snap.settled)
	testing.expect(t, finish(&w))
}

@(test)
drain_timeout_is_sticky_and_late_completion_is_safe :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	window_request_close(&w)
	testing.expect(t, window_unwind_begin(&w))
	testing.expect_value(t, w.phase, Phase.Draining)
	testing.expect(t, !window_drain_done(&w))
	testing.expect_value(t, p.quiet, 1)
	testing.expect_value(t, p.closes, 0)
	testing.expect(t, !window_unwind_begin(&w))
	testing.expect(t, !window_cleanup(&w)) // never destroy GPU-dependent state with work outstanding
	testing.expect_value(t, f.counts[.Release], 0)
	window_drain_timeout(&w)
	testing.expect(t, w.drain_timed_out)
	testing.expect_value(t, w.failure, Failure.Drain_Timeout)
	testing.expect(t, !window_cleanup(&w)) // resources stay retained after the timeout
	testing.expect_value(t, f.counts[.Release], 0)
	testing.expect_value(t, p.quiet, 1)
	testing.expect_value(t, p.closes, 0)
	fake_complete(&w, true) // late completion
	testing.expect(t, window_drain_done(&w))
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, f.counts[.Release], 5)
	testing.expect_value(t, w.failure, Failure.Drain_Timeout) // failure never clears
	res := window_result(&w)
	testing.expect(t, !result_ok(res))
	testing.expect_value(t, p.closes, 1)
}

@(test)
failure_on_the_last_completion_is_reported_after_the_barrier :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	window_request_close(&w)
	testing.expect(t, window_unwind_begin(&w))
	fake_complete(&w, false)
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, w.failure, Failure.Gpu) // checked again after the barrier
	res := window_result(&w)
	testing.expect(t, !result_ok(res))
	testing.expect_value(t, res.gpu.failed, u32(1))
	testing.expect_value(t, result_diag(&res), "fake GPU error")
}

@(test)
async_gpu_failure_is_found_by_the_health_poll_while_clean :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
	testing.expect(t, !w.dirty) // clean: nothing is drawing
	window_poll(&w)
	testing.expect_value(t, w.failure, Failure.None)
	fake_complete(&w, false)
	window_poll(&w)
	testing.expect_value(t, w.failure, Failure.Gpu)
	testing.expect(t, w.stopped)
	testing.expect_value(t, w.phase, Phase.Stopping)
	window_poll(&w) // repeated polls are harmless
	testing.expect_value(t, w.stop_count, 0) // no loop was entered
	testing.expect(t, finish(&w))
}

@(test)
failure_text_is_bounded_and_first_failure_wins :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	p := Probe{}
	w: Window
	testing.expect(t, go_live(&w, &f, &p))
	long: [600]u8
	for i in 0 ..< len(long) {
		long[i] = 'y'
	}
	window_fail(&w, .Front, string(long[:]))
	window_fail(&w, .Gpu, "later")
	testing.expect_value(t, w.failure, Failure.Front)
	testing.expect_value(t, w.diag_len, DIAG_CAPACITY)
	window_request_close(&w) // the first error is preserved when close was already requested
	testing.expect_value(t, w.failure, Failure.Front)
	testing.expect(t, finish(&w))
	res := window_result(&w)
	testing.expect_value(t, res.diag_len, DIAG_CAPACITY)
}

// ---- registered classes -------------------------------------------------------------------

stub_key_down_count: int

stub_key_down :: proc "c" (self: ^NS.Object, _: NS.SEL, event: rawptr) {
	stub_key_down_count += 1
}

stub_accepts_first_responder :: proc "c" (self: ^NS.Object, _: NS.SEL) -> bool {
	return true
}

// Stands in for ime.install: claims both selectors and the protocol.
stub_claiming_installer :: proc(cls: NS.Class) -> bool {
	ok := bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("keyDown:"), auto_cast stub_key_down, "v@:@"))
	ok = bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("acceptsFirstResponder"), auto_cast stub_accepts_first_responder, "B@:")) && ok
	proto := objc_getProtocol("NSTextInputClient")
	return proto != nil && class_addProtocol(cls, proto) && ok
}

// Claims only one selector: not a complete text client.
stub_partial_installer :: proc(cls: NS.Class) -> bool {
	return bool(ObjC.class_addMethod(cls, intrinsics.objc_find_selector("keyDown:"), auto_cast stub_key_down, "v@:@"))
}

@(test)
text_client_class_has_exactly_one_key_down_dispatch :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	cls, err := build_view_class(.Text_Client, stub_claiming_installer, "GekkoTestTextClientView")
	testing.expect_value(t, err, Class_Error.None)
	testing.expect(t, cls != nil)
	if cls == nil {
		return
	}
	// A disposable instance (never initialized as an MTKView, so no GPU is needed).
	obj := ObjC.class_createInstance(cls, 0)
	testing.expect(t, obj != nil)
	stub_key_down_count = 0
	intrinsics.objc_send(nil, (^MTK.View)(obj), "keyDown:", (rawptr)(nil))
	testing.expect_value(t, stub_key_down_count, 1) // only the adapter interprets key-down, once
	accepts := intrinsics.objc_send(bool, (^MTK.View)(obj), "acceptsFirstResponder")
	testing.expect(t, accepts)
	testing.expect(t, bound_window(obj) == nil) // unbound instances are inert
	ObjC.object_dispose(obj)
}

@(test)
class_collisions_and_incomplete_installers_are_rejected_unregistered :: proc(t: ^testing.T) {
	// Normal mode: the library owns keyDown: and acceptsFirstResponder, so a claiming
	// extension collides and the pair is disposed.
	cls, err := build_view_class(.Normal, stub_claiming_installer, "GekkoTestCollisionView")
	testing.expect_value(t, err, Class_Error.Installer)
	testing.expect(t, cls == nil)
	testing.expect(t, ObjC.objc_lookUpClass("GekkoTestCollisionView") == nil)
	// Text-client mode requires the installer to claim both selectors and the protocol.
	cls, err = build_view_class(.Text_Client, nil, "GekkoTestNoInstallerView")
	testing.expect_value(t, err, Class_Error.Verify)
	testing.expect(t, cls == nil)
	testing.expect(t, ObjC.objc_lookUpClass("GekkoTestNoInstallerView") == nil)
	cls, err = build_view_class(.Text_Client, stub_partial_installer, "GekkoTestPartialView")
	testing.expect_value(t, err, Class_Error.Verify)
	testing.expect(t, cls == nil)
	testing.expect(t, ObjC.objc_lookUpClass("GekkoTestPartialView") == nil)
}

@(test)
normal_class_binds_one_to_one_and_detached_is_inert :: proc(t: ^testing.T) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	cls, err := build_view_class(.Normal, nil, "GekkoTestNormalView")
	testing.expect_value(t, err, Class_Error.None)
	if cls == nil {
		return
	}
	obj := ObjC.class_createInstance(cls, 0)
	testing.expect(t, obj != nil)
	accepts := intrinsics.objc_send(bool, (^MTK.View)(obj), "acceptsFirstResponder")
	testing.expect(t, accepts)
	testing.expect(t, class_getInstanceMethod(cls, intrinsics.objc_find_selector("keyDown:")) != nil)

	w: Window
	w.native_state.view = (^MTK.View)(obj)
	testing.expect(t, bound_window(obj) == nil)
	testing.expect(t, bind_view(obj, &w))
	testing.expect(t, !bind_view(obj, &w)) // one to one
	testing.expect(t, bound_window(obj) == nil) // binding is not live until the session says so
	w.native_state.bound = true
	testing.expect(t, bound_window(obj) == &w)
	other: Window
	other.native_state.view = nil
	other.native_state.bound = true
	// A session that does not own this view is rejected.
	slot := slot_for(obj, VIEW_IVAR)
	testing.expect(t, slot != nil)
	slot^ = &other
	testing.expect(t, bound_window(obj) == nil)
	slot^ = &w
	w.native_state.bound = false // detached: stale bindings are rejected
	testing.expect(t, bound_window(obj) == nil)
	unbind_view(obj)
	testing.expect(t, bound_window(obj) == nil)
	ObjC.object_dispose(obj)
}

@(test)
class_cache_reuses_registered_classes :: proc(t: ^testing.T) {
	a, ea := view_class_for(.Normal, nil)
	b, eb := view_class_for(.Normal, nil)
	testing.expect_value(t, ea, Class_Error.None)
	testing.expect_value(t, eb, Class_Error.None)
	testing.expect(t, a != nil && a == b)
	testing.expect(t, registered_class_count() >= 1)
	d1 := window_delegate_class()
	d2 := window_delegate_class()
	testing.expect(t, d1 != nil && d1 == d2)
}

@(test)
ordinary_disposition_observes_commit_before_close :: proc(t: ^testing.T) {
	for abandon in ([2]bool{false,true}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		w: Window
		s: Disposition_State
		s.w,s.abandon = &w,abandon
		h := Hooks{}
		h.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
			state := (^Disposition_State)(user)
			// The fake backend never invokes the borrowed identity.
			block := (^NS.Block)(user)
			if on_frame_completion(w,nil) || !on_frame_completion(w,block) ||
			   on_frame_completion(w,block) || w.frame_completion != block {return false}
			if state.abandon {request_close(w)}
			return true
		}
		h.disposition = proc(user: rawptr, sequence: u32, committed: bool) {
			state := (^Disposition_State)(user)
			win := state.w
			state.calls += 1
			state.valid = win.frame_completion == nil && !on_frame_completion(win,(^NS.Block)(user)) &&
			              sequence == 1 && committed == !state.abandon && win.in_draw &&
			              win.depth > 0 && win.draw_depth == 0 && win.stopped == state.abandon &&
			              gpu_snapshot(win).submitted == (1 if committed else 0)
			request_close(win)
		}
		if !testing.expect(t,window_begin(&w,test_config(&f),h,&s,&f.b)) {return}
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		if !testing.expect(t,window_enter_init(&w)) {return}
		result := window_frame_cycle(&w)
		testing.expect(t,result == (.Abandoned if abandon else .Submitted))
		testing.expect(t,s.calls == 1 && s.valid && w.stopped)
		if !abandon {fake_complete(&w,true)}
		testing.expect(t,finish(&w) && s.calls == 1)
	}
}

Disposition_State :: struct {w: ^Window, abandon, valid: bool, calls: int}

// Capture must not change which native window modes are valid.
@(test)
capture_config_window_modes :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 cfg := test_config(&f)
 cfg.activate = false
 capture_modes := [2]bool{false, true}
 for capture in capture_modes {
  cfg.capture_drawable = capture
  cfg.utility_panel = false
  cfg.nonactivating = false
  testing.expect(t, config_valid(cfg, probe_hooks()))
  cfg.nonactivating = true
  testing.expect(t, config_valid(cfg, probe_hooks()))
  cfg.utility_panel = true
  testing.expect(t, !config_valid(cfg, probe_hooks()))
  cfg.nonactivating = false
  testing.expect(t, config_valid(cfg, probe_hooks()))
  cfg.activate = true
  testing.expect(t, !config_valid(cfg, probe_hooks()))
  cfg.activate = false
 }
}

@(test)
focus_accessors_preserve_marks_while_window_is_key :: proc(t: ^testing.T) {
	testing.expect_value(t, focus_state(nil), Focus_State{})
	testing.expect(t, !key_lost(nil))
	w: Window
	for key in ([2]bool{false, true}) {
		for responder in ([2]bool{false, true}) {
			focus_seed(&w, key, responder)
			testing.expect_value(t, focus_state(&w), Focus_State{key, responder, key && responder})
			testing.expect_value(t, key_lost(&w), !key)
		}
	}
}
