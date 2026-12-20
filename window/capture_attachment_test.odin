#+test

#+build darwin
package window

import "core:testing"
import MTL "vendor:darwin/Metal"

@(test)
capture_attachment_extraction :: proc(t: ^testing.T) {
 device := MTL.CreateSystemDefaultDevice()
 testing.expect(t, device != nil)
 if device == nil {return}
 defer device->release()
 desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, 4, 4, false)
 desc->setUsage({.RenderTarget})
 texture := device->newTextureWithDescriptor(desc)
 other := device->newTextureWithDescriptor(desc)
 testing.expect(t, texture != nil && other != nil)
 if texture == nil || other == nil {
  if texture != nil {texture->release()}
  if other != nil {other->release()}
  return
 }
 defer texture->release()
 defer other->release()
 pass := MTL.RenderPassDescriptor.renderPassDescriptor()
 testing.expect(t, pass != nil)
 if pass == nil {return}
 attachment := pass->colorAttachments()->object(0)
 attachment->setTexture(texture)
 testing.expect(t, capture_native_target_valid(capture_extract_target(pass, texture, device, 4, 4)))
 testing.expect(t, !capture_native_target_valid(capture_extract_target(pass, other, device, 4, 4)))
 testing.expect(t, !capture_native_target_valid(capture_extract_target(pass, texture, device, 5, 4)))
}
