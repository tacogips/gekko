#+build darwin
package main

// Independent public consumer of window/fixture. Opens a disposable
// ordinary 320x180 point window through window.run, installs the
// fixture tick in init, encodes deterministic content in draw, and
// forwards every frame and the close hook to the fixture. It first
// requests the window's actual scale, then attempts the other scale;
// each transaction must reach Ready and verified restoration, or an
// explicit Unavailable with a fresh verified recovery presentation at
// the original scale. A missing scale is reported separately and never
// claimed as tested. Prints FIXTURE_CONSUMER_OK only after orderly
// close, a successful window result and a settled GPU, counting only
// distinct witnessed Ready presentations.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import fx "../"
import gm "../../../metal"
import win "../../"
import MTL "vendor:darwin/Metal"

CONSUMER_BUDGET :: 120 * time.Second
WATCHDOG_BUDGET :: 180 * time.Second
WIN_W :: 320.0
WIN_H :: 180.0

Stage :: enum {
	Want_First,
	In_First,
	Want_Second,
	In_Second,
	Closing,
	Done,
}

App :: struct {
	fixture:       fx.Fixture,
	w:             ^win.Window,
	stage:         Stage,
	frames:        int,
	last_seq:      u32,
	started:       time.Time,
	failed:        bool,
	closes:        int,
	current_scale: i64, // requested scale of the active transaction
	actual_scale:  i64, // decoded from the first settled publication
	counted:       [3]bool,
	presented:     int,
	restored:      int,
	terminal:      [3]fx.Report,
	has_terminal:  [3]bool,
	missing:       [3]bool,
	ready_actual:  [3]i64,
	ready_w:       [3]i64,
	ready_h:       [3]i64,
	ready_pw:      [3]i64,
	ready_ph:      [3]i64,
	stable_rev:    u64,
	stable_count:  int,
}

app: App
watchdog_cancel: u32

fail :: proc(msg: string) {
	if !app.failed {
		fmt.eprintln("fixture consumer:", msg)
	}
	app.failed = true
	if app.w != nil && app.stage != .Closing && app.stage != .Done {
		app.stage = .Closing
		win.request_close(app.w)
	}
}

watchdog :: proc() {
	start := time.now()
	for sync.atomic_load(&watchdog_cancel) == 0 {
		if time.since(start) > WATCHDOG_BUDGET {
			fmt.eprintln("fixture consumer: process deadline exceeded")
			os.exit(1)
		}
		time.sleep(50 * time.Millisecond)
	}
}

// ---- hooks ---------------------------------------------------------------------

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	a := (^App)(user)
	a.w = w
	a.started = time.now()
	if !fx.install_tick(&a.fixture, w, on_tick, a) {
		fmt.eprintln("fixture consumer: tick installation failed")
		return false
	}
	return true
}

h_resize :: proc(w: ^win.Window, user: rawptr, m: win.Metrics) {
}

h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	a := (^App)(user)
	m := f.metrics
	full := gm.Rect{0, 0, m.width, m.height}
	// Deterministic content; the color encodes the observed scale so a
	// stale-scale draw is visibly distinct in capture.
	accent := [4]f32{0.85, 0.35, 0.30, 1}
	if m.scale > 1.5 {
		accent = {0.30, 0.55, 0.85, 1}
	}
	quads := [?]gm.Quad {
		{bounds = gm.Rect{0, 0, m.width, m.height}, clip = full, rgba = {0.12, 0.14, 0.20, 1}},
		{bounds = gm.Rect{24, 24, m.width - 48, m.height - 48}, clip = full, rgba = accent},
	}
	ok, err := gm.encode_quads(f.renderer, f.command_buffer, f.pass, m.width, m.height, quads[:], MTL.ClearColor{0.08, 0.08, 0.10, 1})
	if !ok {
		fmt.eprintln("fixture consumer: encode failed:", err)
		return false
	}
	a.frames += 1
	a.last_seq = f.sequence
	_ = fx.observe_draw(&a.fixture, w, f)
	return true
}

h_close :: proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {
	a := (^App)(user)
	a.closes += 1
	rep := fx.close(&a.fixture, w)
	a.w = nil
	if a.stage != .Closing && a.stage != .Done {
		// Unexpected close before the consumer asked for it.
		if !(rep.status == .Restored) {
			fmt.eprintfln("fixture consumer: early close stage %v status %v", a.stage, rep.status)
			a.failed = true
			return
		}
	}
	// A Restored terminal report was already recorded from the poll
	// that reached it; close preserves that stored report.
	_ = has_terminal_current(a)
}

// ---- transaction driver -------------------------------------------------------------

has_terminal_current :: proc(a: ^App) -> bool {
	return a.current_scale >= 1 && a.current_scale <= 2 && a.has_terminal[a.current_scale]
}

try_start :: proc(a: ^App, scale: i64) {
	w := a.w
	if w == nil {
		return
	}
	m, ok := win.current_metrics(w)
	if !ok || m.revision == 0 {
		return
	}
	snap := win.gpu_snapshot(w)
	if a.frames < 1 || !snap.settled || snap.failed > 0 || snap.submitted == 0 || snap.submitted != a.last_seq {
		return // wait for settled publications with matching draws
	}
	// Wait for the publication to stop moving before begin: a freshly
	// fronted window can still be settling its initial layout (frame,
	// bounds and drawable size) for the first few ticks, and a legal
	// seek must not burn its three resolved samples or five-second leg
	// budget on that transient. Twenty-five consecutive settled ticks
	// at the same revision (about 500 ms at the 20 ms tick) bound the
	// wait, well inside the consumer budget.
	if m.revision != a.stable_rev {
		a.stable_rev = m.revision
		a.stable_count = 0
		return
	}
	a.stable_count += 1
	if a.stable_count < 25 {
		return
	}
	actual: i64 = 0
	if m.scale == 1 {
		actual = 1
	} else if m.scale == 2 {
		actual = 2
	} else {
		fail("actual scale is not 1 or 2")
		return
	}
	if a.actual_scale == 0 {
		a.actual_scale = actual
	}
	a.current_scale = scale
	rep := fx.begin(&a.fixture, w, int(scale))
	if rep.active {
		a.stage = .In_First if scale == a.actual_scale else .In_Second
		return
	}
	switch rep.status {
	case .Pending:
		return // retryable: host deadline in on_tick bounds this
	case .Invalid, .Unsupported, .Owner, .Thread, .Busy, .Phase:
		fmt.eprintfln(
			"fixture consumer: begin(%d) rejected status %v cause %v diag=%d metrics_w=%v metrics_h=%v metrics_scale=%v pixels=%dx%d revision=%d screen=%d/%v",
			scale, rep.status, rep.cause, rep.begin_diag, m.width, m.height, m.scale,
			m.pixel_w, m.pixel_h, m.revision, rep.screen_id, rep.screen_valid,
		)
		fail("begin rejected")
	case .None, .Ready, .Retry, .Restoring, .Restored, .Restore_Failed, .Closed:
		fail("begin returned unexpected status")
	}
	_ = actual
}

print_request_record :: proc(a: ^App, scale: i64, rep: fx.Report) {
	actual := a.ready_actual[scale]
	source := "display"
	if rep.source == .None {
		source = "none"
		actual = rep.backing // recovery presentation at the original scale
	}
	fmt.printfln(
		"fixture request=%d actual=%d source=%s points=%dx%d pixels=%dx%d status=%v cause=%v revision=%d sequence=%d submitted=%d finished=%d completed=%d failed=%d restoration=%v verified=%v sample_diag=%d begin_diag=%d",
		scale, actual, source,
		rep.width, rep.height, rep.pixel_w, rep.pixel_h,
		rep.status, rep.cause, rep.revision, rep.sequence,
		rep.gpu.submitted, rep.gpu.finished, rep.gpu.completed, rep.gpu.failed,
		rep.cleanup, rep.verified, rep.sample_diag, rep.begin_diag,
	)
	if rep.cause == .Unavailable {
		fmt.printfln("fixture missing scale=%d coverage unavailable (display of requested scale not attached)", scale)
	}
}

on_restored :: proc(a: ^App, rep: fx.Report) {
	scale := a.current_scale
	if scale < 1 || scale > 2 {
		fail("restored with no current scale")
		return
	}
	if a.has_terminal[scale] {
		return
	}
	a.terminal[scale] = rep
	a.has_terminal[scale] = true
	a.restored += 1
	if rep.cause == .Unavailable {
		a.missing[scale] = true
	}
	// Only a transaction that completes (verified restore with the
	// Complete cause) whose Ready was witnessed counts as presented.
	if rep.cause == .Complete && rep.verified && a.ready_actual[scale] == scale {
		if !a.counted[scale] {
			a.counted[scale] = true
			a.presented += 1
		}
	}
	print_request_record(a, scale, rep)
	if scale == a.actual_scale {
		a.stage = .Want_Second
		other := i64(3) - a.actual_scale
		try_start(a, other)
		if a.stage == .Want_Second && !a.failed {
			// Second begin may need a later tick (settled publication);
			// on_tick retries while Want_Second.
		}
		return
	}
	a.stage = .Closing
	if a.w != nil {
		win.request_close(a.w)
	}
}

on_tick :: proc(user: rawptr, rep: fx.Report) {
	a := (^App)(user)
	if a.w == nil || a.stage == .Closing || a.stage == .Done {
		return
	}
	if time.since(a.started) > CONSUMER_BUDGET {
		fail("consumer deadline exceeded")
		return
	}
	switch a.stage {
	case .Want_First:
		if a.actual_scale == 0 {
			// Learn the actual scale from the settled publication in
			// try_start only once a candidate scale is chosen; peek
			// at metrics here without beginning.
			m, ok := win.current_metrics(a.w)
			if ok && (m.scale == 1 || m.scale == 2) {
				a.actual_scale = i64(m.scale)
			} else {
				return
			}
		}
		try_start(a, a.actual_scale)
	case .Want_Second:
		other := i64(3) - a.actual_scale
		try_start(a, other)
	case .In_First, .In_Second:
		switch rep.status {
		case .Ready:
			scale := a.current_scale
			// Record the witnessed Ready, but do not count presentation
			// yet: counting happens only when the transaction completes
			// with a verified Restored/Complete (on_restored).
			if scale >= 1 && scale <= 2 {
				a.ready_actual[scale] = rep.backing
				a.ready_w[scale] = rep.width
				a.ready_h[scale] = rep.height
				a.ready_pw[scale] = rep.pixel_w
				a.ready_ph[scale] = rep.pixel_h
				fmt.printfln(
					"fixture ready request=%d actual=%d source=display points=%dx%d pixels=%dx%d revision=%d sequence=%d presented=%v",
					scale, rep.backing, rep.width, rep.height, rep.pixel_w, rep.pixel_h,
					rep.revision, rep.sequence, rep.presented_time,
				)
			}
			rep2 := fx.finish(&a.fixture, a.w)
			if rep2.status != .Restoring || rep2.cause != .Complete {
				fmt.eprintfln(
					"fixture consumer: finish returned status %v cause %v (want Restoring/Complete)",
					rep2.status, rep2.cause,
				)
				fail("finish not restoring with Complete cause")
			}
		case .Restored:
			if rep.requested_scale != a.current_scale || has_terminal_current(a) {
				return // stale terminal report from the previous transaction
			}
			if !rep.verified {
				fail("restored report not verified")
				return
			}
			on_restored(a, rep)
		case .Retry:
			// A resolved sample was rejected; log the failed coherence
			// bits so a timeout rollback is diagnosable from the log.
			fmt.printfln(
				"fixture retry request=%d sample_diag=%d revision=%d sequence=%d phase=%v",
				a.current_scale, rep.sample_diag, rep.revision, rep.sequence, rep.phase,
			)
		case .Pending, .Restoring:
			// Keep polling via the tick timer.
		case .Restore_Failed, .Closed:
			fmt.eprintfln(
				"fixture consumer: transaction failed status %v cause %v sample_diag=%d phase=%v",
				rep.status, rep.cause, rep.sample_diag, rep.phase,
			)
			fail("transaction restore failed or closed")
		case .Invalid, .Unsupported, .Owner, .Thread, .Busy, .Phase:
			// Stale poll reports before begin / after terminal gaps are
			// ignored only while no transaction is counted active;
			// fx.Report.active distinguishes them.
			if rep.active {
				fmt.eprintfln("fixture consumer: poll rejected status %v", rep.status)
				fail("poll rejected")
			}
		case .None:
			if rep.active {
				fail("poll returned no status while active")
			}
		}
	case .Closing, .Done:
	}
}

// ---- main ----------------------------------------------------------------------------

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	wd := thread.create_and_start(watchdog)
	cfg := win.Config {
		title    = "Gekko fixture consumer (disposable)",
		width    = WIN_W,
		height   = WIN_H,
		// Frontmost so the disposable window is actually presented by
		// the WindowServer while its drawable evidence is sampled.
		activate = true,
	}
	hooks := win.Hooks {
		init  = h_init,
		resize = h_resize,
		draw  = h_draw,
		close = h_close,
	}
	res := win.run(cfg, hooks, &app)
	sync.atomic_store(&watchdog_cancel, 1)
	thread.join(wd)
	thread.destroy(wd)

	ok := win.result_ok(res) && !app.failed && app.closes == 1 && app.restored == 2 && app.presented >= 1 &&
		res.gpu.settled && res.gpu.submitted > 0
	for s in ([?]i64{1, 2}) {
		if !app.has_terminal[s] || !app.terminal[s].verified || app.terminal[s].status != .Restored {
			ok = false
		}
		// Coverage accounting: a scale is covered only by a Ready at
		// that scale that was counted and then verified-restored.
		if app.counted[s] && app.ready_actual[s] != s {
			ok = false
		}
		if app.missing[s] && app.counted[s] {
			ok = false
		}
	}
	actual := app.actual_scale
	if actual == 1 || actual == 2 {
		// The actual scale must end Complete (counted at Ready and
		// verified-restored); the other scale must end either Complete
		// (counted) or Unavailable (missing, never counted). Any other
		// cause (Timeout/Setup/Fault/Cancel/Close/Restore_Failed) fails.
		other := i64(3) - actual
		if !app.counted[actual] || app.terminal[actual].cause != .Complete {
			ok = false
		}
		if app.counted[other] {
			if app.terminal[other].cause != .Complete || app.ready_actual[other] != other {
				ok = false
			}
		} else if app.missing[other] {
			if app.terminal[other].cause != .Unavailable {
				ok = false
			}
		} else {
			ok = false
		}
		for s in ([?]i64{1, 2}) {
			if app.has_terminal[s] && app.terminal[s].cause != .Complete && app.terminal[s].cause != .Unavailable {
				ok = false
			}
		}
	}
	if res.failure != .None {
		fmt.eprintfln("fixture consumer: run failed: %v (%s)", res.failure, win.result_diag(&res))
	}
	code := 0
	if ok {
		fmt.printfln("FIXTURE_CONSUMER_OK presented=%d restored=1", app.presented)
	} else {
		code = 1
		fmt.eprintfln(
			"fixture consumer FAILED ok=%v failed=%v closes=%d restored=%d presented=%d actual=%d failure=%v gpu=%v",
			ok, app.failed, app.closes, app.restored, app.presented, app.actual_scale, res.failure, res.gpu,
		)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
