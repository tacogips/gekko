#+build darwin
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import win "../../window"
import fx "../../window/fixture"
import gm "../../metal"

Id :: ^NS.Object
App :: struct { fixture: fx.Fixture, w: ^win.Window, before: i32, events: [8]bool, n, ticks, pointers, keys, closes: int, failed: bool }
observer_app: ^App
activation :: proc "c" (self: rawptr, sel: ObjC.SEL, note: rawptr) {
 context = runtime.default_context()
 if observer_app != nil {
  info := intrinsics.objc_send(Id, Id(note), "userInfo")
  key := NS.String.alloc()->initWithOdinString("NSWorkspaceApplicationKey")
  app := intrinsics.objc_send(Id, info, "objectForKey:", key)
  intrinsics.objc_send(nil, key, "release")
  if app == nil {observer_app.failed = true} else {
   pid := intrinsics.objc_send(i32, app, "processIdentifier")
   fmt.printf("workspace activation PID: %d\n", pid)
   if pid != observer_app.before || pid == i32(os.get_pid()) {observer_app.failed = true}
  }
  observe(observer_app, "workspace activation sample")
 }
}
front :: proc() -> i32 {
 cls := Id(intrinsics.objc_find_class("NSWorkspace"))
 ws := intrinsics.objc_send(Id, cls, "sharedWorkspace")
 app := intrinsics.objc_send(Id, ws, "frontmostApplication")
 if app == nil {return 0}
 return intrinsics.objc_send(i32, app, "processIdentifier")
}
observe :: proc(a: ^App, label: string) {
 p := front()
 fmt.printf("%s front PID: %d\n", label, p)
 if p != a.before || p == i32(os.get_pid()) {a.failed = true}
}
init :: proc(w: ^win.Window, u: rawptr, n: win.Native, r: ^gm.Renderer) -> bool {
 a := (^App)(u); a.w = w
 return fx.install_tick(&a.fixture, w, tick, a)
}
draw :: proc(w: ^win.Window, u: rawptr, f: win.Frame) -> bool {return true}
focus :: proc(w: ^win.Window, u: rawptr, active: bool) {
 a := (^App)(u)
 fmt.printf("focus callback: %v\n", active)
 if a.n < len(a.events) {a.events[a.n] = active} else {a.failed = true}
 a.n += 1
}
pointer :: proc(w: ^win.Window, u: rawptr, p: win.Pointer) {if p.kind == .Move && win.synthetic_event(w) != nil {(^App)(u).pointers += 1}}
key :: proc(w: ^win.Window, u: rawptr, k: win.Key) -> bool {if k.kind == .Down && k.key_code == 0 && win.synthetic_event(w) == k.event {(^App)(u).keys += 1}; return true}
close :: proc(w: ^win.Window, u: rawptr, n: win.Native, reason: win.Reason) {
 a := (^App)(u); observe(a, "close"); a.closes += 1; _ = fx.close(&a.fixture, w)
}
tick :: proc(u: rawptr, rep: fx.Report) {
 a := (^App)(u); a.ticks += 1
 if a.ticks > 250 {a.failed = true; win.request_close(a.w); return}
 if a.n == 0 {return}
 observe(a, "during")
 nw := win.native_window(a.w); nv := win.native_view(a.w)
 if !intrinsics.objc_send(bool, nw, "isKindOfClass:", intrinsics.objc_find_class("NSPanel")) {a.failed = true}
 if !intrinsics.objc_send(bool, nw, "isKeyWindow") || intrinsics.objc_send(rawptr, nw, "firstResponder") != rawptr(nv) {a.failed = true}
 if a.n != 1 || !a.events[0] {a.failed = true} else {
  if !bool(intrinsics.objc_send(bool, nw, "makeFirstResponder:", rawptr(nil))) {a.failed = true}
  observe(a, "after responder cleared")
  if a.n != 2 || a.events[1] || !intrinsics.objc_send(bool, nw, "isKeyWindow") || intrinsics.objc_send(rawptr, nw, "firstResponder") == rawptr(nv) {a.failed = true}
  if !win.request_focus(a.w) {a.failed = true}
  observe(a, "after responder restored")
  if a.n != 3 || !a.events[2] || !intrinsics.objc_send(bool, nw, "isKeyWindow") || intrinsics.objc_send(rawptr, nw, "firstResponder") != rawptr(nv) {a.failed = true}
  if !win.send_synthetic_mouse(a.w, .Move, 10, 10) {a.failed = true}
  if a.pointers != 1 || a.keys != 0 {a.failed = true}
  if !win.send_synthetic_key(a.w, .Down, 0, "a") {a.failed = true}
  if a.pointers != 1 || a.keys != 1 {a.failed = true}
 }
 win.request_close(a.w)
}
main :: proc() {
 a: App; a.before = front(); observe(&a, "before")
 observer_app = &a
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoUtilityPanelObserver", 0)
 if cls == nil || !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("activated:"), auto_cast activation, "v@:@")) {os.exit(1)}
 ObjC.objc_registerClassPair(cls)
 observer := intrinsics.objc_send(Id, Id(cls), "new")
 ws := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSWorkspace")), "sharedWorkspace")
 center := intrinsics.objc_send(Id, ws, "notificationCenter")
 name := NS.String.alloc()->initWithOdinString("NSWorkspaceDidActivateApplicationNotification")
 intrinsics.objc_send(nil, center, "addObserver:selector:name:object:", observer, ObjC.sel_registerName("activated:"), name, rawptr(nil))
 hooks := win.Hooks{init=init, draw=draw, focus=focus, pointer=pointer, key=key, close=close}
 cfg := win.Config{title="Utility panel exercise", width=320, height=180, utility_panel=true}
 bad := cfg; bad.activate = true
 bad_result := win.run(bad, hooks, &a)
 if bad_result.failure != .Bad_Config {a.failed = true}
 result := win.run(cfg, hooks, &a)
 observe(&a, "after")
 intrinsics.objc_send(nil, center, "removeObserver:", observer)
 observer_app = nil
 intrinsics.objc_send(nil, observer, "release")
 intrinsics.objc_send(nil, name, "release")
 if !win.result_ok(result) || a.failed || a.closes != 1 || a.n != 3 {fmt.eprintfln("utility panel failed: %v", result.failure); os.exit(1)}
 fmt.println("UTILITY_PANEL_OK")
}
