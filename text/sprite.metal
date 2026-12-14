#include <metal_stdlib>
using namespace metal;

// Must match Sprite_Constants in painter.odin: float4 + int2 + int2, 32 bytes,
// offsets 0, 16 and 24.
struct SpriteConstants {
    float4 rect;   // left, top, right, bottom of the full sprite in NDC
    int2   origin; // sprite top-left in target pixels (may be negative)
    int2   size;   // sprite size in pixels
};

struct VertexOut {
    float4 position [[position]];
    int2   origin   [[flat]];
    int2   size     [[flat]];
};

// Triangle strip corners in TL, TR, BL, BR order. Up to 127 records arrive in one
// setVertexBytes call (under 4 KiB); draw i uses vertexStart = i * 4, so vid >> 2
// selects the sprite record and vid & 3 selects the corner. The geometry always covers
// the whole sprite; the scissor rectangle does the clipping, so texels keep their
// original position and nothing is rescaled.
vertex VertexOut sprite_vertex(uint vid [[vertex_id]],
                               constant SpriteConstants *records [[buffer(0)]]) {
    constant SpriteConstants &c = records[vid >> 2];
    float2 corners[4] = {
        float2(c.rect.x, c.rect.y),
        float2(c.rect.z, c.rect.y),
        float2(c.rect.x, c.rect.w),
        float2(c.rect.z, c.rect.w),
    };
    VertexOut out;
    out.position = float4(corners[vid & 3], 0.0, 1.0);
    out.origin = c.origin;
    out.size = c.size;
    return out;
}

// Reads the premultiplied texel under the fragment's pixel. Blending (One,
// OneMinusSourceAlpha) is done by the pipeline.
fragment float4 sprite_fragment(VertexOut in [[stage_in]],
                                texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(floor(in.position.xy)) - in.origin;
    if (p.x < 0 || p.y < 0 || p.x >= in.size.x || p.y >= in.size.y) {
        discard_fragment();
    }
    return tex.read(uint2(p));
}
