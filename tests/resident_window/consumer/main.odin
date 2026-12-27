#+build darwin
package main

// Finite native consumer of window.run_resident (tests/resident_window/design.md). A real
// accessory application with a real status item and a real scene_paint window, driven by an
// in-process user (driver.odin). Each scenario runs in its own fresh process:
//
//   --scenario reopen       open from the menu, close the window natively, post a benign
//                           event and edit the menu while closed, reopen, quit while live
//   --scenario menu_close   open, close from the menu, edit the menu while closed, quit
//                           while closed (the resident scope ends with no window)
//   --scenario idle_quit    quit from the menu before any window was ever opened
//   --scenario rejected     the first attempt's init is rejected, the retry succeeds, quit
//   --scenario cycles       three open and native-close cycles, then quit while idle
//   --scenario ordinary     ordinary blocking window.run in a fresh process (regular policy),
//                           with the guard exclusion checked from inside the session
//
// Output lines: `MILESTONE <n> <name>` in order, one `ATTEMPT ...` per delivered Ended, one
// `WITNESS ...` line per native target and a final `CONSUMER scenario=<s> ok=<bool> ...`.
// Exit 0 only when every check passed, no allocation leaked and the run returned cleanly.
// Command meanings live here, not in the library. The Frame handed to the draw hook is
// forwarded unchanged; its fields are never read.

import "core:fmt"
import "core:mem"
import "core:os"
import paint "../../../scene_paint"
import si "../../../status_item"
import ui "../../../ui"
import window "../../../window"

// The gate builds the consumer with -define:WINDOW_HIDDEN_PRESENTATION=true: the window
// package then never orders, keys or activates the window (window/hidden_darwin.odin). The
// interactive build omits the define and shows the window as an application would.
HIDDEN :: #config(WINDOW_HIDDEN_PRESENTATION, false)

CMD_OPEN :: 1
CMD_CLOSE :: 2
CMD_EDIT :: 3
CMD_QUIT :: 9

TITLE :: "Gekko Resident Consumer"
MAX_TURNS :: 3000
POLICY_ACCESSORY :: 1
POLICY_REGULAR :: 0

Scenario :: enum {
	Reopen,
	Menu_Close,
	Idle_Quit,
	Rejected,
	Cycles,
	Ordinary,
}

App :: struct {
	scenario:      Scenario,
	handle:        si.Handle,
	rev:           u64, // the status item's current revision
	sec_a:         [3]si.Row,
	sec_b:         [1]si.Row,
	secs:          [2]si.Section,
	edited:        bool, // the checked state of the edit row
	edits_ok:      int,
	edit_flag:     bool, // intent recorded by the handler; the update runs after the batch
	open_flag:     bool,
	close_flag:    bool,
	quit_flag:     bool,
	turns:         int,
	// session bookkeeping
	painter:       paint.Painter,
	host:          paint.Host,
	scene_window:  ui.Window,
	reject_next:   bool,
	draws:         int, // successful paint.draw returns, total
	session_draws: int,
	opens:         int, // admitted opens
	binds:         int, // painter bindings created
	gen_init_bind: int, // the binding seen by an accepted on_init of the current generation
	gen_close_bnd: int, // the binding seen by on_close of the current generation
	gen_init_ok:   int, // accepted on_init calls of the current generation
	gen_close:     int, // on_close calls of the current generation
	init_ok_total: int,
	close_total:   int,
	ended:         int,
	ended_ok:      int,
	ended_failed:  int,
	cycle:         int,
	step:          int, // scenario script position
	pending_wait:  int, // turns to wait after a click
	submitted:     u32,
	finished:      u32,
	milestones:    int,
	last_phase:    window.Resident_Phase,
	failed_checks: int,
	title:         string,
	// status events
	clicks:        int,
	events:        int,
	expect_id:     u64,
	// closed-state evidence
	closed_pumps:  int,
	benign_posted: bool,
	benign_seen:   bool,
	// application invariants
	app_delegate:  Id,
	nested_done:   bool,
	// ordinary scenario
	ord_nested:    bool,
}

milestone :: proc(a: ^App, name: string) {
	a.milestones += 1
	fmt.printfln("MILESTONE %d %s", a.milestones, name)
}

check :: proc(a: ^App, ok: bool, what: string) {
	if !ok {
		a.failed_checks += 1
		fmt.eprintln("CONSUMER check failed:", what)
	}
}

// ---- status item ------------------------------------------------------------------------

build_spec :: proc(a: ^App) -> si.Spec {
	a.sec_a = {
		{kind = .Action, id = CMD_OPEN, title = "Open window", enabled = true},
		{kind = .Action, id = CMD_CLOSE, title = "Close window", enabled = true},
		{kind = .Action, id = CMD_EDIT, title = "Edited", enabled = true, checked = a.edited},
	}
	a.sec_b = {{kind = .Action, id = CMD_QUIT, title = "Quit", enabled = true}}
	a.secs = {{a.sec_a[:]}, {a.sec_b[:]}}
	return si.Spec{title = "Resident", tooltip = "Gekko resident window consumer", sections = a.secs[:]}
}

// Handlers only record intent; nothing here updates, pumps or waits.
on_event :: proc(ev: si.Event, user: rawptr) {
	a := (^App)(user)
	a.events += 1
	check(a, ev.handle == a.handle && ev.revision == a.rev && ev.id == a.expect_id, "event handle, revision and id")
	switch ev.id {
	case CMD_OPEN:
		a.open_flag = true
	case CMD_CLOSE:
		a.close_flag = true
	case CMD_EDIT:
		a.edit_flag = true
	case CMD_QUIT:
		a.quit_flag = true
	}
}

// One pump with a positive wait, then every queued menu event, then the deferred update.
pump :: proc(a: ^App) {
	status, res := si.pump_once(10)
	if res != .Ok {
		check(a, false, "pump_once")
		return
	}
	if status == .Dispatched && a.benign_posted {
		a.benign_seen = true
	}
	for _ in 0 ..< 32 {
		r := si.dispatch_one(a.handle, on_event, a)
		if r == .Empty {
			break
		}
		if r != .Ok {
			check(a, false, "dispatch_one")
			break
		}
	}
	over, ores := si.take_overflow(a.handle)
	check(a, ores == .Ok && !over, "take_overflow")
	if a.edit_flag {
		a.edit_flag = false
		a.edited = !a.edited
		release_menu() // the capture of the old revision is relinquished before the update
		if si.update(a.handle, build_spec(a)) == .Ok {
			a.edits_ok += 1
			a.rev += 1
		} else {
			check(a, false, "si.update")
		}
	}
}

// ---- window ------------------------------------------------------------------------------

build_scene :: proc(w: ^ui.Window) -> bool {
	ui.window_init(w)
	if ui.begin_frame(w, {0, 0, 320, 180}) != .None {return false}
	if ui.add_decoration(w, {0, 0, 320, 180}, .Ordinary, {0.1, 0.2, 0.6, 1}) != .None {return false}
	if ui.add_decoration(w, {20, 20, 120, 60}, .Ordinary, {0.9, 0.4, 0.1, 0.8}) != .None {return false}
	if _, err := ui.commit_frame(w); err != .None {return false}
	return true
}

// The frame is forwarded unchanged; the metrics come from the public accessor.
on_draw :: proc(h: ^paint.Host, w: ^window.Window, f: window.Frame) -> bool {
	a := (^App)(h.user)
	m, ok := window.current_metrics(w)
	if !ok {
		return false
	}
	s := h.scene
	s.width, s.height, s.scale = m.width, m.height, m.scale
	if paint.draw(h.painter, f, s) != .None {
		return false
	}
	a.draws += 1
	a.session_draws += 1
	if a.scenario == .Ordinary && !a.ord_nested {
		ordinary_inside(a)
	}
	return true
}

// The deallocation witnesses are attached before the init is accepted or rejected.
on_init :: proc(h: ^paint.Host, w: ^window.Window) -> bool {
	a := (^App)(h.user)
	nw := Id(window.native_window(w))
	nv := Id(window.native_view(w))
	check(a, witness_attach(nw, .Window), "witness NSWindow")
	check(a, witness_attach(nv, .View), "witness MTKView")
	check(a, witness_attach(delegate_of(nw), .Window_Delegate), "witness window delegate")
	check(a, witness_attach(delegate_of(nv), .View_Delegate), "witness view delegate")
	check(a, h.painter != nil && h.painter.state != nil && a.binds == a.opens, "a fresh binding at init")
	if a.reject_next {
		a.reject_next = false
		return false
	}
	a.gen_init_ok += 1
	a.gen_init_bind = a.binds
	return true
}

on_close :: proc(h: ^paint.Host, w: ^window.Window, reason: window.Reason) {
	a := (^App)(h.user)
	a.gen_close += 1
	a.gen_close_bnd = a.binds
	check(a, h.painter != nil && h.painter.state != nil, "the painter is still bound in on_close")
}

// The request of an admitted open. The painter is created per attempt: its close hook
// destroys it, and a rejected attempt leaves it for the consumer to destroy.
open_request :: proc(a: ^App) -> window.Resident_Request {
	if a.painter.state != nil {
		paint.destroy(&a.painter)
	}
	check(a, a.painter.state == nil, "no stale binding before a reopen")
	if paint.init(&a.painter, {max_quads = 512, max_labels = 4}) != .None {
		check(a, false, "painter init")
		return {action = .Quit}
	}
	a.binds += 1
	a.session_draws = 0
	a.gen_init_ok, a.gen_close, a.gen_init_bind, a.gen_close_bnd = 0, 0, 0, 0
	a.host = paint.Host {
		painter  = &a.painter,
		on_init  = on_init,
		on_close = on_close,
		draw     = on_draw,
		user     = a,
		scene    = {scene = &a.scene_window, generation = 1, clear = {0, 0, 0, 1}},
	}
	a.opens += 1
	return window.Resident_Request {
		action = .Open,
		config = {title = a.title, width = 320, height = 180},
		hooks  = paint.hooks(),
		user   = &a.host,
	}
}

// ---- scenarios -----------------------------------------------------------------------------
// A script step is taken only when its precondition holds; it clicks as the user would. The
// decision itself (open, close, quit) comes from the menu events the click produced, which the
// next turn's single pump dispatches.

live_ready :: proc(a: ^App) -> bool {
	when HIDDEN {
		if a.session_draws < 1 {
			return false
		}
		check(a, visible_windows(a.title) == 0 && !app_active(), "a live window stays hidden")
		return count_windows(a.title) == 1
	} else {
		return a.session_draws >= 1 && visible_windows(a.title) == 1
	}
}

click :: proc(a: ^App, row: string, id: u64) {
	a.expect_id = id
	a.clicks += 1
	check(a, click_menu_row(row), row)
	a.step += 1
}

// Posts the benign event; the next pump must send it and return Dispatched.
post_benign :: proc(a: ^App) {
	a.benign_seen = false
	a.benign_posted = post_benign_event()
	check(a, a.benign_posted, "post benign event")
}

script :: proc(a: ^App, ev: window.Resident_Event) {
	switch a.scenario {
	case .Ordinary:
	case .Idle_Quit:
		if a.step == 0 && ev.phase == .Idle {
			milestone(a, "quit_requested_idle")
			click(a, "Quit", CMD_QUIT)
		}
	case .Reopen:
		switch a.step {
		case 0:
			if ev.phase == .Idle {
				milestone(a, "open_requested")
				click(a, "Open window", CMD_OPEN)
			}
		case 1:
			if ev.phase == .Live && live_ready(a) {
				milestone(a, "frames_before_close")
				check(a, count_windows(a.title) == 1, "one window while live")
				check(a, perform_close(a.title), "perform_close")
				a.step += 1
			}
		case 2:
			if ev.phase == .Idle && a.ended == 1 {
				milestone(a, "closed_idle")
				check(a, count_windows(a.title) == 0 && visible_windows(a.title) == 0, "no window while closed")
				post_benign(a)
				a.step += 1
			}
		case 3:
			if a.benign_seen {
				check(a, count_windows(a.title) == 0, "no old window before the menu edit")
				milestone(a, "closed_event_sent")
				click(a, "Edited", CMD_EDIT)
			}
		case 4:
			if a.edits_ok == 1 {
				milestone(a, "menu_updated_while_closed")
				checked, found := menu_row_checked("Edited")
				check(a, found && checked, "edited row is checked in the native menu")
				check(a, count_windows(a.title) == 0, "no old window before the reopen")
				click(a, "Open window", CMD_OPEN)
			}
		case 5:
			if ev.phase == .Live && live_ready(a) && a.opens == 2 {
				milestone(a, "frames_after_reopen")
				milestone(a, "quit_requested_live")
				click(a, "Quit", CMD_QUIT)
			}
		}
	case .Menu_Close:
		switch a.step {
		case 0:
			if ev.phase == .Idle {
				milestone(a, "open_requested")
				click(a, "Open window", CMD_OPEN)
			}
		case 1:
			if ev.phase == .Live && live_ready(a) {
				milestone(a, "frames_before_close")
				click(a, "Close window", CMD_CLOSE)
			}
		case 2:
			if ev.phase == .Idle && a.ended == 1 {
				milestone(a, "closed_idle")
				post_benign(a)
				a.step += 1
			}
		case 3:
			if a.benign_seen {
				milestone(a, "closed_event_sent")
				click(a, "Edited", CMD_EDIT)
			}
		case 4:
			if a.edits_ok == 1 {
				milestone(a, "menu_updated_while_closed")
				milestone(a, "quit_requested_idle")
				click(a, "Quit", CMD_QUIT)
			}
		}
	case .Rejected:
		switch a.step {
		case 0:
			if ev.phase == .Idle {
				a.reject_next = true
				milestone(a, "open_requested_rejecting")
				click(a, "Open window", CMD_OPEN)
			}
		case 1:
			if ev.phase == .Idle && a.ended == 1 {
				milestone(a, "rejected_ended")
				click(a, "Open window", CMD_OPEN)
			}
		case 2:
			if ev.phase == .Live && live_ready(a) && a.opens == 2 {
				milestone(a, "frames_after_retry")
				milestone(a, "quit_requested_live")
				click(a, "Quit", CMD_QUIT)
			}
		}
	case .Cycles:
		switch a.step % 3 {
		case 0:
			if a.cycle >= 3 {
				if ev.phase == .Idle {
					milestone(a, "quit_requested_idle")
					click(a, "Quit", CMD_QUIT)
				}
			} else if ev.phase == .Idle && a.ended == a.cycle {
				click(a, "Open window", CMD_OPEN)
			}
		case 1:
			if ev.phase == .Live && live_ready(a) && a.opens == a.cycle + 1 {
				milestone(a, fmt.tprintf("cycle_%d_frames", a.cycle + 1))
				check(a, perform_close(a.title), "perform_close")
				a.step += 1
			}
		case 2:
			if ev.phase == .Idle && a.ended == a.cycle + 1 {
				a.cycle += 1
				a.step += 1
			}
		}
	}
}

// ---- the turn ------------------------------------------------------------------------------

record_ended :: proc(a: ^App, r: window.Result) {
	a.ended += 1
	fmt.printfln(
		"ATTEMPT %d failure=%v reason=%v submitted=%d finished=%d completed=%d failed=%d settled=%v ok=%v draws=%d",
		a.ended, r.failure, r.reason, r.gpu.submitted, r.gpu.finished, r.gpu.completed, r.gpu.failed, r.gpu.settled,
		window.result_ok(r), a.session_draws,
	)
	if a.painter.state != nil {
		paint.destroy(&a.painter) // a rejected attempt: the library never took ownership
	}
	a.submitted += r.gpu.submitted
	a.finished += r.gpu.finished
	a.init_ok_total += a.gen_init_ok
	a.close_total += a.gen_close
	if window.result_ok(r) {
		a.ended_ok += 1
		check(a, r.gpu.submitted > 0 && r.gpu.finished == r.gpu.completed && r.gpu.settled, "a rendered attempt settled")
		check(a, a.session_draws >= 1, "frames before the close")
		check(a, a.gen_init_ok == 1 && a.gen_close == 1, "one accepted on_init and one on_close per successful generation")
		check(a, a.gen_init_bind == a.binds && a.gen_close_bnd == a.binds, "init and close saw this generation's binding")
	} else {
		a.ended_failed += 1
		check(a, a.scenario == .Rejected && r.failure == .Init_Rejected, "only the deliberate rejection may fail")
		check(a, a.gen_init_ok == 0 && a.gen_close == 0, "no accepted init and no on_close for a rejected init")
	}
}

// The application invariants that must survive every cycle.
check_app :: proc(a: ^App) {
	check(a, app_policy() == POLICY_ACCESSORY, "accessory policy")
	check(a, app_delegate() == a.app_delegate, "the application delegate is unchanged")
	check(a, !app_running(), "no NSApplication.run is active")
}

// Inside the resident scope both entry points are refused by the shared guard, before any
// callback.
nested_turn :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	(^int)(user)^ += 1
	return {action = .Quit}
}

nested_checks :: proc(a: ^App) {
	calls := 0
	check(a, window.run_resident(nested_turn, &calls).failure == .Nested_Run && calls == 0, "nested run_resident is refused")
	check(a, window.run({title = "nested"}, {}, nil).failure == .Nested_Run, "nested run is refused")
}

turn :: proc(ev: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	a := (^App)(user)
	a.turns += 1
	a.last_phase = ev.phase
	if a.turns > MAX_TURNS {
		check(a, false, "turn budget exhausted")
		return {action = .Quit}
	}
	if !a.nested_done {
		a.nested_done = true
		nested_checks(a)
	}
	check_app(a)
	if ev.phase == .Ended {
		record_ended(a, ev.result)
		a.open_flag, a.close_flag = false, false
		return {action = .Wait}
	}
	pump(a) // the only pump of this turn
	if ev.phase == .Idle && a.ended > 0 {
		a.closed_pumps += 1
	}
	if a.failed_checks != 0 || a.quit_flag {
		return {action = .Quit}
	}
	if ev.phase == .Idle && a.open_flag {
		a.open_flag = false
		return open_request(a)
	}
	if ev.phase == .Live && a.close_flag {
		a.close_flag = false
		return {action = .Close}
	}
	if ev.phase != .Idle {
		a.open_flag = false
	}
	// AppKit may retire a closed window on a later run loop turn. Never send a scripted
	// command to an earlier window with the same title.
	if ev.phase != .Idle || a.ended == 0 || count_windows(a.title) == 0 {
		script(a, ev)
	}
	return {action = .Wait}
}

// ---- ordinary blocking run -----------------------------------------------------------------

noop_turn :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	(^int)(user)^ += 1
	return {action = .Quit}
}

// Inside the first successful frame of the blocking run: both drivers are refused and the app's
// own window is closed through performClose, delivered by the application loop.
ordinary_inside :: proc(a: ^App) {
	a.ord_nested = true
	calls := 0
	check(a, window.run_resident(noop_turn, &calls).failure == .Nested_Run && calls == 0, "resident entry refused inside run")
	check(a, window.run({title = "nested"}, {}, nil).failure == .Nested_Run, "nested run refused inside run")
	// The first frame can be drawn reentrantly during front, before the loop is entered, so
	// neither visibility nor the running loop is asserted here.
	check(a, perform_close_later(a.title, 0.05), "schedule performClose")
}

ordinary_run :: proc(a: ^App) {
	calls := 0
	// Before any application exists the resident entry refuses without calling the turn.
	check(a, window.run_resident(noop_turn, &calls).failure == .Bad_Config && calls == 0, "resident entry needs an application")
	milestone(a, "ordinary_started")
	a.painter = {}
	if paint.init(&a.painter, {max_quads = 512, max_labels = 4}) != .None {
		check(a, false, "painter init")
		return
	}
	a.host = paint.Host {
		painter = &a.painter,
		on_init = on_init,
		draw    = on_draw,
		user    = a,
		scene   = {scene = &a.scene_window, generation = 1, clear = {0, 0, 0, 1}},
	}
	a.opens += 1
	a.binds += 1
	r := window.run({title = a.title, width = 320, height = 180}, paint.hooks(), &a.host)
	milestone(a, "ordinary_returned")
	fmt.printfln(
		"ATTEMPT 1 failure=%v reason=%v submitted=%d finished=%d completed=%d failed=%d settled=%v ok=%v draws=%d",
		r.failure, r.reason, r.gpu.submitted, r.gpu.finished, r.gpu.completed, r.gpu.failed, r.gpu.settled,
		window.result_ok(r), a.session_draws,
	)
	a.ended += 1
	check(a, window.result_ok(r) && r.reason == .Native_Closed, "ordinary run ended through the native close")
	check(a, r.gpu.submitted > 0 && r.gpu.finished == r.gpu.completed && r.gpu.finished == r.gpu.submitted && r.gpu.settled, "ordinary frames settled")
	check(a, a.ord_nested && a.session_draws >= 1, "a frame was rendered inside the ordinary run")
	a.submitted, a.finished = r.gpu.submitted, r.gpu.finished
	// The ordinary run made the application regular; the resident driver now refuses it.
	check(a, app_policy() == POLICY_REGULAR, "the ordinary run uses the regular policy")
	check(a, window.run_resident(noop_turn, &calls).failure == .Bad_Config && calls == 0, "resident entry refuses a regular application")
	check(a, !app_running(), "the loop ended")
	if a.painter.state != nil {
		paint.destroy(&a.painter)
	}
	milestone(a, "ordinary_guard_released")
}

// ---- run -----------------------------------------------------------------------------------

expected_milestones :: proc(s: Scenario) -> int {
	switch s {
	case .Reopen:
		return 7
	case .Menu_Close:
		return 6
	case .Idle_Quit:
		return 1
	case .Rejected:
		return 4
	case .Cycles:
		return 4
	case .Ordinary:
		return 3
	}
	return -1
}

expected_ended :: proc(s: Scenario) -> int {
	switch s {
	case .Reopen:
		return 2 // the native close, then the quit while live
	case .Menu_Close:
		return 1
	case .Idle_Quit:
		return 0
	case .Rejected:
		return 2 // the rejection, then the retry ended by the quit while live
	case .Cycles:
		return 3
	case .Ordinary:
		return 1
	}
	return -1
}

report_witnesses :: proc(a: ^App) {
	for k in Witness {
		fmt.printfln("WITNESS %v attached=%d deallocated=%d", k, g_attached[k], g_deallocated[k])
	}
	for k in Witness {
		if k == .Menu {
			check(a, g_attached[k] > 0 || a.scenario == .Ordinary, "menu coverage is positive")
		} else {
			check(a, g_attached[k] == a.opens, fmt.tprintf("%v attached once per admitted open", k))
		}
		check(a, g_deallocated[k] == g_attached[k], fmt.tprintf("%v deallocated == attached", k))
	}
}

scenario_run :: proc(s: Scenario) -> (ok: bool) {
	a := new(App)
	defer free(a)
	a.scenario = s
	a.title = fmt.aprintf("%s %d", TITLE, os.get_pid())
	defer delete(a.title)

	if !witness_register() {
		fmt.eprintln("CONSUMER: cannot register witnesses")
		return false
	}
	if !build_scene(&a.scene_window) {
		fmt.eprintln("CONSUMER: scene build failed")
		return false
	}
	defer ui.window_close(&a.scene_window)
	if s == .Ordinary {
		ordinary_run(a)
		return finish_ordinary(a)
	}
	if !observe_menus() {
		fmt.eprintln("CONSUMER: cannot observe menus")
		return false
	}
	defer unobserve_menus()
	if res := si.begin_accessory(); res != .Ok {
		fmt.eprintln("CONSUMER: begin_accessory:", res)
		return false
	}
	a.app_delegate = app_delegate()
	h, res := si.attach(build_spec(a))
	if res != .Ok {
		fmt.eprintln("CONSUMER: attach:", res)
		return false
	}
	a.handle = h
	a.rev = h.lifetime // the first revision of a handle is its lifetime
	milestone(a, "attached")
	check(a, g_menu != nil, "status menu observed")
	check_app(a)

	r := window.run_resident(turn, a)
	release_menu() // the capture is relinquished before detach
	check(a, si.detach(a.handle) == .Ok, "status item detached")
	unobserve_menus()
	check_app(a)
	calls := 0
	// The guard is released: a nil turn is refused for its own reason, not as nested.
	check(a, window.run_resident(nil, &calls).failure == .Bad_Config, "the run guard was released")

	if a.painter.state != nil {
		paint.destroy(&a.painter)
	}
	// The final result: a terminal quit returns the owned attempt, or an empty result.
	check(a, r.failure == .None, "run_resident returned without a failure")
	if s == .Reopen || s == .Rejected {
		check(a, window.result_ok(r) && r.gpu.submitted > 0, "the final live attempt rendered and settled")
	}
	check(a, a.quit_flag, "the run ended through the menu's Quit")
	// Collect the deferred native releases with fresh pools, outside the driver, with a healthy
	// pump and without any further application turn.
	for _ in 0 ..< 200 {
		if a.failed_checks != 0 || (count_windows(a.title) == 0 && witnesses_settled()) {
			break
		}
		_, pump_result := si.pump_once(5)
		if pump_result != .Ok {
			check(a, false, "final pump")
			break
		}
	}
	check(a, count_windows(a.title) == 0, "no window remains")
	report_witnesses(a)
	check(a, a.milestones - 1 == expected_milestones(s), fmt.tprintf("milestone count %d", a.milestones - 1))
	// Every admitted attempt delivers exactly one Ended, a live quit's included.
	check(a, a.ended == expected_ended(s) && a.ended == a.opens, fmt.tprintf("ended count %d", a.ended))
	check(a, a.ended_failed == (1 if s == .Rejected else 0), "exact rejection count")
	check(a, a.init_ok_total == a.ended_ok && a.close_total == a.ended_ok, "accepted init and close totals")
	check(a, a.submitted == a.finished, "all submitted frames finished")
	check(a, a.draws >= 1 || s == .Idle_Quit, "frames were rendered")
	check(a, a.clicks == a.events, "every click produced exactly one event")
	if s != .Idle_Quit && s != .Rejected && s != .Cycles {
		check(a, a.closed_pumps >= 1, "positive closed pump turns")
		check(a, a.benign_seen, "the benign event was sent while closed")
	}
	if s == .Cycles {
		check(a, a.closed_pumps >= 1, "positive closed pump turns")
	}
	fmt.printfln(
		"CONSUMER scenario=%v ok=%v turns=%d opens=%d ended=%d draws=%d edits=%d closed_pumps=%d final_failure=%v final_gpu=%d/%d/%d/%d checks_failed=%d",
		s, a.failed_checks == 0, a.turns, a.opens, a.ended, a.draws, a.edits_ok, a.closed_pumps, r.failure,
		r.gpu.submitted, r.gpu.finished, r.gpu.completed, r.gpu.failed, a.failed_checks,
	)
	return a.failed_checks == 0
}

finish_ordinary :: proc(a: ^App) -> bool {
	for _ in 0 ..< 200 {
		if count_windows(a.title) == 0 && witnesses_settled() {
			break
		}
		pump_run_loop(0.01)
	}
	check(a, count_windows(a.title) == 0, "no window remains")
	report_witnesses(a)
	check(a, a.milestones == expected_milestones(.Ordinary), fmt.tprintf("milestone count %d", a.milestones))
	check(a, a.submitted == a.finished, "all submitted frames finished")
	fmt.printfln(
		"CONSUMER scenario=%v ok=%v turns=%d opens=%d ended=%d draws=%d edits=%d closed_pumps=%d final_failure=%v final_gpu=%d/%d/%d/%d checks_failed=%d",
		a.scenario, a.failed_checks == 0, a.turns, a.opens, a.ended, a.draws, a.edits_ok, a.closed_pumps, window.Failure.None,
		a.submitted, a.finished, a.finished, 0, a.failed_checks,
	)
	return a.failed_checks == 0
}

parse_scenario :: proc(name: string) -> (Scenario, bool) {
	switch name {
	case "reopen":
		return .Reopen, true
	case "menu_close":
		return .Menu_Close, true
	case "idle_quit":
		return .Idle_Quit, true
	case "rejected":
		return .Rejected, true
	case "cycles":
		return .Cycles, true
	case "ordinary":
		return .Ordinary, true
	}
	return {}, false
}

main :: proc() {
	if len(os.args) != 3 || os.args[1] != "--scenario" {
		fmt.eprintfln("usage: %s --scenario reopen|menu_close|idle_quit|rejected|cycles|ordinary", os.args[0])
		os.exit(2)
	}
	s, known := parse_scenario(os.args[2])
	if !known {
		fmt.eprintln("CONSUMER: unknown scenario", os.args[2])
		os.exit(2)
	}
	when HIDDEN {
		// The ordinary run makes the application regular and runs its loop: interactive only.
		if s == .Ordinary {
			fmt.eprintln("CONSUMER: the ordinary scenario needs the interactive build")
			os.exit(2)
		}
	}
	original := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, original)
	context.allocator = mem.tracking_allocator(&track)
	ok := scenario_run(s)
	context.allocator = original // restore before the tracker is inspected and destroyed
	code := 0 if ok else 1
	outstanding := len(track.allocation_map) + len(track.bad_free_array)
	if outstanding != 0 {
		fmt.eprintfln("CONSUMER memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
