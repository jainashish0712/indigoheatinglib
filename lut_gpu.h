// The GPU pass of the live preview. Separate from the hooks so test_gpu.m can run the same code on a Mac.
#pragma once
#import <Metal/Metal.h>
#import "lut_core.h"

typedef struct {
    uint32_t isLinear;  // the frame holds linear light; the LUT expects sRGB-encoded values
    uint32_t isP3;      // the frame uses Display P3 primaries; the LUT expects Rec.709/sRGB
    float size;         // LUT grid points per axis
} LutParams;

static NSString *const kLutShader = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Params { uint isLinear; uint isP3; float size; };\n"
"struct Corner { float4 position [[position]]; };\n"
"constant float3x3 kP3ToSRGB = float3x3(float3(1.2249402, -0.0420570, -0.0196376), float3(-0.2249402, 1.0420570, -0.0786360), float3(0.0, 0.0, 1.0982736));\n"
"constant float3x3 kSRGBToP3 = float3x3(float3(0.8224620, 0.0331942, 0.0170826), float3(0.1775380, 0.9668058, 0.0723974), float3(0.0, 0.0, 0.9105199));\n"
"static float3 toLinear(float3 c) { return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= float3(0.04045)); }\n"
"static float3 toSRGB(float3 c) { return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= float3(0.0031308)); }\n"
"vertex Corner lutVertex(uint i [[vertex_id]]) {\n"
"    float2 p = float2(float((i << 1) & 2), float(i & 2));\n"
"    Corner v; v.position = float4(p * 2.0 - 1.0, 0.0, 1.0); return v;\n"
"}\n"
"fragment float4 lutFragment(Corner in [[stage_in]], texture2d<float> source [[texture(0)]],\n"
"                            texture3d<float> lut [[texture(1)]], constant Params &p [[buffer(0)]]) {\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    float4 pixel = source.read(uint2(in.position.xy));\n"
"    float3 c = saturate(pixel.rgb);\n"
"    bool convert = p.isP3 != 0 || p.isLinear != 0;\n"
"    if (convert && p.isLinear == 0) c = toLinear(c);\n"
"    if (p.isP3 != 0) c = saturate(kP3ToSRGB * c);\n"
"    if (convert) c = toSRGB(c);\n"
"    c = lut.sample(s, (c * (p.size - 1.0) + 0.5) / p.size).rgb;\n"
"    if (convert) c = toLinear(c);\n"
"    if (p.isP3 != 0) c = saturate(kSRGBToP3 * c);\n"
"    if (convert && p.isLinear == 0) c = toSRGB(c);\n"
"    return float4(c, pixel.a);\n"
"}\n";

static inline id<MTLTexture> lut_make_texture(id<MTLDevice> device, const Lut3D *lut) {
    if (!lut) return nil;
    NSUInteger n = (NSUInteger)lut->n, count = n * n * n;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
    descriptor.textureType = MTLTextureType3D;
    descriptor.pixelFormat = MTLPixelFormatRGBA16Unorm;  // 32-bit float textures cannot be interpolated on every GPU
    descriptor.width = n;
    descriptor.height = n;
    descriptor.depth = n;
    descriptor.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    uint16_t *texels = (uint16_t *)malloc(count * 4 * sizeof(uint16_t));
    if (!texture || !texels) {
        free(texels);
        return nil;
    }
    for (NSUInteger i = 0; i < count; i++) {
        for (NSUInteger c = 0; c < 3; c++) texels[i * 4 + c] = (uint16_t)(lut->rgb[i * 3 + c] * 65535.0f + 0.5f);
        texels[i * 4 + 3] = 65535;
    }
    [texture replaceRegion:MTLRegionMake3D(0, 0, 0, n, n, n) mipmapLevel:0 slice:0 withBytes:texels
               bytesPerRow:n * 8 bytesPerImage:n * n * 8];
    free(texels);
    return texture;
}

static inline id<MTLRenderPipelineState> lut_make_pipeline(id<MTLDevice> device, MTLPixelFormat format, NSError **error) {
    id<MTLLibrary> library = [device newLibraryWithSource:kLutShader options:nil error:error];
    if (!library) return nil;
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"lutVertex"];
    descriptor.fragmentFunction = [library newFunctionWithName:@"lutFragment"];
    descriptor.colorAttachments[0].pixelFormat = format;
    return [device newRenderPipelineStateWithDescriptor:descriptor error:error];
}

// Re-draws `frame` through the LUT. A texture cannot be read while it is drawn to, so the pass reads `copy`,
// which must have the same size and pixel format.
static inline void lut_encode(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> frame, id<MTLTexture> copy,
                              id<MTLTexture> lutTexture, id<MTLRenderPipelineState> pipeline, LutParams params) {
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit copyFromTexture:frame toTexture:copy];
    [blit endEncoding];

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = frame;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;  // every pixel is drawn again
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentTexture:copy atIndex:0];
    [encoder setFragmentTexture:lutTexture atIndex:1];
    [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
