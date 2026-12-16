#include <metal_stdlib>
using namespace metal;

// Clipped draw of one BGRA8Unorm texture. Row zero of the texture is the top row of the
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

struct RegionUniforms {
    float2 origin, start, denominator;
    int2 axis;
};
static_assert(sizeof(RegionUniforms) == 32, "region uniform layout");

fragment float4 pixel_buffer_fragment(PixelBufferVertexOut in [[stage_in]],
                                      texture2d<float> tex [[texture(0)]],
                                      constant RegionUniforms &region [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, mip_filter::none,
                        address::clamp_to_edge);
    float2 delta = floor(in.position.xy) - region.origin;
    float2 along = select(delta.xx, delta.yy, abs(region.axis) == 2);
    float2 cell = region.start + select(along, -along, region.axis < 0);
    float2 uv = (cell + 0.5f) / region.denominator;
    return tex.sample(s, uv);
}
