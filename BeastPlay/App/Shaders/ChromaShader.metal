#include <metal_stdlib>
using namespace metal;

// Must match ChromaUniforms in VideoRenderer.swift (96 bytes).
struct ChromaUniforms {
    float2 redOffset;     // pixels, +x right, +y down
    float2 blueOffset;    // pixels, +x right, +y down
    float redRadial;      // outward pixels at the left/right edge
    float blueRadial;     // outward pixels at the left/right edge
    uint filterMode;      // 0 nearest, 1 bilinear, 2 Catmull-Rom
    uint compareMode;     // 0 corrected, 1 original, 2 split
    // Extra shift at each side of the picture, in pixels, fading to 0 at the middle.
    float2 redTop;
    float2 redBottom;
    float2 redLeft;
    float2 redRight;
    float2 blueTop;
    float2 blueBottom;
    float2 blueLeft;
    float2 blueRight;
};

struct VertexOut {
    float4 position [[position]];
};

// One triangle that covers the whole target.
vertex VertexOut chroma_vertex(uint vid [[vertex_id]]) {
    float2 corner = float2(float((vid << 1) & 2), float(vid & 2));
    VertexOut out;
    out.position = float4(corner.x * 2.0f - 1.0f, corner.y * 2.0f - 1.0f, 0.0f, 1.0f);
    return out;
}

static float texel(texture2d<float> src, int x, int y, uint channel) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    float4 c = src.read(uint2(uint(clamp(x, 0, w - 1)), uint(clamp(y, 0, h - 1))));
    return c[channel];
}

static void catmullRom(float t, thread float *w) {
    float t2 = t * t;
    float t3 = t2 * t;
    w[0] = -0.5f * t3 + t2 - 0.5f * t;
    w[1] = 1.5f * t3 - 2.5f * t2 + 1.0f;
    w[2] = -1.5f * t3 + 2.0f * t2 + 0.5f * t;
    w[3] = 0.5f * t3 - 0.5f * t2;
}

// p is in texel-index space: an integer p addresses exactly one texel.
static float resample(texture2d<float> src, float2 p, uint channel, uint mode) {
    if (mode == 0u) {
        return texel(src, int(floor(p.x + 0.5f)), int(floor(p.y + 0.5f)), channel);
    }

    float bx = floor(p.x);
    float by = floor(p.y);
    float tx = p.x - bx;
    float ty = p.y - by;
    int ix = int(bx);
    int iy = int(by);

    // Whole-pixel shift: copy the texel, no filtering at all.
    if (tx < 0.0001f && ty < 0.0001f) {
        return texel(src, ix, iy, channel);
    }

    float a = texel(src, ix, iy, channel);
    float b = texel(src, ix + 1, iy, channel);
    float c = texel(src, ix, iy + 1, channel);
    float d = texel(src, ix + 1, iy + 1, channel);

    if (mode == 1u) {
        return mix(mix(a, b, tx), mix(c, d, tx), ty);
    }

    float wx[4];
    float wy[4];
    catmullRom(tx, wx);
    catmullRom(ty, wy);

    float sum = 0.0f;
    for (int j = 0; j < 4; ++j) {
        float row = 0.0f;
        for (int i = 0; i < 4; ++i) {
            row += wx[i] * texel(src, ix + i - 1, iy + j - 1, channel);
        }
        sum += wy[j] * row;
    }
    // Limit overshoot to the range of the four nearest texels (no halos).
    return clamp(sum, min(min(a, b), min(c, d)), max(max(a, b), max(c, d)));
}

// The source texture has the same pixel size as the render target.
// Green is the reference channel and is never moved or filtered.
static float4 chromaPixel(texture2d<float> src, float2 position, constant ChromaUniforms &u) {
    float2 size = float2(float(src.get_width()), float(src.get_height()));
    int x = int(position.x);
    int y = int(position.y);
    float4 original = src.read(uint2(uint(x), uint(y)));

    if (u.compareMode == 1u) {
        return original;
    }
    if (u.compareMode == 2u) {
        float middle = floor(size.x * 0.5f);
        if (abs(position.x - middle) < 1.0f) {
            return float4(0.25f, 0.25f, 0.25f, 1.0f);
        }
        if (position.x < middle) {
            return original;
        }
    }

    float2 index = float2(float(x), float(y));
    float2 fromCentre = (position - size * 0.5f) / (size.x * 0.5f);
    float2 redShift = u.redOffset + fromCentre * u.redRadial;
    float2 blueShift = u.blueOffset + fromCentre * u.blueRadial;
    // The fringes of the four sides can differ, so each has its own amount.
    float2 place = (position - size * 0.5f) / (size * 0.5f); // -1 left or top, +1 right or bottom
    float4 side = max(float4(-place.y, place.y, -place.x, place.x), float4(0.0f)); // top, bottom, left, right
    redShift += u.redTop * side.x + u.redBottom * side.y + u.redLeft * side.z + u.redRight * side.w;
    blueShift += u.blueTop * side.x + u.blueBottom * side.y + u.blueLeft * side.z + u.blueRight * side.w;

    float red = resample(src, index - redShift, 0u, u.filterMode);
    float blue = resample(src, index - blueShift, 2u, u.filterMode);
    return float4(red, original[1], blue, 1.0f);
}

// Optional, against a blue glow: less blue in a soft band along the picture's border.
// Must match EdgeUniforms in VideoRenderer.swift (32 bytes).
struct EdgeUniforms {
    float4 picture;   // left, top, right, bottom of the video, in pixels
    float strength;     // top and bottom: 0 off, 1 removes all blue at the very border,
    float width;        // more than 1 carries that further in; band width in pixels
    float sideStrength; // the same two for the left and right borders
    float sideWidth;
};

static float4 correctedPixel(texture2d<float> src, float2 position,
                             constant ChromaUniforms &u, constant EdgeUniforms &edge) {
    float4 colour = chromaPixel(src, position, u);
    if (max(edge.strength, edge.sideStrength) > 0.0f) {
        float2 p = position;
        float fromSides = min(p.x - edge.picture.x, edge.picture.z - p.x);
        float fromEnds = min(p.y - edge.picture.y, edge.picture.w - p.y);
        float sides = edge.sideStrength * (1.0f - smoothstep(0.0f, max(edge.sideWidth, 1.0f), fromSides));
        float ends = edge.strength * (1.0f - smoothstep(0.0f, max(edge.width, 1.0f), fromEnds));
        colour.b *= 1.0f - saturate(max(sides, ends)); // linear light, the source view decodes sRGB
    }
    return colour;
}

fragment float4 chroma_fragment(VertexOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                constant ChromaUniforms &u [[buffer(0)]],
                                constant EdgeUniforms &edge [[buffer(1)]]) {
    return correctedPixel(src, in.position.xy, u, edge);
}

// An SDR picture on an HDR screen with its bright parts lifted, written as HDR10 (PQ,
// BT.2020). A conversion made here: the game sent no HDR. 100 nits stands for SDR white,
// matching the layer's metadata.
fragment float4 expand_fragment(VertexOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                constant ChromaUniforms &u [[buffer(0)]],
                                constant EdgeUniforms &edge [[buffer(1)]],
                                constant float &peak [[buffer(2)]]) {
    float3 c = max(correctedPixel(src, in.position.xy, u, edge).rgb, float3(0.0f)); // linear light
    float bright = saturate((max(c.r, max(c.g, c.b)) - 0.4f) / 0.6f);
    c *= 1.0f + (peak - 1.0f) * bright * bright; // the darker parts stay as they were
    float3 wide = float3(0.6274f * c.r + 0.3293f * c.g + 0.0433f * c.b,
                         0.0691f * c.r + 0.9195f * c.g + 0.0114f * c.b,
                         0.0164f * c.r + 0.0880f * c.g + 0.8956f * c.b);
    float3 y = pow(saturate(wide * (100.0f / 10000.0f)), float3(0.1593017578125f));
    float3 pq = pow((0.8359375f + 18.8515625f * y) / (1.0f + 18.6875f * y), float3(78.84375f));
    return float4(pq, 1.0f);
}
