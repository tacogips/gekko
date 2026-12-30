#+build darwin
package main

// Scripted runs of the example on a window that never activates the application. Native
// scripting stays in this file. Exit 0 with a final "PASS name" line only when every check held.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import ax "../../../accessibility"
import "../../../window"
import NS "core:sys/darwin/Foundation"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import AK "vendor:darwin/AppKit"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object

Script :: struct {
	name:   string,
	turn:   int,
	failed: int,
	timer:  ^NS.Timer,
	done:   bool,
	cover:  os.Process, // Owned by the scripted run until script_cleanup reaps it.
	cover_started: time.Tick,
}

@(private = "file")
expect :: proc(a: ^App, ok: bool, what: string, args: ..any) {
	if !ok {
		a.script.failed += 1
		fmt.printf("CHECK FAILED %s turn %d: ", a.script.name, a.script.turn)
		fmt.printfln(what, ..args)
	}
}

@(private = "file")
application :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
}

@(private = "file")
finish_script :: proc(a: ^App) {
	a.script.done = true
	a.script.timer->invalidate()
	window.request_close(a.w)
}

// ---- visibility ---------------------------------------------------------------------

@(private = "file")
heard_exactly :: proc(a: ^App, want: []window.Visibility) {
	got := a.heard[:min(a.heard_n, len(a.heard))]
	expect(a, a.heard_n == len(want) && slice.equal(got, want), "heard %v, want %v", got, want)
}

@(private = "file")
menu_is :: proc(a: ^App, open: bool) {
	expect(a, menu_open(a) == open, "menu open %v, want %v", menu_open(a), open)
	if !open {expect(a, a.closed_why == .Hide, "closed with %v, want Hide", a.closed_why)}
}

@(private = "file")
screen_locked :: proc() -> bool {
	session := CG.SessionCopyCurrentDictionary()
	if session == nil {return false}
	defer CF.Release(session)
	key := NS.String.stringWithUTF8String("CGSSessionScreenIsLocked")
	value := (^NS.Number)(CF.DictionaryGetValue(session, key))
	return value != nil && value->boolValue()
}

@(private = "file")
report_cover :: proc(win: ^AK.Window, locked: bool) {
	fmt.printfln("screen locked=%v main display asleep=%v", locked, CG.DisplayIsAsleep(CG.MainDisplayID()))
	number := win->windowNumber()
	if number <= 0 || u64(number) > u64(max(u32)) {
		fmt.printfln("on-screen windows above: test window number unavailable (%d)", number)
		return
	}
	windows := CG.WindowListCopyWindowInfo(.OnScreenAboveWindow, CG.WindowID(number))
	if windows == nil {
		fmt.println("on-screen windows above: unavailable")
		return
	}
	defer CF.Release(windows)
	fmt.printfln("on-screen windows above: %d", CF.ArrayGetCount(windows))
	for i in 0 ..< CF.ArrayGetCount(windows) {
		row := CF.DictionaryRef(CF.ArrayGetValueAtIndex(windows, i))
		owner := CF.DictionaryGetValue(row, CG.WindowOwnerName)
		layer := (^NS.Number)(CF.DictionaryGetValue(row, CG.WindowLayer))
		bounds := CF.DictionaryRef(CF.DictionaryGetValue(row, CG.WindowBounds))
		rect: CG.Rect
		has_bounds := bounds != nil && bool(CG.RectMakeWithDictionaryRepresentation(bounds, &rect))
		fmt.printfln("owner=%q layer=%v bounds=%v available=%v",
		             text_of(Id(owner)), layer->intValue() if layer != nil else -1, rect, has_bounds)
	}
}

@(private = "file")
cover_open :: proc(a: ^App, win: ^AK.Window) -> os.Error {
	frame := win->frame()
	buffers: [5][64]byte
	args := []string{
		os.args[0], "--cover-window", fmt.bprintf(buffers[0][:], "%d", os.get_pid()),
		fmt.bprintf(buffers[1][:], "%.6f", frame.origin.x - 2),
		fmt.bprintf(buffers[2][:], "%.6f", frame.origin.y - 2),
		fmt.bprintf(buffers[3][:], "%.6f", frame.size.width + 4),
		fmt.bprintf(buffers[4][:], "%.6f", frame.size.height + 4),
	}
	child, err := os.process_start({command = args, stderr = os.stderr})
	if err != nil {return err}
	a.script.cover = child
	a.script.cover_started = time.tick_now()
	return nil
}

cover_window :: proc(args: []string) -> int {
	if len(args) != 5 {return 2}
	parent, valid := strconv.parse_int(args[0], 10)
	if !valid || parent <= 1 || parent != os.get_ppid() {return 2}
	values: [4]f64
	for &value, i in values {
		parsed, ok := strconv.parse_f64(args[i + 1])
		if !ok || !(parsed >= -1_000_000 && parsed <= 1_000_000) {return 2}
		value = parsed
	}
	if values[2] <= 0 || values[3] <= 0 {return 2}
	frame := CG.Rect{{values[0], values[1]}, {values[2], values[3]}}
	NS.scoped_autoreleasepool()
	app := AK.Application.sharedApplication()
	if app == nil || !app->setActivationPolicy(.Accessory) {return 1}
	app->finishLaunching()
	cover := AK.Window.alloc()->initWithContentRect_styleMask_backing_defer(frame, {}, .Buffered, false)
	if cover == nil {return 1}
	cover->setReleasedWhenClosed(false)
	defer cover->release()
	defer cover->close()
	cover->setOpaque(true)
	cover->setBackgroundColor(AK.Color.blackColor())
	cover->setHasShadow(false)
	cover->setIgnoresMouseEvents(true)
	cover->setLevel(AK.NormalWindowLevel)
	cover->orderFrontRegardless()
	for os.get_ppid() == parent {
		NS.scoped_autoreleasepool()
		if app->isActive() {return 1}
		NS.RunLoop.currentRunLoop()->runUntilDate(NS.Date.dateWithTimeIntervalSinceNow(0.1))
	}
	return 0
}

script_cleanup :: proc(a: ^App) {
	if cover := a.script.cover; cover.pid != 0 {
		a.script.cover = {}
		kill_err := os.process_kill(cover)
		state, wait_err := os.process_wait(cover, os.TIMEOUT_INFINITE if kill_err == nil else 0)
		expect(a, kill_err == nil && wait_err == nil && state.exited && state.signal == int(posix.Signal.SIGKILL),
		       "cover helper cleanup: pid=%d kill=%v wait=%v exit=%d signal=%d",
		       cover.pid, kill_err, wait_err, state.exit_code, state.signal)
	}
}

@(private = "file")
Cover_Position :: enum {Missing, Above, Below}

@(private = "file")
cover_position :: proc(win: ^AK.Window, pid: int) -> Cover_Position {
	if pid == 0 {return .Missing}
	windows := CG.WindowListCopyWindowInfo(.OnScreenOnly, 0)
	if windows == nil {return .Missing}
	defer CF.Release(windows)
	target := win->windowNumber()
	if target <= 0 {return .Missing}
	test_rect, cover_rect: CG.Rect
	test_row, cover_row: CF.Index = -1, -1
	for i in 0 ..< CF.ArrayGetCount(windows) {
		row := CF.DictionaryRef(CF.ArrayGetValueAtIndex(windows, i))
		number := (^NS.Number)(CF.DictionaryGetValue(row, CG.WindowNumber))
		owner := (^NS.Number)(CF.DictionaryGetValue(row, CG.WindowOwnerPID))
		layer := (^NS.Number)(CF.DictionaryGetValue(row, CG.WindowLayer))
		bounds := CF.DictionaryRef(CF.DictionaryGetValue(row, CG.WindowBounds))
		if bounds == nil {continue}
		if number != nil && number->longLongValue() == i64(target) {
			if CG.RectMakeWithDictionaryRepresentation(bounds, &test_rect) {test_row = i}
		} else if owner != nil && i64(owner->intValue()) == i64(pid) && layer != nil && layer->intValue() == 0 {
			if CG.RectMakeWithDictionaryRepresentation(bounds, &cover_rect) {cover_row = i}
		}
	}
	if test_row == -1 || cover_row == -1 || !CG.RectContainsRect(cover_rect, test_rect) {return .Missing}
	return .Above if cover_row < test_row else .Below
}

// Each turn that acts first checks what the previous action produced.
@(private = "file")
visibility_turn :: proc(a: ^App) {
	win := Id(window.native_window(a.w))
	app := application()
	nobody: Id
	H, V :: window.Visibility.Hidden, window.Visibility.Visible
	locked := screen_locked()
	heard := a.heard[:min(a.heard_n, len(a.heard))]
	for v in heard {
		if v == .Covered {
			report_cover((^AK.Window)(win), locked)
			if !locked && cover_position((^AK.Window)(win), a.script.cover.pid) == .Above {
				fmt.println("cover helper above target")
			}
			expect(a, false, "Covered was heard: %v", heard)
			finish_script(a)
			return
		}
	}
	if locked {
		report_cover((^AK.Window)(win), locked)
		expect(a, false, "screen is locked")
		finish_script(a)
		return
	}
	switch a.script.turn {
	case 1:
		if a.script.name == "cover" {
			if err := cover_open(a, (^AK.Window)(win)); err != nil {
				expect(a, false, "could not start the cover helper: %v", err)
				finish_script(a)
			}
		}
	case 2:
		if a.script.name == "cover" && cover_position((^AK.Window)(win), a.script.cover.pid) == .Missing {
			if time.tick_since(a.script.cover_started) < 5 * time.Second {
				a.script.turn -= 1
				return
			}
			report_cover((^AK.Window)(win), locked)
			expect(a, false, "no matching on-screen window from cover helper pid=%d", a.script.cover.pid)
			finish_script(a)
		}
	case 10:
		if a.script.name == "cover" {
			position := cover_position((^AK.Window)(win), a.script.cover.pid)
			expect(a, position == .Below, "cover helper pid=%d position=%v, want Below", a.script.cover.pid, position)
		}
		script_cleanup(a)
		heard_exactly(a, {})
		menu_is(a, true)
		intrinsics.objc_send(nil, win, "orderOut:", nobody)
	case 20:
		heard_exactly(a, {H})
		menu_is(a, false)
		intrinsics.objc_send(nil, win, "orderFrontRegardless")
		expect(a, open_menu(a), "could not reopen the menu")
	case 30:
		heard_exactly(a, {H, V})
		menu_is(a, true)
		intrinsics.objc_send(nil, app, "hide:", nobody)
	case 40:
		heard_exactly(a, {H, V, H})
		menu_is(a, false)
		intrinsics.objc_send(nil, app, "unhideWithoutActivation")
	case 50:
		heard_exactly(a, {H, V, H, V})
		menu_is(a, false)
		intrinsics.objc_send(nil, win, "miniaturize:", nobody)
	case 70:
		heard_exactly(a, {H, V, H, V, H})
		menu_is(a, false)
		intrinsics.objc_send(nil, win, "deminiaturize:", nobody)
	case 90:
		heard_exactly(a, {H, V, H, V, H, V})
		menu_is(a, false)
		finish_script(a)
	}
}

// ---- rows ---------------------------------------------------------------------------

when ax.AX_TEST_POSTS {
	@(private = "file")
	Post :: struct {target: rawptr, name: string}
	@(private = "file")
	g_posts: [32]Post
	@(private = "file")
	g_post_count: int

	@(private = "file")
	record_post :: proc(target: rawptr, name: cstring, info: rawptr) {
		if g_post_count < len(g_posts) {g_posts[g_post_count] = {target, string(name)}}
		g_post_count += 1
	}
}

@(private = "file")
children_of :: proc(a: ^App) -> (rows: [ROWS]Id, count: int) {
	view := Id(window.native_view(a.w))
	children := intrinsics.objc_send(Id, view, "accessibilityChildren")
	total := int(intrinsics.objc_send(NS.UInteger, children, "count"))
	// Registered at run time, so a cached class lookup would keep the first miss.
	cls := ObjC.objc_getClass("GekkoAccessibilityElement")
	for i in 0 ..< total {
		item := intrinsics.objc_send(Id, children, "objectAtIndex:", NS.UInteger(i))
		if cls != nil && intrinsics.objc_send(bool, item, "isKindOfClass:", cls) {
			if count < ROWS {rows[count] = item}
			count += 1
		}
	}
	return
}

@(private = "file")
text_of :: proc(value: Id) -> string {
	if value == nil {return ""}
	return string(intrinsics.objc_send(cstring, value, "UTF8String"))
}

// Role, label, selection, enabled and value of every row, read back through the view.
@(private = "file")
check_rows :: proc(a: ^App, role: string) -> (rows: [ROWS]Id) {
	count: int
	rows, count = children_of(a)
	expect(a, count == ROWS, "%d rows published", count)
	if count != ROWS {return}
	for row, i in rows {
		got := text_of(intrinsics.objc_send(Id, row, "accessibilityRole"))
		expect(a, got == role, "row %d role %q, want %q", i, got, role)
		label := text_of(intrinsics.objc_send(Id, row, "accessibilityLabel"))
		expect(a, label == NAMES[i], "row %d label %q", i, label)
		expect(a, intrinsics.objc_send(bool, row, "isAccessibilitySelected") == (i == a.selected), "row %d selection", i)
		expect(a, intrinsics.objc_send(bool, row, "isAccessibilityEnabled") == (i != DISABLED_ROW), "row %d enabled", i)
		expect(a, intrinsics.objc_send(Id, row, "accessibilityValue") == nil, "row %d has a value", i)
	}
	expect(a, !intrinsics.objc_send(bool, rows[DISABLED_ROW], "accessibilityPerformPress"), "the disabled row took a press")
	return
}

// Publishes after moving the selection and checks what was posted: the layout notification,
// then at most one selection notification.
@(private = "file")
move_and_check :: proc(a: ^App, selected: int, note: string) {
	when ax.AX_TEST_POSTS {
		a.selected = selected
		g_post_count = 0
		expect(a, publish_rows(a), "publish")
		rows, count := children_of(a)
		if count != ROWS {
			expect(a, false, "%d rows", count)
			return
		}
		want := 1 if note == "" else 2
		expect(a, g_post_count == want, "%d notifications, want %d: %v", g_post_count, want, g_posts[:min(g_post_count, len(g_posts))])
		expect(a, g_posts[0].name == "AXLayoutChanged", "first notification %s", g_posts[0].name)
		if note != "" && g_post_count == 2 {
			target := rawptr(rows[selected])
			if note == "AXSelectedChildrenChanged" {target = rawptr(intrinsics.objc_send(Id, rows[selected], "accessibilityParent"))}
			expect(a, g_posts[1].name == note && g_posts[1].target == target, "notification %s on the wrong target or name, want %s", g_posts[1].name, note)
		}
	}
}

@(private = "file")
rows_turn :: proc(a: ^App) {
	switch a.script.turn {
	case 2:
		check_rows(a, "AXMenuItem")
		move_and_check(a, 0, "") // unchanged selection posts nothing more
		move_and_check(a, 2, "AXMenuItemSelected")
		check_rows(a, "AXMenuItem")
	case 3:
		a.role = .Button
		move_and_check(a, 2, "") // already selected under the same id
		check_rows(a, "AXButton")
		move_and_check(a, 0, "AXSelectedChildrenChanged")
		check_rows(a, "AXButton")
	case 4:
		finish_script(a)
	}
}

// ---- driver -------------------------------------------------------------------------

@(private = "file")
tick :: proc "c" (user: rawptr, _: ^NS.Timer) {
	context = runtime.default_context()
	a := (^App)(user)
	if a.script.done {return}
	a.script.turn += 1
	expect(a, !intrinsics.objc_send(bool, application(), "isActive"), "the application is active")
	switch a.script.name {
	case "visibility", "cover":
		visibility_turn(a)
	case "rows":
		rows_turn(a)
	}
}

// Called from the init hook. Without a scenario nothing is scripted.
script_start :: proc(a: ^App) -> bool {
	if a.script.name == "" {return true}
	native := (^AK.Window)(window.native_window(a.w))
	if native == nil {return false}
	native->setLevel(AK.FloatingWindowLevel)
	when ax.AX_TEST_POSTS {
		ax.test_post_observer = record_post
	} else {
		if a.script.name == "rows" {
			fmt.eprintln("rows needs -define:AX_TEST_POSTS=true")
			return false
		}
	}
	block := NS.Block_createGlobalWithParam(a, tick)
	a.script.timer = NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast block)
	return a.script.timer != nil
}

script_finish :: proc(a: ^App, res: window.Result) -> int {
	expect(a, window.result_ok(res), "window result %v", res.failure)
	expect(a, a.script.done, "the scenario did not run to the end")
	if a.script.name == "visibility" || a.script.name == "cover" {expect(a, a.heard_n == 6, "%d values heard", a.heard_n)}
	if a.script.failed != 0 {return 1}
	fmt.printfln("PASS %s", a.script.name)
	return 0
}
