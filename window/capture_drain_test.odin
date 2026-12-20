#+test
#+build darwin
package window

import "core:testing"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"
import gm "../metal"

Drain_Probe :: struct {
 t: ^testing.T,
 w: ^Window,
 f: ^Fake,
 id: Capture_ID,
 loops, quiet: int,
 capture: Capture_Fault_Fixture,
 cmd: ^MTL.CommandBuffer,
}

@(private)
drain_prepare :: proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status) {
 p := (^Drain_Probe)(w.user)
 p.capture.prepares += 1
 return {sequence = 7, width = 1, height = 1}, 4, 4, rawptr(&p.capture.pixels), nil, &p.capture.pixels[0], .Ok
}
@(private)
drain_discard :: proc(w: ^Window, buffer, block: rawptr) {
 p := (^Drain_Probe)(w.user)
 p.capture.discards += 1
}

@(test)
capture_drain_pump_preserves_ownership :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 p := Drain_Probe{t = t}
 w: Window
 cfg := test_config(&f)
 cfg.capture_drawable = true
 hooks := probe_hooks()
 hooks.init = nil
 hooks.resize = nil
 hooks.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
  p := (^Drain_Probe)(user)
  info, status := stage_frame_capture(w)
  testing.expect_value(p.t, status, Capture_Status.Ok)
  p.id = info.id
  return true
 }
 hooks.quiesce = proc(user: rawptr, reason: Reason) {
  p := (^Drain_Probe)(user)
  p.quiet += 1
  testing.expect_value(p.t, p.loops, 0)
  timer := (^NS.Timer)(rawptr(uintptr(0x1000)))
  p.w.native_state.timer = timer
  stops := p.f.counts[.Loop_Stop]
  ak_health_tick(p.w, timer)
  testing.expect(p.t, !p.w.drain_pump_armed)
  testing.expect_value(p.t, p.f.counts[.Loop_Stop], stops)
  p.w.native_state.timer = nil
 }
 hooks.close = nil
 w.capture.native = {prepare = drain_prepare, discard = drain_discard}
 testing.expect(t, window_begin(&w, cfg, hooks, &p, &f.b))
 p.w = &w
 p.f = &f
 // window_begin initializes the window, so install the injected capture backend afterward.
 w.capture.native = {prepare = drain_prepare, discard = drain_discard}
 for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
 testing.expect(t, window_enter_init(&w))
 testing.expect(t, window_loop_begin(&w))
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
 capture_submit(&w, p.id)
 window_request_close(&w)
 testing.expect(t, !window_unwind_begin(&w))
 window_loop_end(&w)
 testing.expect(t, window_unwind_begin(&w))
 testing.expect_value(t, p.quiet, 1)
 testing.expect(t, !window_loop_begin(&w))
 testing.expect(t, !window_cleanup(&w))
 testing.expect_value(t, release_frame_capture(&w, p.id), Capture_Status.Pending)
 testing.expect_value(t, p.capture.discards, 0)
 f.user = &p
 f.loop_script = proc(w: ^Window, f: ^Fake) {
  p := (^Drain_Probe)(f.user)
  p.loops += 1
  testing.expect(p.t, w.drain_pump_armed)
  testing.expect_value(p.t, f.counts[.Release], 0)
  testing.expect(p.t, !window_loop_begin(w))
  if p.loops == 2 {
   capture_publish(&w.capture, true)
   testing.expect_value(p.t, poll_frame_capture(w, p.id), Capture_Status.Ready)
   fake_complete(w, true)
  }
 }
 window_drain_pump(&w)
 testing.expect_value(t, p.loops, 2)
 testing.expect_value(t, release_frame_capture(&w, p.id), Capture_Status.Ok)
 testing.expect(t, window_cleanup(&w))
 testing.expect_value(t, p.capture.discards, 1)
}

@(test)
capture_between_pumps :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 p := Drain_Probe{t = t}
 w: Window
 cfg := test_config(&f)
 cfg.capture_drawable = true
 hooks := probe_hooks()
 hooks.init = proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {return true}
 hooks.resize = nil
 hooks.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
  p := (^Drain_Probe)(user)
  info, status := stage_frame_capture(w)
  testing.expect_value(p.t, status, Capture_Status.Ok)
  p.id = info.id
  return true
 }
 hooks.quiesce = proc(user: rawptr, reason: Reason) {
  p := (^Drain_Probe)(user)
  p.quiet += 1
 }
 hooks.close = proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
  p := (^Drain_Probe)(user)
  testing.expect_value(p.t, poll_frame_capture(w, p.id), Capture_Status.Ready)
  testing.expect_value(p.t, p.capture.discards, 0)
 }
 testing.expect(t, window_begin(&w, cfg, hooks, &p, &f.b))
 w.capture.native = {prepare = drain_prepare, discard = drain_discard}
 for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
 testing.expect(t, window_enter_init(&w))
 testing.expect(t, window_loop_begin(&w))
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
 capture_submit(&w, p.id)
 window_request_close(&w)
 window_loop_end(&w)
 testing.expect(t, window_unwind_begin(&w))
 testing.expect_value(t, p.quiet, 1)
 testing.expect(t, !window_drain_done(&w))
 testing.expect(t, !window_cleanup(&w))
 stops_before_tick := f.counts[.Loop_Stop]
 // The owned timer can fire while the host is quiescent, before any drain pump.
 timer := (^NS.Timer)(rawptr(uintptr(0x1000)))
 w.native_state.timer = timer
 ak_health_tick(&w, timer)
 testing.expect_value(t, f.counts[.Run_Loop], 0)
 testing.expect_value(t, f.counts[.Loop_Stop], stops_before_tick)
 testing.expect(t, !w.drain_pump_armed)
 testing.expect_value(t, poll_frame_capture(&w, p.id), Capture_Status.Pending)
 // One host loop entry returns with debt; completion arrives before the drain entry.
 f.b.run_loop(&f.b, &w)
 testing.expect_value(t, f.counts[.Run_Loop], 1)
 testing.expect(t, !window_drain_done(&w))
 capture_publish(&w.capture, true)
 fake_complete(&w, true)
 testing.expect(t, window_drain_done(&w))
 ak_health_tick(&w, timer)
 testing.expect_value(t, f.counts[.Loop_Stop], stops_before_tick)
 window_drain_pump(&w)
 testing.expect_value(t, f.counts[.Run_Loop], 1)
 w.native_state.timer = nil
 testing.expect(t, window_cleanup(&w))
 testing.expect_value(t, p.capture.discards, 1)
}

@(test)
capture_drain_completed_before_pump_and_later_abandon :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 p: Probe
 w: Window
 testing.expect(t, go_live(&w, &f, &p))
 fixture: Capture_Fault_Fixture
 w.user = &fixture
 w.config.capture_drawable = true
 w.capture.native = {prepare = capture_fault_prepare, discard = capture_fault_discard}
 w.in_draw = true
 w.depth, w.draw_depth = 1, 1
 first, status := stage_frame_capture(&w)
 testing.expect_value(t, status, Capture_Status.Ok)
 capture_submit(&w, first.id)
 capture_publish(&w.capture, true)
 testing.expect_value(t, release_frame_capture(&w, first.id), Capture_Status.Ok)
 second, again := stage_frame_capture(&w)
 testing.expect_value(t, again, Capture_Status.Ok)
 capture_abandon(&w, first.id)
 testing.expect_value(t, poll_frame_capture(&w, second.id), Capture_Status.Pending)
 capture_abandon(&w, second.id)
 testing.expect_value(t, poll_frame_capture(&w, second.id), Capture_Status.Stale)
 w.in_draw = false
 w.depth, w.draw_depth = 0, 0
 w.user = &p
 window_request_close(&w)
 testing.expect(t, window_unwind_begin(&w))
 window_drain_pump(&w)
 testing.expect_value(t, f.counts[.Run_Loop], 0)
 testing.expect(t, window_cleanup(&w))
 testing.expect_value(t, fixture.discards, 2)
}

@(test)
capture_drain_non_capture_session :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 p: Probe
 w: Window
 testing.expect(t, go_live(&w, &f, &p))
 window_request_close(&w)
 testing.expect(t, window_unwind_begin(&w))
 window_drain_blocking(&w)
 testing.expect_value(t, f.counts[.Run_Loop], 0)
 testing.expect(t, window_cleanup(&w))
}

@(test)
capture_unread_teardown :: proc(t: ^testing.T) {
 device := MTL.CreateSystemDefaultDevice()
 testing.expect(t, device != nil)
 if device == nil {return}
 defer device->release()
 queue := device->newCommandQueue()
 testing.expect(t, queue != nil)
 if queue == nil {return}
 defer queue->release()
 cmd := queue->commandBuffer()
 testing.expect(t, cmd != nil)
 if cmd == nil {return}

 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 p := Drain_Probe{t = t}
 w: Window
 cfg := test_config(&f)
 cfg.capture_drawable = true
 hooks := probe_hooks()
 hooks.init = proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {return true}
 hooks.resize = nil
 hooks.quiesce = nil
 hooks.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
  p := (^Drain_Probe)(user)
  info, status := stage_frame_capture(w)
  testing.expect_value(p.t, status, Capture_Status.Ok)
  p.id = info.id
  return true
 }
 hooks.close = proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
  p := (^Drain_Probe)(user)
  p.quiet += 1
  testing.expect_value(p.t, poll_frame_capture(w, p.id), Capture_Status.Ready)
  testing.expect_value(p.t, p.capture.discards, 0)
 }
 testing.expect(t, window_begin(&w, cfg, hooks, &p, &f.b))
 w.capture.native = {prepare = drain_prepare, discard = drain_discard}
 w.capture.gpu = &w.gpu
 for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
 testing.expect(t, window_enter_init(&w))
 testing.expect(t, window_loop_begin(&w))
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
 capture_submit(&w, p.id)
 window_request_close(&w)
 window_loop_end(&w)
 testing.expect(t, window_unwind_begin(&w))
 testing.expect(t, !window_cleanup(&w))
 cmd->commit()
 cmd->waitUntilCompleted()
 capture_native_completed(&w.capture, cmd)
 testing.expect_value(t, poll_frame_capture(&w, p.id), Capture_Status.Ready)
 snap := gpu_stats_snapshot(&w.gpu)
 testing.expect_value(t, snap.finished, u32(1))
 testing.expect_value(t, snap.completed, u32(1))
 testing.expect(t, window_cleanup(&w))
 testing.expect_value(t, p.quiet, 1)
 testing.expect_value(t, p.capture.prepares, 1)
 testing.expect_value(t, p.capture.discards, 1)
 testing.expect_value(t, poll_frame_capture(&w, p.id), Capture_Status.Stale)
 testing.expect(t, window_cleanup(&w))
 testing.expect_value(t, p.capture.discards, 1)
}

@(test)
capture_armed_timer_between_owned_entries :: proc(t: ^testing.T) {
 device := MTL.CreateSystemDefaultDevice()
 testing.expect(t, device != nil)
 if device == nil {return}
 defer device->release()
 queue := device->newCommandQueue()
 testing.expect(t, queue != nil)
 if queue == nil {return}
 defer queue->release()
 for between in ([2]bool{false, true}) {
  cmd := queue->commandBuffer()
  testing.expect(t, cmd != nil)
  if cmd == nil {return}
  cmd->commit()
  cmd->waitUntilCompleted()
  f: Fake
  fake_init(&f)
  p := Drain_Probe{t = t, f = &f, cmd = cmd}
  w: Window
  p.w = &w
  cfg := test_config(&f)
  cfg.capture_drawable = true
  hooks := probe_hooks()
  hooks.init = nil
  hooks.resize = nil
  hooks.quiesce = nil
  hooks.close = nil
  hooks.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
   p := (^Drain_Probe)(user)
   info, status := stage_frame_capture(w)
   testing.expect_value(p.t, status, Capture_Status.Ok)
   p.id = info.id
   return true
  }
  testing.expect(t, window_begin(&w, cfg, hooks, &p, &f.b))
  w.capture.native = {prepare = drain_prepare, discard = drain_discard}
  w.capture.gpu = &w.gpu
  for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
  testing.expect(t, window_enter_init(&w))
  testing.expect(t, window_loop_begin(&w))
  testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
  capture_submit(&w, p.id)
  window_request_close(&w)
  window_loop_end(&w)
  testing.expect(t, window_unwind_begin(&w))
  w.native_state.timer = (^NS.Timer)(rawptr(uintptr(0x1000)))
  f.user = &p
  if between {
   f.b.drain_returned = proc(b: ^Backend, w: ^Window) {
    f := fake_of(b)
    p := (^Drain_Probe)(f.user)
    testing.expect_value(p.t, f.counts[.Run_Loop], 1)
    testing.expect(p.t, !w.drain_pump_armed)
    capture_native_completed(&w.capture, p.cmd)
   }
  } else {
   f.loop_script = proc(w: ^Window, f: ^Fake) {
    p := (^Drain_Probe)(f.user)
    testing.expect(p.t, w.drain_pump_armed)
    capture_native_completed(&w.capture, p.cmd)
    stops, wakes := f.counts[.Loop_Stop], f.counts[.Loop_Wake]
    ak_health_tick(w, w.native_state.timer)
    testing.expect_value(p.t, f.counts[.Loop_Stop], stops + 1)
    testing.expect_value(p.t, f.counts[.Loop_Wake], wakes + 1)
   }
  }
  window_drain_pump(&w)
  testing.expect_value(t, f.counts[.Run_Loop], 1)
  testing.expect(t, window_drain_done(&w))
  testing.expect_value(t, poll_frame_capture(&w, p.id), Capture_Status.Ready)
  w.native_state.timer = nil
  testing.expect(t, window_cleanup(&w))
  fake_destroy(&f)
 }
}

@(test)
drain_deadline_strict_boundary :: proc(t: ^testing.T) {
 testing.expect(t, !drain_deadline_expired(4_889_294_250))
 testing.expect(t, !drain_deadline_expired(5_000_000_000))
 testing.expect(t, drain_deadline_expired(5_000_000_001))
}
