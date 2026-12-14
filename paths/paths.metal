#include <metal_stdlib>
using namespace metal;

// Must match Path_Constants in painter.odin: 64 bytes, offsets 0, 16, 32, 48, 52.
// Bound with setVertexBytes and setFragmentBytes at buffer index 0.
struct PathConstants {
    float4 rect;       // left, top, right, bottom of the draw box in NDC
    float4 clip;       // x0, y0, x1, y1 in target pixels (half-open)
    float4 color;      // straight RGBA
    uint   rule;       // 0 even-odd, 1 nonzero
    uint   band_count;
    uint   pad0;
    uint   pad1;
};

struct VertexOut {
    float4 position [[position]];
};

// Triangle strip corners in TL, TR, BL, BR order over the integer draw box.
vertex VertexOut path_vertex(uint vid [[vertex_id]],
                             constant PathConstants &c [[buffer(0)]]) {
    float2 corners[4] = {
        float2(c.rect.x, c.rect.y),
        float2(c.rect.z, c.rect.y),
        float2(c.rect.x, c.rect.w),
        float2(c.rect.z, c.rect.w),
    };
    VertexOut out;
    out.position = float4(corners[vid], 0.0, 1.0);
    return out;
}

// Coverage by a 4 x 4 lattice at offsets (2i + 1) / 8. Edges of the pixel's 8-row band are
// ordered by increasing y for the arithmetic, which keeps coincident reversed edges
// identical; the original direction supplies the winding sign. A sample is counted when
// y0 <= sy < y1 and the sample lies left of the edge (the edge is hit by a ray to +x).
fragment float4 path_fragment(VertexOut in [[stage_in]],
                              constant PathConstants &c [[buffer(0)]],
                              const device float4 *edges [[buffer(1)]],
                              const device uint *offsets [[buffer(2)]],
                              const device uint *indices [[buffer(3)]]) {
    float2 pf = floor(in.position.xy);
    uint band = uint(pf.y) / 8u;
    if (band >= c.band_count) {
        discard_fragment();
    }
    uint s0 = offsets[band];
    uint s1 = offsets[band + 1u];
    if (s0 == s1) {
        discard_fragment();
    }

    int acc[16];
    for (int i = 0; i < 16; ++i) {
        acc[i] = 0;
    }
    for (uint k = s0; k < s1; ++k) {
        float4 e = edges[indices[k]];
        float x0 = e.x, y0 = e.y, x1 = e.z, y1 = e.w;
        int dir = 1;
        if (y0 > y1) {
            float tx = x0; x0 = x1; x1 = tx;
            float ty = y0; y0 = y1; y1 = ty;
            dir = -1;
        }
        float dy = y1 - y0;
        float dx = x1 - x0;
        for (int j = 0; j < 4; ++j) {
            float sy = pf.y + float(2 * j + 1) * 0.125f;
            if (sy >= y0 && sy < y1) {
                float rhs = (sy - y0) * dx;
                for (int i = 0; i < 4; ++i) {
                    float sx = pf.x + float(2 * i + 1) * 0.125f;
                    if ((sx - x0) * dy < rhs) {
                        acc[j * 4 + i] += dir;
                    }
                }
            }
        }
    }

    int count = 0;
    for (int j = 0; j < 4; ++j) {
        float sy = pf.y + float(2 * j + 1) * 0.125f;
        for (int i = 0; i < 4; ++i) {
            float sx = pf.x + float(2 * i + 1) * 0.125f;
            bool inside_clip = sx >= c.clip.x && sx < c.clip.z && sy >= c.clip.y && sy < c.clip.w;
            int a = acc[j * 4 + i];
            bool selected = (c.rule == 0u) ? ((a & 1) != 0) : (a != 0);
            if (inside_clip && selected) {
                count += 1;
            }
        }
    }
    if (count == 0) {
        discard_fragment();
    }
    float coverage = float(count) * 0.0625f;
    return float4(c.color.rgb, c.color.a * coverage);
}
