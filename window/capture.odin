#+build darwin
package window

CAPTURE_NATIVE_TEST_HOOKS :: #config(CAPTURE_NATIVE_TEST_HOOKS, false)
when CAPTURE_NATIVE_TEST_HOOKS {
 capture_test_buffers_created, capture_test_blocks_created: int
 capture_test_host_attachments: int
 capture_test_buffers_released, capture_test_blocks_released: int
}

import "core:sync"
import MTL "vendor:darwin/Metal"

Capture_ID :: distinct u64
Capture_Info :: struct {id: Capture_ID, sequence: u32, width, height: int}
Capture_Image :: struct {info: Capture_Info, bgra: []u8}
Capture_Status :: enum u8 {
 Ok, Pending, Ready, Gpu_Error, Stale, Disabled, Invalid_Draw, Invalid_Target,
 Invalid_Layout, Busy, Exhausted, Resource_Failure,
}

// Native integration supplies these operations. prepare validates the acquired
// target and encodes the copy; on failure it releases all partial resources.
@(private)
Capture_Native :: struct {
 prepare: proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status),
 discard: proc(w: ^Window, buffer, block: rawptr),
}
@(private)
Capture_Phase :: enum u32 {Empty, Staged, Submitted, Ready, Failed}
@(private)
Capture_State :: struct {
 native: Capture_Native,
 pass: ^MTL.RenderPassDescriptor,
 width, height: int,
 gpu: ^Gpu_Stats,
 next_id: u64,
 active_id: Capture_ID,
 phase: u32, // atomic: completion publishes Ready or Failed
 info: Capture_Info,
 row, pitch: int,
 buffer, block: rawptr,
 mapping: ^u8,
}

// Call on the main thread during a valid draw, after ending user encoders.
// The final color attachment must be stored. On Ok, the window owns the one
// outstanding capture and returns its session-unique ID. Busy means another
// capture must be taken or released before retrying in a later valid draw.
// A failed stage transfers no capture ownership.
stage_frame_capture :: proc(w: ^Window) -> (Capture_Info, Capture_Status) {
 if w == nil || !w.config.capture_drawable {return {}, .Disabled}
 if w.phase != .Live || !w.in_draw || w.draw_depth <= 0 || w.depth != w.draw_depth || w.frame_deferral != .None {return {}, .Invalid_Draw}
 c := &w.capture
 if Capture_Phase(sync.atomic_load(&c.phase)) != .Empty {return {}, .Busy}
 if c.next_id == max(u64) {return {}, .Exhausted}
 if c.native.prepare == nil || c.native.discard == nil {return {}, .Resource_Failure}
 info, row, pitch, buffer, block, mapping, status := c.native.prepare(w)
 if status != .Ok {return {}, status}
 c.next_id += 1
 info.id = Capture_ID(c.next_id)
 c.info, c.row, c.pitch = info, row, pitch
 c.buffer, c.block, c.mapping = buffer, block, mapping
 c.active_id = info.id
 sync.atomic_store(&c.phase, u32(Capture_Phase.Staged))
 return info, .Ok
}

// Call on the main thread with the ID returned by stage. Pending means retry
// polling later; the window retains ownership and take/release cannot finish.
// Ready may be taken or released; Gpu_Error must be released. Stale IDs
// no longer name an outstanding capture.
poll_frame_capture :: proc(w: ^Window, id: Capture_ID) -> Capture_Status {
 if w == nil || id == 0 {return .Stale}
 c := &w.capture
 phase := Capture_Phase(sync.atomic_load(&c.phase))
 if phase == .Empty || c.info.id != id {return .Stale}
 #partial switch phase {
 case .Staged, .Submitted: return .Pending
 case .Ready: return .Ready
 case .Failed: return .Gpu_Error
 case: return .Stale
 }
}

@(private)
capture_clear :: proc(w: ^Window) {
 c := &w.capture
 if c.native.discard != nil {c.native.discard(w, c.buffer, c.block)}
 c.info = {}; c.row = 0; c.pitch = 0
 c.buffer = nil; c.block = nil; c.mapping = nil; c.active_id = 0
 sync.atomic_store(&c.phase, u32(Capture_Phase.Empty))
}

// Call on the main thread while the window is valid, including from its close hook.
// The allocator must not reenter capture operations for this window. On success,
// bgra is top-down packed BGRA8Unorm and remains valid independently of the window;
// delete it with the supplied allocator. The window releases its capture and
// the ID becomes stale. Allocation failure leaves the ready capture owned by
// the window for retry or release. Pending and other poll statuses leave it unchanged.
take_frame_capture :: proc(w: ^Window, id: Capture_ID, allocator := context.allocator) -> (Capture_Image, Capture_Status) {
 status := poll_frame_capture(w, id)
 if status != .Ready {return {}, status}
 c := &w.capture
 bytes, err := make([]u8, c.row * c.info.height, allocator)
 if err != nil {return {}, .Resource_Failure}
 source := ([^]u8)(c.mapping)
 for y in 0..<c.info.height {
  copy(bytes[y*c.row:(y+1)*c.row], source[y*c.pitch:y*c.pitch+c.row])
 }
 image := Capture_Image{info = c.info, bgra = bytes}
 capture_clear(w)
 return image, .Ok
}

// Call on the main thread. Releases a ready or failed capture and makes its ID
// stale. Pending work remains owned by the window; poll and retry later. Other
// statuses leave ownership unchanged. The close hook may poll, take, or release
// an outstanding result; after that hook, window teardown frees any unread result.
release_frame_capture :: proc(w: ^Window, id: Capture_ID) -> Capture_Status {
 status := poll_frame_capture(w, id)
 if status == .Ready || status == .Gpu_Error {capture_clear(w); return .Ok}
 return status
}

// The native owner calls these only for the acquisition bearing active_id.
@(private)
capture_submit :: proc(w: ^Window, id: Capture_ID) {
 c := &w.capture
 if id != 0 && c.active_id == id && Capture_Phase(sync.atomic_load(&c.phase)) == .Staged {
  sync.atomic_store(&c.phase, u32(Capture_Phase.Submitted))
 }
}
@(private)
capture_abandon :: proc(w: ^Window, id: Capture_ID) {
 c := &w.capture
 if id != 0 && c.active_id == id && Capture_Phase(sync.atomic_load(&c.phase)) == .Staged {capture_clear(w)}
}
@(private)
capture_publish :: proc(c: ^Capture_State, succeeded: bool) {
 phase := Capture_Phase.Failed
 if succeeded {phase = .Ready}
 sync.atomic_store(&c.phase, u32(phase))
}
