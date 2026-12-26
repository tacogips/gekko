#+build darwin
package main

// Native consumer of window.run_resident_unattended (impl-plans/gekko-quiet-resident/design.md).
// A separate package importing only the public window API plus gekko metal. It is a finite client:
// no status item, no event pump, no activation. Its turn callback is the whole data pump. Each
// scenario runs in a fresh process; `sequence` repeats two scopes in one process.
//
//   --scenario sequence    two scopes, each: window A (draw, Close, Ended, Idle) then a window B with a
//                          distinct owner (draw, Quit while Live)
//   --scenario recover     init rejected (one Ended, paired close), then a clean reopen and Close
//   --scenario invalid     every unsupported config is refused with Bad_Config and one Ended each; nil
//                          turn, worker thread and nested entry are rejected; a clean window follows
//   --scenario singleton   an incompatible application is rejected unchanged; after the client makes it
//                          Accessory the same call succeeds
//   --scenario stall       a Live attempt that makes no progress fails with Stalled in about five
//                          seconds; the next attempt in the same scope is clean
//
// Output: ordered `WIT ...` boundary witnesses (see tests/resident_unattended/check.py, which
// validates them independently), one `ENDED ...` per delivered Ended, `SCOPE ...` per scope and a
// final `CONSUMER scenario=<s> ok=<bool> ...`. Every check is an explicit conditional so optimized
// builds keep it. No terminal, launcher, activation helper, permission or global event is used.

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:thread"
import "core:time"
import gm "../../../metal"
import window "../../../window"
import AK "vendor:darwin/AppKit"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

POLICY_ACCESSORY :: 1

Color :: [3]f64

GREEN :: Color{0, 1, 0}
RED :: Color{1, 0, 0}
BLUE :: Color{0, 0, 1}

Bad :: enum {
	None,
	Not_Unattended,
	Activate,
	Nonactivating,
	Panel,
	Capture,
	Appearance,
	Backend,
	Service_Hook,
	Invalid_Size,
}

Plan :: struct {
	label:       string,
	frames:      int,
	colors:      [2]Color,
	reject_init: bool,
	hang:        bool, // never request or close after the first frame
	quit_live:   bool, // reply Quit while the window is Live
	bad:         Bad,
	want:        window.Failure,
}

Session :: struct {
	plan:          Plan,
	id:            int, // owner tag, distinct per attempt of the run
	attempt:       u64,
	w:             ^window.Window,
	open:          bool, // between init entry and close return
	inits:         int,
	closes:        int,
	quiesces:      int,
	draws:         int,
	dispositions:  int,
	committed:     int,
	abandoned:     int,
	resizes:       int,
	forbidden_cb:  int,
	path:          window.Present_Path,
	close_snap:    window.Gpu_Snapshot,
}

Client :: struct {
	plans:  []Plan,
	sess:   []Session,
	next:   int,
	cur:    ^Session,
	ended:  int,
	nested: bool, // run the nested entry checks at the first Idle
	last:   window.Result,
	last_ended: bool,
}

g_checks: int
g_failed: int
g_run: int
g_seq: int
g_check_inert := true

expect :: proc(cond: bool, what: string, args: ..any) {
	g_checks += 1
	if !cond {
		g_failed += 1
		fmt.eprintf("CHECK FAILED: ")
		fmt.eprintfln(what, ..args)
	}
}

b2i :: proc(b: bool) -> int {
	return 1 if b else 0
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

// One ordered boundary witness with the actual process and window probes at this instant.
witness :: proc(kind: string, attempt: u64, owner: int, w: ^window.Window) {
	g_seq += 1
	facts := window.unattended_process_facts() // one reading for the witness and its message
	exists := facts.exists
	inert := window.unattended_facts_inert(facts)
	st := window.unattended_window_state(w)
	d := window.unattended_dispatch_state(w)
	tg := window.unattended_target(w)
	snap: window.Gpu_Snapshot
	if w != nil {
		snap = window.gpu_snapshot(w)
	}
	fmt.printfln(
		"WIT run=%d seq=%d attempt=%d owner=%d kind=%s win=%d exists=%d inert=%d forb=%d key=%d main=%d vis=%d depth=%d ddepth=%d indraw=%d path=%s sub=%d fin=%d comp=%d failed=%d",
		g_run, g_seq, attempt, owner, kind, b2i(w != nil), b2i(exists), b2i(inert), window.unattended_forbidden_count(),
		b2i(st.key), b2i(st.main), b2i(st.visible), d.depth, d.draw_depth, b2i(d.in_draw), path_name(tg.path),
		snap.submitted, snap.finished, snap.completed, snap.failed,
	)
	if g_check_inert {
		text: [256]u8
		expect(!exists || inert, "process not inert at %s: %s", kind, window.unattended_facts_text(text[:], facts))
	}
	expect(!st.key && !st.main && !st.visible, "window key=%v main=%v visible=%v at %s", st.key, st.main, st.visible, kind)
	expect(window.unattended_forbidden_count() == 0, "forbidden call recorded at %s", kind)
}

// ---- hooks --------------------------------------------------------------------------------

h_init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gm.Renderer) -> bool {
	s := (^Session)(user)
	s.inits += 1
	s.w = w
	s.open = true
	expect(native.window != nil && native.view != nil && renderer != nil, "init handles")
	witness("init", s.attempt, s.id, w)
	return !s.plan.reject_init
}

h_resize :: proc(w: ^window.Window, user: rawptr, m: window.Metrics) {
	s := (^Session)(user)
	s.resizes += 1
	expect(m.width > 0 && m.height > 0 && m.scale > 0 && m.pixel_w > 0 && m.pixel_h > 0, "metrics positive")
}

h_draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
	s := (^Session)(user)
	s.draws += 1
	witness("draw", s.attempt, s.id, w)
	expect(f.renderer != nil && f.command_buffer != nil && f.pass != nil, "frame handles")
	expect(f.sequence == u32(s.committed + 1), "sequence %d for commit %d", f.sequence, s.committed + 1)
	tg := window.unattended_target(w)
	s.path = tg.path
	expect(tg.path == .Drawable || tg.path == .Offscreen, "presentation path %s at draw", path_name(tg.path))
	c := s.plan.colors[min(s.committed, len(s.plan.colors) - 1)]
	att := f.pass->colorAttachments()->object(0)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(MTL.ClearColor{c[0], c[1], c[2], 1})
	enc := f.command_buffer->renderCommandEncoderWithDescriptor(f.pass)
	if enc == nil {
		return false
	}
	enc->endEncoding()
	return true
}

h_disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
	s := (^Session)(user)
	s.dispositions += 1
	witness("disposition", s.attempt, s.id, s.w)
	if !committed {
		s.abandoned += 1
		return
	}
	s.committed += 1
	expect(sequence == u32(s.committed), "disposition sequence %d for commit %d", sequence, s.committed)
	if s.committed < s.plan.frames {
		window.request_display(s.w)
	}
}

h_quiesce :: proc(user: rawptr, reason: window.Reason) {
	s := (^Session)(user)
	s.quiesces += 1
	witness("quiesce", s.attempt, s.id, s.w)
}

h_close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
	s := (^Session)(user)
	s.closes += 1
	expect(native.window != nil && native.view != nil, "close handles")
	s.close_snap = window.gpu_snapshot(w)
	expect(s.close_snap.finished == s.close_snap.submitted, "GPU debt at close")
	witness("close", s.attempt, s.id, w)
	s.open = false
}

h_key :: proc(w: ^window.Window, user: rawptr, e: window.Key) -> bool {
	(^Session)(user).forbidden_cb += 1
	return false
}
h_pointer :: proc(w: ^window.Window, user: rawptr, e: window.Pointer) {(^Session)(user).forbidden_cb += 1}
h_scroll :: proc(w: ^window.Window, user: rawptr, e: window.Scroll) {(^Session)(user).forbidden_cb += 1}
h_focus :: proc(w: ^window.Window, user: rawptr, active: bool) {(^Session)(user).forbidden_cb += 1}

h_service :: proc(w: ^window.Window, user: rawptr) {}

hooks :: proc(bad: Bad) -> window.Hooks {
	h := window.Hooks {
		init = h_init, resize = h_resize, key = h_key, pointer = h_pointer, scroll = h_scroll, focus = h_focus,
		draw = h_draw, disposition = h_disposition, quiesce = h_quiesce, close = h_close,
	}
	if bad == .Service_Hook {
		h.unattended_service = h_service
	}
	return h
}

// The explicit opt-in: Config.unattended is part of every Open.
config :: proc(p: Plan, be: ^window.Backend) -> window.Config {
	c := window.Config{title = p.label, width = 320, height = 240, unattended = true}
	switch p.bad {
	case .None, .Service_Hook:
	case .Not_Unattended:
		c.unattended = false
	case .Activate:
		c.activate = true
	case .Nonactivating:
		c.nonactivating = true
	case .Panel:
		c.utility_panel = true
	case .Capture:
		c.capture_drawable = true
	case .Appearance:
		c.appearance = window.Backdrop_Request{surface = .Transparent}
	case .Backend:
		c.backend = be
	case .Invalid_Size:
		c.width = 0
	}
	return c
}

// ---- the finite client ----------------------------------------------------------------------

g_backend_probe: window.Backend

turn :: proc(ev: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	c := (^Client)(user)
	s := c.cur
	switch ev.phase {
	case .Idle:
		witness("turn-idle", ev.attempt, 0, nil)
		if c.nested {
			c.nested = false
			inner := window.run_resident_unattended(turn, user)
			expect(inner.failure == .Nested_Run, "nested entry returned %v", inner.failure)
			ordinary := window.run(window.Config{title = "inner", width = 10, height = 10, unattended = true}, hooks(.None), &Session{})
			expect(ordinary.failure == .Nested_Run, "run inside the scope returned %v", ordinary.failure)
		}
		if c.next >= len(c.plans) {
			return {action = .Quit}
		}
		s = &c.sess[c.next]
		c.cur = s
		c.next += 1
		s.id = c.next
		s.attempt = ev.attempt + 1
		return window.Resident_Request{action = .Open, config = config(s.plan, &g_backend_probe), hooks = hooks(s.plan.bad), user = s}
	case .Live:
		if s == nil || !s.open {
			expect(false, "Live turn without an open owned session")
			return {action = .Quit}
		}
		witness("turn-live", ev.attempt, s.id, s.w)
		expect(ev.attempt == s.attempt, "Live attempt %d, owner attempt %d", ev.attempt, s.attempt)
		if s.plan.hang {
			return {}
		}
		if s.committed >= s.plan.frames {
			return {action = .Quit if s.plan.quit_live else .Close}
		}
	case .Draining:
		witness("turn-drain", ev.attempt, s.id if s != nil else 0, nil)
	case .Ended:
		witness("turn-ended", ev.attempt, s.id if s != nil else 0, nil)
		c.ended += 1
		c.last = ev.result
		c.last_ended = true
		check_ended(s, ev)
	}
	return {}
}

check_ended :: proc(s: ^Session, ev: window.Resident_Event) {
	r := ev.result
	expect(s != nil && s.attempt == ev.attempt, "Ended for attempt %d, owner attempt %d", ev.attempt, s.attempt if s != nil else 0)
	if s == nil {
		return
	}
	expect(r.failure == s.plan.want, "%s: failure %v, wanted %v (%s)", s.plan.label, r.failure, s.plan.want, window.result_diag(&r))
	expect(s.closes == s.inits && s.closes <= 1, "%s: %d closes for %d inits", s.plan.label, s.closes, s.inits)
	expect(!s.open, "%s: still open at Ended", s.plan.label)
	expect(s.forbidden_cb == 0, "%s: %d input or focus callbacks", s.plan.label, s.forbidden_cb)
	expect(r.gpu.finished == r.gpu.submitted && r.gpu.failed == 0, "%s: GPU debt or failure after Ended", s.plan.label)
	if s.plan.want == .None {
		expect(s.committed == s.plan.frames, "%s: %d commits for %d frames", s.plan.label, s.committed, s.plan.frames)
		expect(r.reason == .Requested, "%s: reason %v", s.plan.label, r.reason)
		expect(r.gpu.submitted > 0 && int(r.gpu.submitted) == s.committed && r.gpu.completed == r.gpu.submitted,
			"%s: gpu %d/%d/%d for %d commits", s.plan.label, r.gpu.submitted, r.gpu.finished, r.gpu.completed, s.committed)
		expect(s.dispositions == s.draws, "%s: %d dispositions for %d draws", s.plan.label, s.dispositions, s.draws)
	}
	fmt.printfln(
		"ENDED run=%d attempt=%d owner=%d label=%s failure=%v reason=%v frames=%d committed=%d draws=%d inits=%d closes=%d path=%s gpu=%d/%d/%d/%d",
		g_run, ev.attempt, s.id, s.plan.label, r.failure, r.reason, s.plan.frames, s.committed, s.draws, s.inits, s.closes,
		path_name(s.path), r.gpu.submitted, r.gpu.finished, r.gpu.completed, r.gpu.failed,
	)
}

run_scope :: proc(label: string, plans: []Plan, nested := false) -> (c: ^Client, res: window.Result) {
	g_run += 1
	g_seq = 0
	c = new(Client)
	c.plans = plans
	c.sess = make([]Session, len(plans))
	for p, i in plans {
		c.sess[i].plan = p
	}
	c.nested = nested
	if g_check_inert {
		expect(!window.unattended_app_exists() || window.unattended_process_inert(), "process not inert before scope %s", label)
	}
	res = window.run_resident_unattended(turn, c)
	if g_check_inert {
		expect(window.unattended_app_exists() && window.unattended_process_inert(), "process not inert after scope %s", label)
	}
	expect(window.unattended_forbidden_count() == 0, "forbidden call during scope %s", label)
	expect(c.ended == len(plans), "scope %s: %d Ended for %d attempts", label, c.ended, len(plans))
	fmt.printfln("SCOPE run=%d label=%s failure=%v reason=%v attempts=%d ended=%d", g_run, label, res.failure, res.reason, len(plans), c.ended)
	return
}

release :: proc(c: ^Client) {
	delete(c.sess)
	free(c)
}

// ---- scenarios -------------------------------------------------------------------------------

two_windows :: proc(round: int) -> [2]Plan {
	return {
		{label = fmt.tprintf("library-%d", round), frames = 2, colors = {GREEN, RED}},
		{label = fmt.tprintf("reader-%d", round), frames = 1, colors = {BLUE, BLUE}, quit_live = true},
	}
}

scenario_sequence :: proc() {
	first_path := window.Present_Path.Unselected
	for round in 1 ..= 2 {
		plans := two_windows(round)
		c, res := run_scope(fmt.tprintf("sequence-%d", round), plans[:])
		// Quit while Live: the Result is the Ended result of the last attempt.
		expect(res.failure == .None && res.reason == .Requested, "scope %d result %v/%v", round, res.failure, res.reason)
		expect(c.sess[0].id != c.sess[1].id && c.sess[0].attempt + 1 == c.sess[1].attempt, "owners or attempts not distinct")
		for s in c.sess {
			if first_path == .Unselected {first_path = s.path}
			expect(s.path == first_path, "%s: presentation path changed from %s to %s", s.plan.label, path_name(first_path), path_name(s.path))
			expect(s.draws >= 1 && s.committed >= 1, "%s: no real draw", s.plan.label)
		}
		release(c)
	}
	fmt.printfln("PATH %s", path_name(first_path))
}

scenario_recover :: proc() {
	plans := [?]Plan {
		{label = "rejected", frames = 1, colors = {RED, RED}, reject_init = true, want = .Init_Rejected},
		{label = "recovered", frames = 1, colors = {GREEN, GREEN}},
	}
	c, res := run_scope("recover", plans[:])
	expect(res.failure == .None, "scope result %v after recovery", res.failure)
	expect(c.sess[0].inits == 1 && c.sess[0].closes == 1 && c.sess[0].draws == 0, "init rejection accounting")
	expect(c.sess[1].committed == 1, "recovered window committed %d", c.sess[1].committed)
	release(c)
	// A second scope in the same process is clean.
	plans2 := [?]Plan{{label = "again", frames = 1, colors = {BLUE, BLUE}}}
	c2, res2 := run_scope("recover-again", plans2[:])
	expect(res2.failure == .None && c2.sess[0].committed == 1, "next scope after recovery: %v", res2.failure)
	release(c2)
}

worker_result: window.Result

scenario_invalid :: proc() {
	expect(!window.unattended_app_exists(), "NSApp existed before any run")
	// rejected before AppKit is touched
	nilres := window.run_resident_unattended(nil, nil)
	expect(nilres.failure == .Bad_Config, "nil turn returned %v", nilres.failure)
	t := thread.create_and_start(proc() {
		worker_result = window.run_resident_unattended(turn, nil)
	})
	thread.join(t)
	thread.destroy(t)
	expect(worker_result.failure == .Not_Main_Thread, "worker entry returned %v", worker_result.failure)
	expect(!window.unattended_app_exists(), "a rejected entry created NSApp")
	expect(window.unattended_forbidden_count() == 0, "forbidden call during validation")
	plans := [?]Plan {
		{label = "not-unattended", frames = 1, bad = .Not_Unattended, want = .Bad_Config},
		{label = "activate", frames = 1, bad = .Activate, want = .Bad_Config},
		{label = "nonactivating", frames = 1, bad = .Nonactivating, want = .Bad_Config},
		{label = "panel", frames = 1, bad = .Panel, want = .Bad_Config},
		{label = "capture", frames = 1, bad = .Capture, want = .Bad_Config},
		{label = "appearance", frames = 1, bad = .Appearance, want = .Bad_Config},
		{label = "backend", frames = 1, bad = .Backend, want = .Bad_Config},
		{label = "service-hook", frames = 1, bad = .Service_Hook, want = .Bad_Config},
		{label = "invalid-size", frames = 1, bad = .Invalid_Size, want = .Bad_Config},
		{label = "clean", frames = 1, colors = {GREEN, GREEN}},
	}
	c, res := run_scope("invalid", plans[:], nested = true)
	expect(res.failure == .None, "scope result %v", res.failure)
	for s, i in c.sess {
		if i < len(plans) - 1 {
			expect(s.inits == 0 && s.closes == 0 && s.draws == 0, "%s ran hooks", s.plan.label)
		}
	}
	expect(c.sess[len(plans) - 1].committed == 1, "clean window after refusals committed %d", c.sess[len(plans) - 1].committed)
	release(c)
}

scenario_singleton :: proc() {
	app := AK.Application.sharedApplication()
	before := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	expect(before != NS.Integer(POLICY_ACCESSORY), "fresh process already accessory (%d)", before)
	g_check_inert = false
	plans := [?]Plan{{label = "incompatible", frames = 1, colors = {GREEN, GREEN}}}
	calls := 0
	c := new(Client)
	c.plans = plans[:]
	c.sess = make([]Session, 1)
	res := window.run_resident_unattended(turn, c)
	calls = c.ended + c.next
	expect(res.failure == .Bad_Config, "incompatible singleton returned %v", res.failure)
	expect(calls == 0, "the turn ran %d times against an incompatible process", calls)
	after := intrinsics.objc_send(NS.Integer, app, "activationPolicy")
	expect(after == before, "the rejected entry changed the activation policy %d -> %d", before, after)
	expect(!intrinsics.objc_send(bool, app, "isActive"), "the rejected entry activated the application")
	release(c)
	g_check_inert = true
	// The client now establishes the policy itself; the same call is accepted and reuses it.
	intrinsics.objc_send(bool, app, "setActivationPolicy:", NS.Integer(POLICY_ACCESSORY))
	plans2 := [?]Plan{{label = "reuse", frames = 1, colors = {GREEN, GREEN}}}
	c2, res2 := run_scope("reuse", plans2[:])
	expect(res2.failure == .None && c2.sess[0].committed == 1, "reuse result %v", res2.failure)
	expect(intrinsics.objc_send(NS.Integer, app, "activationPolicy") == NS.Integer(POLICY_ACCESSORY), "policy left changed")
	release(c2)
}

scenario_stall :: proc() {
	plans := [?]Plan {
		{label = "stalled", frames = 1, colors = {RED, RED}, hang = true, want = .Stalled},
		{label = "after-stall", frames = 1, colors = {GREEN, GREEN}},
	}
	start := time.tick_now()
	c, res := run_scope("stall", plans[:])
	elapsed := f64(time.tick_since(start)) / 1e9
	expect(res.failure == .None, "scope result %v", res.failure)
	expect(c.sess[0].committed == 1 && c.sess[1].committed == 1, "commits %d/%d", c.sess[0].committed, c.sess[1].committed)
	expect(elapsed >= 4.5 && elapsed < 20, "stall failed after %.2fs", elapsed)
	fmt.printfln("STALL seconds=%.2f", elapsed)
	release(c)
}

main :: proc() {
	if len(os.args) != 3 || os.args[1] != "--scenario" {
		fmt.eprintfln("usage: %s --scenario sequence|recover|invalid|singleton|stall", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	switch os.args[2] {
	case "sequence":
		scenario_sequence()
	case "recover":
		scenario_recover()
	case "invalid":
		scenario_invalid()
	case "singleton":
		scenario_singleton()
	case "stall":
		scenario_stall()
	case:
		fmt.eprintfln("unknown scenario %s", os.args[2])
		os.exit(2)
	}
	free_all(context.temp_allocator)
	leaked := len(track.allocation_map) + len(track.bad_free_array)
	expect(leaked == 0, "%d leaked or bad-free allocations", leaked)
	ok := g_failed == 0
	fmt.printfln("CONSUMER scenario=%s ok=%v checks=%d failed=%d", os.args[2], ok, g_checks, g_failed)
	mem.tracking_allocator_destroy(&track)
	os.exit(0 if ok else 1)
}
