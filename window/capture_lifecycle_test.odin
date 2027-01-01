#+test
#+build darwin
package window

import "core:sync"
import "core:testing"
import "core:mem"

@(test)
capture_lifecycle_publication :: proc(t: ^testing.T) {
 w: Window
 w.capture.info = {id = Capture_ID(1), width = 1, height = 1}
 w.capture.active_id = Capture_ID(1)
 sync.atomic_store(&w.capture.phase, u32(Capture_Phase.Staged))
 testing.expect(t, poll_frame_capture(&w, 1) == .Pending)
 testing.expect(t, release_frame_capture(&w, 1) == .Pending)
 capture_abandon(&w, 2)
 testing.expect(t, poll_frame_capture(&w, 1) == .Pending)
 capture_abandon(&w, 1)
 testing.expect(t, poll_frame_capture(&w, 1) == .Stale)
 w.capture.info = {id = Capture_ID(2)}
 w.capture.active_id = Capture_ID(2)
 sync.atomic_store(&w.capture.phase, u32(Capture_Phase.Staged))
 capture_submit(&w, 2)
 capture_abandon(&w, 2)
 testing.expect(t, poll_frame_capture(&w, 2) == .Pending)
 capture_publish(&w.capture, false)
 testing.expect(t, poll_frame_capture(&w, 2) == .Gpu_Error)
 capture_abandon(&w, 2)
 testing.expect(t, poll_frame_capture(&w, 2) == .Gpu_Error)
 testing.expect(t, release_frame_capture(&w, 2) == .Ok)
 testing.expect(t, release_frame_capture(&w, 2) == .Stale)
}

@(test)
capture_take_packs_rows :: proc(t: ^testing.T) {
 w: Window
 data := [12]u8{1, 2, 3, 4, 99, 99, 5, 6, 7, 8, 99, 99}
 w.capture.info = {id = Capture_ID(3), width = 1, height = 2}
 w.capture.row, w.capture.pitch = 4, 6
 w.capture.mapping = &data[0]
 sync.atomic_store(&w.capture.phase, u32(Capture_Phase.Ready))
 w.capture.active_id = 3
 capture_abandon(&w, 3)
 testing.expect(t, poll_frame_capture(&w, 3) == .Ready)
 failed, failure := take_frame_capture(&w, 3, mem.Allocator{procedure = ret_fail_alloc})
 testing.expect(t, failure == .Resource_Failure)
 testing.expect(t, len(failed.bgra) == 0 && failed.info.id == 0)
 testing.expect(t, poll_frame_capture(&w, 3) == .Ready)
 image, status := take_frame_capture(&w, 3)
 testing.expect(t, status == .Ok)
 testing.expect(t, len(image.bgra) == 8)
 if len(image.bgra) == 8 {
  for i in 0..<8 {testing.expect(t, image.bgra[i] == u8(i+1))}
 }
 delete(image.bgra)
 testing.expect(t, poll_frame_capture(&w, 3) == .Stale)
}

@(test)
capture_stage_rejects_invalid_scope :: proc(t: ^testing.T) {
 w: Window
 _, disabled := stage_frame_capture(&w)
 testing.expect(t, disabled == .Disabled)
 w.config.capture_drawable = true
 _, outside_draw := stage_frame_capture(&w)
 testing.expect(t, outside_draw == .Invalid_Draw)
 testing.expect(t, poll_frame_capture(&w, 1) == .Stale)
}
