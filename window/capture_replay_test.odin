#+test
#+build darwin
package window

import "core:sync"
import "core:testing"
import NS "core:sys/darwin/Foundation"

// Directed lifecycle witness: an unrelated abandonment cannot consume the
// staged acquisition, and a submitted acquisition is unavailable until the
// completion callback publishes it.
@(test)
capture_replay_publication_and_identity :: proc(t: ^testing.T) {
 w: Window
 w.capture.info = {id = Capture_ID(1), sequence = 7}
 w.capture.active_id = 1
 sync.atomic_store(&w.capture.phase, u32(Capture_Phase.Staged))
 capture_abandon(&w, 2)
 testing.expect(t, poll_frame_capture(&w, 1) == .Pending)
 capture_submit(&w, 2)
 testing.expect(t, poll_frame_capture(&w, 1) == .Pending)
 testing.expect(t, Capture_Phase(sync.atomic_load(&w.capture.phase)) == .Staged)
 capture_submit(&w, 1)
 capture_abandon(&w, 1)
 testing.expect(t, poll_frame_capture(&w, 1) == .Pending)
 testing.expect(t, release_frame_capture(&w, 1) == .Pending)
 capture_publish(&w.capture, false)
 testing.expect(t, poll_frame_capture(&w, 1) == .Gpu_Error)
 testing.expect(t, w.capture.info.sequence == 7)
 testing.expect(t, release_frame_capture(&w, 1) == .Ok)
 testing.expect(t, poll_frame_capture(&w, 1) == .Stale)
}

@(test)
capture_replay_mismatched_identity :: proc(t: ^testing.T) {
 fixture: Capture_Fault_Fixture
 w: Window
 w.user = &fixture
 w.config.capture_drawable = true
 w.phase = .Live
 w.in_draw = true
 w.depth, w.draw_depth = 1, 1
 w.capture.native = {prepare = capture_fault_prepare, discard = capture_fault_discard}
 info, status := stage_frame_capture(&w)
 testing.expect_value(t, status, Capture_Status.Ok)
 capture_submit(&w, info.id + 1)
 capture_abandon(&w, info.id + 1)
 testing.expect_value(t, poll_frame_capture(&w, info.id), Capture_Status.Pending)
 testing.expect_value(t, Capture_Phase(sync.atomic_load(&w.capture.phase)), Capture_Phase.Staged)
 testing.expect_value(t, fixture.discards, 0)
 capture_submit(&w, info.id)
 capture_publish(&w.capture, true)
 testing.expect_value(t, poll_frame_capture(&w, info.id), Capture_Status.Ready)
 testing.expect_value(t, release_frame_capture(&w, info.id), Capture_Status.Ok)
 testing.expect_value(t, fixture.prepares, 1)
 testing.expect_value(t, fixture.discards, 1)
}

Capture_Order_State :: struct {
 t: ^testing.T,
 w: ^Window,
 pixels: [4]u8,
 ids: [3]Capture_ID,
 draws, dispositions, completions, attachments: int,
}

@(test)
capture_disposition_order :: proc(t: ^testing.T) {
 f: Fake
 fake_init(&f)
 defer fake_destroy(&f)
 w: Window
 s := Capture_Order_State{t = t, w = &w}
 cfg := test_config(&f)
 cfg.capture_drawable = true
 h := Hooks{}
 h.draw = proc(w: ^Window, user: rawptr, frame: Frame) -> bool {
  s := (^Capture_Order_State)(user)
  i := s.draws
  s.draws += 1
  info, status := stage_frame_capture(w)
  testing.expect_value(s.t, status, Capture_Status.Ok)
  s.ids[i] = info.id
  testing.expect_value(s.t, frame.sequence, u32(1 if i < 2 else 2))
  if i < 2 {
   testing.expect(s.t, on_frame_completion(w, (^NS.Block)(user)))
  }
  if i == 0 {testing.expect(s.t, defer_frame(w))}
  if i == 2 {
   // The prior command's callback finishes after its capture was transferred
   // and a new capture has acquired the slot.
   gpu_record(&w.gpu, true, "")
   s.completions += 1
   testing.expect_value(s.t, poll_frame_capture(w, s.ids[2]), Capture_Status.Pending)
   testing.expect_value(s.t, gpu_snapshot(w).completed, u32(1))
  }
  return true
 }
 h.disposition = proc(user: rawptr, sequence: u32, committed: bool) {
  s := (^Capture_Order_State)(user)
  s.dispositions += 1
  testing.expect(s.t, s.w.frame_completion == nil)
  if s.dispositions == 1 {
   testing.expect(s.t, !committed && sequence == 1)
   testing.expect_value(s.t, poll_frame_capture(s.w, s.ids[0]), Capture_Status.Stale)
   testing.expect_value(s.t, s.completions, 0)
   testing.expect_value(s.t, s.attachments, 0)
  } else if s.dispositions == 2 {
   testing.expect(s.t, committed && sequence == 1 && s.ids[1] != s.ids[0])
   testing.expect_value(s.t, poll_frame_capture(s.w, s.ids[1]), Capture_Status.Ready)
   image, status := take_frame_capture(s.w, s.ids[1])
   testing.expect_value(s.t, status, Capture_Status.Ok)
   delete(image.bgra)
  } else {
   testing.expect(s.t, committed && sequence == 2)
  }
 }
 f.b.frame_abandon = proc(b: ^Backend, w: ^Window) {
  capture_abandon(w, w.capture.active_id)
 }
 f.b.frame_commit = proc(b: ^Backend, w: ^Window) {
  s := (^Capture_Order_State)(w.user)
  if w.frame_completion != nil {s.attachments += 1}
  capture_submit(w, w.capture.active_id)
  capture_publish(&w.capture, true)
 }
 if !testing.expect(t, window_begin(&w, cfg, h, &s, &f.b)) {return}
 w.capture.native = {
  prepare = proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status) {
   s := (^Capture_Order_State)(w.user)
   return {sequence = 7, width = 1, height = 1}, 4, 4, rawptr(&s.pixels), nil, &s.pixels[0], .Ok
  },
  discard = proc(w: ^Window, buffer, block: rawptr) {},
 }
 for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
 if !testing.expect(t, window_enter_init(&w)) {return}
 if !testing.expect(t, window_loop_begin(&w)) {return}
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Skipped)
 request_display(&w)
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
 request_display(&w)
 testing.expect_value(t, window_frame_cycle(&w), Frame_Outcome.Submitted)
 testing.expect_value(t, s.attachments, 1)
 testing.expect_value(t, s.dispositions, 3)
 testing.expect_value(t, s.draws, 3)
 testing.expect_value(t, s.completions, 1)
 capture_publish(&w.capture, true)
 testing.expect_value(t, release_frame_capture(&w, s.ids[2]), Capture_Status.Ok)
 fake_complete(&w, true)
 snap := gpu_snapshot(&w)
 testing.expect_value(t, snap.submitted, u32(2))
 testing.expect_value(t, snap.completed, u32(2))
 testing.expect(t, snap.settled)
 window_loop_end(&w)
 testing.expect(t, finish(&w))
}
