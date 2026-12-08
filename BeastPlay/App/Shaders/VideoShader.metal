// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include <metal_stdlib>
using namespace metal;

struct VideoVertex {
    float4 position [[position]];
    float2 uv;
};

// Must match GradeUniforms in VideoRenderer.swift (18 floats).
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
    float sharpness;   // 0...2 [0]
    float upscaling;   // 1 when drawn larger than the source
    float clarity;     // local contrast, 0...1.5 [0]
    float split;       // 1 leaves the left half untouched, to compare [0]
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

// `scale` turns a sample into its 8-bit equivalent: 1 for 8-bit input, 65535/65280 for 10-bit
// input held in the upper bits of 16. The same offsets then fit both.

// Brightness of one output pixel, resized and sharpened on request.
static float lumaAt(texture2d<float> luma, float2 uv, constant GradeUniforms &g) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    if (g.split > 0.5f && uv.x < 0.5f) return luma.sample(s, uv).r;
    float value = g.upscaling > 0.5f ? catmullRom9(luma, s, uv) : luma.sample(s, uv).r;

    if (g.sharpness > 0.0f) { // brightness only, so it adds no colour fringes
        float2 d = 1.0f / float2(luma.get_width(), luma.get_height());
        float n = luma.sample(s, uv - float2(0.0f, d.y)).r;
        float so = luma.sample(s, uv + float2(0.0f, d.y)).r;
        float w = luma.sample(s, uv - float2(d.x, 0.0f)).r;
        float e = luma.sample(s, uv + float2(d.x, 0.0f)).r;
        float low = min(value, min(min(n, so), min(w, e)));
        float high = max(value, max(max(n, so), max(w, e)));
        float margin = 0.25f * (high - low) * g.sharpness; // limits halos
        value = clamp(value + g.sharpness * (4.0f * value - n - so - w - e),
                      low - margin, high + margin);
    }

    if (g.clarity > 0.0f) { // texture lifted away from its surroundings, 5 source pixels out
        float2 r = 5.0f / float2(luma.get_width(), luma.get_height());
        float2 k = r * 0.7071f;
        float around = (luma.sample(s, uv + float2(r.x, 0.0f)).r + luma.sample(s, uv - float2(r.x, 0.0f)).r
                      + luma.sample(s, uv + float2(0.0f, r.y)).r + luma.sample(s, uv - float2(0.0f, r.y)).r
                      + luma.sample(s, uv + k).r + luma.sample(s, uv - k).r
                      + luma.sample(s, uv + float2(k.x, -k.y)).r + luma.sample(s, uv + float2(-k.x, k.y)).r)
                      * 0.125f;
        float detail = value - around;
        // Strong edges are left alone, or they would get glowing outlines.
        value = saturate(value + g.clarity * detail * (1.0f - smoothstep(0.08f, 0.35f, abs(detail))));
    }
    return value;
}

// The picture after the colour settings, or untouched in the left half of a comparison,
// with a white line between the halves.
static float3 finish(float3 rgb, float2 uv, float width, constant GradeUniforms &g) {
    if (g.split > 0.5f) {
        if (abs(uv.x - 0.5f) * width < 1.5f) return float3(1.0f);
        if (uv.x < 0.5f) return rgb;
    }
    return grade(rgb, g);
}

static float lumaRange(float value) {
    return (value - 16.0f / 255.0f) * (255.0f / 219.0f);
}

static float2 chromaRange(float2 value) {
    return (value - 128.0f / 255.0f) * (255.0f / 224.0f);
}

// BT.709, video range, bi-planar input. Output stays gamma-encoded.
fragment float4 video_fragment(VideoVertex in [[stage_in]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]],
                               constant GradeUniforms &g [[buffer(0)]],
                               constant float &scale [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = lumaRange(lumaAt(luma, in.uv, g) * scale);
    float2 c = chromaRange(chroma.sample(s, in.uv).rg * scale);
    float3 rgb = float3(y + 1.5748f * c.y,
                        y - 0.1873f * c.x - 0.4681f * c.y,
                        y + 1.8556f * c.x);
    return float4(finish(saturate(rgb), in.uv, float(luma.get_width()), g), 1.0f);
}

// BT.2020 Y'CbCr to R'G'B', still PQ-encoded.
static float3 bt2020(float y, float2 c) {
    return saturate(float3(y + 1.4746f * c.y,
                           y - 0.16455f * c.x - 0.57135f * c.y,
                           y + 1.8814f * c.x));
}

// HDR10 for an HDR screen: the PQ values go to a PQ layer unchanged. No colour adjustments.
fragment float4 hdr_fragment(VideoVertex in [[stage_in]],
                             texture2d<float> luma [[texture(0)]],
                             texture2d<float> chroma [[texture(1)]],
                             constant GradeUniforms &g [[buffer(0)]],
                             constant float &scale [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = lumaRange(lumaAt(luma, in.uv, g) * scale);
    float2 c = chromaRange(chroma.sample(s, in.uv).rg * scale);
    return float4(bt2020(y, c), 1.0f);
}

// HDR10 on an SDR screen: PQ to light (SMPTE ST 2084), BT.2020 to BT.709, highlights
// rolled off above 0.75 of SDR white (203 nits), then sRGB and the usual adjustments.
fragment float4 tonemap_fragment(VideoVertex in [[stage_in]],
                                 texture2d<float> luma [[texture(0)]],
                                 texture2d<float> chroma [[texture(1)]],
                                 constant GradeUniforms &g [[buffer(0)]],
                                 constant float &scale [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = lumaRange(lumaAt(luma, in.uv, g) * scale);
    float2 c = chromaRange(chroma.sample(s, in.uv).rg * scale);

    float3 p = pow(bt2020(y, c), float3(1.0f / 78.84375f));
    float3 light = pow(max(p - 0.8359375f, float3(0.0f)) / (18.8515625f - 18.6875f * p),
                       float3(1.0f / 0.1593017578125f)) * (10000.0f / 203.0f);

    float3 rgb = float3( 1.6605f * light.r - 0.5876f * light.g - 0.0728f * light.b,
                        -0.1246f * light.r + 1.1329f * light.g - 0.0083f * light.b,
                        -0.0182f * light.r - 0.1006f * light.g + 1.1187f * light.b);
    rgb = max(rgb, float3(0.0f));

    const float knee = 0.75f;
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    if (peak > knee) {
        float t = (peak - knee) / (1.0f - knee);
        rgb *= (knee + (1.0f - knee) * t / (1.0f + t)) / peak;
    }
    float3 encoded = select(1.055f * pow(rgb, float3(1.0f / 2.4f)) - 0.055f,
                            rgb * 12.92f, rgb <= 0.0031308f);
    return float4(finish(saturate(encoded), in.uv, float(luma.get_width()), g), 1.0f);
}

// Calibration pattern: 2 px white lines every 120 px, symmetric around the centre.
fragment float4 pattern_fragment(VideoVertex in [[stage_in]],
                                 constant float2 &size [[buffer(0)]]) {
    float2 q = floor(in.position.xy) - floor(size * 0.5f);
    float2 m = q - 120.0f * floor(q / 120.0f);
    float on = (m.x < 2.0f || m.y < 2.0f) ? 1.0f : 0.0f;
    return float4(float3(on), 1.0f);
}

// Draws an already converted picture. One bilinear read averages up to 2x2 source pixels (at
// exactly half size, the mean of four); shrinking further, as from 8K, four reads cover more.
fragment float4 resample_fragment(VideoVertex in [[stage_in]],
                                  texture2d<float> picture [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 size = float2(picture.get_width(), picture.get_height());
    float2 covered = fwidth(in.uv) * size; // source pixels under one output pixel
    if (max(covered.x, covered.y) <= 2.5f) return picture.sample(s, in.uv);
    float2 d = covered * 0.25f / size;
    return 0.25f * (picture.sample(s, in.uv + d) + picture.sample(s, in.uv - d)
                  + picture.sample(s, in.uv + float2(d.x, -d.y))
                  + picture.sample(s, in.uv + float2(-d.x, d.y)));
}
