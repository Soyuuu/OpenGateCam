#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct LogShaderParams {
    float R0;
    float Rt;
    float c;
    float beta;
    float gamma;
    float delta;
    uint enableGammaAssist; // 1 = view Rec.709 assist on preview while recording Log (when LUT off)
    uint mirrorPreviewX;    // 1 = mirror horizontally on front-camera preview only
};

struct PipelineUniforms {
    float3x3 homography;        // offset 0   (48 bytes)
    float3x3 gamutMatrix;       // offset 48  (48 bytes)
    LogShaderParams logParams;  // offset 96  (32 bytes)
    float3 lutDomainMin;        // offset 128 (16 bytes)
    float3 lutDomainMax;        // offset 144 (16 bytes)
    float3 peakingColor;        // offset 160 (16 bytes)
    float2 uvScale;             // offset 176 (8 bytes)  - aspect-fit scale (preview) or (1,1) (record)
    float2 eisScale;            // offset 184 (8 bytes)  - combined (eisCrop / digitalZoomFactor)
    float2 sourceSize;          // offset 192 (8 bytes)
    float temporalWeight;       // offset 200 (4 bytes)
    float zebraThreshold;       // offset 204 (4 bytes)
    float peakingThreshold;     // offset 208 (4 bytes)
    float timeSeconds;          // offset 212 (4 bytes)
    uint isFullRange;           // offset 216 (4 bytes)
    uint useBicubic;            // offset 220 (4 bytes)
    uint enableLog;             // offset 224 (4 bytes)
    uint enableLUT;             // offset 228 (4 bytes)
    uint lutSize;               // offset 232 (4 bytes)
    uint enableZebra;           // offset 236 (4 bytes)
    uint enablePeaking;         // offset 240 (4 bytes)
    uint enableFalseColor;      // offset 244 (4 bytes)
    uint isRecordPass;          // offset 248 (4 bytes)
    uint useBT2020YCbCr;        // offset 252 (4 bytes)
    float isoDigitalGain;       // offset 256 (4 bytes) - linear gain >1.0 for Expandable ISO (up to 25600)
    float proMistStrength;      // offset 260 (4 bytes) - Digital Black Pro-Mist linear highlight bloom strength
    uint _pad1;                 // offset 264 (4 bytes)
    uint _pad2;                 // offset 268 (4 bytes)
};                              // Total: 272 bytes, align 16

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

// MARK: - Combined Digital Zoom + Gyro-EIS Homography Warp

inline float2 warpEISUV(float2 uv, constant PipelineUniforms& u) {
    float2 centered = (uv - 0.5f) * u.eisScale + 0.5f;
    float3 proj = u.homography * float3(centered, 1.0f);
    float2 warped = proj.xy / max(proj.z, 1e-5f);
    return clamp(warped, float2(0.0f), float2(1.0f));
}

// MARK: - 5-Tap Catmull-Rom Bicubic Luma Sampling (Explicit LOD 0 for Fragment + Compute)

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
    result += tex.sample(s, float2(tc12.x, tc0.y), level(0.0f)).r * (w12.x * w0.y);
    result += tex.sample(s, float2(tc0.x, tc12.y), level(0.0f)).r * (w0.x * w12.y);
    result += tex.sample(s, float2(tc12.x, tc12.y), level(0.0f)).r * (w12.x * w12.y);
    result += tex.sample(s, float2(tc3.x, tc12.y), level(0.0f)).r * (w3.x * w12.y);
    result += tex.sample(s, float2(tc12.x, tc3.y), level(0.0f)).r * (w12.x * w3.y);

    float weightSum =
        (w12.x * w0.y) +
        (w0.x * w12.y) +
        (w12.x * w12.y) +
        (w3.x * w12.y) +
        (w12.x * w3.y);

    return result / max(weightSum, 1e-5f);
}

// MARK: - Color Space Conversion, Software Log (Apple Log / Log 2), Gamma Assist & 3D LUT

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

inline float inverseRec709Channel(float v) {
    if (v < 0.081f) {
        return v / 4.5f;
    }
    return pow((v + 0.099f) / 1.099f, 1.0f / 0.45f);
}

inline float3 linearizeRec709(float3 rgb) {
    return float3(
        inverseRec709Channel(rgb.r),
        inverseRec709Channel(rgb.g),
        inverseRec709Channel(rgb.b)
    );
}

inline float encodeRec709Channel(float v) {
    float c = clamp(v, 0.0f, 1.0f);
    if (c < 0.018f) {
        return 4.5f * c;
    }
    return clamp(1.099f * pow(c, 0.45f) - 0.099f, 0.0f, 1.0f);
}

inline float3 encodeRec709(float3 lin) {
    return float3(
        encodeRec709Channel(lin.r),
        encodeRec709Channel(lin.g),
        encodeRec709Channel(lin.b)
    );
}

inline float encodeLogChannel(float R, LogShaderParams p) {
    if (R >= p.Rt) {
        return p.gamma * log2(R + p.beta) + p.delta;
    } else if (R >= p.R0) {
        float d = R - p.R0;
        return p.c * d * d;
    }
    return 0.0f;
}

inline float3 applyLUT3D(
    float3 rgb,
    texture3d<float, access::sample> lutTex,
    uint size,
    float3 domainMin,
    float3 domainMax
) {
    constexpr sampler trilinear(coord::normalized, address::clamp_to_edge, filter::linear);
    float3 normalized = (rgb - domainMin) / max(domainMax - domainMin, float3(1e-5f));
    float s = float(max(size, 2u));
    float3 uvw = clamp(normalized, 0.0f, 1.0f) * ((s - 1.0f) / s) + (0.5f / s);
    return clamp(lutTex.sample(trilinear, uvw, level(0.0f)).rgb, 0.0f, 1.0f);
}

inline float3 sampleProMistBloom(
    texture2d<float, access::sample> lumaTex,
    texture2d<float, access::sample> chromaTex,
    sampler s,
    float2 uv,
    float2 sourceSize,
    uint isFullRange
) {
    // Aspect-correct UV-percentage radii so halo size looks identical across 4K, 3K, 1080p, and 720p!
    float aspect = max(sourceSize.x, 1.0f) / max(sourceSize.y, 1.0f);
    float2 uvAspect = float2(1.0f, aspect);

    const float2 dirs8[8] = {
        float2( 1.0f,  0.0f), float2(-1.0f,  0.0f),
        float2( 0.0f,  1.0f), float2( 0.0f, -1.0f),
        float2( 0.7071f,  0.7071f), float2(-0.7071f,  0.7071f),
        float2( 0.7071f, -0.7071f), float2(-0.7071f, -0.7071f)
    };
    const float2 dirs8Rot[8] = {
        float2( 0.9239f,  0.3827f), float2(-0.9239f,  0.3827f),
        float2( 0.9239f, -0.3827f), float2(-0.9239f, -0.3827f),
        float2( 0.3827f,  0.9239f), float2(-0.3827f,  0.9239f),
        float2( 0.3827f, -0.9239f), float2(-0.3827f, -0.9239f)
    };

    float3 accum = float3(0.0f);
    float weightTotal = 0.0f;

    // Ring 1 (0.65% width — tight creamy glow around highlights)
    for (int i = 0; i < 8; i++) {
        float2 su = clamp(uv + dirs8[i] * uvAspect * 0.0065f, float2(0.0f), float2(1.0f));
        float yS = lumaTex.sample(s, su, level(0.0f)).r;
        float2 cS = chromaTex.sample(s, su, level(0.0f)).rg;
        float3 linS = linearizeRec709(ycbcrToRGB(yS, cS, isFullRange));
        float lum = dot(linS, float3(0.2126f, 0.7152f, 0.0722f));
        float mask = smoothstep(0.26f, 0.92f, lum);
        accum += linS * mask * 1.0f;
        weightTotal += 1.0f;
    }

    // Ring 2 (1.6% width — classic Tiffen Black Pro-Mist mid-halo)
    for (int i = 0; i < 8; i++) {
        float2 su = clamp(uv + dirs8Rot[i] * uvAspect * 0.016f, float2(0.0f), float2(1.0f));
        float yS = lumaTex.sample(s, su, level(0.0f)).r;
        float2 cS = chromaTex.sample(s, su, level(0.0f)).rg;
        float3 linS = linearizeRec709(ycbcrToRGB(yS, cS, isFullRange));
        float lum = dot(linS, float3(0.2126f, 0.7152f, 0.0722f));
        float mask = smoothstep(0.30f, 0.95f, lum);
        accum += linS * mask * 0.75f;
        weightTotal += 0.75f;
    }

    // Ring 3 (3.0% width — wide dreamy atmospheric halation veil)
    for (int i = 0; i < 4; i++) {
        float2 su = clamp(uv + dirs8[i] * uvAspect * 0.030f, float2(0.0f), float2(1.0f));
        float yS = lumaTex.sample(s, su, level(0.0f)).r;
        float2 cS = chromaTex.sample(s, su, level(0.0f)).rg;
        float3 linS = linearizeRec709(ycbcrToRGB(yS, cS, isFullRange));
        float lum = dot(linS, float3(0.2126f, 0.7152f, 0.0722f));
        float mask = smoothstep(0.38f, 0.98f, lum);
        accum += linS * mask * 0.55f;
        weightTotal += 0.55f;
    }

    return (accum / max(weightTotal, 1.0f)) * float3(1.06f, 0.99f, 0.93f);
}

// Shared single-pass color evaluation (Zoom/EIS -> Scale -> Temporal Blend -> Pro-Mist -> Log -> 3D LUT / Gamma Assist)
inline float3 evaluateColorPipeline(
    float2 frameUV,
    texture2d<float, access::sample> lumaTex,
    texture2d<float, access::sample> chromaTex,
    texture3d<float, access::sample> lutTex,
    texture2d<float, access::sample> prevTex,
    constant PipelineUniforms& u,
    sampler linearSampler
) {
    float2 warpedUV = warpEISUV(frameUV, u);

    float luma;
    if (u.useBicubic != 0u) {
        luma = sampleLumaBicubic(lumaTex, linearSampler, warpedUV, u.sourceSize);
    } else {
        luma = lumaTex.sample(linearSampler, warpedUV, level(0.0f)).r;
    }

    float2 chroma = chromaTex.sample(linearSampler, warpedUV, level(0.0f)).rg;
    float3 baseRec709RGB = ycbcrToRGB(luma, chroma, u.isFullRange);

    // Optional Slow Shutter Temporal Frame Blending (before Log/LUT)
    if (u.temporalWeight > 0.0f && u.temporalWeight < 0.999f) {
        float3 prevRGB = prevTex.sample(linearSampler, frameUV, level(0.0f)).rgb;
        baseRec709RGB = mix(prevRGB, baseRec709RGB, u.temporalWeight);
    }

    // Expandable ISO Digital Linear Gain + Optional Digital Black Pro-Mist (linear light BEFORE Log / Rec.709 / LUT)
    float gain = max(u.isoDigitalGain, 1.0f);
    bool hasDigitalGain = gain > 1.001f;
    bool hasProMist = u.proMistStrength > 0.001f;

    float3 linearBloom = float3(0.0f);
    if (hasProMist) {
        linearBloom = sampleProMistBloom(lumaTex, chromaTex, linearSampler, warpedUV, u.sourceSize, u.isFullRange) * u.proMistStrength;
    }

    // Gamma Display Assist (Preview Only): when shooting Log without a custom LUT,
    // display the clean Rec.709 monitoring image on screen while recording pure Log to disk!
    if (u.isRecordPass == 0u && u.enableLog != 0u && u.enableLUT == 0u && u.logParams.enableGammaAssist != 0u) {
        if (hasDigitalGain || hasProMist) {
            return encodeRec709((linearizeRec709(baseRec709RGB) + linearBloom) * gain);
        }
        return baseRec709RGB;
    }

    float3 rgb = baseRec709RGB;

    // Optional Software Log (Apple Log Rec.2020 or Apple Log 2 Apple Wide Gamut)
    if (u.enableLog != 0u) {
        float3 lin = (linearizeRec709(rgb) + linearBloom) * gain;
        float3 targetLin = max(u.gamutMatrix * lin, float3(u.logParams.R0));
        rgb = clamp(float3(
            encodeLogChannel(targetLin.r, u.logParams),
            encodeLogChannel(targetLin.g, u.logParams),
            encodeLogChannel(targetLin.b, u.logParams)
        ), 0.0f, 1.0f);
    } else if (hasDigitalGain || hasProMist) {
        rgb = encodeRec709((linearizeRec709(rgb) + linearBloom) * gain);
    }

    // Optional 3D LUT (.cube)
    if (u.enableLUT != 0u && u.lutSize >= 17u) {
        rgb = applyLUT3D(rgb, lutTex, u.lutSize, u.lutDomainMin, u.lutDomainMax);
    }

    return rgb;
}

// MARK: - Preview-Only Monitoring Overlays (False Color, Focus Peaking, Zebra)

inline float3 falseColorForIRE(float ire) {
    if (ire < 0.02f) return float3(0.45f, 0.00f, 0.70f);
    if (ire < 0.10f) return float3(0.05f, 0.25f, 0.90f);
    if (ire < 0.22f) return float3(0.00f, 0.65f, 0.85f);
    if (ire < 0.38f) return float3(0.28f, 0.28f, 0.28f);
    if (ire < 0.43f) return float3(0.15f, 0.85f, 0.25f);
    if (ire < 0.52f) return float3(0.50f, 0.50f, 0.50f);
    if (ire < 0.58f) return float3(0.95f, 0.55f, 0.72f);
    if (ire < 0.72f) return float3(0.72f, 0.72f, 0.72f);
    if (ire < 0.85f) return float3(0.95f, 0.88f, 0.10f);
    if (ire < 0.95f) return float3(0.98f, 0.48f, 0.05f);
    return float3(0.98f, 0.08f, 0.08f);
}

inline float sampleEdgeMagnitude(
    texture2d<float, access::sample> lumaTex,
    sampler s,
    float2 uv,
    float2 texSize
) {
    float2 texelStep = 1.5f / max(texSize, float2(1.0f));
    float tl = lumaTex.sample(s, uv + float2(-texelStep.x, -texelStep.y), level(0.0f)).r;
    float tc = lumaTex.sample(s, uv + float2( 0.0f,        -texelStep.y), level(0.0f)).r;
    float tr = lumaTex.sample(s, uv + float2( texelStep.x, -texelStep.y), level(0.0f)).r;
    float ml = lumaTex.sample(s, uv + float2(-texelStep.x,  0.0f       ), level(0.0f)).r;
    float mr = lumaTex.sample(s, uv + float2( texelStep.x,  0.0f       ), level(0.0f)).r;
    float bl = lumaTex.sample(s, uv + float2(-texelStep.x,  texelStep.y), level(0.0f)).r;
    float bc = lumaTex.sample(s, uv + float2( 0.0f,         texelStep.y), level(0.0f)).r;
    float br = lumaTex.sample(s, uv + float2( texelStep.x,  texelStep.y), level(0.0f)).r;

    float gx = -tl - 2.0f * ml - bl + tr + 2.0f * mr + br;
    float gy = -tl - 2.0f * tc - tr + bl + 2.0f * bc + br;
    return sqrt(gx * gx + gy * gy);
}

// MARK: - Fragment Shader (BGRA Record, Preview, Temporal Update & 320x240 Scopes)

fragment float4 mainCameraFragment(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> lumaTex [[texture(0)]],
    texture2d<float, access::sample> chromaTex [[texture(1)]],
    texture3d<float, access::sample> lutTex [[texture(2)]],
    texture2d<float, access::sample> prevTex [[texture(3)]],
    constant PipelineUniforms& u [[buffer(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 frameUV = (in.uv - 0.5f) * u.uvScale + 0.5f;
    if (frameUV.x < 0.0f || frameUV.x > 1.0f || frameUV.y < 0.0f || frameUV.y > 1.0f) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }

    if (u.isRecordPass == 0u && u.logParams.mirrorPreviewX != 0u) {
        frameUV.x = 1.0f - frameUV.x;
    }

    float3 rgb = evaluateColorPipeline(frameUV, lumaTex, chromaTex, lutTex, prevTex, u, linearSampler);

    if (u.isRecordPass == 0u) {
        float lumaIRE = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));

        if (u.enableFalseColor != 0u) {
            rgb = falseColorForIRE(lumaIRE);
        }

        if (u.enablePeaking != 0u) {
            float2 warpedUV = warpEISUV(frameUV, u);
            float edge = sampleEdgeMagnitude(lumaTex, linearSampler, warpedUV, u.sourceSize);
            if (edge > u.peakingThreshold) {
                rgb = mix(rgb, u.peakingColor, 0.85f);
            }
        }

        if (u.enableZebra != 0u && lumaIRE >= u.zebraThreshold) {
            float stripe = sin((in.position.x + in.position.y) * 0.55f + u.timeSeconds * 6.0f);
            if (stripe > 0.0f) {
                rgb = mix(rgb, float3(1.0f, 1.0f, 1.0f), 0.75f);
            } else {
                rgb = mix(rgb, float3(0.05f, 0.05f, 0.05f), 0.75f);
            }
        }
    }

    return float4(rgb, 1.0f);
}

// MARK: - Single-Pass 10-bit YCbCr (x420) Compute Kernel for HEVC 10-bit (Main10)

inline float3 rgbToYCbCrNormalized(float3 rgb, uint useBT2020) {
    float y;
    float cb;
    float cr;
    if (useBT2020 != 0u) {
        y  =  0.262700f * rgb.r + 0.678000f * rgb.g + 0.059300f * rgb.b;
        cb = -0.139630f * rgb.r - 0.360370f * rgb.g + 0.500000f * rgb.b;
        cr =  0.500000f * rgb.r - 0.459786f * rgb.g - 0.040214f * rgb.b;
    } else {
        y  =  0.212600f * rgb.r + 0.715200f * rgb.g + 0.072200f * rgb.b;
        cb = -0.114572f * rgb.r - 0.385428f * rgb.g + 0.500000f * rgb.b;
        cr =  0.500000f * rgb.r - 0.454153f * rgb.g - 0.045847f * rgb.b;
    }

    float y16  = clamp((64.0f + y * 876.0f), 64.0f, 940.0f) * (64.0f / 65535.0f);
    float cb16 = clamp((512.0f + cb * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);
    float cr16 = clamp((512.0f + cr * 896.0f), 64.0f, 960.0f) * (64.0f / 65535.0f);
    return float3(y16, cb16, cr16);
}

kernel void renderToYCbCr10BitKernel(
    texture2d<float, access::sample> lumaTex [[texture(0)]],
    texture2d<float, access::sample> chromaTex [[texture(1)]],
    texture3d<float, access::sample> lutTex [[texture(2)]],
    texture2d<float, access::sample> prevTex [[texture(3)]],
    texture2d<float, access::write> outLumaTex [[texture(4)]],
    texture2d<float, access::write> outChromaTex [[texture(5)]],
    constant PipelineUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint chromaW = outChromaTex.get_width();
    uint chromaH = outChromaTex.get_height();
    if (gid.x >= chromaW || gid.y >= chromaH) { return; }

    uint outW = outLumaTex.get_width();
    uint outH = outLumaTex.get_height();
    float2 invOut = 1.0f / float2(float(outW), float(outH));

    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    uint2 p00 = uint2(gid.x * 2,     gid.y * 2);
    uint2 p10 = uint2(min(p00.x + 1, outW - 1), p00.y);
    uint2 p01 = uint2(p00.x,                    min(p00.y + 1, outH - 1));
    uint2 p11 = uint2(min(p00.x + 1, outW - 1), min(p00.y + 1, outH - 1));

    float3 c00 = evaluateColorPipeline((float2(p00) + 0.5f) * invOut, lumaTex, chromaTex, lutTex, prevTex, u, linearSampler);
    float3 c10 = evaluateColorPipeline((float2(p10) + 0.5f) * invOut, lumaTex, chromaTex, lutTex, prevTex, u, linearSampler);
    float3 c01 = evaluateColorPipeline((float2(p01) + 0.5f) * invOut, lumaTex, chromaTex, lutTex, prevTex, u, linearSampler);
    float3 c11 = evaluateColorPipeline((float2(p11) + 0.5f) * invOut, lumaTex, chromaTex, lutTex, prevTex, u, linearSampler);

    float3 ycc00 = rgbToYCbCrNormalized(c00, u.useBT2020YCbCr);
    float3 ycc10 = rgbToYCbCrNormalized(c10, u.useBT2020YCbCr);
    float3 ycc01 = rgbToYCbCrNormalized(c01, u.useBT2020YCbCr);
    float3 ycc11 = rgbToYCbCrNormalized(c11, u.useBT2020YCbCr);

    outLumaTex.write(float4(ycc00.x, 0, 0, 1), p00);
    if (p10.x != p00.x) outLumaTex.write(float4(ycc10.x, 0, 0, 1), p10);
    if (p01.y != p00.y) outLumaTex.write(float4(ycc01.x, 0, 0, 1), p01);
    if (p11.x != p00.x && p11.y != p00.y) outLumaTex.write(float4(ycc11.x, 0, 0, 1), p11);

    float2 avgCbCr = 0.25f * (ycc00.yz + ycc10.yz + ycc01.yz + ycc11.yz);
    outChromaTex.write(float4(avgCbCr.x, avgCbCr.y, 0, 1), gid);
}
