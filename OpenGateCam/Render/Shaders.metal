#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct RenderUniforms {
    float3x3 homography;   // Identity in Phase 1; K * R_comp * inverse(K) in Phase 2 (Gyro-EIS)
    float2 uvScale;        // Aspect-fit scale (preview) or EIS crop scale (record)
    float2 uvOffset;       // Reserved offset (0, 0)
    float2 sourceSize;     // Source luma dimensions (width, height)
    uint isFullRange;      // 1 = 420f (full range), 0 = 420v (video range)
    uint useBicubic;       // 1 = 5-tap Catmull-Rom downscale, 0 = hardware bilinear
};

// Full-screen triangle vertex shader (3 vertices, zero vertex buffer overhead).
vertex VertexOut fullscreenVertex(uint vid [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0f,  1.0f),
        float2(-1.0f, -3.0f),
        float2( 3.0f,  1.0f)
    };
    const float2 uvs[3] = {
        float2(0.0f, 0.0f),
        float2(0.0f, 2.0f),
        float2(2.0f, 0.0f)
    };

    VertexOut out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    out.uv = uvs[vid];
    return out;
}

// Optimized 5-tap Catmull-Rom bicubic sampling for crisp 4K -> 3K/2K Open Gate downscaling.
inline float sampleLumaBicubic(
    texture2d<float, access::sample> tex,
    sampler s,
    float2 uv,
    float2 texSize
) {
    float2 invTexSize = 1.0f / max(texSize, float2(1.0f));
    float2 samplePos = uv * texSize;
    float2 tc1 = floor(samplePos - 0.5f) + 0.5f;
    float2 f = samplePos - tc1;
    float2 f2 = f * f;
    float2 f3 = f2 * f;

    float2 w0 = f2 - 0.5f * (f3 + f);
    float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
    float2 w3 = 0.5f * (f3 - f2);
    float2 w2 = 1.0f - w0 - w1 - w3;

    float2 w12 = w1 + w2;
    float2 tc0 = (tc1 - 1.0f) * invTexSize;
    float2 tc3 = (tc1 + 2.0f) * invTexSize;
    float2 tc12 = (tc1 + w2 / max(w12, float2(1e-5f))) * invTexSize;

    float result = 0.0f;
    result += tex.sample(s, float2(tc12.x, tc0.y)).r * (w12.x * w0.y);
    result += tex.sample(s, float2(tc0.x, tc12.y)).r * (w0.x * w12.y);
    result += tex.sample(s, float2(tc12.x, tc12.y)).r * (w12.x * w12.y);
    result += tex.sample(s, float2(tc3.x, tc12.y)).r * (w3.x * w12.y);
    result += tex.sample(s, float2(tc12.x, tc3.y)).r * (w12.x * w3.y);

    float weightSum =
        (w12.x * w0.y) +
        (w0.x * w12.y) +
        (w12.x * w12.y) +
        (w3.x * w12.y) +
        (w12.x * w3.y);

    return result / max(weightSum, 1e-5f);
}

// BT.709 / Display P3 D65 YCbCr -> RGB conversion (supports both 420v and 420f).
inline float3 ycbcrToRGB(float ySample, float2 cbcrSample, uint isFullRange) {
    float y;
    float cb;
    float cr;

    if (isFullRange != 0u) {
        y = ySample;
        cb = cbcrSample.x - 0.5f;
        cr = cbcrSample.y - 0.5f;
    } else {
        y = (ySample - (16.0f / 255.0f)) * (255.0f / 219.0f);
        cb = (cbcrSample.x - (128.0f / 255.0f)) * (255.0f / 224.0f);
        cr = (cbcrSample.y - (128.0f / 255.0f)) * (255.0f / 224.0f);
    }

    float r = y + 1.5748f * cr;
    float g = y - 0.187324f * cb - 0.468124f * cr;
    float b = y + 1.8556f * cb;

    return clamp(float3(r, g, b), 0.0f, 1.0f);
}

fragment float4 passthroughYCbCrFragment(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> lumaTexture [[texture(0)]],
    texture2d<float, access::sample> chromaTexture [[texture(1)]],
    constant RenderUniforms& u [[buffer(0)]]
) {
    constexpr sampler linearSampler(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear
    );

    float2 scaledUV = (in.uv - 0.5f) * u.uvScale + 0.5f + u.uvOffset;

    // Outside active aspect-fit frame (letterbox/pillarbox in preview)
    if (scaledUV.x < 0.0f || scaledUV.x > 1.0f || scaledUV.y < 0.0f || scaledUV.y > 1.0f) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }

    float3 projected = u.homography * float3(scaledUV, 1.0f);
    float2 warpedUV = clamp(projected.xy / max(projected.z, 1e-5f), float2(0.0f), float2(1.0f));

    float luma;
    if (u.useBicubic != 0u) {
        luma = sampleLumaBicubic(lumaTexture, linearSampler, warpedUV, u.sourceSize);
    } else {
        luma = lumaTexture.sample(linearSampler, warpedUV).r;
    }

    float2 chroma = chromaTexture.sample(linearSampler, warpedUV).rg;
    float3 rgb = ycbcrToRGB(luma, chroma, u.isFullRange);

    return float4(rgb, 1.0f);
}
