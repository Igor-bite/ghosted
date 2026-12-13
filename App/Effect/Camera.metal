#include <metal_stdlib>
using namespace metal;

// Camera frame (bi-planar 4:2:0 YCbCr) → BGRA output: aspect-fill crop, scale and colour conversion in one pass.

struct CameraParams {
    float2 uvOrigin;     // crop origin in source uv
    float2 uvScale;      // crop size in source uv
    float4 yScaleBias;   // x: luma scale, y: luma bias, z: chroma scale, w: chroma bias
    float4 crCoeffs;     // R += x*Cr, G += y*Cb + z*Cr
    float4 cbCoeffs;     // B += x*Cb
};

struct CamOut { float4 position [[position]]; float2 uv; };

vertex CamOut cameraVertex(uint vid [[vertex_id]], constant CameraParams &P [[buffer(0)]]) {
    float2 pos = float2((vid << 1) & 2, vid & 2);
    CamOut o;
    o.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    o.uv = P.uvOrigin + float2(pos.x, 1.0 - pos.y) * P.uvScale;
    return o;
}

fragment half4 cameraFragment(CamOut in [[stage_in]],
                              texture2d<float> lumaTex [[texture(0)]],
                              texture2d<float> chromaTex [[texture(1)]],
                              constant CameraParams &P [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = lumaTex.sample(s, in.uv).r * P.yScaleBias.x + P.yScaleBias.y;
    float2 c = chromaTex.sample(s, in.uv).rg * P.yScaleBias.z + P.yScaleBias.w;   // (Cb, Cr)
    float3 rgb = float3(y + P.crCoeffs.x * c.y,
                        y + P.crCoeffs.y * c.x + P.crCoeffs.z * c.y,
                        y + P.cbCoeffs.x * c.x);
    return half4(half3(saturate(rgb)), 1.0h);
}
