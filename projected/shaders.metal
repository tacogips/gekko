#include <metal_stdlib>
using namespace metal;

// Must match Instance in projected.odin: eight consecutive float4 lanes,
// 128 bytes, offsets 0,16,...,112. Planes use lanes 0..3 for the clip-space
// corners (TL,TR,BR,BL), lanes 4..5 for paired UVs and lane 6.x for opacity.
// Links use lanes 0..1 for endpoints and lane 6 for premultiplied color.
struct Instance {
    float4 lanes[8];
};

struct PlaneOut {
    float4 position [[position]];
    float2 uv;
    float  opacity [[flat]];
};

// One triangle-list draw per plane: vertices 0..5 select corners
// 0,1,2, 0,2,3 (TL,TR,BR / TL,BR,BL). UV is interpolated by Metal with
// default perspective correction from the homogeneous w values.
vertex PlaneOut projected_plane_vertex(uint vid [[vertex_id]],
                                       uint iid [[instance_id]],
                                       constant Instance *records [[buffer(0)]]) {
    constant Instance &rec = records[iid];
    uint corner = (vid == 0 || vid == 3) ? 0u : (vid == 1) ? 1u : (vid == 2 || vid == 4) ? 2u : 3u;
    PlaneOut out;
    out.position = rec.lanes[corner];
    if (corner < 2u) {
        out.uv = rec.lanes[4].xy;
        if (corner == 1u) { out.uv = rec.lanes[4].zw; }
    } else {
        out.uv = rec.lanes[5].xy;
        if (corner == 3u) { out.uv = rec.lanes[5].zw; }
    }
    out.opacity = rec.lanes[6].x;
    return out;
}

fragment float4 projected_plane_fragment(PlaneOut in [[stage_in]],
                                         texture2d<float, access::sample> tex [[texture(0)]]) {
    constexpr sampler s(coord::normalized, filter::nearest, mip_filter::none,
                        address::clamp_to_edge);
    float4 c = tex.sample(s, in.uv, level(0)) * in.opacity;
    if (c.a == 0.0) {
        discard_fragment();
    }
    return c;
}

struct LinkOut {
    float4 position [[position]];
    float4 color [[flat]];
};

vertex LinkOut projected_link_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant Instance *records [[buffer(0)]]) {
    constant Instance &rec = records[iid];
    LinkOut out;
    out.position = rec.lanes[vid & 1u];
    out.color = rec.lanes[6];
    return out;
}

fragment float4 projected_link_fragment(LinkOut in [[stage_in]]) {
    return in.color;
}
