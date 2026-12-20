#+test
package gekko_metal

import "core:testing"
import MTL "vendor:darwin/Metal"
import NS "core:sys/darwin/Foundation"

@(test)
triangle_inline_boundaries :: proc(t: ^testing.T) {
    testing.expect_value(t, TRIANGLE_BATCH_CAPACITY, 85)
    testing.expect_value(t, size_of([85]Triangle_Constants), 4080)
    testing.expect_value(t, size_of([86]Triangle_Constants), 4128)
    testing.expect(t, triangles_valid(nil, nil, 0, 16, 16))
    records := [1]Triangle{{scissor = {0, 0, 32, 32}}}
    testing.expect(t, !triangles_valid(nil, records[:], 0, 16, 16))
}

@(test)
triangle_native_emission_probe :: proc(t: ^testing.T) {
    r: Renderer
    err := renderer_init(&r)
    if !testing.expectf(t, err == "", "renderer_init: %s", err) {delete(err); return}
    defer renderer_destroy(&r)
    pool := NS.AutoreleasePool.alloc()->init()
    defer pool->drain()
    td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(PIXEL_FORMAT, 32, 32, false)
    td->setUsage({.RenderTarget})
    td->setStorageMode(.Private)
    tex := r.device->newTextureWithDescriptor(td)
    if !testing.expect(t, tex != nil) {return}
    defer tex->release()
    rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
    att := rpd->colorAttachments()->object(0)
    att->setTexture(tex)
    att->setLoadAction(.Clear)
    att->setStoreAction(.Store)
    for scenario in 0..<5 {
        records: [86]Triangle
        count := 1
        if scenario == 2 {count = 85}
        if scenario >= 3 {count = 86}
        for &record in records[:count] {
            record.vertices = {{-0.1, -0.1}, {0.1, -0.1}, {0, 0.1}}
            if scenario == 1 {record.vertices = {{-1, -1}, {1, -1}, {0, 1}}}
            record.rgba = {1, 0, 0, 1}
            record.scissor = {0, 0, 32, 32}
        }
        if scenario == 4 {records[1].scissor = {0, 0, 16, 16}}
        cmd := r.queue->commandBuffer()
        enc := cmd->renderCommandEncoderWithDescriptor(rpd)
        if !testing.expect(t, enc != nil) {return}
        enc->setViewport(MTL.Viewport{0, 0, 32, 32, 0, 1})
        probe: Triangle_Probe
        emit_ordered(&r, enc, {32, 32}, {32, 32}, nil, records[:count], nil, &probe)
        enc->endEncoding()
        cmd->commit()
        cmd->waitUntilCompleted()
        testing.expect(t, cmd->status() == .Completed)
        expected_draws := 1
        if scenario == 3 {expected_draws = 2}
        if scenario == 4 {expected_draws = 3}
        testing.expect_value(t, probe.draws, expected_draws)
        total := 0
        for i in 0..<probe.draws {
            testing.expect_value(t, probe.vertices[i], 3)
            testing.expect_value(t, probe.upload_bytes[i], probe.instances[i] * 48)
            total += probe.instances[i]
        }
        testing.expect_value(t, total, count)
        if scenario < 2 {testing.expect_value(t, probe.upload_bytes[0], 48)}
        if scenario == 2 || scenario == 3 {testing.expect_value(t, probe.upload_bytes[0], 4080)}
        if scenario == 3 {testing.expect_value(t, probe.upload_bytes[1], 48)}
    }
}
