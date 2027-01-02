#+build darwin
package main

// Native consumer of Config.unattended (impl-plans/gekko-background/design.md). A separate
// package importing only the public window API plus gekko metal for independent GPU readback.
// It runs the target use case in one background process: library (1 frame) -> reader (2 frames,
// native resize between them) -> library again (1 frame), twice, with follow-up frames driven by
// production hooks. Application meaning (colors, frame counts, resize) lives here, not in the
// library. No terminal, launcher, activation helper, accessibility permission or global event
// is used.
//
//   --scenario sequence    two rounds of 1/2/1 sessions
//   --scenario invalid     every invalid configuration returns Bad_Config before NSApp exists;
//                          a nested run is refused
//   --scenario singleton   an incompatible existing singleton is rejected unchanged; after the
//                          client makes it Accessory the same call succeeds
//   --scenario failure     draw rejection and init rejection, each followed by a clean session
//   --scenario refusal     a refused reading says why; a reading with the policy set to Prohibited
//                          is accepted
//   --scenario load        five seconds of drawing with repeated readings; any refusal is printed
//   --scenario stall       a session that never requests or closes fails with Stalled in about
//                          five seconds, then a clean session follows
//
// Output: `SESSION ...` per session and one final `CONSUMER scenario=<s> ok=<bool> ...`. Every
// check is an explicit conditional (never an assert) so optimized builds keep it. Exit 0 only
// when every check passed, no allocation leaked and every run returned as expected.

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import gm "../../../metal"
import window "../../../window"
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

POLICY_ACCESSORY :: 1

Scenario :: enum {
	Sequence,
	Invalid,
	Singleton,
	Failure,
	Stall,
	Service,
	Service_Dropped,
	Scripted_Key,
	Refusal,
	Load,
}

Color :: [3]f64

GREEN :: Color{0, 1, 0}
RED :: Color{1, 0, 0}
BLUE :: Color{0, 0, 1}

Plan :: struct {
	label:       string,
	frames:      int,
	colors:      [2]Color,
	resize_after: int, // resize the native window after this committed frame (0: never)
	reject_draw: int, // draw rejects this draw ordinal (0: never)
	reject_init: bool,
	hang:        bool, // never request or close after the first frame
}

Session :: struct {
	plan:           Plan,
	w:              ^window.Window,
	renderer:       ^gm.Renderer,
	inits:          int,
	closes:         int,
	quiesces:       int,
	draws:          int,
	dispositions:   int,
	committed:      int,
	abandoned:      int,
	resizes:        int,
	forbidden_cb:   int, // key, pointer, scroll, focus callbacks: must stay zero
	last_revision:  u64,
	frame_rev:      [3]u64,
	frame_pw:       [3]int,
	frame_ph:       [3]int,
	path:           window.Present_Path,
	readbacks:      int,
	close_snapshot: window.Gpu_Snapshot,
	reason:         window.Reason,
}

g_checks: int
g_failed: int

expect :: proc(cond: bool, what: string, args: ..any) {
	g_checks += 1
	if !cond {
		g_failed += 1
		fmt.eprintf("CHECK FAILED: ")
		fmt.eprintfln(what, ..args)
	}
}

// Process and window state: accessory, inactive, no key or visible window, not running.
g_check_inert := true // the singleton scenario deliberately starts with a non-accessory application
g_samples, g_refused: int // readings made by inert

inert :: proc(s: ^Session, where_: string) {
	if g_check_inert {
		facts := window.unattended_process_facts() // one reading for the decision and its message
		ok := !facts.exists || window.unattended_facts_inert(facts)
		g_samples += 1
		if !ok {
			g_refused += 1
		}
		text: [256]u8
		expect(ok, "process not inert at %s: %s", where_, window.unattended_facts_text(text[:], facts))
	}
	if s != nil && s.w != nil {
		st := window.unattended_window_state(s.w)
		expect(!st.key && !st.main && !st.visible, "window key=%v main=%v visible=%v at %s", st.key, st.main, st.visible, where_)
	}
	expect(window.unattended_forbidden_count() == 0, "forbidden call recorded at %s", where_)
}

// ---- hooks --------------------------------------------------------------------------------

h_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
	s := (^Session)(user)
	s.inits += 1
	s.w = w
	s.renderer = renderer
	expect(native.window != nil && native.view != nil && renderer != nil, "init handles")
	inert(s, "init")
	return !s.plan.reject_init
}

h_resize :: proc(w: ^window.Window, user: rawptr, m: window.Metrics) {
	s := (^Session)(user)
	s.resizes += 1
	expect(m.width > 0 && m.height > 0 && m.scale > 0 && m.pixel_w > 0 && m.pixel_h > 0, "metrics positive")
	expect(m.revision > s.last_revision, "revision %d did not grow past %d", m.revision, s.last_revision)
	s.last_revision = m.revision
	inert(s, "resize")
}

h_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	s := (^Session)(user)
	s.draws += 1
	inert(s, "draw")
	expect(f.renderer != nil && f.command_buffer != nil && f.pass != nil, "frame handles")
	expect(f.sequence == u32(s.committed + 1), "sequence %d for commit %d", f.sequence, s.committed+1)
	if s.plan.reject_draw == s.draws {
		return false
	}
	idx := min(s.committed, len(s.plan.colors) - 1)
	c := s.plan.colors[idx]
	att := f.pass->colorAttachments()->object(0)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(MTL.ClearColor{c[0], c[1], c[2], 1})
	enc := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if enc == nil {
		return false
	}
	enc->endEncoding()
	if s.committed < len(s.frame_rev) {
		m, _ := window.current_metrics(w)
		s.frame_rev[s.committed], s.frame_pw[s.committed], s.frame_ph[s.committed] = m.revision, m.pixel_w, m.pixel_h
	}
	return true
}

// Waits for every submitted buffer to finish, then reads the whole offscreen target through an
// independent blit and compares each pixel with the expected clear color.
readback :: proc(s: ^Session, c: Color) {
	tg := window.unattended_target(s.w)
	s.path = tg.path
	if tg.path != .Offscreen || tg.texture == nil {
		return // the drawable path has framebufferOnly storage: no readback is possible
	}
	deadline := time.tick_now()
	for {
		snap := window.gpu_snapshot(s.w)
		if snap.finished >= snap.submitted {break}
		if i64(time.tick_since(deadline)) > 5_000_000_000 {
			expect(false, "GPU did not finish before readback")
			return
		}
		time.sleep(time.Millisecond)
	}
	pw, ph := int(tg.texture->width()), int(tg.texture->height())
	n := pw * ph * 4
	buf := s.renderer.device->newBufferWithLength(NS.UInteger(n), MTL.ResourceOptions{.HazardTrackingModeTracked})
	if buf == nil || buf->contents() == nil {
		expect(false, "readback buffer")
		return
	}
	defer buf->release()
	cmd := s.renderer.queue->commandBuffer()
	blit := cmd->blitCommandEncoder()
	blit->copyFromTexture(tg.texture, 0, 0, MTL.Origin{0, 0, 0}, MTL.Size{NS.UInteger(pw), NS.UInteger(ph), 1}, buf, 0, NS.UInteger(pw * 4), NS.UInteger(n))
	blit->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	expect(cmd->status() == .Completed && cmd->error() == nil, "readback command did not complete")
	px := ([^]u8)(buf->contents())[:n]
	want := [4]u8{u8(c[2] * 255), u8(c[1] * 255), u8(c[0] * 255), 255} // BGRA8
	bad := 0
	for i := 0; i < n; i += 4 {
		if px[i] != want[0] || px[i + 1] != want[1] || px[i + 2] != want[2] || px[i + 3] != want[3] {
			bad += 1
		}
	}
	expect(bad == 0, "%d of %d pixels differ from the expected color", bad, pw * ph)
	s.readbacks += 1
}

h_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	s := (^Session)(user)
	s.dispositions += 1
	inert(s, "disposition")
	if !committed {
		s.abandoned += 1
		return
	}
	s.committed += 1
	expect(sequence == u32(s.committed), "disposition sequence %d for commit %d", sequence, s.committed)
	idx := min(s.committed - 1, len(s.plan.colors) - 1)
	readback(s, s.plan.colors[idx])
	if s.plan.hang && s.committed == 1 {
		return // a client that neither requests nor closes: the stall bound must fail it
	}
	if s.committed >= s.plan.frames {
		window.request_close(s.w)
		return
	}
	if s.plan.resize_after == s.committed {
		win := window.native_window(s.w)
		intrinsics.objc_send(nil, win, "setContentSize:", NS.Size{440, 330})
		if cv := intrinsics.objc_send(^NS.Object, win, "contentView"); cv != nil {
			intrinsics.objc_send(nil, cv, "layoutSubtreeIfNeeded")
		}
	}
	window.request_display(s.w)
}

h_quiesce :: proc(user: rawptr, reason: window.Reason) {
	s := (^Session)(user)
	s.quiesces += 1
	s.reason = reason
	inert(s, "quiesce")
}

h_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	s := (^Session)(user)
	s.closes += 1
	expect(native.window != nil && native.view != nil, "close handles")
	s.close_snapshot = window.gpu_snapshot(w)
	expect(s.close_snapshot.finished == s.close_snapshot.submitted, "GPU debt at close")
	inert(s, "close")
}

h_key :: proc(w: ^window.Window, user: rawptr, e: window.Key) -> bool {
	(^Session)(user).forbidden_cb += 1
	return false
}
h_pointer :: proc(w: ^window.Window, user: rawptr, e: window.Pointer) {(^Session)(user).forbidden_cb += 1}
h_scroll :: proc(w: ^window.Window, user: rawptr, e: window.Scroll) {(^Session)(user).forbidden_cb += 1}
h_focus :: proc(w: ^window.Window, user: rawptr, active: bool) {(^Session)(user).forbidden_cb += 1}

hooks :: proc() -> window.Hooks {
	return window.Hooks {
		init = h_init, resize = h_resize, key = h_key, pointer = h_pointer, scroll = h_scroll, focus = h_focus,
		draw = h_draw, disposition = h_disposition, quiesce = h_quiesce, close = h_close,
	}
}

config :: proc(title: string) -> window.Config {
	return window.Config{title = title, width = 320, height = 240, unattended = true}
}

// ---- sessions -----------------------------------------------------------------------------

run_session :: proc(plan: Plan, want: window.Failure) -> (s: Session, res: window.Result) {
	s.plan = plan
	inert(nil, "before open")
	res = window.run(config(plan.label), hooks(), &s)
	inert(nil, "after return")
	expect(res.failure == want, "%s: failure %v, wanted %v (%s)", plan.label, res.failure, want, window.result_diag(&res))
	expect(s.closes == s.inits, "%s: %d closes for %d inits", plan.label, s.closes, s.inits)
	expect(s.closes <= 1, "%s: close ran %d times", plan.label, s.closes)
	expect(s.forbidden_cb == 0, "%s: %d input or focus callbacks", plan.label, s.forbidden_cb)
	expect(res.gpu.finished == res.gpu.submitted, "%s: GPU debt after return", plan.label)
	expect(res.gpu.failed == 0, "%s: %d GPU failures", plan.label, res.gpu.failed)
	expect(int(res.gpu.completed) == s.committed, "%s: %d completions for %d commits", plan.label, res.gpu.completed, s.committed)
	expect(int(res.gpu.submitted) == s.committed, "%s: %d submissions for %d commits", plan.label, res.gpu.submitted, s.committed)
	expect(s.dispositions == s.draws, "%s: %d dispositions for %d draws", plan.label, s.dispositions, s.draws)
	return
}

path_name :: proc(p: window.Present_Path) -> string {
	switch p {
	case .Unselected:
		return "unselected"
	case .Drawable:
		return "drawable"
	case .Offscreen:
		return "offscreen"
	}
	return "?"
}

report :: proc(s: ^Session, res: window.Result) {
	fmt.printfln(
		"SESSION %s frames=%d committed=%d draws=%d resizes=%d revisions=%v/%v/%v readbacks=%d path=%s gpu=%d/%d/%d failure=%v closes=%d",
		s.plan.label, s.plan.frames, s.committed, s.draws, s.resizes, s.frame_rev[0], s.frame_rev[1], s.frame_rev[2],
		s.readbacks, path_name(s.path), res.gpu.submitted, res.gpu.finished, res.gpu.failed, res.failure, s.closes,
	)
}

ok_session :: proc(label: string, frames: int, colors: [2]Color, resize_after: int) -> Session {
	plan := Plan{label = label, frames = frames, colors = colors, resize_after = resize_after}
	s, res := run_session(plan, .None)
	expect(res.reason == .Requested, "%s: reason %v", label, res.reason)
	expect(s.committed == frames, "%s: %d commits for %d frames", label, s.committed, frames)
	expect(s.abandoned == 0, "%s: %d abandoned", label, s.abandoned)
	expect(s.resizes >= 1, "%s: no metrics published", label)
	if s.path == .Offscreen {
		expect(s.readbacks == frames, "%s: %d readbacks for %d frames", label, s.readbacks, frames)
	}
	if resize_after > 0 {
		expect(s.frame_rev[1] > s.frame_rev[0], "%s: revision %d did not change from %d", label, s.frame_rev[1], s.frame_rev[0])
		expect(s.frame_pw[1] != s.frame_pw[0] || s.frame_ph[1] != s.frame_ph[0], "%s: pixel extent did not change", label)
	}
	report(&s, res)
	return s
}

scenario_sequence :: proc() {
	first_path := window.Present_Path.Unselected
	for round in 1 ..= 2 {
		a := ok_session(fmt.tprintf("library-%d", round), 1, {GREEN, GREEN}, 0)
		b := ok_session(fmt.tprintf("reader-%d", round), 2, {RED, BLUE}, 1)
		c := ok_session(fmt.tprintf("library-again-%d", round), 1, {GREEN, GREEN}, 0)
		for s in ([]Session{a, b, c}) {
			if first_path == .Unselected {first_path = s.path}
			expect(s.path == first_path, "%s: presentation path changed from %s to %s", s.plan.label, path_name(first_path), path_name(s.path))
		}
		expect(a.frame_rev[0] > 0 && b.frame_rev[0] > 0, "revisions restart per session")
	}
	fmt.printfln("PATH %s", path_name(first_path))
}

scenario_invalid :: proc() {
	expect(!window.unattended_app_exists(), "NSApp existed before any run")
	bad := [?]window.Config {
		{title = "x", width = 100, height = 100, unattended = true, activate = true},
		{title = "x", width = 100, height = 100, unattended = true, nonactivating = true},
		{title = "x", width = 100, height = 100, unattended = true, utility_panel = true},
		{title = "x", width = 100, height = 100, unattended = true, capture_drawable = true},
		{title = "x", width = 100, height = 100, unattended = true, appearance = window.Backdrop_Request{surface = .Transparent}},
		{title = "x", width = 0, height = 100, unattended = true},
		{title = "x", width = 100, height = 100, unattended = true, key_mode = .Text_Client},
	}
	for c, i in bad {
		probe := Session{}
		res := window.run(c, hooks(), &probe)
		expect(res.failure == .Bad_Config, "invalid config %d returned %v", i, res.failure)
		expect(probe.inits == 0 && probe.closes == 0 && probe.draws == 0, "invalid config %d ran hooks", i)
	}
	expect(!window.unattended_app_exists(), "an invalid configuration created NSApp")
	expect(window.unattended_forbidden_count() == 0, "forbidden call during validation")
	// nested entry: a run inside init is refused and the outer session is unaffected
	nested := Session{plan = Plan{label = "nested", frames = 1, colors = {GREEN, GREEN}}}
	nested_hooks := hooks()
	nested_hooks.init = proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
		inner := Session{}
		res := window.run(config("inner"), hooks(), &inner)
		expect(res.failure == .Nested_Run, "nested run returned %v", res.failure)
		expect(inner.inits == 0, "nested run entered init")
		return h_init(w, user, native, renderer)
	}
	res := window.run(config("nested"), nested_hooks, &nested)
	expect(res.failure == .None && nested.committed == 1, "outer session after nested refusal: %v", res.failure)
	report(&nested, res)
}

scenario_singleton :: proc() {
	app := AK.Application.sharedApplication()
	before := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	expect(before != NS.Integer(POLICY_ACCESSORY), "fresh process already accessory (%d)", before)
	g_check_inert = false
	s1, r1 := run_session(Plan{label = "incompatible", frames = 1, colors = {GREEN, GREEN}}, .Bad_Config)
	g_check_inert = true
	expect(s1.inits == 0 && s1.draws == 0, "incompatible singleton ran hooks")
	after := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	expect(after == before, "the rejected run changed the activation policy %d -> %d", before, after)
	expect(!intrinsics.objc_send(bool, app, "isActive"), "the rejected run activated the application")
	_ = r1
	// The client now establishes the policy itself; the same call is accepted and reuses it.
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(POLICY_ACCESSORY))
	s := ok_session("reuse", 1, {RED, RED}, 0)
	expect(s.committed == 1, "reuse committed %d", s.committed)
	expect(intrinsics.objc_send(NS.Integer, app, "activationPolicy") == NS.Integer(POLICY_ACCESSORY), "policy left changed")
}

scenario_failure :: proc() {
	// native draw rejection, first draw
	s1, r1 := run_session(Plan{label = "draw-rejected", frames = 2, colors = {RED, BLUE}, reject_draw = 1}, .Draw_Rejected)
	expect(s1.committed == 0 && s1.abandoned == 1 && s1.inits == 1, "draw rejection accounting")
	report(&s1, r1)
	ok_session("after-draw-rejection", 1, {GREEN, GREEN}, 0)
	// init rejected: close is still paired with the entered init
	s2, r2 := run_session(Plan{label = "init-rejected", frames = 1, colors = {RED, RED}, reject_init = true}, .Init_Rejected)
	expect(s2.draws == 0 && s2.inits == 1 && s2.closes == 1, "init rejection accounting")
	report(&s2, r2)
	// a service hook is never delivered after a rejected init
	sv: Svc
	sv.base.plan = Plan{label = "init-rejected-service", frames = 1, colors = {RED, RED}, reject_init = true}
	rs := window.run(config("init-rejected-service"), svc_hooks(true), &sv)
	expect(rs.failure == .Init_Rejected, "init-rejected-service: failure %v", rs.failure)
	expect(sv.calls == 0 && sv.base.draws == 0 && sv.base.closes == 1, "service after rejected init: calls %d draws %d", sv.calls, sv.base.draws)
	ok_session("after-init-rejection", 2, {RED, BLUE}, 1)
}

scenario_stall :: proc() {
	start := time.tick_now()
	s, res := run_session(Plan{label = "stalled", frames = 1, colors = {RED, RED}, hang = true}, .Stalled)
	elapsed := f64(time.tick_since(start)) / 1e9
	expect(s.committed == 1, "stalled session committed %d", s.committed)
	expect(elapsed >= 4.5 && elapsed < 20, "stall failed after %.2fs", elapsed)
	expect(res.reason == .Failure, "stall reason %v", res.reason)
	report(&s, res)
	fmt.printfln("STALL seconds=%.2f", elapsed)
	ok_session("after-stall", 1, {GREEN, GREEN}, 0)
}

// ---- service consumer ---------------------------------------------------------------------
//
// A client that advances ONLY from Hooks.unattended_service after GPU completions: draw and
// disposition never request display, close or wait. Frame 1 is drawn at startup. Service that
// sees one settled submission requests frame 2; its first draw defers (one uncommitted
// disposition, Waiting) and only a later service wakes it; the retry commits. Service that sees
// two settled submissions requests display and closes in the same call. Without delivery frame 1
// stays idle and the session fails by stall.

Svc :: struct {
	base:          Session, // first field: the shared init, resize, quiesce and close hooks take it
	busy:          bool, // a hook of this session is on the stack
	calls:         int, // service deliveries
	stage:         int,
	waiting_polls: int,
	deferred:      int, // defer_frame accepted
	m1, m2, m3:    bool, // the three service milestones
	close_called:  bool,
	late_service:  int, // service entered after close was requested
	late_draw:     int, // draw entered after close was requested
	overlaps:      int,
	off_main:      int,
	bad_depth:     int,
	sync_draws:    int, // a draw ran inside request_display or request_close
	nested_ok:     bool,
	with_service:  bool,
}

svc_enter :: proc(v: ^Svc, what: string) {
	if v.busy {
		v.overlaps += 1
		expect(false, "hook %s overlapped another hook", what)
	}
	v.busy = true
	if !bool(NS.Thread.isMainThreadStatic()) {
		v.off_main += 1
	}
}

h_svc_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	v := (^Svc)(user)
	svc_enter(v, "draw")
	defer v.busy = false
	if v.close_called {
		v.late_draw += 1
	}
	if v.base.draws == 1 { // the second draw: defer it and succeed
		v.base.draws += 1
		expect(f.sequence == 2, "deferred draw sequence %d", f.sequence)
		expect(window.defer_frame(w), "defer_frame refused in the draw")
		v.deferred += 1
		return true
	}
	return h_draw(w, user, f)
}

h_svc_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	v := (^Svc)(user)
	svc_enter(v, "disposition")
	defer v.busy = false
	s := &v.base
	s.dispositions += 1
	if !committed {
		s.abandoned += 1
		return
	}
	s.committed += 1
	expect(sequence == u32(s.committed), "disposition sequence %d for commit %d", sequence, s.committed)
}

h_svc_service :: proc(w: ^window.Window, user: rawptr) {
	v := (^Svc)(user)
	svc_enter(v, "service")
	defer v.busy = false
	v.calls += 1
	if v.close_called {
		v.late_service += 1
		return
	}
	d := window.unattended_dispatch_state(w)
	if d.depth != 0 || d.draw_depth != 0 || d.in_draw || !d.service_active {
		v.bad_depth += 1
	}
	if v.calls == 1 {
		inner := Session{}
		res := window.run(config("inner"), hooks(), &inner)
		v.nested_ok = res.failure == .Nested_Run && inner.inits == 0
		expect(v.nested_ok, "run inside service returned %v", res.failure)
	}
	s := &v.base
	snap := window.gpu_snapshot(w)
	draws := s.draws
	switch v.stage {
	case 0: // frame 1 committed and its completion observed
		if s.committed == 1 && snap.submitted == 1 && snap.finished == 1 {
			window.request_display(w)
			v.m1, v.stage = true, 1
			if s.draws != draws {v.sync_draws += 1}
		}
	case 1: // frame 2 deferred: Waiting, polls do nothing, a later service wakes it
		if s.abandoned == 1 && d.waiting {
			v.waiting_polls += 1
			expect(s.draws == 2 && snap.submitted == 1, "frame advanced while waiting (draws %d, submitted %d)", s.draws, snap.submitted)
			if v.waiting_polls >= 3 {
				window.request_display(w)
				v.m2, v.stage = true, 2
				if s.draws != draws {v.sync_draws += 1}
			}
		}
	case 2: // frame 2 committed and settled: request and close in one call
		if s.committed == 2 && snap.submitted == 2 && snap.finished == 2 {
			window.request_display(w)
			window.request_close(w)
			v.close_called, v.m3, v.stage = true, true, 3
			if s.draws != draws {v.sync_draws += 1}
		}
	}
}

svc_hooks :: proc(with_service: bool) -> window.Hooks {
	h := window.Hooks {
		init = h_init, resize = h_resize, key = h_key, pointer = h_pointer, scroll = h_scroll, focus = h_focus,
		draw = h_svc_draw, disposition = h_svc_disposition, quiesce = h_quiesce, close = h_close,
	}
	if with_service {
		h.unattended_service = h_svc_service
	}
	return h
}

scenario_service :: proc() {
	v: Svc
	v.with_service = true
	v.base.plan = Plan{label = "service", frames = 2, colors = {RED, BLUE}}
	res := window.run(config("service"), svc_hooks(true), &v)
	s := &v.base
	inert(nil, "after service return")
	expect(res.failure == .None && res.reason == .Requested, "service session: %v/%v (%s)", res.failure, res.reason, window.result_diag(&res))
	expect(s.inits == 1 && s.closes == 1 && s.quiesces == 1, "lifecycle inits %d closes %d quiesces %d", s.inits, s.closes, s.quiesces)
	expect(s.draws == 3 && s.dispositions == 3, "draws %d dispositions %d", s.draws, s.dispositions)
	expect(s.committed == 2 && s.abandoned == 1 && v.deferred == 1, "commits %d abandoned %d deferred %d", s.committed, s.abandoned, v.deferred)
	expect(res.gpu.submitted == 2 && res.gpu.finished == 2 && res.gpu.completed == 2 && res.gpu.failed == 0, "gpu %d/%d/%d failed %d",
		res.gpu.submitted, res.gpu.finished, res.gpu.completed, res.gpu.failed)
	expect(v.m1 && v.m2 && v.m3, "milestones %v %v %v", v.m1, v.m2, v.m3)
	expect(v.waiting_polls >= 3, "waiting polls %d", v.waiting_polls)
	expect(v.calls >= 5,"only %d service deliveries", v.calls)
	expect(v.nested_ok, "nested run was not rejected from service")
	expect(v.late_service == 0 && v.late_draw == 0, "late service %d late draw %d", v.late_service, v.late_draw)
	expect(v.overlaps == 0 && v.off_main == 0 && v.bad_depth == 0 && v.sync_draws == 0,
		"overlaps %d off-main %d bad depth %d synchronous draws %d", v.overlaps, v.off_main, v.bad_depth, v.sync_draws)
	expect(s.forbidden_cb == 0, "%d input or focus callbacks", s.forbidden_cb)
	fmt.printfln("SERVICE milestones=%d calls=%d draws=%d committed=%d abandoned=%d completions=%d late=%d closes=%d",
		int(v.m1) + int(v.m2) + int(v.m3), v.calls, s.draws, s.committed, s.abandoned, res.gpu.completed,
		v.late_service + v.late_draw, s.closes)
	// the window package stays reusable
	ok_session("after-service", 1, {GREEN, GREEN}, 0)
}

// Negative control: the same client with delivery dropped never leaves frame 1 and stalls.
scenario_service_dropped :: proc() {
	v: Svc
	v.base.plan = Plan{label = "service-dropped", frames = 2, colors = {RED, BLUE}}
	start := time.tick_now()
	res := window.run(config("service-dropped"), svc_hooks(false), &v)
	elapsed := f64(time.tick_since(start)) / 1e9
	s := &v.base
	expect(res.failure == .Stalled, "dropped delivery ended with %v, wanted Stalled", res.failure)
	expect(s.committed == 1 && s.draws == 1 && v.calls == 0 && !v.m1, "dropped delivery advanced: commits %d draws %d calls %d", s.committed, s.draws, v.calls)
	expect(elapsed >= 4.5 && elapsed < 20, "dropped delivery failed after %.2fs", elapsed)
	expect(s.closes == 1 && res.gpu.finished == res.gpu.submitted, "dropped teardown")
	fmt.printfln("DROPPED failure=%v committed=%d draws=%d calls=%d seconds=%.2f", res.failure, s.committed, s.draws, v.calls, elapsed)
}

// ---- refused facts ------------------------------------------------------------------------

POLICY_PROHIBITED :: 2
LOAD_NS :: 5_000_000_000
LOAD_READINGS :: 20 // per service call

h_refusal_service :: proc(w: ^window.Window, user: rawptr) {
	v := (^Svc)(user)
	v.calls += 1
	if v.close_called {
		return
	}
	app := AK.Application.sharedApplication()
	g_check_inert = false
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(POLICY_PROHIBITED))
	facts := window.unattended_process_facts()
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(POLICY_ACCESSORY))
	g_check_inert = true
	text: [256]u8
	line := window.unattended_facts_text(text[:], facts)
	expect(facts.exists && facts.policy == POLICY_PROHIBITED, "prohibited reading: %s", line)
	expect(!facts.active && !facts.running && !facts.key_window && facts.visible_windows == 0, "other facts: %s", line)
	expect(window.unattended_facts_inert(facts), "a prohibited reading was refused: %s", line)
	expect(strings.contains(line, "policy=2 "), "text: %s", line)
	// A refused reading made by hand: the process is not changed and nothing is shown.
	regular := facts
	regular.policy = 0
	refused_text: [256]u8
	refused := window.unattended_facts_text(refused_text[:], regular)
	expect(!window.unattended_facts_inert(regular), "a regular reading was accepted: %s", refused)
	fmt.printfln("REFUSED %s", refused)
	expect(window.unattended_process_inert(), "not inert after the policy was restored")
	fmt.printfln("REFUSAL %s", line)
	inert(&v.base, "after refusal")
	v.close_called = true
	window.request_close(w)
}

scenario_refusal :: proc() {
	v: Svc
	v.base.plan = Plan{label = "refusal", frames = 1, colors = {GREEN, GREEN}}
	h := svc_hooks(false)
	h.draw = h_draw
	h.unattended_service = h_refusal_service
	res := window.run(config("refusal"), h, &v)
	inert(nil, "after refusal return")
	expect(res.failure == .None && v.close_called, "refusal session: %v (%s)", res.failure, window.result_diag(&res))
	expect(v.base.closes == 1, "refusal closes %d", v.base.closes)
}

Load :: struct {
	base:  Svc, // first field: the shared session hooks take it
	start: time.Tick,
}

h_load_service :: proc(w: ^window.Window, user: rawptr) {
	l := (^Load)(user)
	v := &l.base
	if v.close_called {
		return
	}
	for _ in 0 ..< LOAD_READINGS {
		inert(&v.base, "service")
	}
	if i64(time.tick_since(l.start)) >= LOAD_NS {
		v.close_called = true
		window.request_close(w)
		return
	}
	snap := window.gpu_snapshot(w)
	if snap.finished == snap.submitted && int(snap.submitted) == v.base.committed {
		window.request_display(w) // keeps submitting, so the stall bound stays away
	}
}

scenario_load :: proc() {
	l := Load{start = time.tick_now()}
	l.base.base.plan = Plan{label = "load", colors = {GREEN, GREEN}}
	h := svc_hooks(false)
	h.draw = h_draw
	h.unattended_service = h_load_service
	res := window.run(config("load"), h, &l)
	s := &l.base.base
	inert(nil, "after load return")
	expect(res.failure == .None && l.base.close_called, "load session: %v (%s)", res.failure, window.result_diag(&res))
	expect(s.closes == 1 && res.gpu.finished == res.gpu.submitted, "load teardown")
	fmt.printfln("LOAD samples=%d refused=%d", g_samples, g_refused)
}

parse_scenario :: proc(name: string) -> (Scenario, bool) {
	switch name {
	case "service":
		return .Service, true
	case "service-dropped":
		return .Service_Dropped, true
	case "scripted-key":
		return .Scripted_Key, true
	case "sequence":
		return .Sequence, true
	case "invalid":
		return .Invalid, true
	case "singleton":
		return .Singleton, true
	case "failure":
		return .Failure, true
	case "stall":
		return .Stall, true
	case "refusal":
		return .Refusal, true
	case "load":
		return .Load, true
	}
	return {}, false
}

main :: proc() {
	if len(os.args) != 3 || os.args[1] != "--scenario" {
		fmt.eprintfln("usage: %s --scenario sequence|invalid|singleton|failure|stall|service|service-dropped|scripted-key|refusal|load", os.args[0])
		os.exit(2)
	}
	sc, valid := parse_scenario(os.args[2])
	if !valid {
		fmt.eprintfln("unknown scenario %s", os.args[2])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	switch sc {
	case .Sequence:
		scenario_sequence()
	case .Invalid:
		scenario_invalid()
	case .Singleton:
		scenario_singleton()
	case .Failure:
		scenario_failure()
	case .Stall:
		scenario_stall()
	case .Service:
		scenario_service()
	case .Service_Dropped:
		scenario_service_dropped()
	case .Scripted_Key:
		scenario_scripted_key()
	case .Refusal:
		scenario_refusal()
	case .Load:
		scenario_load()
	}
	free_all(context.temp_allocator)
	leaked := len(track.allocation_map) + len(track.bad_free_array)
	expect(leaked == 0, "%d leaked or bad-free allocations", leaked)
	ok := g_failed == 0
	fmt.printfln("CONSUMER scenario=%s ok=%v checks=%d failed=%d", os.args[2], ok, g_checks, g_failed)
	mem.tracking_allocator_destroy(&track)
	os.exit(0 if ok else 1)
}
