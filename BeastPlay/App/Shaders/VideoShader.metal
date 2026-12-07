// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include <metal_stdlib>
using namespace metal;

struct VideoVertex {
    float4 position [[position]];
    float2 uv;
};

// One triangle covering the viewport; uv (0,0) is the top-left of the picture.
vertex VideoVertex video_vertex(uint vid [[vertex_id]]) {
    float2 c = float2(float((vid << 1) & 2), float(vid & 2));
    VideoVertex out;
    out.position = float4(c.x * 2.0f - 1.0f, 1.0f - c.y * 2.0f, 0.0f, 1.0f);
    out.uv = c;
    return out;
}

// BT.709, video range, 8-bit bi-planar input. Output stays gamma-encoded.
fragment float4 video_fragment(VideoVertex in [[stage_in]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = (luma.sample(s, in.uv).r - 16.0f / 255.0f) * (255.0f / 219.0f);
    float2 c = (chroma.sample(s, in.uv).rg - 128.0f / 255.0f) * (255.0f / 224.0f);
    float3 rgb = float3(y + 1.5748f * c.y,
                        y - 0.1873f * c.x - 0.4681f * c.y,
                        y + 1.8556f * c.x);
    return float4(saturate(rgb), 1.0f);
}
