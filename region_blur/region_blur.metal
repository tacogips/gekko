#include <metal_stdlib>
using namespace metal;

// Every coordinate is an integer texel index and every fetch is clamped, so no sampler and no
// address mode takes part. Mirrors Constants in region_blur.odin.
struct Constants {
    int4   source;  // source width, height, factor, half taps
    int4   cells;   // first cell x, y and count x, y of the final (need) box
    int4   rows;    // first cell row, row count, first cell column, column count of the pass
    float4 bounds;  // rounded rect: left, top, right, bottom
    float4 cover;   // bounds intersected with clip and target: left, top, right, bottom
    float4 tint;    // premultiplied RGBA
    float4 mixing;  // corner radius, opacity, 0, 0
    float4 weights[7]; // weights[k / 4][k % 4] for k in 0..=24, normalized over -h..=h
};

struct Vertex_Out { float4 position [[position]]; };

vertex Vertex_Out blur_vertex(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    Vertex_Out out;
    out.position = float4(p[vid % 3], 0.0, 1.0);
    return out;
}

static float weight_at(constant Constants& c, int k) { int a = abs(k); return c.weights[a / 4][a % 4]; }

static float4 source_at(texture2d<float, access::read> tex, constant Constants& c, int2 p) {
    return tex.read(uint2(clamp(p, int2(0), c.source.xy - 1)));
}

// Mean of factor x factor clamped source pixels.
fragment float4 blur_down(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                          texture2d<float, access::read> tex [[texture(0)]]) {
    int f = c.source.z;
    int2 origin = (int2(in.position.xy) + int2(c.rows.z, c.rows.x)) * f;
    float4 sum = float4(0.0);
    for (int y = 0; y < f; y++)
        for (int x = 0; x < f; x++) sum += source_at(tex, c, origin + int2(x, y));
    return sum / float(f * f);
}

// Horizontal pass, factor 1: reads the source with clamping.
fragment float4 blur_across_source(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                                   texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(c.cells.x, c.rows.x);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++) sum += weight_at(c, k) * source_at(tex, c, p + int2(k, 0));
    return sum;
}

// Horizontal pass, factor > 1: the downsampled apron holds every tap.
fragment float4 blur_across(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                            texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(c.cells.x - c.rows.z, 0);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++)
        sum += weight_at(c, k) * tex.read(uint2(clamp(p.x + k, 0, c.rows.w - 1), p.y));
    return sum;
}

fragment float4 blur_down_rows(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                               texture2d<float, access::read> tex [[texture(0)]]) {
    int2 p = int2(in.position.xy) + int2(0, c.cells.y - c.rows.x);
    float4 sum = float4(0.0);
    for (int k = -c.source.w; k <= c.source.w; k++)
        sum += weight_at(c, k) * tex.read(uint2(p.x, clamp(p.y + k, 0, c.rows.y - 1)));
    return sum;
}

struct Dual_Out {
    float4 color  [[color(0), index(0)]]; // m * C
    float4 factor [[color(0), index(1)]]; // m in every channel
};

static float coverage(constant Constants& c, float2 center) {
    float2 span = min(center + 0.5, c.cover.zw) - max(center - 0.5, c.cover.xy);
    span = clamp(span, 0.0, 1.0);
    float area = span.x * span.y;
    float r = c.mixing.x;
    if (r > 0.0) {
        float2 d = max(max(c.bounds.xy + r - center, center - (c.bounds.zw - r)), 0.0);
        if (d.x > 0.0 && d.y > 0.0) area = min(area, clamp(0.5 - (length(d) - r), 0.0, 1.0));
    }
    return area;
}

static Dual_Out resolve(constant Constants& c, float2 center, float4 blurred) {
    float m = coverage(c, center) * c.mixing.y;
    float4 color = c.tint + (1.0 - c.tint.a) * blurred;
    Dual_Out out;
    out.color = m * color;
    out.factor = float4(m);
    return out;
}

fragment Dual_Out blur_resolve_source(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                                      texture2d<float, access::read> tex [[texture(0)]]) {
    return resolve(c, in.position.xy, source_at(tex, c, int2(in.position.xy)));
}

fragment Dual_Out blur_resolve(Vertex_Out in [[stage_in]], constant Constants& c [[buffer(0)]],
                               texture2d<float, access::read> tex [[texture(0)]]) {
    float2 u = in.position.xy / float(c.source.z) - 0.5;
    float2 base = floor(u);
    float2 t = u - base;
    int2 lo = clamp(int2(base) - c.cells.xy, int2(0), c.cells.zw - 1);
    int2 hi = min(lo + 1, c.cells.zw - 1);
    float4 top = mix(tex.read(uint2(lo)), tex.read(uint2(hi.x, lo.y)), t.x);
    float4 bottom = mix(tex.read(uint2(lo.x, hi.y)), tex.read(uint2(hi)), t.x);
    return resolve(c, in.position.xy, mix(top, bottom, t.y));
}
