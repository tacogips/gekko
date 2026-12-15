#include <metal_stdlib>
using namespace metal;

// Must match Image_Constants in types.odin: two float4, 32 bytes, offsets 0 and 16.
struct ImageConstants {
    float4 rect; // NDC left, top, right, bottom of the integer pixel coverage box
    float4 box;  // the whole unclipped image rectangle in target pixels: x, y, width, height
};

struct VertexOut {
    float4 position [[position]];
    float4 box      [[flat]];
};

// Triangle strip corners in TL, TR, BL, BR order. The strip covers exactly the integer
// coverage box, so raster edges sit on pixel boundaries. The sampling box is the whole
// image rectangle, so clipping never rescales the visible texels.
vertex VertexOut image_vertex(uint vid [[vertex_id]],
                              constant ImageConstants &c [[buffer(0)]]) {
    float2 corners[4] = {
        float2(c.rect.x, c.rect.y),
        float2(c.rect.z, c.rect.y),
        float2(c.rect.x, c.rect.w),
        float2(c.rect.z, c.rect.w),
    };
    VertexOut out;
    out.position = float4(corners[vid & 3], 0.0, 1.0);
    out.box = c.box;
    return out;
}

// The texture is RGBA8Unorm with row zero at the top, so the unit square maps to the image
// rectangle with no flip. The filtered value is returned unchanged; the pipeline's blend
// factors select straight or premultiplied source-over.
fragment float4 image_fragment(VertexOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, mip_filter::none,
                        address::clamp_to_edge);
    float2 uv = (in.position.xy - in.box.xy) / in.box.zw;
    return tex.sample(s, uv);
}
