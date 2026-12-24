#+build darwin
package main

// Scripted runs of the example on a window that never activates the application. Native
// scripting stays in this file. Exit 0 with a final "PASS name" line only when every check held.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:slice"
import ax "../../../accessibility"
import "../../../window"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object

Script :: struct {
	name:   string,
	turn:   int,
	failed: int,
	timer:  ^NS.Timer,
	done:   bool,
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

// Each turn that acts first checks what the previous action produced.
@(private = "file")
visibility_turn :: proc(a: ^App) {
	win := Id(window.native_window(a.w))
	app := application()
	nobody: Id
	H, V :: window.Visibility.Hidden, window.Visibility.Visible
	for v in a.heard[:min(a.heard_n, len(a.heard))] {
		if v == .Covered {
			expect(a, false, "Covered was heard: another window covers this one, or the hidden test is wrong: %v", a.heard[:a.heard_n])
			finish_script(a)
			return
		}
	}
	switch a.script.turn {
	case 10:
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
	case "visibility":
		visibility_turn(a)
	case "rows":
		rows_turn(a)
	}
}

// Called from the init hook. Without a scenario nothing is scripted.
script_start :: proc(a: ^App) -> bool {
	if a.script.name == "" {return true}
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
	if a.script.name == "visibility" {expect(a, a.heard_n == 6, "%d values heard", a.heard_n)}
	if a.script.failed != 0 {return 1}
	fmt.printfln("PASS %s", a.script.name)
	return 0
}
