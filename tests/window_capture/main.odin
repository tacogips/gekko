#+build darwin
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"
import gpu "../../gpu"
import shapes "../../shapes"
import window "../../window"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Id :: ^NS.Object
App :: struct {
 w: ^window.Window,
 painter: shapes.Painter,
 geometry_size: [2]int,
 timer: ^NS.Timer,
 block: ^NS.Block,
 completion_block: ^NS.Block,
 completions: u32,
 dispositions: int,
 abandoned: bool,
 abandoned_id: window.Capture_ID,
 abandoned_sequence: u32,
 disposition_committed: bool,
 started: time.Time,
 front: i32,
 info: window.Capture_Info,
 frame: window.Frame,
 draws, closes: int,
 checked, failed: bool,
 reason: window.Reason,
}
app: App
observer: Id
activated, became_key: bool
unread, disabled: bool

completion :: proc "c" (user: rawptr, command_buffer: rawptr) {
 intrinsics.atomic_add_explicit(&app.completions, 1, .Release)
}
disposition :: proc(user: rawptr, sequence: u32, committed: bool) {
 if !committed && !app.abandoned && app.info.id != 0 && sequence == app.info.sequence {
  app.abandoned = true
  app.abandoned_id = app.info.id
  app.abandoned_sequence = sequence
  return
 }
 if app.info.id != 0 && sequence == app.info.sequence {
  app.dispositions += 1
  app.disposition_committed = committed
 }
}

activation_note :: proc "c" (self: Id, sel: NS.SEL, note: ^NS.Notification) {activated = true}
key_note :: proc "c" (self: Id, sel: NS.SEL, note: ^NS.Notification) {became_key = true}

install_witness :: proc() -> bool {
 cls := ObjC.objc_allocateClassPair(intrinsics.objc_find_class("NSObject"), "GekkoCaptureWitness", 0)
 if cls == nil {return false}
 if !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("activated:"), auto_cast activation_note, "v@:@")) || !bool(ObjC.class_addMethod(cls, ObjC.sel_registerName("becameKey:"), auto_cast key_note, "v@:@")) {ObjC.objc_disposeClassPair(cls); return false}
 ObjC.objc_registerClassPair(cls)
 observer = intrinsics.objc_send(Id, intrinsics.objc_send(Id, Id(cls), "alloc"), "init")
 center := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSNotificationCenter")), "defaultCenter")
 if observer == nil || center == nil {return false}
 entries := [2][2]cstring{{"NSApplicationDidBecomeActiveNotification", "activated:"}, {"NSWindowDidBecomeKeyNotification", "becameKey:"}}
 for entry in entries {
  name := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSString")), "stringWithUTF8String:", entry[0])
  if name == nil {return false}
  intrinsics.objc_send(nil, center, "addObserver:selector:name:object:", observer, ObjC.sel_registerName(entry[1]), name, Id(nil))
 }
 return true
}

witness_ok :: proc(front, baseline, own: i32, active, key, activation, key_event: bool) -> bool {
 return !active && !key && !activation && !key_event && (baseline == 0 && front == 0 || baseline != 0 && baseline != own && front == baseline)
}
local_ok :: proc(w: ^window.Window, front: i32) -> bool {
 application := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSApplication")), "sharedApplication")
 if application == nil {return false}
 active := intrinsics.objc_send(bool, application, "isActive")
 key := intrinsics.objc_send(Id, application, "keyWindow") != nil
 if w != nil {nw := Id(window.native_window(w)); if nw == nil {return false}; key = key || intrinsics.objc_send(bool, nw, "isKeyWindow")}
 process := intrinsics.objc_send(Id, Id(intrinsics.objc_find_class("NSProcessInfo")), "processInfo")
 if process == nil {return false}
 own := intrinsics.objc_send(i32, process, "processIdentifier")
 return own != 0 && witness_ok(front, app.front, own, active, key, activated, became_key)
}

front_pid :: proc() -> i32 {
 cls := intrinsics.objc_find_class("NSWorkspace")
 ws := intrinsics.objc_send(Id, Id(cls), "sharedWorkspace")
 if ws == nil {return 0}
 front := intrinsics.objc_send(Id, ws, "frontmostApplication")
 if front == nil {return 0}
 return intrinsics.objc_send(i32, front, "processIdentifier")
}
observe :: proc(w: ^window.Window) -> (bool, bool) {
 nw := Id(window.native_window(w))
 if nw == nil {return false, false}
 visible := intrinsics.objc_send(bool, nw, "isVisible") && (u64(intrinsics.objc_send(NS.UInteger, nw, "occlusionState")) & 2) != 0
 key := intrinsics.objc_send(bool, nw, "isKeyWindow")
 front := front_pid()
 ok := !key && local_ok(w, front)
 fmt.eprintfln("WINDOW_CAPTURE: live visible=%v key=%v front_before=%v front_now=%v", visible, key, app.front, front)
 return ok, visible
}
fail :: proc(msg: string) {
 fmt.eprintln("WINDOW_CAPTURE:", msg)
 app.failed = true
 if app.w != nil {window.request_close(app.w)}
}
init :: proc(w: ^window.Window, user: rawptr, native: window.Native, renderer: ^gpu.Renderer) -> bool {
 app.w = w
 if !local_ok(w, front_pid()) {return false}
 if !shapes.init(&app.painter, renderer) {return false}
 app.completion_block = NS.Block_createLocalWithParam(nil, completion)
 if app.completion_block == nil {return false}
 app.block = NS.Block_createLocalWithParam(nil, tick)
 if app.block == nil {return false}
 app.timer = NS.Timer.scheduledTimerWithTimeInterval_repeats_block(0.05, true, auto_cast app.block)
 if app.timer == nil {return false}
 app.timer->retain()
 return true
}
draw :: proc(w: ^window.Window, user: rawptr, f: window.Frame) -> bool {
 m := f.metrics
 if m.pixel_w <= 0 || m.pixel_h <= 0 {return false}
 size := [2]int{m.pixel_w, m.pixel_h}
 // Never rewrite shared geometry while a submitted frame can read it.
 // A changed extent cannot satisfy this probe's pixel witness.
 if app.geometry_size != ([2]int{}) && app.geometry_size != size {fail("drawable size changed during probe"); return false}
 enc := gpu.begin_clear(f.renderer, f.command_buffer, f.pass, size, {0, 0, 1, 1})
 if enc == nil {return false}
 split := m.pixel_h / 3
 rect := shapes.Inst{box = {0, 0, f32(m.pixel_w), f32(split)}, clip = {0, 0, f32(m.pixel_w), f32(m.pixel_h)}, color = {1, 0, 0, 1}, b = {0, 0, f32(m.pixel_w), f32(split)}}
 ok := true
 if app.geometry_size == ([2]int{}) {
  _, err := shapes.upload(&app.painter, []shapes.Inst{rect})
  ok = err == .None
  if ok {app.geometry_size = size}
 }
 ok = ok && shapes.emit(&app.painter, enc, size, 0, 1)
 gpu.end_overlay(enc)
 if !ok {return false}
 app.draws += 1
 if disabled {
  info, status := window.stage_frame_capture(w)
  if status != .Disabled || info.id != 0 {fail("default capture was not disabled"); return false}
  app.checked = true
  return true
 }
 if app.info.id == 0 {
  info, status := window.stage_frame_capture(w)
  if status != .Ok {fail("stage failed"); return false}
  app.info, app.frame = info, f
  if !window.on_frame_completion(w, app.completion_block) {fail("completion registration failed"); return false}
  if !app.abandoned {
   if !window.defer_frame(w) {fail("frame deferral failed"); return false}
  } else if info.id == app.abandoned_id || info.sequence != app.abandoned_sequence {fail("abandoned capture identity or sequence"); return false}
 }
 return true
}
tick :: proc "c" (user: rawptr, timer: ^NS.Timer) {
 context = runtime.default_context()
 if time.since(app.started) > 20*time.Second {fail("timeout"); return}
 if app.w == nil {return}
 witness, visible := observe(app.w)
 if !witness {fail("activation, key status or frontmost PID"); return}
 // Ordering and occlusion notifications can lag the first draw. Keep the
 // witness active while waiting, and require visibility before taking bytes.
 if disabled {if visible && app.checked {window.request_close(app.w)}; return}
 if app.abandoned && app.info.id == app.abandoned_id {
  if window.poll_frame_capture(app.w, app.abandoned_id) != .Stale || intrinsics.atomic_load_explicit(&app.completions, .Acquire) != 0 {fail("abandoned capture or completion"); return}
  when window.CAPTURE_NATIVE_TEST_HOOKS {
   if window.capture_test_host_attachments != 0 {fail("abandoned frame attached completion"); return}
  }
  app.info = {}
  window.request_display(app.w)
  return
 }
 if !visible || app.info.id == 0 {return}
 completions := intrinsics.atomic_load_explicit(&app.completions, .Acquire)
 if app.dispositions > 1 || (app.dispositions == 1 && !app.disposition_committed) || completions > 1 {fail("completion or disposition count"); return}
 if app.dispositions != 1 || completions != 1 {return}
 status := window.poll_frame_capture(app.w, app.info.id)
 if status == .Pending {return}
 if status != .Ready {fail("capture did not complete"); return}
 if unread {
  app.checked = true
  window.request_close(app.w)
  return
 }
 image, taken := window.take_frame_capture(app.w, app.info.id)
 if taken != .Ok {fail("take failed"); return}
 defer delete(image.bgra)
 info := image.info
 m := app.frame.metrics
 ok := info == app.info && info.sequence == app.frame.sequence && info.width == m.pixel_w && info.height == m.pixel_h && info.width*4%256 != 0 && len(image.bgra) == info.width*info.height*4
 if !ok {fmt.eprintfln("WINDOW_CAPTURE: metadata info=%v staged=%v frame_sequence=%v metrics=%v bytes=%v", info, app.info, app.frame.sequence, m, len(image.bgra))}
 if ok {
  for y in 0..<info.height {
   expected := [4]u8{255, 0, 0, 255}
   if y < info.height/3 {expected = {0, 0, 255, 255}}
   for x in 0..<info.width {
    i := (y*info.width+x)*4
    if image.bgra[i] != expected[0] || image.bgra[i+1] != expected[1] || image.bgra[i+2] != expected[2] || image.bgra[i+3] != expected[3] {fmt.eprintfln("WINDOW_CAPTURE: pixel at (%v,%v) got=%v expected=%v", x, y, image.bgra[i:i+4], expected); ok = false; break}
   }
   if !ok {break}
  }
 }
 _, again := window.take_frame_capture(app.w, app.info.id)
 if !ok || again != .Stale {fail("pixels, identity or one-shot take"); return}
 app.checked = true
 window.request_close(app.w)
}
close :: proc(w: ^window.Window, user: rawptr, native: window.Native, reason: window.Reason) {
 if !local_ok(w, front_pid()) {app.failed = true}
 if unread && window.poll_frame_capture(w, app.info.id) != .Ready {app.failed = true}
 app.closes += 1
 app.reason = reason
 if app.timer != nil {app.timer->invalidate(); app.timer->release(); app.timer = nil}
 if app.block != nil {app.block->release(); app.block = nil}
 shapes.destroy(&app.painter)
 app.w = nil
}
main :: proc() {
 for arg in os.args[1:] {
  if arg == "--unread" {unread = true} else if arg == "--disabled" {disabled = true} else {fmt.eprintln("WINDOW_CAPTURE: unknown argument", arg); os.exit(1)}
 }
 if !install_witness() {fmt.eprintln("WINDOW_CAPTURE: witness setup failed"); os.exit(1)}
 app.front = front_pid()
 fmt.eprintfln("WINDOW_CAPTURE: baseline front_before=%v", app.front)
 if !local_ok(nil, app.front) {fmt.eprintln("WINDOW_CAPTURE: initial observation failed"); os.exit(1)}
 if app.front == 0 {fmt.eprintln("WINDOW_CAPTURE: global attribution unavailable; checking local nonactivation")}
 app.started = time.now()
 after_setup := front_pid()
 fmt.eprintfln("WINDOW_CAPTURE: pre-run front_before=%v front_now=%v", app.front, after_setup)
 if !local_ok(nil, after_setup) {os.exit(1)}
 config := window.Config{title = "Gekko Capture", width = 321, height = 240, nonactivating = true}
 if !disabled {config.capture_drawable = true}
 result := window.run(config, {init = init, draw = draw, close = close, disposition = disposition}, &app)
 if app.completion_block != nil {app.completion_block->release(); app.completion_block = nil}
 when window.CAPTURE_NATIVE_TEST_HOOKS {
  if !disabled && window.capture_test_host_attachments != 1 {app.failed = true}
  if disabled && (window.capture_test_buffers_created != 0 || window.capture_test_blocks_created != 0) {app.failed = true}
  if unread && (window.capture_test_buffers_created != 2 || window.capture_test_blocks_created != 2 || window.capture_test_buffers_released != 2 || window.capture_test_blocks_released != 2) {
   fmt.eprintfln("WINDOW_CAPTURE: native ownership counts: %v %v %v %v", window.capture_test_buffers_created, window.capture_test_blocks_created, window.capture_test_buffers_released, window.capture_test_blocks_released)
   app.failed = true
  }
 } else {
  if unread || disabled {fmt.eprintln("WINDOW_CAPTURE: native test hooks required"); app.failed = true}
 }
 after_close := front_pid()
 fmt.eprintfln("WINDOW_CAPTURE: post-close front_before=%v front_now=%v", app.front, after_close)
 if !app.failed && app.checked && (disabled || app.abandoned && intrinsics.atomic_load_explicit(&app.completions, .Acquire) == 1 && app.dispositions == 1 && app.disposition_committed) && app.draws > 0 && app.closes == 1 && app.reason == .Requested && window.result_ok(result) && result.gpu.settled && result.gpu.submitted > 0 && result.gpu.failed == 0 && local_ok(nil, after_close) {
  if disabled {fmt.println("WINDOW_CAPTURE: local nonactivation verified; capture disabled verified")} else {fmt.println("WINDOW_CAPTURE: local nonactivation verified; real capture verified")}
  fmt.println("WINDOW_CAPTURE_OK")
  return
 }
 fmt.eprintfln("WINDOW_CAPTURE FAILED result=%v gpu=%v", result.failure, result.gpu)
 os.exit(1)
}
