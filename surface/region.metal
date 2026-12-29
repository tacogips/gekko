#include <metal_stdlib>
using namespace metal;

// Must match Region_Constants in region.odin.
struct RegionConstants {
    int4 dest;   // first pixel x, y and extent of the snapped rectangle
    int4 source; // source extent, 1 when drawn without scaling, 0
};

struct RegionOut {
    float4 position [[position]];
};

// One fullscreen triangle; the scissor box is the coverage.
vertex RegionOut region_vertex(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    RegionOut out;
    out.position = float4(p[vid % 3], 0.0, 1.0);
    return out;
}

// Without scaling, texel i is stored unchanged at pixel dest + i; the edge texel repeats for the
// one pixel by which a rounded rectangle may be larger. Otherwise bilinear, clamped to the edge.
fragment float4 region_fragment(RegionOut in [[stage_in]],
                                constant RegionConstants &c [[buffer(0)]],
                                texture2d<float> tex [[texture(0)]]) {
    int2 offset = int2(in.position.xy) - c.dest.xy;
    if (c.source.z != 0) {
        return tex.read(uint2(clamp(offset, int2(0), c.source.xy - 1)));
    }
    constexpr sampler s(coord::normalized, filter::linear, mip_filter::none, address::clamp_to_edge);
    return tex.sample(s, (float2(offset) + 0.5) / float2(c.dest.zw));
}
