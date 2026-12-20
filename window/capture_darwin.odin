#+build darwin
#+private
package window

import "base:runtime"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private)
capture_native_completed :: proc "c" (user: rawptr, cmd: ^MTL.CommandBuffer) {
 context = runtime.default_context()
 c := (^Capture_State)(user)
 stats := c.gpu
 NS.scoped_autoreleasepool()
 ok := cmd->status() == .Completed
 text := "command buffer ended without Completed status"
 if !ok {
  if e := cmd->error(); e != nil {text = e->localizedDescription()->odinString()}
 }
 capture_publish(c, ok)
 gpu_record(stats, ok, text)
}

capture_native_discard :: proc(w: ^Window, buffer, block: rawptr) {
 if buffer != nil {
  when CAPTURE_NATIVE_TEST_HOOKS {capture_test_buffers_released += 1}
  (^MTL.Buffer)(buffer)->release()
 }
 if block != nil {
  when CAPTURE_NATIVE_TEST_HOOKS {capture_test_blocks_released += 1}
  (^NS.Block)(block)->release()
 }
}

@(private)
Capture_Native_Target :: struct {
 attachment_matches, attachment_base, device_matches, texture_2d, format_supported, single_sample: bool,
 width, height: u64,
 expected_width, expected_height: int,
}

@(private)
capture_native_target_valid :: proc(target: Capture_Native_Target) -> bool {
 return target.attachment_matches && target.attachment_base && target.device_matches &&
  target.texture_2d && target.format_supported && target.single_sample &&
  target.width > 0 && target.height > 0 && target.width <= u64(max(int)) &&
  target.height <= u64(max(int)) && int(target.width) == target.expected_width &&
  int(target.height) == target.expected_height
}

@(private)
Capture_Resource_Ops :: struct {
 create_buffer: proc(rawptr, int) -> rawptr,
 length: proc(rawptr, rawptr) -> u64,
 mapping: proc(rawptr, rawptr) -> ^u8,
 create_block: proc(rawptr) -> rawptr,
 encoder: proc(rawptr) -> rawptr,
 release_buffer: proc(rawptr, rawptr),
 release_block: proc(rawptr, rawptr),
}

@(private)
capture_resources :: proc(ctx: rawptr, ops: Capture_Resource_Ops, padded: int) -> (buffer, block, encoder: rawptr, mapping: ^u8, ok: bool) {
 buffer = ops.create_buffer(ctx, padded)
 if buffer == nil {return}
 mapping = ops.mapping(ctx, buffer)
 if ops.length(ctx, buffer) < u64(padded) || mapping == nil {
  ops.release_buffer(ctx, buffer)
  return nil, nil, nil, nil, false
 }
 block = ops.create_block(ctx)
 if block == nil {
  ops.release_buffer(ctx, buffer)
  return nil, nil, nil, nil, false
 }
 encoder = ops.encoder(ctx)
 if encoder == nil {
  ops.release_block(ctx, block)
  ops.release_buffer(ctx, buffer)
  return nil, nil, nil, nil, false
 }
 return buffer, block, encoder, mapping, true
}

@(private)
Capture_Resource_Context :: struct { device: ^MTL.Device, cmd: ^MTL.CommandBuffer, capture: ^Capture_State }
@(private)
capture_buffer_create :: proc(p: rawptr, size: int) -> rawptr {return rawptr((^Capture_Resource_Context)(p).device->newBufferWithLength(NS.UInteger(size), MTL.ResourceOptions{}))}
@(private)
capture_buffer_length :: proc(p, b: rawptr) -> u64 {return u64((^MTL.Buffer)(b)->length())}
@(private)
capture_buffer_mapping :: proc(p, b: rawptr) -> ^u8 {return (^u8)((^MTL.Buffer)(b)->contents())}
@(private)
capture_block_create :: proc(p: rawptr) -> rawptr {return rawptr(NS.Block_createLocalWithParam((^Capture_Resource_Context)(p).capture, capture_native_completed))}
@(private)
capture_encoder_create :: proc(p: rawptr) -> rawptr {return rawptr((^Capture_Resource_Context)(p).cmd->blitCommandEncoder())}
@(private)
capture_buffer_release :: proc(p, b: rawptr) {(^MTL.Buffer)(b)->release()}
@(private)
capture_block_release :: proc(p, b: rawptr) {(^NS.Block)(b)->release()}

@(private)
capture_extract_target :: proc(pass: ^MTL.RenderPassDescriptor, tex: ^MTL.Texture, device: ^MTL.Device, width, height: int) -> Capture_Native_Target {
 if pass == nil || tex == nil || device == nil {return {}}
 attachments := pass->colorAttachments()
 if attachments == nil {return {}}
 att := attachments->object(0)
 if att == nil {return {}}
 tw, th := tex->width(), tex->height()
 return Capture_Native_Target{
  attachment_matches = att->texture() == tex,
  attachment_base = att->level() == 0 && att->slice() == 0 && att->depthPlane() == 0,
  device_matches = tex->device() == device,
  texture_2d = tex->textureType() == ._2D,
  format_supported = tex->pixelFormat() == .BGRA8Unorm,
  single_sample = tex->sampleCount() == 1,
  width = u64(tw), height = u64(th), expected_width = width, expected_height = height,
 }
}

@(private)
capture_native_prepare :: proc(w: ^Window) -> (Capture_Info, int, int, rawptr, rawptr, ^u8, Capture_Status) {
 if w == nil || !w.config.capture_drawable {return {}, 0, 0, nil, nil, nil, .Disabled}
 ns := &w.native_state
 c := &w.capture
 cmd, drawable, pass := ns.cmd, ns.drawable, c.pass
 device := ns.renderer.device
 if cmd == nil || drawable == nil || pass == nil || device == nil || cmd->status() != .NotEnqueued || cmd->device() != device {return {}, 0, 0, nil, nil, nil, .Invalid_Target}
 tex := drawable->texture()
 target := capture_extract_target(pass, tex, device, c.width, c.height)
 if !capture_native_target_valid(target) {return {}, 0, 0, nil, nil, nil, .Invalid_Target}
 tw, th := tex->width(), tex->height()
 limit := int(min(u64(device->maxBufferLength()), u64(max(int))))
 row, pitch, _, padded, valid := capture_layout(int(tw), int(th), limit)
 if !valid {return {}, 0, 0, nil, nil, nil, .Invalid_Layout}
 resource_context := Capture_Resource_Context{device, cmd, c}
 ops := Capture_Resource_Ops{capture_buffer_create, capture_buffer_length, capture_buffer_mapping, capture_block_create, capture_encoder_create, capture_buffer_release, capture_block_release}
 buffer, block, encoder, mapping, ok := capture_resources(&resource_context, ops, padded)
 when CAPTURE_NATIVE_TEST_HOOKS {
  if ok {capture_test_buffers_created += 1; capture_test_blocks_created += 1}
 }
 if !ok {return {}, 0, 0, nil, nil, nil, .Resource_Failure}
 blit := (^MTL.BlitCommandEncoder)(encoder)
 blit->copyFromTexture(tex, 0, 0, {0, 0, 0}, {tw, th, 1}, (^MTL.Buffer)(buffer), 0, NS.UInteger(pitch), NS.UInteger(padded))
 blit->endEncoding()
 return {sequence = sync.atomic_load(&w.gpu.submitted) + 1, width = int(tw), height = int(th)}, row, pitch, buffer, block, mapping, .Ok
}
