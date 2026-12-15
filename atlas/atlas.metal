#include <metal_stdlib>
using namespace metal;

// Region sampling over a shared atlas page. Must match Atlas_Constants in atlas.odin:
// float4 + 3 x int2 + padding, 48 bytes, offsets 0, 16, 24, 32.
struct AtlasConstants {
    float4 rect;   // left, top, right, bottom of the sprite in NDC
    int2   origin; // sprite top-left in target pixels (may be negative)
    int2   size;   // region size in texels
    int2   atlas;  // region top-left in the page texture
    int2   pad;
};

struct VertexOut {
    float4 position [[position]];
    int2   origin   [[flat]];
    int2   size     [[flat]];
    int2   atlas    [[flat]];
};

// Corners in TL, TR, BL, BR order. Uniform-scissor batches issue one instanced draw
// (vertexStart = 0, vertexCount = 4, instanceCount = n, baseInstance = 0), selecting
// records[iid]. Mixed-scissor batches issue one instanced draw per contiguous same-scissor
// run (vertexStart = 0, vertexCount = 4, instanceCount = run, baseInstance = start) or an
// individual strip (vertexStart = 4*i, vertexCount = 4, instanceCount = 1, iid = 0) for
// length-1 runs; in MSL, instance_id includes baseInstance, so (vid >> 2) + iid selects
// record start+k or i in bounds. Never combine a nonzero vertexStart with multiple
// instances. The geometry covers the whole region and the scissor clips, so texels never
// move or rescale.
vertex VertexOut atlas_vertex(uint vid [[vertex_id]],
                              uint iid [[instance_id]],
                              constant AtlasConstants *records [[buffer(0)]]) {
    constant AtlasConstants &c = records[(vid >> 2) + iid];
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
    out.atlas = c.atlas;
    return out;
}

// Integer fetch inside the region only: neighbouring regions of the page are never read,
// so no bleed and no filtering. Premultiplied output; the pipeline blends (One,
// OneMinusSourceAlpha).
fragment float4 atlas_fragment(VertexOut in [[stage_in]],
                               texture2d<float, access::read> page [[texture(0)]]) {
    int2 p = int2(floor(in.position.xy)) - in.origin;
    if (p.x < 0 || p.y < 0 || p.x >= in.size.x || p.y >= in.size.y) {
        discard_fragment();
    }
    return page.read(uint2(p + in.atlas));
}
