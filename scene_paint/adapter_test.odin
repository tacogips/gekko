#+build darwin
#+test
package gekko_scene_paint

// Windowless tests of the window adapter. window.run_session drives the real session
// lifecycle on window's fake backend. The fake backend's renderer is a real Metal renderer
// and its frame_begin is wrapped to attach a fixture command and pass, so the adapter's draw
// hook encodes with the production composite routine. No NSApplication, window or input is
// involved. Rejected inits are followed by the actual close dispatch the window performs.

import "core:testing"
import metal "../metal"
import ui "../ui"
import window "../window"

LOG_INIT :: u8(1)
LOG_DRAW :: u8(2)
LOG_CLOSE :: u8(3)

Rig :: struct {
	t:           ^testing.T,
	fake:        window.Fake,
	backend:     window.Backend,
	painter:     Painter,
	host:        Host,
	scene_ui:    ui.Window,
	scene:       Scene,
	log:         [16]u8,
	n:           int,
	init_result: bool,
	cycles:      int,
	pair_check:  bool,
	ff:          Fixture_Frame,
	inits:       int,
	draws:       int,
	closes:      int,
	reason:      window.Reason,
	live_at_close:            bool,
	renderer_freed_at_close:  bool,
}

rig_log :: proc(r: ^Rig, v: u8) {
	if r.n < len(r.log) {
		r.log[r.n] = v
		r.n += 1
	}
}

rig_log_is :: proc(r: ^Rig, want: []u8) -> bool {
	if r.n != len(want) {
		return false
	}
	for i in 0 ..< r.n {
		if r.log[i] != want[i] {
			return false
		}
	}
	return true
}

rig_on_init :: proc(h: ^Host, w: ^window.Window) -> bool {
	r := (^Rig)(h.user)
	r.inits += 1
	rig_log(r, LOG_INIT)
	return r.init_result
}

rig_draw :: proc(h: ^Host, w: ^window.Window, frame: window.Frame) -> bool {
	r := (^Rig)(h.user)
	r.draws += 1
	rig_log(r, LOG_DRAW)
	return draw(h.painter, frame, r.scene) == .None
}

rig_on_close :: proc(h: ^Host, w: ^window.Window, reason: window.Reason) {
	r := (^Rig)(h.user)
	r.closes += 1
	rig_log(r, LOG_CLOSE)
	r.reason = reason
	// The painter must still be live, and the window must not have released its renderer yet.
	r.live_at_close = h.painter != nil && h.painter.state != nil
	for e in r.fake.ledger {
		if e.op == .Release && e.slot == .Renderer {
			r.renderer_freed_at_close = true
		}
	}
}

// Frame source: a fresh fixture pass and command on the fake renderer for every cycle.
rig_frame_begin :: proc(b: ^window.Backend, w: ^window.Window, fr: ^window.Frame) -> window.Frame_Decision {
	f := window.fake_of(b)
	r := (^Rig)(f.user)
	window.fake_note(f, .Frame_Begin)
	ff, ok := frame_on(r.t, &f.renderer, 64, 48, 1, 64, 48)
	if !ok {
		return .Fail
	}
	r.ff = ff
	fr.metrics = f.metrics
	fr.command_buffer = ff.frame.command_buffer
	fr.pass = ff.frame.pass
	return .Draw
}

rig_loop :: proc(w: ^window.Window, f: ^window.Fake) {
	r := (^Rig)(f.user)
	if r.pair_check {
		rig_pair_check(r, w)
	}
	for _ in 0 ..< r.cycles {
		window.window_request_display(w)
		window.window_frame_cycle(w)
		if r.ff.tex != nil {
			fixture_drop(&r.ff) // the owner never submits the fixture command
		}
	}
	window.window_request_close(w)
}

// Draw forwards only for the exact accepted (Host, window) pair; close consumes only it.
rig_pair_check :: proc(r: ^Rig, w: ^window.Window) {
	t := r.t
	other := new(window.Window)
	defer free(other)
	h2 := r.host
	before := r.draws
	testing.expect(t, !host_draw(other, &r.host, window.Frame{}), "a different window is refused")
	testing.expect(t, !host_draw(w, &h2, window.Frame{}), "a different Host is refused")
	testing.expect(t, !host_draw(w, nil, window.Frame{}), "a nil context is refused")
	testing.expect_value(t, r.draws, before)
	// A mismatched close is a no-op: the painter stays live and on_close is not called.
	host_close(other, &r.host, window.Native{}, .Requested)
	host_close(w, &h2, window.Native{}, .Requested)
	host_close(w, nil, window.Native{}, .Requested)
	testing.expect_value(t, r.closes, 0)
	testing.expect(t, r.painter.state != nil, "mismatched close leaves the painter live")
	// The exact pair forwards (the zero frame is then rejected by the painter itself).
	testing.expect(t, !host_draw(w, &r.host, window.Frame{}), "zero frame is rejected by draw")
	testing.expect_value(t, r.draws, before + 1)
}

rig_init :: proc(t: ^testing.T, r: ^Rig, with_renderer := true) -> bool {
	r^ = {}
	r.t = t
	window.fake_init(&r.fake)
	r.fake.metrics = window.Metrics{width = 64, height = 48, scale = 1, pixel_w = 64, pixel_h = 48}
	r.fake.complete_on_commit = 1
	r.fake.user = r
	r.fake.loop_script = rig_loop
	r.backend = r.fake.b
	r.backend.frame_begin = rig_frame_begin
	if with_renderer {
		err := metal.renderer_init(&r.fake.renderer)
		if !testing.expectf(t, err == "", "renderer_init: %s", err) {
			if len(err) > 0 {
				delete(err)
			}
			return false
		}
	}
	fills := [?]Fill{{{4, 4, 20, 10}, {1, 0, 0, 1}}}
	if !commit_fills(&r.scene_ui, ui.Rect{0, 0, 64, 48}, fills[:]) {
		return false
	}
	r.init_result = true
	r.host = Host {
		painter  = &r.painter,
		user     = r,
		on_init  = rig_on_init,
		on_close = rig_on_close,
		draw     = rig_draw,
	}
	r.scene = Scene{scene = &r.scene_ui, generation = 1, width = 64, height = 48, scale = 1, clear = {0, 0, 0, 1}}
	return true
}

rig_free :: proc(r: ^Rig) {
	destroy(&r.painter)
	scene_destroy(&r.scene_ui)
	metal.renderer_destroy(&r.fake.renderer)
	window.fake_destroy(&r.fake)
}

rig_run :: proc(r: ^Rig, user: rawptr) -> window.Result {
	cfg := window.Config{title = "scene_paint adapter test", width = 64, height = 48, backend = &r.backend}
	return window.run_session(cfg, hooks(), user)
}

// Retain and release counts must not move across a rejected run.
retain_balance :: proc() -> int {
	return cnt(.Retain) - cnt(.Release)
}

expect_rejected :: proc(t: ^testing.T, r: ^Rig, res: window.Result, what: string) {
	testing.expectf(t, res.failure == .Init_Rejected, "%s: failure %v", what, res.failure)
	testing.expectf(t, r.closes == 0, "%s: on_close ran for a rejected init", what)
	testing.expectf(t, !window.result_ok(res), "%s: rejected run reported ok", what)
}

// ---- rejection rows -----------------------------------------------------------------------------

@(test)
adapter_rejects_nil_context_and_painter :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)

	res := rig_run(&r, nil)
	expect_rejected(t, &r, res, "nil context")

	r.host.painter = nil
	res = rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "nil painter")
	testing.expect_value(t, r.inits, 0)

	// A dead painter: never initialized, or destroyed.
	r.host.painter = &r.painter
	res = rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "zero painter")
	testing.expect(t, init_ok(t, &r.painter), "init")
	destroy(&r.painter)
	res = rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "destroyed painter")
	testing.expect_value(t, r.inits, 0)
	testing.expect_value(t, cold_acq(), 0)
}

@(test)
adapter_rejects_missing_draw_and_unready_renderer :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	st := st_of(&r.painter)

	r.host.draw = nil
	res := rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "missing draw")
	testing.expect_value(t, st.mode, Mode.Unbound)
	testing.expect_value(t, r.inits, 0)
	testing.expect_value(t, cold_acq(), 0)

	// An unready renderer: no renderer was initialized on this fake.
	r2: Rig
	if !rig_init(t, &r2, false) {return}
	defer rig_free(&r2)
	if !init_ok(t, &r2.painter) {return}
	res = rig_run(&r2, &r2.host)
	expect_rejected(t, &r2, res, "unready renderer")
	testing.expect_value(t, r2.inits, 0)
	testing.expect_value(t, st_of(&r2.painter).mode, Mode.Unbound)
	testing.expect_value(t, retain_balance(), 0)

	// The first painter is untouched and still usable: restore draw and run for real.
	r.host.draw = rig_draw
	r.cycles = 1
	res = rig_run(&r, &r.host)
	testing.expect(t, window.result_ok(res), "a later run with a draw callback succeeds")
	testing.expect_value(t, r.draws, 1)
	testing.expect_value(t, r.closes, 1)
}

@(test)
adapter_rejects_bound_painters_and_keeps_them_usable :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	st := st_of(&r.painter)

	// Draw-bound by an earlier direct binding to the same renderer.
	testing.expect_value(t, bind_draw(st, &r.fake.renderer), Error.None)
	balance := retain_balance()
	res := rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "draw-bound painter")
	testing.expect_value(t, retain_balance(), balance)
	testing.expect_value(t, st.mode, Mode.Draw)
	testing.expect(t, st.session_host == nil, "no session recorded by a rejection")
	// Still usable: draw into a fixture frame of that renderer.
	ff, ok := frame_on(t, &r.fake.renderer, 64, 48, 1, 64, 48)
	if !ok {return}
	testing.expect_value(t, draw(&r.painter, ff.frame, r.scene), Error.None)
	img, fok := finish_on(t, &r.fake.renderer, &ff)
	if !fok {return}
	testing.expect_value(t, pixel_at(img, 10, 8), [4]int{255, 0, 0, 255})
	image_destroy(&img)
	destroy(&r.painter)

	// Capture-bound.
	r2: Rig
	if !rig_init(t, &r2) {return}
	defer rig_free(&r2)
	if !init_ok(t, &r2.painter) {return}
	px, cok := capture_ok(t, &r2.painter, r2.scene)
	if !cok {return}
	release(&px)
	res = rig_run(&r2, &r2.host)
	expect_rejected(t, &r2, res, "capture-bound painter")
	testing.expect_value(t, st_of(&r2.painter).mode, Mode.Capture)
	r2.scene.generation = 2
	px, cok = capture_ok(t, &r2.painter, r2.scene)
	if !cok {return}
	release(&px)
	testing.expect_value(t, st_of(&r2.painter).generation, u64(2))
}

@(test)
adapter_on_init_false_unwinds_and_skips_on_close :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	r.init_result = false
	res := rig_run(&r, &r.host)
	expect_rejected(t, &r, res, "on_init false")
	testing.expect(t, rig_log_is(&r, {LOG_INIT}), "only on_init ran")
	testing.expect_value(t, st_of(&r.painter).mode, Mode.Unbound)
	testing.expect_value(t, retain_balance(), 0)
	if HOOKS {
		testing.expect_value(t, cnt(.Pipeline_New), cnt(.Pipeline_Free))
	}

	// The same painter works in a fresh, accepted run.
	r.init_result = true
	r.n = 0
	r.cycles = 1
	res = rig_run(&r, &r.host)
	testing.expect(t, window.result_ok(res), "accepted run")
	testing.expect(t, rig_log_is(&r, {LOG_INIT, LOG_DRAW, LOG_CLOSE}), "init, draw, close")
}

when SCENE_PAINT_TEST_HOOKS {
	@(test)
	adapter_rejects_failed_pipeline :: proc(t: ^testing.T) {
		pool := pool_begin()
		defer pool->drain()
		reset_hooks()
		r: Rig
		if !rig_init(t, &r) {return}
		defer rig_free(&r)
		if !init_ok(t, &r.painter) {return}
		arm(.Pipeline)
		res := rig_run(&r, &r.host)
		expect_rejected(t, &r, res, "failed pipeline")
		testing.expect_value(t, r.inits, 0)
		testing.expect_value(t, st_of(&r.painter).mode, Mode.Unbound)
		testing.expect_value(t, retain_balance(), 0)
		testing.expect_value(t, cnt(.Pipeline_New), 0)
		// Retry succeeds.
		r.cycles = 1
		res = rig_run(&r, &r.host)
		testing.expect(t, window.result_ok(res), "retry after a failed pipeline")
		testing.expect_value(t, cnt(.Pipeline_New), cnt(.Pipeline_Free))
		testing.expect_value(t, retain_balance(), 0)
	}
}

// ---- accepted sessions ---------------------------------------------------------------------------------

@(test)
adapter_accepted_session_order_and_teardown :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	r.cycles = 2

	res := rig_run(&r, &r.host)
	testing.expect(t, window.result_ok(res), "run ok")
	testing.expect_value(t, res.reason, window.Reason.Requested)
	testing.expect_value(t, res.gpu.submitted, u32(2))
	testing.expect(t, res.gpu.settled, "settled GPU accounting")
	testing.expect(t, rig_log_is(&r, {LOG_INIT, LOG_DRAW, LOG_DRAW, LOG_CLOSE}), "callback order")
	testing.expect_value(t, r.closes, 1)
	testing.expect_value(t, r.reason, window.Reason.Requested)
	testing.expect(t, r.live_at_close, "on_close sees a live painter")
	testing.expect(t, !r.renderer_freed_at_close, "the window releases its renderer after close")
	// The adapter owned teardown.
	testing.expect(t, r.painter.state == nil, "painter destroyed by the adapter")
	if HOOKS {
		testing.expect_value(t, retain_balance(), 0)
		testing.expect_value(t, cnt(.Pipeline_New), 1)
		testing.expect_value(t, cnt(.Pipeline_Free), 1)
		testing.expect_value(t, cnt(.Sprite_New), cnt(.Sprite_Free))
		testing.expect_value(t, cnt(.Encode), 2)
	}
	// Destroying again is harmless.
	destroy(&r.painter)
}

@(test)
adapter_startup_failure_after_accepted_init_closes_once :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	r.fake.fail_front = true
	res := rig_run(&r, &r.host)
	testing.expect_value(t, res.failure, window.Failure.Front)
	testing.expect(t, rig_log_is(&r, {LOG_INIT, LOG_CLOSE}), "init then exactly one close")
	testing.expect_value(t, r.closes, 1)
	testing.expect(t, r.live_at_close, "painter live during close")
	testing.expect(t, r.painter.state == nil, "adapter destroyed the painter")
	testing.expect_value(t, retain_balance(), 0)
}

@(test)
adapter_draw_and_close_forward_only_for_the_exact_pair :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	reset_hooks()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	r.pair_check = true
	res := rig_run(&r, &r.host)
	testing.expect(t, window.result_ok(res), "run ok")
	testing.expect_value(t, r.closes, 1)
	testing.expect_value(t, r.draws, 1) // only the exact pair's forwarded call
	testing.expect(t, r.painter.state == nil, "the real close destroyed the painter once")
}

@(test)
adapter_draws_labels_through_the_hook :: proc(t: ^testing.T) {
	pool := pool_begin()
	defer pool->drain()
	r: Rig
	if !rig_init(t, &r) {return}
	defer rig_free(&r)
	if !init_ok(t, &r.painter) {return}
	labels := [?]Label{Label{text = "Hi", size_pt = 12, tint = {1, 1, 1, 1}, baseline = {6, 30}, clip = {0, 0, 64, 48}}}
	r.scene.labels = labels[:]
	r.cycles = 1
	res := rig_run(&r, &r.host)
	testing.expect(t, window.result_ok(res), "adapter draw succeeded")
	testing.expect_value(t, r.draws, 1)
}
