#+build darwin
package dialogs

// Private deterministic auto-response fixtures for the AppKit lifecycle tests. Everything
// here exists only when the package is built with -define:DIALOGS_TEST_HOOKS=true. A
// production build contains none of it: the else branch below is three empty seams and
// the production path to the selected URLs. tests/dialogs/check.py verifies both the
// absent symbols and that a consumer cannot name a hook without the define.

import "base:intrinsics"
import "base:runtime"
import st "state"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

@(private)
TEST_HOOKS :: #config(DIALOGS_TEST_HOOKS, false)

@(private)
Presentation :: enum {
	Alert,
	Panel,
}

// Keeps every import referenced in both configurations.
@(private)
Import_Anchor :: struct {
	ctx: runtime.Context,
	obj: ObjC.id,
	ns:  NS.UInteger,
	ph:  st.Phase,
}

when !TEST_HOOKS {
	@(private)
	fixture_begin :: #force_inline proc(_: Presentation, _: Id) {}
	@(private)
	fixture_end :: #force_inline proc() {}
	// The production selection: exactly what the panel reports.
	@(private)
	selected_urls :: proc(panel: Id) -> Id {
		return intrinsics.objc_send(Id, panel, "URLs")
	}
} else {
	Test_Action :: enum {
		None, // observe, then abort the modal
		Click_Button, // perform a click on button `index` of an alert
		Press_Return,
		Press_Escape,
		Panel_Cancel,
		Panel_Select, // stop with OK and report one URL built from `path`
		Panel_Select_Two,
		Panel_Select_None,
	}

	Test_Observation :: struct {
		presented:        bool, // an actual modal window was observed
		timed_out:        bool,
		acted:            bool,
		is_alert:         bool,
		is_panel:         bool,
		modal_is_key:     bool,
		app_key_is_modal: bool,
		active:           bool,
		policy:           int, // activation policy observed during presentation
		buttons:          int,
		first_is_return:  bool,
		escape_last_only: bool,
		reentered:        bool,
		reentry_choose:   Result,
		reentry_index:    int,
		reentry_open:     Result,
		reentry_path:     string,
	}

	Test_Machine :: struct {
		phase:     int, // 0 idle, 1 pending, 2 done
		admitted:  int,
		completed: int,
	}

	MAX_TICKS :: 600 // 10 ms ticks

	g_ctx: runtime.Context
	g_action: Test_Action
	g_index: int
	g_path: string
	g_reenter: bool
	g_obs: Test_Observation
	g_subject: Id
	g_kind: Presentation
	g_timer: Id
	g_ticks: int
	g_seen_tick: int
	g_acted_tick: int
	g_override: Id
	g_presentations: int
	g_target_class: NS.Class
	g_target: Id
	g_host_mode: bool
	g_host_cb: proc()
	g_host_win: Id
	g_host_done: bool
	g_delegate: Id

	Point :: struct {
		x, y: f64,
	}
	Rect :: struct {
		x, y, w, h: f64,
	}

	// ---- arming and observation ------------------------------------------------------

	// Arms the next presentation. `path` is borrowed until the presentation ends; a
	// "url:" prefix selects a URL string instead of a file path.
	test_arm :: proc(action: Test_Action, index := 0, path := "", reenter := false) {
		g_ctx = context
		g_action, g_index, g_path, g_reenter = action, index, path, reenter
		g_obs = {}
		g_ticks, g_seen_tick, g_acted_tick = 0, 0, 0
		if g_override != nil {
			release_obj(g_override)
			g_override = nil
		}
	}

	test_observation :: proc() -> Test_Observation {
		return g_obs
	}

	test_presentations :: proc() -> int {
		return g_presentations
	}

	test_machine :: proc() -> Test_Machine {
		return Test_Machine{int(g_machine.phase), g_machine.admitted, g_machine.completed}
	}

	// ---- seams called by native.odin -------------------------------------------------

	@(private)
	fixture_begin :: proc(kind: Presentation, subject: Id) {
		g_presentations += 1
		g_subject, g_kind = subject, kind
		g_ticks = 0
		g_host_mode = false
		g_timer = make_timer()
	}

	@(private)
	fixture_end :: proc() {
		if g_timer != nil {
			intrinsics.objc_send(nil, g_timer, "invalidate")
			g_timer = nil
		}
		g_subject = nil
	}

	// Consumes the fixture selection, if any, and hands it to the enclosing pool.
	@(private)
	selected_urls :: proc(panel: Id) -> Id {
		if g_override != nil {
			u := g_override
			g_override = nil
			intrinsics.objc_send(Id, u, "autorelease")
			return u
		}
		return intrinsics.objc_send(Id, panel, "URLs")
	}

	// ---- timer target -----------------------------------------------------------------

	tick_imp :: proc "c" (self: ^NS.Object, _: NS.SEL, timer: ^NS.Object) {
		context = g_ctx
		tick(timer)
	}

	ensure_target :: proc() -> bool {
		if g_target != nil {
			return true
		}
		cls := ObjC.objc_lookUpClass("GekkoDialogsFixtureTarget")
		if cls == nil {
			super := intrinsics.objc_find_class("NSObject")
			cls = ObjC.objc_allocateClassPair(super, "GekkoDialogsFixtureTarget", 0)
			if cls == nil {
				return false
			}
			_ = ObjC.class_addMethod(cls,ObjC.sel_registerName("fire:"), auto_cast tick_imp, "v@:@")
			ObjC.objc_registerClassPair(cls)
		}
		g_target_class = cls
		raw := intrinsics.objc_send(Id, (Id)(cls), "alloc")
		g_target = intrinsics.objc_send(Id, raw, "init")
		return g_target != nil
	}

	make_timer :: proc() -> Id {
		if !ensure_target() {
			return nil
		}
		t := intrinsics.objc_send(Id, class_id("NSTimer"), "timerWithTimeInterval:target:selector:userInfo:repeats:", f64(0.01), g_target, ObjC.sel_registerName("fire:"), Id(nil), bool(true))
		mode := ns_string("kCFRunLoopCommonModes")
		defer release_obj(mode)
		loop := intrinsics.objc_send(Id, class_id("NSRunLoop"), "currentRunLoop")
		if t != nil && loop != nil {
			intrinsics.objc_send(nil, loop, "addTimer:forMode:", t, mode)
		}
		return t
	}

	stop_timer :: proc(timer: Id) {
		if timer != nil {
			intrinsics.objc_send(nil, timer, "invalidate")
		}
		if timer == g_timer {
			g_timer = nil
		}
	}

	key_is :: proc(button: Id, s: string) -> bool {
		k := intrinsics.objc_send(Id, button, "keyEquivalent")
		lit := ns_string(s)
		defer release_obj(lit)
		return k != nil && intrinsics.objc_send(bool, k, "isEqualToString:", lit)
	}

	make_url :: proc(path: string) -> Id {
		ns := ns_string(path[4:] if len(path) >= 4 && path[:4] == "url:" else path)
		defer release_obj(ns)
		if len(path) >= 4 && path[:4] == "url:" {
			return intrinsics.objc_send(Id, class_id("NSURL"), "URLWithString:", ns)
		}
		return intrinsics.objc_send(Id, class_id("NSURL"), "fileURLWithPath:", ns)
	}

	key_event :: proc(win: Id, chars: string, code: u16) -> Id {
		cs := ns_string(chars)
		defer release_obj(cs)
		return intrinsics.objc_send(
			Id,
			class_id("NSEvent"),
			"keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
			NS.UInteger(10),
			Point{},
			NS.UInteger(0),
			f64(0),
			intrinsics.objc_send(NS.Integer, win, "windowNumber"),
			Id(nil),
			cs,
			cs,
			bool(false),
			code,
		)
	}

	tick :: proc(timer: Id) {
		app := existing_app()
		g_ticks += 1
		if g_host_mode {
			host_tick(app, timer)
			return
		}
		win := intrinsics.objc_send(Id, app, "modalWindow")
		if g_obs.acted {
			if g_ticks - g_acted_tick > MAX_TICKS / 2 {
				g_obs.timed_out = true
				stop_timer(timer)
				intrinsics.objc_send(nil, app, "abortModal")
			}
			return
		}
		if win == nil {
			if g_ticks > MAX_TICKS {
				g_obs.timed_out = true
				stop_timer(timer)
			}
			return
		}
		if g_seen_tick == 0 {
			g_seen_tick = g_ticks
		}
		key := intrinsics.objc_send(bool, win, "isKeyWindow")
		// Purely passive: the observer never activates the app or keys the window. It only
		// waits a bounded time for the product's own presentation to become key.
		limit := 500
		if !key && g_ticks - g_seen_tick < limit {
			return // let the window become key before it is observed
		}
		g_obs.presented = true
		g_obs.modal_is_key = key
		g_obs.app_key_is_modal = intrinsics.objc_send(Id, app, "keyWindow") == win
		g_obs.active = intrinsics.objc_send(bool, app, "isActive")
		g_obs.policy = int(intrinsics.objc_send(NS.Integer, app, "activationPolicy"))
		buttons: Id
		if g_kind == .Alert {
			g_obs.is_alert = intrinsics.objc_send(Id, g_subject, "window") == win
			buttons = intrinsics.objc_send(Id, g_subject, "buttons")
			n := int(intrinsics.objc_send(NS.UInteger, buttons, "count"))
			g_obs.buttons = n
			if n > 0 {
				g_obs.first_is_return = key_is(intrinsics.objc_send(Id, buttons, "objectAtIndex:", NS.UInteger(0)), "\r")
				only := key_is(intrinsics.objc_send(Id, buttons, "objectAtIndex:", NS.UInteger(n - 1)), "\x1b")
				for i in 0 ..< n - 1 {
					if key_is(intrinsics.objc_send(Id, buttons, "objectAtIndex:", NS.UInteger(i)), "\x1b") {
						only = false
					}
				}
				g_obs.escape_last_only = only
			}
		} else {
			g_obs.is_panel = intrinsics.objc_send(bool, win, "isKindOfClass:", class_id("NSOpenPanel"))
		}
		if g_reenter {
			g_obs.reentered = true
			labels := [2]string{"x", "y"}
			g_obs.reentry_index, g_obs.reentry_choose = choose("reenter", "", labels[:])
			g_obs.reentry_path, g_obs.reentry_open = open_file("reenter", "reenter", context.allocator)
		}
		g_obs.acted = true
		g_acted_tick = g_ticks
		switch g_action {
		case .None:
			intrinsics.objc_send(nil, app, "abortModal")
		case .Click_Button:
			if buttons != nil && g_index >= 0 && g_index < g_obs.buttons {
				b := intrinsics.objc_send(Id, buttons, "objectAtIndex:", NS.UInteger(g_index))
				intrinsics.objc_send(nil, b, "performClick:", Id(nil))
			} else {
				intrinsics.objc_send(nil, app, "abortModal")
			}
		case .Press_Return:
			intrinsics.objc_send(nil, app, "sendEvent:", key_event(win, "\r", 36))
		case .Press_Escape:
			intrinsics.objc_send(nil, app, "sendEvent:", key_event(win, "\x1b", 53))
		case .Panel_Cancel:
			intrinsics.objc_send(nil, g_subject, "cancel:", Id(nil))
		case .Panel_Select, .Panel_Select_Two, .Panel_Select_None:
			raw := intrinsics.objc_send(Id, class_id("NSMutableArray"), "alloc")
			arr := intrinsics.objc_send(Id, raw, "init")
			count := 1 if g_action == .Panel_Select else (2 if g_action == .Panel_Select_Two else 0)
			for _ in 0 ..< count {
				intrinsics.objc_send(nil, arr, "addObject:", make_url(g_path))
			}
			g_override = arr
			intrinsics.objc_send(nil, app, "stopModalWithCode:", NS.Integer(1))
		}
	}

	// ---- host modal session -----------------------------------------------------------

	new_window :: proc() -> Id {
		raw := intrinsics.objc_send(Id, class_id("NSWindow"), "alloc")
		win := intrinsics.objc_send(Id, raw, "initWithContentRect:styleMask:backing:defer:", Rect{100, 100, 320, 200}, NS.UInteger(3), NS.UInteger(2), bool(false))
		if win != nil {
			intrinsics.objc_send(nil, win, "setReleasedWhenClosed:", bool(false))
		}
		return win
	}

	host_tick :: proc(app: Id, timer: Id) {
		if g_host_done {
			if g_ticks > MAX_TICKS {
				stop_timer(timer)
				intrinsics.objc_send(nil, app, "abortModal")
			}
			return
		}
		if intrinsics.objc_send(Id, app, "modalWindow") == g_host_win {
			g_host_done = true
			g_host_cb()
			stop_timer(timer)
			intrinsics.objc_send(nil, app, "stopModal")
		} else if g_ticks > MAX_TICKS {
			stop_timer(timer)
			intrinsics.objc_send(nil, app, "abortModal")
		}
	}

	// Runs a host-owned app-modal session on a plain window and calls `cb` once inside it.
	// Returns whether the callback ran inside the observed modal session.
	test_run_host_modal :: proc(cb: proc()) -> bool {
		app := existing_app()
		if app == nil || cb == nil {
			return false
		}
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		win := new_window()
		if win == nil {
			return false
		}
		g_ctx = context
		g_host_cb, g_host_win, g_host_done, g_host_mode, g_ticks = cb, win, false, true, 0
		g_timer = make_timer()
		intrinsics.objc_send(NS.Integer, app, "runModalForWindow:", win)
		stop_timer(g_timer)
		g_host_mode = false
		intrinsics.objc_send(nil, win, "orderOut:", Id(nil))
		release_obj(win)
		g_host_win = nil
		return g_host_done
	}

	// ---- host state -----------------------------------------------------------------

	test_policy :: proc() -> int {
		return int(intrinsics.objc_send(NS.Integer, existing_app(), "activationPolicy"))
	}

	test_set_policy :: proc(p: int) -> bool {
		return intrinsics.objc_send(bool, existing_app(), "setActivationPolicy:", NS.Integer(p))
	}

	test_install_delegate :: proc() -> rawptr {
		raw := intrinsics.objc_send(Id, class_id("NSObject"), "alloc")
		d := intrinsics.objc_send(Id, raw, "init")
		if d == nil {
			return nil
		}
		intrinsics.objc_send(nil, existing_app(), "setDelegate:", d)
		release_obj(g_delegate)
		g_delegate = d
		return rawptr(d)
	}

	test_delegate :: proc() -> rawptr {
		return rawptr(intrinsics.objc_send(Id, existing_app(), "delegate"))
	}

	// A visible titled window made key (activating the application first).
	test_make_key_window :: proc() -> rawptr {
		app := existing_app()
		win := new_window()
		if app == nil || win == nil {
			return nil
		}
		intrinsics.objc_send(nil, app, "activateIgnoringOtherApps:", bool(true))
		intrinsics.objc_send(nil, win, "makeKeyAndOrderFront:", Id(nil))
		return rawptr(win)
	}

	test_key_window :: proc() -> rawptr {
		return rawptr(intrinsics.objc_send(Id, existing_app(), "keyWindow"))
	}

	test_window_is_key :: proc(w: rawptr) -> bool {
		return w != nil && intrinsics.objc_send(bool, (Id)(w), "isKeyWindow")
	}

	test_close_window :: proc(w: rawptr) {
		if w != nil {
			intrinsics.objc_send(nil, (Id)(w), "orderOut:", Id(nil))
			release_obj((Id)(w))
		}
	}

	// Posts one application-defined event and reports whether the host loop delivered it.
	test_pump :: proc() -> bool {
		app := existing_app()
		if app == nil {
			return false
		}
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		ev := intrinsics.objc_send(
			Id,
			class_id("NSEvent"),
			"otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
			NS.UInteger(15),
			Point{},
			NS.UInteger(0),
			f64(0),
			NS.Integer(0),
			Id(nil),
			i16(7),
			NS.Integer(11),
			NS.Integer(0),
		)
		intrinsics.objc_send(nil, app, "postEvent:atStart:", ev, bool(false))
		date := intrinsics.objc_send(Id, class_id("NSDate"), "dateWithTimeIntervalSinceNow:", f64(0.2))
		mode := ns_string("kCFRunLoopDefaultMode")
		defer release_obj(mode)
		for _ in 0 ..< 32 {
			e := intrinsics.objc_send(Id, app, "nextEventMatchingMask:untilDate:inMode:dequeue:", ~NS.UInteger(0), date, mode, bool(true))
			if e == nil {
				return false
			}
			if intrinsics.objc_send(NS.UInteger, e, "type") == 15 && intrinsics.objc_send(i16, e, "subtype") == 7 {
				return true
			}
			intrinsics.objc_send(nil, app, "sendEvent:", e)
		}
		return false
	}

	// ---- file fixtures and the validation boundary ----------------------------------------

	// The TMPDIR of this process (set by the isolated runner); empty when absent.
	test_tmpdir :: proc(allocator := context.allocator) -> string {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		info := intrinsics.objc_send(Id, class_id("NSProcessInfo"), "processInfo")
		env := intrinsics.objc_send(Id, info, "environment")
		key := ns_string("TMPDIR")
		defer release_obj(key)
		d := intrinsics.objc_send(Id, env, "objectForKey:", key)
		if d == nil {
			return ""
		}
		s := string(intrinsics.objc_send(cstring, d, "UTF8String"))
		out := make([]u8, len(s), allocator)
		copy(out, s)
		return string(out)
	}

	@(private = "file")
	file_manager :: proc() -> Id {
		return intrinsics.objc_send(Id, class_id("NSFileManager"), "defaultManager")
	}

	test_fs_dir :: proc(path: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		p := ns_string(path)
		defer release_obj(p)
		return intrinsics.objc_send(bool, file_manager(), "createDirectoryAtPath:withIntermediateDirectories:attributes:error:", p, bool(true), Id(nil), rawptr(nil))
	}

	test_fs_file :: proc(path, content: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		p := ns_string(path)
		defer release_obj(p)
		data := intrinsics.objc_send(Id, class_id("NSData"), "dataWithBytes:length:", rawptr(raw_data(content)), NS.UInteger(len(content)))
		return intrinsics.objc_send(bool, file_manager(), "createFileAtPath:contents:attributes:", p, data, Id(nil))
	}

	test_fs_symlink :: proc(link, target: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		l, t := ns_string(link), ns_string(target)
		defer release_obj(l)
		defer release_obj(t)
		return intrinsics.objc_send(bool, file_manager(), "createSymbolicLinkAtPath:withDestinationPath:error:", l, t, rawptr(nil))
	}

	// True when two UTF-8 paths are canonically equivalent (same text under NFC), which
	// the file system treats as the same name.
	test_canonically_equal :: proc(a, b: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		x, y := ns_string(a), ns_string(b)
		defer release_obj(x)
		defer release_obj(y)
		if x == nil || y == nil {
			return false
		}
		px := intrinsics.objc_send(Id, x, "precomposedStringWithCanonicalMapping")
		py := intrinsics.objc_send(Id, y, "precomposedStringWithCanonicalMapping")
		return px != nil && py != nil && intrinsics.objc_send(bool, px, "isEqualToString:", py)
	}

	// The production validation of one selected URL, fed a file path.
	test_validate_path :: proc(path: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		ns := ns_string(path)
		defer release_obj(ns)
		_, ok := validate_url(intrinsics.objc_send(Id, class_id("NSURL"), "fileURLWithPath:", ns))
		return ok
	}

	// The same, fed an arbitrary URL string (remote authorities, other schemes).
	test_validate_url :: proc(s: string) -> bool {
		pool := NS.AutoreleasePool.alloc()->init()
		defer pool->drain()
		ns := ns_string(s)
		defer release_obj(ns)
		_, ok := validate_url(intrinsics.objc_send(Id, class_id("NSURL"), "URLWithString:", ns))
		return ok
	}
}
