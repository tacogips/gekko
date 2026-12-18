#+build darwin
package main

// Public consumer for retained window retirement. Exercises the real window
// API twice over: a focus-neutral native macOS run with a real MTLTexture on
// the renderer device held across the Pending boundary, and an injected
// Fake run with committed work whose completion arrives only after the
// bounded return. Prints RETIREMENT_CONSUMER_OK alone only after every
// check; any discrepancy exits nonzero.

import "core:fmt"
import "core:os"
import win "../.."
import gpu "../../../gpu"
import gm "../../../metal"
import MTL "vendor:darwin/Metal"

App :: struct {
	window:         ^win.Window,
	fake:           win.Fake,
	native_mode:    bool,
	tex:            ^MTL.Texture,
	device_kept:    ^MTL.Device,
	inits:          int,
	closes:         int,
	draws:          int,
	disps:          int,
	recons:         int,
	releases:       int,
	defer_recons:   int,
	committed_one:  bool,
	ready_at_init:  bool,
	ready_at_recon: bool,
	owns_at_recon:  bool,
	ready_at_release: bool,
	owns_at_release: bool,
}

fail :: proc(msg: string) {
	fmt.eprintfln("consumer: %s", msg)
	os.exit(1)
}

check :: proc(cond: bool, msg: string) {
	if !cond {
		fail(msg)
	}
}

app_of :: proc(user: rawptr) -> ^App {
	return (^App)(user)
}

c_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	p := app_of(user)
	p.window = w
	p.inits += 1
	if p.native_mode {
		p.ready_at_init = gpu.ready(renderer)
		d := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(gm.PIXEL_FORMAT, 4, 4, false)
		d->setStorageMode(.Shared)
		d->setUsage({.RenderTarget})
		p.tex = renderer.device->newTextureWithDescriptor(d)
		p.device_kept = gpu.retain_device(renderer.device)
		// Focus-neutral close: request before fronting can make a key window.
		win.request_close(w)
	}
	return true
}

c_draw :: proc(w: ^win.Window, user: rawptr, frame: win.Frame) -> bool {
	app_of(user).draws += 1
	return true
}

c_close :: proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {
	app_of(user).closes += 1
}

c_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	p := app_of(user)
	p.disps += 1
	if committed && sequence == 1 {
		p.committed_one = true
	}
}

c_reconcile :: proc(user: rawptr, renderer: ^gm.Renderer, snap: win.Gpu_Snapshot) -> bool {
	p := app_of(user)
	p.recons += 1
	if gpu.ready(renderer) {
		p.ready_at_recon = true
	}
	if p.tex != nil && gpu.owns_texture(renderer, p.tex) {
		p.owns_at_recon = true
	}
	return p.recons > p.defer_recons
}

c_release :: proc(user: rawptr, renderer: ^gm.Renderer) {
	p := app_of(user)
	p.releases += 1
	if gpu.ready(renderer) {
		p.ready_at_release = true
	}
	if p.tex != nil && gpu.owns_texture(renderer, p.tex) {
		p.owns_at_release = true
	}
	if p.tex != nil {
		p.tex->release()
		p.tex = nil
	}
	gpu.release_device(&p.device_kept)
}

hooks_for :: proc() -> win.Retained_Hooks {
	return win.Retained_Hooks{
		live = win.Hooks{init = c_init, draw = c_draw, close = c_close},
		disposition = c_disposition,
		reconcile = c_reconcile,
		release = c_release,
	}
}

// Drives progress to Done with a hard cap; a pending owner is never dropped.
drive_to_done :: proc(rep: win.Retirement_Report, what: string) -> win.Retirement_Report {
	cur := rep
	for _ in 0 ..< 16 {
		if cur.status == .Done {
			return cur
		}
		check(cur.status == .Pending, what)
		check(cur.owner != 0, what)
		cur = win.retirement_progress(cur.owner)
	}
	fail(what)
	return cur
}

native_scenario :: proc() {
	app: App
	app.native_mode = true
	app.defer_recons = 1 // force host deferral at zero debt on the first turn
	cfg := win.Config{title = "retirement consumer", width = 320, height = 240, activate = false}
	rep := win.run_retained(cfg, hooks_for(), &app, 1_000_000)
	check(rep.status == .Pending, "native: forced deferral must return Pending")
	check(!rep.timed_out, "native: deferral at zero debt is not a timeout")
	check(app.tex != nil, "native: texture must survive the Pending boundary")
	check(app.closes == 1, "native: close notification fired exactly once")
	check(app.releases == 0, "native: no release while deferred")
	done := drive_to_done(rep, "native: progress must reach Done")
	check(win.result_ok(done.result), "native: final result must be ok")
	check(app.ready_at_init, "native: renderer ready in init")
	check(app.tex == nil, "native: texture released by the release hook")
	check(app.device_kept == nil, "native: retained device released")
	check(app.ready_at_recon && app.owns_at_recon, "native: renderer owned the texture at reconcile")
	check(app.ready_at_release && app.owns_at_release, "native: renderer still valid at release")
	check(app.releases == 1, "native: release exactly once")
	check(app.closes == 1, "native: close still exactly once")
	check(app.disps == 0, "native: no draws before close in init")

	// A second successful run after complete retirement. Ownership flags
	// reset first, so they prove the second run independently.
	rel_before := app.releases
	app.defer_recons = 0
	app.ready_at_init = false
	app.ready_at_recon = false
	app.owns_at_recon = false
	app.ready_at_release = false
	app.owns_at_release = false
	rep2 := win.run_retained(cfg, hooks_for(), &app, 1_000_000)
	done2 := drive_to_done(rep2, "native: second run must reach Done")
	check(win.result_ok(done2.result), "native: second run result ok")
	check(app.releases == rel_before + 1, "native: second run released exactly once")
	check(app.tex == nil, "native: second texture released")
	check(app.ready_at_init, "native: second run renderer ready in init")
	check(app.ready_at_recon && app.owns_at_recon, "native: second run owned the texture at reconcile")
	check(app.ready_at_release && app.owns_at_release, "native: second run renderer valid at release")
}

fake_scenario :: proc() {
	app: App
	win.fake_init(&app.fake)
	defer win.fake_destroy(&app.fake)
	app.fake.loop_script = proc(w: ^win.Window, f: ^win.Fake) {
		win.window_frame_cycle(w) // one committed draw, completion still outstanding
		win.request_close(w)
	}
	cfg := win.Config{title = "retirement fake", width = 320, height = 240, backend = &app.fake.b}
	rep := win.run_retained(cfg, hooks_for(), &app, 0)
	check(rep.status == .Pending, "fake: zero budget with late completion must return Pending")
	check(rep.timed_out, "fake: expiry at positive debt sets timed_out")
	check(rep.result.failure == .Drain_Timeout, "fake: drain timeout latched")
	check(app.committed_one && app.disps == 1, "fake: one committed disposition")
	check(app.recons == 0, "fake: no reconcile during the initial positive wait")
	check(app.releases == 0, "fake: nothing released while completion is late")
	check(app.window != nil, "fake: window captured")
	win.fake_complete(app.window, true) // late callback after control returned
	done := drive_to_done(rep, "fake: progress must reach Done")
	check(done.timed_out, "fake: timeout stays sticky")
	check(done.result.failure == .Drain_Timeout, "fake: late completion does not mask the timeout")
	check(done.result.gpu.finished == 1 && done.result.gpu.submitted == 1, "fake: late completion accounted")
	check(app.releases == 1, "fake: release exactly once after discharge")
}

main :: proc() {
	native_scenario()
	fake_scenario()
	fmt.println("RETIREMENT_CONSUMER_OK")
}
