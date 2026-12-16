#include <metal_stdlib>
using namespace metal;

// Full-target stretch of one BGRA8Unorm texture. Row zero of the texture is the top row of the
// target, so the unit square maps with no flip. The hardware returns logical RGBA for a BGRA
// texture. The pipeline's blend factors select straight or premultiplied source-over.
struct PixelBufferVertexOut {
    float4 position [[position]];
};

vertex PixelBufferVertexOut pixel_buffer_vertex(uint vid [[vertex_id]]) {
    float2 corners[3] = {
        float2(-1.0, -1.0),
        float2(3.0, -1.0),
        float2(-1.0, 3.0),
    };
    PixelBufferVertexOut out;
    out.position = float4(corners[vid % 3], 0.0, 1.0);
    return out;
}

fragment float4 pixel_buffer_fragment(PixelBufferVertexOut in [[stage_in]],
                                      texture2d<float> tex [[texture(0)]],
                                      constant float2 &extent [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, mip_filter::none,
                        address::clamp_to_edge);
    float2 uv = in.position.xy / extent;
    return tex.sample(s, uv);
}
