#include <metal_stdlib>
using namespace metal;

// Instanced analytic shapes for ordered 2D spans. One 96 byte record per shape, mirrored
// by Inst in shapes.odin: five float4 and one uint4. Records live in one persistent shared
// buffer; every draw binds it once and a per-draw base index selects the first record, so a
// span of any length is one draw. All geometry is in target pixels (origin top left, y
// down). The fragment clips against an integer half-open pixel box, which is exactly the
// scissor the CPU computed from logical edges with ceil(scale * edge - 0.5).

struct Inst {
    float4 box;   // rasterized quad: x0, y0, x1, y1 (already clipped and expanded for AA)
    float4 clip;  // half-open integer clip: x0, y0, x1, y1
    float4 color; // straight RGBA
    float4 a;
    float4 b;
    uint4  meta;  // x = kind
};

struct Frame {
    float2 size;  // attachment pixels
    uint   base;  // first record of this draw
    uint   pad;
};

struct VertexOut {
    float4 position [[position]];
    float4 clip  [[flat]];
    float4 color [[flat]];
    float4 a     [[flat]];
    float4 b     [[flat]];
    uint   kind  [[flat]];
};

vertex VertexOut shape_vertex(uint vid [[vertex_id]],
                              uint iid [[instance_id]],
                              const device Inst *insts [[buffer(0)]],
                              constant Frame &frame [[buffer(1)]]) {
    const device Inst &s = insts[frame.base + iid];
    float2 lo = s.box.xy;
    float2 hi = s.box.zw;
    float2 corner = float2((vid & 1u) ? hi.x : lo.x, (vid & 2u) ? hi.y : lo.y);
    VertexOut o;
    o.position = float4(2.0 * corner.x / frame.size.x - 1.0, 1.0 - 2.0 * corner.y / frame.size.y, 0.0, 1.0);
    o.clip = s.clip;
    o.color = s.color;
    o.a = s.a;
    o.b = s.b;
    o.kind = s.meta.x;
    return o;
}

// Signed distance of a rounded rectangle given as x0, y0, x1, y1.
static float rrect_distance(float2 p, float4 rect, float radius) {
    float2 c = (rect.xy + rect.zw) * 0.5;
    float2 h = (rect.zw - rect.xy) * 0.5;
    float r = min(radius, min(h.x, h.y));
    float2 q = abs(p - c) - h + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static float capsule_coverage(float2 p, float2 a, float2 b, float hw, bool butt) {
    float2 pa = p - a;
    float2 ba = b - a;
    float len2 = dot(ba, ba);
    float d;
    if (len2 < 1e-8) {
        d = butt ? 1e9 : length(pa) - hw;
    } else if (butt) {
        float len = sqrt(len2);
        float2 dir = ba / len;
        float along = dot(pa, dir);
        float perp = abs(dot(pa, float2(-dir.y, dir.x)));
        float2 q = float2(abs(along - len * 0.5) - len * 0.5, perp - hw);
        d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    } else {
        float h = clamp(dot(pa, ba) / len2, 0.0, 1.0);
        d = length(pa - ba * h) - hw;
    }
    return clamp(0.5 - d, 0.0, 1.0);
}

static float arc_coverage(float2 p, float2 c, float radius, float hw, float start, float sweep) {
    float2 v = p - c;
    float rr = length(v);
    float radial = abs(rr - radius) - hw;
    float cov = clamp(0.5 - radial, 0.0, 1.0);
    if (sweep >= 6.2831853) {
        return cov;
    }
    float rel = atan2(v.y, v.x) - start;
    const float tau = 6.2831853;
    rel = rel - tau * floor(rel / tau);
    if (rel > 3.14159265 + sweep * 0.5) {
        rel -= tau;
    }
    float ang = min(rel, sweep - rel) * max(rr, 0.0001);
    return cov * clamp(0.5 + ang, 0.0, 1.0);
}

fragment float4 shape_fragment(VertexOut in [[stage_in]]) {
    float2 p = in.position.xy;
    if (p.x < in.clip.x || p.x >= in.clip.z || p.y < in.clip.y || p.y >= in.clip.w) {
        discard_fragment();
    }
    float cov = 0.0;
    switch (in.kind) {
    case 0: { // rounded rectangle fill: b = shape rect, a.x = radius
        float d = rrect_distance(p, in.b, in.a.x);
        cov = clamp(0.5 - d, 0.0, 1.0);
        break;
    }
    case 1: { // rounded rectangle inner border: a.x = radius, a.y = stroke width
        float d = rrect_distance(p, in.b, in.a.x);
        float outer = clamp(0.5 - d, 0.0, 1.0);
        float inner = clamp(0.5 - (d + in.a.y), 0.0, 1.0);
        cov = max(outer - inner, 0.0);
        break;
    }
    case 2: // round capsule: a = endpoints, b.x = half width
        cov = capsule_coverage(p, in.a.xy, in.a.zw, in.b.x, false);
        break;
    case 3: // butt segment
        cov = capsule_coverage(p, in.a.xy, in.a.zw, in.b.x, true);
        break;
    case 4: // arc: a = cx, cy, radius, half width; b = start, sweep
        cov = arc_coverage(p, in.a.xy, in.a.z, in.a.w, in.b.x, in.b.y);
        break;
    case 5: { // panel shadow: b = shadow rect, a = radius, falloff, offset from the panel
        float d = rrect_distance(p, in.b, in.a.x);
        float panel = rrect_distance(p + in.a.zw, in.b, in.a.x);
        cov = (1.0 - smoothstep(-in.a.y, in.a.y, d)) * (1.0 - clamp(0.5 - panel, 0.0, 1.0));
        break;
    }
    default:
        break;
    }
    if (cov <= 0.0) {
        discard_fragment();
    }
    return float4(in.color.rgb, in.color.a * cov);
}
