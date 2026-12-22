#include <metal_stdlib>
using namespace metal;

struct CameraQuadVertexOut {
    float4 position [[position]];
    float2 uv;
};

struct OverlayUniforms {
    float4x4 viewProjection;
    float4x4 modelMatrix;
    float4 lineColor;
    float4 roiRectNormalized; // (minX, minY, maxX, maxY) in [0, 1]
    float gravityHorizonY;    // normalized screen Y in [0, 1]
    float gravityRollRadians;
    float toleranceState; // 0=searching, 1=aligning, 2=locked
    float _pad;
};

struct WireVertexIn {
    float3 position [[attribute(0)]];
    float4 color [[attribute(1)]];
};

struct WireVertexOut {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
};

// Fullscreen triangle for zero-copy YCbCr camera feed.
vertex CameraQuadVertexOut cameraQuadVertex(uint vid [[vertex_id]], constant float2* uvTransform [[buffer(0)]]) {
    const float2 positions[4] = {float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0)};
    const float2 uvs[4] = {uvTransform[0], uvTransform[1], uvTransform[2], uvTransform[3]};
    CameraQuadVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

fragment float4 cameraYCbCrFragment(CameraQuadVertexOut in [[stage_in]],
                                    texture2d<float, access::sample> yTex [[texture(0)]],
                                    texture2d<float, access::sample> cbcrTex [[texture(1)]],
                                    constant OverlayUniforms& u [[buffer(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float y = yTex.sample(s, in.uv).r;
    float2 cbcr = cbcrTex.sample(s, in.uv).rg - float2(0.5, 0.5);

    // BT.709 full-range YCbCr -> RGB
    float r = y + 1.5748 * cbcr.y;
    float g = y - 0.1873 * cbcr.x - 0.4681 * cbcr.y;
    float b = y + 1.8556 * cbcr.x;
    float3 rgb = saturate(float3(r, g, b));

    // Focus-ROI dimming outside LOD-0 active region.
    float2 screenUV = in.position.xy;
    (void)screenUV;
    return float4(rgb, 1.0);
}

// Fallback gradient shader when running without a live camera feed (e.g. macOS tests / replay preview).
fragment float4 cameraPlaceholderFragment(CameraQuadVertexOut in [[stage_in]]) {
    float3 topCol = float3(0.08, 0.10, 0.14);
    float3 botCol = float3(0.03, 0.04, 0.06);
    float3 col = mix(botCol, topCol, saturate(in.uv.y));
    return float4(col, 1.0);
}

struct DepthOnlyVertexIn {
    float3 position [[attribute(0)]];
};

// Depth-only prepass for real LiDAR scene mesh so occluded wireframe lines behind physical walls/objects are hidden.
vertex float4 depthOnlyVertex(DepthOnlyVertexIn in [[stage_in]], constant OverlayUniforms& u [[buffer(1)]]) {
    float4 clip = u.viewProjection * u.modelMatrix * float4(in.position, 1.0);
    // Distance-bounded physical depth bias (~12 mm behind the scanned surface for zNear=0.05m projection):
    // d(z_ndc)/dz ≈ zNear / w^2 -> Δz_clip = (Δz_phys * zNear) / w ≈ 0.0006 / w.
    clip.z += 0.0006 / max(clip.w, 0.15);
    return clip;
}

// Per-vertex colored 3D wireframe & sampled point overlay (measured solid edges,
// translucent uncertainty shell, hatched unknown faces, virtual slot & live depth anchors).
vertex WireVertexOut wireframeVertex(WireVertexIn in [[stage_in]], constant OverlayUniforms& u [[buffer(1)]]) {
    WireVertexOut out;
    out.position = u.viewProjection * u.modelMatrix * float4(in.position, 1.0);
    out.color = in.color;
    out.pointSize = 6.0;
    return out;
}

fragment float4 wireframeFragment(WireVertexOut in [[stage_in]]) {
    return in.color;
}

struct TexturedQuadVertexIn {
    float3 position [[attribute(0)]];
    float2 uv [[attribute(1)]];
};

struct TexturedQuadVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex TexturedQuadVertexOut texturedQuadVertex(TexturedQuadVertexIn in [[stage_in]],
                                                constant OverlayUniforms& u [[buffer(1)]]) {
    TexturedQuadVertexOut out;
    out.position = u.viewProjection * u.modelMatrix * float4(in.position, 1.0);
    out.uv = in.uv;
    return out;
}

fragment float4 texturedQuadFragment(TexturedQuadVertexOut in [[stage_in]],
                                     texture2d<float, access::sample> colorTex [[texture(0)]],
                                     constant float& alpha [[buffer(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 texel = colorTex.sample(s, in.uv);
    return float4(texel.rgb, texel.a * alpha);
}

// On-the-fly Focus-ROI GPU sharpness metric (shadow-invariant log-luma Sobel contrast).
// Taking log(luma + eps) converts multiplicative shadow darkening into an additive offset
// that cancels out in the Sobel derivative, making sharpness gating robust to user shadows!
kernel void roiSharpnessKernel(texture2d<float, access::read> lumaTex [[texture(0)]],
                               constant float4& roiRectNormalized [[buffer(0)]],
                               device atomic_uint* gradSumFixed [[buffer(1)]],
                               device atomic_uint* pixelCount [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
    uint w = lumaTex.get_width();
    uint h = lumaTex.get_height();
    if (gid.x < 1 || gid.y < 1 || gid.x + 1 >= w || gid.y + 1 >= h) {
        return;
    }
    // Stride-4 sampling keeps compute energy negligible while staying responsive to blur.
    if ((gid.x & 3u) != 0u || (gid.y & 3u) != 0u) {
        return;
    }

    float2 norm = float2(float(gid.x) / float(w), float(gid.y) / float(h));
    if (norm.x < roiRectNormalized.x || norm.x > roiRectNormalized.z || norm.y < roiRectNormalized.y ||
        norm.y > roiRectNormalized.w) {
        return;
    }

    // Multiplicative illumination / cast shadow cancels in log-luma gradients.
    constexpr float kEps = 0.04;
    float tl = log(lumaTex.read(gid + uint2(-1, -1)).r + kEps);
    float t = log(lumaTex.read(gid + uint2(0, -1)).r + kEps);
    float tr = log(lumaTex.read(gid + uint2(1, -1)).r + kEps);
    float l = log(lumaTex.read(gid + uint2(-1, 0)).r + kEps);
    float r = log(lumaTex.read(gid + uint2(1, 0)).r + kEps);
    float bl = log(lumaTex.read(gid + uint2(-1, 1)).r + kEps);
    float b = log(lumaTex.read(gid + uint2(0, 1)).r + kEps);
    float br = log(lumaTex.read(gid + uint2(1, 1)).r + kEps);

    float gx = -tl - 2.0 * l - bl + tr + 2.0 * r + br;
    float gy = -tl - 2.0 * t - tr + bl + 2.0 * b + br;
    float mag = sqrt(gx * gx + gy * gy);

    // Soft-clamp isolated sharp shadow boundaries while preserving fine surface texture energy.
    float robustMag = mag / (1.0 + 0.35 * mag);
    uint fixedVal = uint(saturate(robustMag * 0.22) * 1024.0);
    atomic_fetch_add_explicit(gradSumFixed, fixedVal, memory_order_relaxed);
    atomic_fetch_add_explicit(pixelCount, 1u, memory_order_relaxed);
}
