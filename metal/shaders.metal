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

// One instanced strip per record: records[0..n) arrive via setVertexBytes (n <= 127,
// under 4 KiB) and every draw has base instance 0, so instance_id restarts per batch.
// Triangle strip corners in TL, TR, BL, BR order.
vertex VertexOut quad_vertex(uint vid [[vertex_id]],
                             uint iid [[instance_id]],
                             constant QuadConstants *records [[buffer(0)]]) {
    constant QuadConstants &q = records[iid];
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

struct TriangleConstants {
    float4 xy01;
    float4 xy2;
    float4 color;
};
vertex VertexOut triangle_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                 constant TriangleConstants *records [[buffer(0)]]) {
    constant TriangleConstants &t = records[iid];
    float2 p = vid == 0 ? t.xy01.xy : (vid == 1 ? t.xy01.zw : t.xy2.xy);
    VertexOut out;
    out.position = float4(p, 0.0, 1.0);
    out.color = t.color;
    return out;
}
