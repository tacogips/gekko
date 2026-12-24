#+build darwin
package main

// Test driver of the example. It plays the user on a window that is never ordered: it sends
// performClose:, clicks the real close button and sends terminate: from the unattended
// service hook. One scenario per process, because an allowed quit exits it.
//
// Exit 0 with a final "PASS name" line only when every check held. For a quit scenario that
// line is printed by an exit handler, after AppKit decided to terminate.

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "../../../window"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object

foreign import objc_runtime "system:objc"
@(default_calling_convention = "c")
foreign objc_runtime {
	object_setClass :: proc(obj: rawptr, cls: NS.Class) -> NS.Class ---
}

Script :: struct {
	step: proc(e: ^Editor, turn: int) -> bool, // false: finished, tear down
	turn: int,
}

g_failed: int
g_name: string
g_expect_exit: bool // the scenario passes only by exiting through terminate:
g_exiting: ^Editor
g_exit_asks, g_exit_saves: int

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		g_failed += 1
		fmt.printf("CHECK FAILED %s: ", g_name)
		fmt.printfln(what, ..args)
	}
}

app :: proc() -> Id {
	return intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
}
native :: proc(e: ^Editor) -> Id {return Id(window.native_window(e.w))}
press :: proc(e: ^Editor) {intrinsics.objc_send(nil, native(e), "performClose:", Id(nil))}
quit :: proc() {intrinsics.objc_send(nil, app(), "terminate:", Id(nil))}
app_delegate :: proc() -> Id {return intrinsics.objc_send(Id, app(), "delegate")}

// The click a user makes, without a cursor or a visible window.
click :: proc(e: ^Editor) {
	button := intrinsics.objc_send(Id, native(e), "standardWindowButton:", NS.UInteger(0))
	expect(button != nil, "no close button")
	intrinsics.objc_send(nil, button, "performClick:", Id(nil))
}

on_exit :: proc "c" () {
	context = runtime.default_context()
	if !g_expect_exit {return}
	e := g_exiting
	expect(e.asks == g_exit_asks && e.saves == g_exit_saves, "at exit: asks %d saves %d", e.asks, e.saves)
	expect(e.closes == 0, "the close hook ran before a quit")
	if g_failed == 0 {fmt.printfln("PASS %s", g_name)}
}

// ---- scenarios ----------------------------------------------------------------------

step_close :: proc(e: ^Editor, turn: int) -> bool {
	switch turn {
	case 0:
		e.dirty = true
		press(e)
		expect(e.asks == 1 && e.question != 0 && e.source == .Window, "performClose: did not ask")
		press(e)
		click(e)
		expect(!window.perform_close(e.w) && e.asks == 1, "a repeat asked again: %d", e.asks)
		first := e.question
		expect(answer(e, .Keep) && e.dirty, "keep")
		expect(!window.complete_close(first, true), "an answered request was answered twice")
	case 1:
		// The window survived a whole turn after the refusal.
		click(e)
		expect(e.asks == 2 && e.question != 0, "the close button did not ask")
		expect(answer(e, .Save), "save")
		expect(!window.complete_close(e.question, true), "zero id accepted")
	case:
		expect(false, "the window outlived an allowed close")
		return false
	}
	return true
}

step_clean_close :: proc(e: ^Editor, turn: int) -> bool {
	press(e)
	expect(e.asks == 1 && turn == 0, "asks %d turn %d", e.asks, turn)
	return true
}

step_teardown :: proc(e: ^Editor, turn: int) -> bool {
	e.dirty = true
	press(e)
	expect(e.question != 0, "no question")
	return false // request_close while the question is open
}

g_late: window.Close_Id

step_late :: proc(e: ^Editor, turn: int) -> bool {
	expect(!window.complete_close(g_late, true), "a late answer was accepted")
	e.dirty = true
	press(e)
	expect(e.question != 0 && e.question != g_late, "id reused")
	expect(!window.complete_close(g_late, true) && !e.w.stopped, "a late answer closed the reopened window")
	return false
}

step_quit :: proc(e: ^Editor, turn: int) -> bool {
	switch turn {
	case 0:
		e.dirty = true
		quit() // returns at once
		expect(e.asks == 1 && e.question != 0 && e.source == .Quit, "terminate: did not ask")
		quit() // with NSTerminateLater this second one would exit here
		press(e)
		expect(e.asks == 1, "a repeat asked again: %d", e.asks)
		expect(answer(e, .Keep), "keep")
	case 1:
		press(e) // a pending close refuses a quit
		quit()
		expect(e.asks == 2 && e.source == .Window, "quit asked over an open question")
		expect(answer(e, .Keep), "keep 2")
		quit()
		expect(e.asks == 3 && e.source == .Quit, "asks %d", e.asks)
		g_expect_exit, g_exit_asks, g_exit_saves = true, 3, 1
		answer(e, .Save)
		g_expect_exit = false
		expect(false, "an allowed quit returned")
	}
	return turn == 0
}

step_clean_quit :: proc(e: ^Editor, turn: int) -> bool {
	g_expect_exit, g_exit_asks, g_exit_saves = true, 1, 0
	quit()
	g_expect_exit = false
	expect(false, "an allowed quit returned")
	return false
}

step_nohook :: proc(e: ^Editor, turn: int) -> bool {
	expect(app_delegate() == nil, "a delegate was installed without a hook")
	e.dirty = true
	press(e)
	expect(e.asks == 0 && turn == 0, "asked without a hook")
	return true
}

step_nohook_quit :: proc(e: ^Editor, turn: int) -> bool {
	e.dirty = true
	g_expect_exit = true
	quit()
	g_expect_exit = false
	expect(false, "terminate: returned")
	return false
}

imp_self :: proc "c" (self: Id, _: NS.SEL) -> Id {return self}

// A subclass of the object's class whose `sel` returns the object itself. Nothing is shown.
claims :: proc(obj: Id, name, sel: cstring) -> (restore: NS.Class) {
	base := intrinsics.objc_send(NS.Class, obj, "class")
	c := ObjC.objc_allocateClassPair(base, name, 0)
	ObjC.class_addMethod(c, ObjC.sel_registerName(sel), auto_cast imp_self, "@@:")
	ObjC.objc_registerClassPair(c)
	return object_setClass(obj, c)
}

step_modal :: proc(e: ^Editor, turn: int) -> bool {
	e.dirty = true
	for case_ in 0 ..< 2 {
		obj := native(e) if case_ == 0 else app()
		old := claims(obj, "SheetWindow" if case_ == 0 else "ModalApp", "attachedSheet" if case_ == 0 else "modalWindow")
		press(e)
		quit()
		expect(e.asks == 0 && !e.w.stopped, "asked while a sheet or modal was up (%d)", case_)
		object_setClass(obj, old)
	}
	press(e)
	expect(e.asks == 1, "not asked afterwards")
	return false
}

on_service :: proc(w: ^window.Window, user: rawptr) {
	e := (^Editor)(user)
	turn := e.script.turn
	e.script.turn += 1
	if !e.script.step(e, turn) {
		window.request_close(w)
	}
}

drive :: proc(e: ^Editor, step: proc(e: ^Editor, turn: int) -> bool, with_hook := true) -> window.Result {
	s := Script{step = step}
	e.script = &s
	defer e.script = nil
	g_exiting = e
	h := hooks()
	h.unattended_service = on_service
	if !with_hook {h.close_request = nil}
	res := window.run({title = "close request", width = 200, height = 100, unattended = true}, h, e)
	expect(res.failure == .None || res.failure == .Delegate, "failure %v %s", res.failure, window.result_diag(&res))
	expect(window.unattended_forbidden_count() == 0, "forbidden calls %d", window.unattended_forbidden_count())
	expect(window.unattended_process_inert(), "not inert: policy %d active %v running %v key %v",
		intrinsics.objc_send(NS.Integer, app(), "activationPolicy"), intrinsics.objc_send(bool, app(), "isActive"),
		intrinsics.objc_send(bool, app(), "isRunning"), intrinsics.objc_send(Id, app(), "keyWindow") != nil)
	return res
}

run_scenario :: proc(name: string) -> int {
	g_name = name
	libc.atexit(on_exit)
	e := new(Editor) // read by the exit handler
	want := window.Reason.Native_Closed
	res: window.Result
	switch name {
	case "close":
		res = drive(e, step_close)
		expect(e.saves == 1, "saves %d", e.saves)
	case "clean-close":
		res = drive(e, step_clean_close)
	case "late":
		want = .Requested
		r := drive(e, step_teardown)
		expect(r.reason == .Requested && e.closes == 1, "teardown was blocked: %v", r.reason)
		g_late = e.question
		expect(!window.complete_close(g_late, true), "answered after destroy")
		e^ = {}
		res = drive(e, step_late)
	case "quit":
		res = drive(e, step_quit)
	case "clean-quit":
		res = drive(e, step_clean_quit)
	case "modal":
		want = .Requested
		res = drive(e, step_modal)
	case "nohook":
		res = drive(e, step_nohook, false)
	case "nohook-quit":
		res = drive(e, step_nohook_quit, false)
	case "foreign":
		a := app()
		intrinsics.objc_send(bool, a, "setActivationPolicy:", NS.Integer(1))
		d := intrinsics.objc_send(Id, intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSObject")), "alloc"), "init")
		intrinsics.objc_send(nil, a, "setDelegate:", d)
		res = drive(e, step_clean_close)
		expect(res.failure == .Delegate && app_delegate() == d && e.asks == 0, "foreign delegate: %v", res.failure)
		expect(len(window.result_diag(&res)) > 0, "no diagnostic")
		intrinsics.objc_send(nil, a, "setDelegate:", Id(nil))
		want = res.reason
		e.closes = 1
	case:
		fmt.eprintln("unknown scenario", name)
		return 2
	}
	expect(res.reason == want, "reason %v, want %v", res.reason, want)
	expect(e.closes == 1, "close hook ran %d times", e.closes)
	expect(app_delegate() == nil, "the application delegate was left installed")
	if g_failed != 0 {return 1}
	fmt.printfln("PASS %s", name)
	return 0
}
