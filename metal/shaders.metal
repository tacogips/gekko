#include <metal_stdlib>
using namespace metal;

// Must match Quad_Constants in renderer.odin: two float4 fields, 32 bytes.
struct QuadConstants {
    float4 rect;   // left, top, right, bottom in NDC
    float4 color;  // straight RGBA
};

struct VertexOut {
    float4 position [[position]];
    float4 color;
};

// Triangle strip corners in TL, TR, BL, BR order.
vertex VertexOut quad_vertex(uint vid [[vertex_id]],
                             constant QuadConstants &q [[buffer(0)]]) {
    float2 corners[4] = {
        float2(q.rect.x, q.rect.y),
        float2(q.rect.z, q.rect.y),
        float2(q.rect.x, q.rect.w),
        float2(q.rect.z, q.rect.w),
    };
    VertexOut out;
    out.position = float4(corners[vid], 0.0, 1.0);
    out.color = q.color;
    return out;
}

fragment float4 quad_fragment(VertexOut in [[stage_in]]) {
    return in.color;
}
