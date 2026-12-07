// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include <metal_stdlib>
using namespace metal;

struct VideoVertex {
    float4 position [[position]];
    float2 uv;
};

// Must match GradeUniforms in VideoRenderer.swift (16 floats).
// The values in brackets leave the picture unchanged.
struct GradeUniforms {
    float exposure;    // stops [0]
    float contrast;    // [1]
    float saturation;  // [1]
    float vibrance;    // [0]
    float temperature; // positive is warmer [0]
    float tint;        // positive is towards magenta [0]
    float shadows;     // [0]
    float highlights;  // [0]
    float gamma;       // above 1 brightens the midtones [1]
    float black;       // input level that becomes black [0]
    float gainR;       // [1]
    float gainG;       // [1]
    float gainB;       // [1]
    float hue;         // degrees [0]
    float sharpness;   // 0...1 [0]
    float upscaling;   // 1 when drawn larger than the source
};

// One triangle covering the viewport; uv (0,0) is the top-left of the picture.
vertex VideoVertex video_vertex(uint vid [[vertex_id]]) {
    float2 c = float2(float((vid << 1) & 2), float(vid & 2));
    VideoVertex out;
    out.position = float4(c.x * 2.0f - 1.0f, 1.0f - c.y * 2.0f, 0.0f, 1.0f);
    out.uv = c;
    return out;
}

// Catmull-Rom resize of one channel with 9 bilinear reads.
static float catmullRom9(texture2d<float> t, sampler s, float2 uv) {
    float2 size = float2(t.get_width(), t.get_height());
    float2 pos = uv * size;
    float2 centre = floor(pos - 0.5f) + 0.5f;
    float2 f = pos - centre;
    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);
    float2 w12 = w1 + w2;
    float2 p0 = (centre - 1.0f) / size;
    float2 p12 = (centre + w2 / w12) / size;
    float2 p3 = (centre + 2.0f) / size;

    float sum = t.sample(s, float2(p0.x, p0.y)).r * w0.x * w0.y
              + t.sample(s, float2(p12.x, p0.y)).r * w12.x * w0.y
              + t.sample(s, float2(p3.x, p0.y)).r * w3.x * w0.y
              + t.sample(s, float2(p0.x, p12.y)).r * w0.x * w12.y
              + t.sample(s, float2(p12.x, p12.y)).r * w12.x * w12.y
              + t.sample(s, float2(p3.x, p12.y)).r * w3.x * w12.y
              + t.sample(s, float2(p0.x, p3.y)).r * w0.x * w3.y
              + t.sample(s, float2(p12.x, p3.y)).r * w12.x * w3.y
              + t.sample(s, float2(p3.x, p3.y)).r * w3.x * w3.y;
    return sum;
}

static float3 grade(float3 c, constant GradeUniforms &g) {
    const float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    c = saturate((c - g.black) / (1.0f - g.black));
    c *= exp2(g.exposure);
    c *= float3(g.gainR, g.gainG, g.gainB);
    c *= float3(1.0f + 0.15f * g.temperature + 0.05f * g.tint,
                1.0f - 0.10f * g.tint,
                1.0f - 0.15f * g.temperature + 0.05f * g.tint);
    c = saturate(c);

    float l = dot(c, weights);
    c *= 1.0f + g.shadows * (1.0f - l) * (1.0f - l); // black stays black
    c += g.highlights * 0.25f * l * l;
    c = saturate((c - 0.5f) * g.contrast + 0.5f);
    c = pow(c, float3(1.0f / g.gamma));

    if (g.hue != 0.0f) { // rotate the colour part in YIQ
        float angle = g.hue * M_PI_F / 180.0f;
        float y = dot(c, float3(0.299f, 0.587f, 0.114f));
        float i = dot(c, float3(0.596f, -0.274f, -0.322f));
        float q = dot(c, float3(0.211f, -0.523f, 0.312f));
        float ri = i * cos(angle) - q * sin(angle);
        float rq = i * sin(angle) + q * cos(angle);
        c = saturate(float3(y + 0.956f * ri + 0.621f * rq,
                            y - 0.272f * ri - 0.647f * rq,
                            y - 1.106f * ri + 1.703f * rq));
    }

    l = dot(c, weights);
    c = saturate(mix(float3(l), c, g.saturation));
    // Vibrance acts mostly on colours that are still dull.
    float spread = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
    l = dot(c, weights);
    return saturate(mix(float3(l), c, 1.0f + g.vibrance * (1.0f - spread)));
}

// BT.709, video range, 8-bit bi-planar input. Output stays gamma-encoded.
fragment float4 video_fragment(VideoVertex in [[stage_in]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]],
                               constant GradeUniforms &g [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float lumaValue = g.upscaling > 0.5f ? catmullRom9(luma, s, in.uv) : luma.sample(s, in.uv).r;

    if (g.sharpness > 0.0f) { // brightness only, so it adds no colour fringes
        float2 d = 1.0f / float2(luma.get_width(), luma.get_height());
        float n = luma.sample(s, in.uv - float2(0.0f, d.y)).r;
        float so = luma.sample(s, in.uv + float2(0.0f, d.y)).r;
        float w = luma.sample(s, in.uv - float2(d.x, 0.0f)).r;
        float e = luma.sample(s, in.uv + float2(d.x, 0.0f)).r;
        float low = min(lumaValue, min(min(n, so), min(w, e)));
        float high = max(lumaValue, max(max(n, so), max(w, e)));
        float margin = 0.25f * (high - low) * g.sharpness; // limits halos
        lumaValue = clamp(lumaValue + g.sharpness * (4.0f * lumaValue - n - so - w - e),
                          low - margin, high + margin);
    }

    float y = (lumaValue - 16.0f / 255.0f) * (255.0f / 219.0f);
    float2 c = (chroma.sample(s, in.uv).rg - 128.0f / 255.0f) * (255.0f / 224.0f);
    float3 rgb = float3(y + 1.5748f * c.y,
                        y - 0.1873f * c.x - 0.4681f * c.y,
                        y + 1.8556f * c.x);
    return float4(grade(saturate(rgb), g), 1.0f);
}

// Calibration pattern: 2 px white lines every 120 px, symmetric around the centre.
fragment float4 pattern_fragment(VideoVertex in [[stage_in]],
                                 constant float2 &size [[buffer(0)]]) {
    float2 q = floor(in.position.xy) - floor(size * 0.5f);
    float2 m = q - 120.0f * floor(q / 120.0f);
    float on = (m.x < 2.0f || m.y < 2.0f) ? 1.0f : 0.0f;
    return float4(float3(on), 1.0f);
}

// Draws an already converted picture. At exactly half size each output pixel is the mean of four.
fragment float4 resample_fragment(VideoVertex in [[stage_in]],
                                  texture2d<float> picture [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return picture.sample(s, in.uv);
}
