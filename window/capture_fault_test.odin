#+test
#+build darwin
package window

import "core:sync"
import "core:testing"

Capture_Fault_Fixture :: struct {
 status: Capture_Status,
 prepares, discards: int,
 pixels: [4]u8,
}

@(private)
capture_fault_prepare :: proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status) {
 fixture := (^Capture_Fault_Fixture)(w.user)
 fixture.prepares += 1
 if fixture.status != .Ok {return {}, 0, 0, nil, nil, nil, fixture.status}
 return {sequence = 7, width = 1, height = 1}, 4, 4, rawptr(&fixture.pixels), nil, &fixture.pixels[0], .Ok
}
@(private)
capture_fault_discard :: proc(w: ^Window, buffer, block: rawptr) {
 fixture := (^Capture_Fault_Fixture)(w.user)
 fixture.discards += 1
}

@(test)
capture_fault_stage_ownership :: proc(t: ^testing.T) {
 fixture: Capture_Fault_Fixture
 w: Window
 w.user = &fixture
 w.config.capture_drawable = true
 w.phase = .Live
 w.in_draw = true
 w.depth, w.draw_depth = 1, 1
 w.capture.native = {prepare = capture_fault_prepare, discard = capture_fault_discard}
 statuses := [3]Capture_Status{.Invalid_Target, .Invalid_Layout, .Resource_Failure}
 for status in statuses {
  fixture.status = status
  _, got := stage_frame_capture(&w)
  testing.expect_value(t, got, status)
  testing.expect_value(t, w.capture.next_id, u64(0))
  testing.expect_value(t, fixture.discards, 0)
 }
 fixture.status = .Ok
 w.depth = 2
 _, wrong_scope := stage_frame_capture(&w)
 testing.expect_value(t, wrong_scope, Capture_Status.Invalid_Draw)
 testing.expect_value(t, fixture.prepares, 3)
 w.depth = 1
 first, ok := stage_frame_capture(&w)
 testing.expect_value(t, ok, Capture_Status.Ok)
 _, busy := stage_frame_capture(&w)
 testing.expect_value(t, busy, Capture_Status.Busy)
 testing.expect_value(t, fixture.prepares, 4)
 capture_abandon(&w, first.id)
 testing.expect_value(t, fixture.discards, 1)
 testing.expect_value(t, poll_frame_capture(&w, first.id), Capture_Status.Stale)
 second, again := stage_frame_capture(&w)
 testing.expect_value(t, again, Capture_Status.Ok)
 testing.expect(t, second.id != first.id && second.sequence == first.sequence)
 capture_submit(&w, second.id)
 capture_publish(&w.capture, true)
 testing.expect_value(t, release_frame_capture(&w, second.id), Capture_Status.Ok)
 testing.expect_value(t, release_frame_capture(&w, second.id), Capture_Status.Stale)
 testing.expect_value(t, fixture.discards, 2)
}

@(test)
capture_rejection_does_not_allocate_or_consume_identity :: proc(t: ^testing.T) {
 fixture: Capture_Fault_Fixture
 w: Window
 w.user = &fixture
 w.phase = .Live
 w.in_draw = true
 w.depth, w.draw_depth = 1, 1
 w.capture.native = {prepare = capture_fault_prepare, discard = capture_fault_discard}
 info, disabled := stage_frame_capture(&w)
 testing.expect_value(t, disabled, Capture_Status.Disabled)
 testing.expect_value(t, info.id, Capture_ID(0))
 w.config.capture_drawable = true
 w.capture.next_id = max(u64)
 exhausted_info, exhausted := stage_frame_capture(&w)
 testing.expect_value(t, exhausted, Capture_Status.Exhausted)
 testing.expect_value(t, exhausted_info.id, Capture_ID(0))
 testing.expect_value(t, fixture.prepares, 0)
 testing.expect_value(t, fixture.discards, 0)
 testing.expect_value(t, poll_frame_capture(&w, 0), Capture_Status.Stale)
}

@(test)
capture_native_target_rejection :: proc(t: ^testing.T) {
 target := Capture_Native_Target{
  attachment_matches = true, attachment_base = true, device_matches = true,
  texture_2d = true, format_supported = true, single_sample = true,
  width = 640, height = 480, expected_width = 640, expected_height = 480,
 }
 testing.expect(t, capture_native_target_valid(target))
 invalid := target
 invalid.attachment_matches = false
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.attachment_base = false
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.texture_2d = false
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.format_supported = false
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.width = 0
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.height = 0
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.expected_width += 1
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.expected_height += 1
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.device_matches = false
 testing.expect(t, !capture_native_target_valid(invalid))
 invalid = target
 invalid.single_sample = false
 testing.expect(t, !capture_native_target_valid(invalid))
 w: Window
 _, _, _, buffer, block, mapping, status := capture_native_prepare(&w)
 testing.expect_value(t, status, Capture_Status.Disabled)
 testing.expect(t, buffer == nil && block == nil && mapping == nil)
}

Capture_Partial_Fixture :: struct {
 failure, buffers, blocks, buffer_releases, block_releases, encoders: int,
 pixels: [256]u8,
}
@(private)
partial_buffer :: proc(p: rawptr, size: int) -> rawptr {
 f := (^Capture_Partial_Fixture)(p); f.buffers += 1; return nil if f.failure == 4 else &f.pixels
}
@(private)
partial_length :: proc(p, b: rawptr) -> u64 {
 f := (^Capture_Partial_Fixture)(p); return 255 if f.failure == 1 else 256
}
@(private)
partial_mapping :: proc(p, b: rawptr) -> ^u8 {
 f := (^Capture_Partial_Fixture)(p); return nil if f.failure == 0 else &f.pixels[0]
}
@(private)
partial_block :: proc(p: rawptr) -> rawptr {
 f := (^Capture_Partial_Fixture)(p)
 if f.failure == 2 {return nil}
 f.blocks += 1; return &f.blocks
}
@(private)
partial_encoder :: proc(p: rawptr) -> rawptr {
 f := (^Capture_Partial_Fixture)(p); f.encoders += 1; return nil
}
@(private)
partial_release_buffer :: proc(p, b: rawptr) {(^Capture_Partial_Fixture)(p).buffer_releases += 1}
@(private)
partial_release_block :: proc(p, b: rawptr) {(^Capture_Partial_Fixture)(p).block_releases += 1}
@(private)
partial_prepare :: proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status) {
 ops := Capture_Resource_Ops{partial_buffer, partial_length, partial_mapping, partial_block, partial_encoder, partial_release_buffer, partial_release_block}
 buffer, block, _, mapping, ok := capture_resources(w.user, ops, 256)
 if !ok {return {}, 0, 0, buffer, block, mapping, .Resource_Failure}
 return {}, 4, 256, buffer, block, mapping, .Ok
}

@(private)
partial_discard :: proc(w: ^Window, buffer, block: rawptr) {
 f := (^Capture_Partial_Fixture)(w.user)
 if buffer != nil {partial_release_buffer(f, buffer)}
 if block != nil {partial_release_block(f, block)}
}

@(test)
capture_partial_unwind :: proc(t: ^testing.T) {
 for failure in 0..<5 {
  f := Capture_Partial_Fixture{failure = failure}
  w: Window
  w.user = &f; w.config.capture_drawable = true
  w.phase = .Live; w.in_draw = true; w.depth, w.draw_depth = 1, 1
  w.capture.native = {prepare = partial_prepare, discard = partial_discard}
  _, status := stage_frame_capture(&w)
  testing.expect_value(t, status, Capture_Status.Resource_Failure)
  testing.expect_value(t, f.buffers, 1)
  testing.expect_value(t, f.buffer_releases, 0 if failure == 4 else 1)
  testing.expect_value(t, f.blocks, 1 if failure == 3 else 0)
  testing.expect_value(t, f.block_releases, 1 if failure == 3 else 0)
  testing.expect_value(t, f.encoders, 1 if failure == 3 else 0)
  testing.expect_value(t, w.capture.next_id, u64(0))
  testing.expect_value(t, w.capture.active_id, Capture_ID(0))
  testing.expect_value(t, sync.atomic_load(&w.capture.phase), u32(Capture_Phase.Empty))
  testing.expect_value(t, sync.atomic_load(&w.gpu.submitted), u32(0))
  testing.expect_value(t, sync.atomic_load(&w.gpu.finished), u32(0))
  testing.expect(t, w.capture.buffer == nil && w.capture.block == nil && w.capture.mapping == nil)
  capture_abandon(&w, 0)
  testing.expect_value(t, f.buffer_releases, 0 if failure == 4 else 1)
  testing.expect_value(t, f.block_releases, 1 if failure == 3 else 0)
 }
}
