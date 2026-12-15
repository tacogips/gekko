#include <metal_stdlib>
using namespace metal;

// One fullscreen triangle that copies a caller-owned offscreen target 1:1 into a borrowed
// framebuffer-only drawable. No sampling, no blending, no scaling, no Y inversion: pixel (x, y)
// of the destination takes pixel (x, y) of the target, clamped to the target extent. Alpha and
// transparent RGB bytes pass through unchanged.
struct CompositeOut {
    float4 position [[position]];
};

vertex CompositeOut composite_vertex(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    CompositeOut out;
    out.position = float4(p[vid % 3], 0.0, 1.0);
    return out;
}

fragment float4 composite_fragment(CompositeOut in [[stage_in]],
                                   texture2d<float, access::read> tex [[texture(0)]]) {
    uint2 xy = uint2(in.position.xy);
    uint2 hi = uint2(tex.get_width() - 1, tex.get_height() - 1);
    return tex.read(min(xy, hi));
}
