// Runs on a Mac (GitHub Actions): the live-preview GPU pass must give the same colours as the CPU path used for photos.
// clang -fobjc-arc -framework Foundation -framework Metal test_gpu.m -o test_gpu && ./test_gpu LUT.cube
#import <Foundation/Foundation.h>
#import "lut_gpu.h"

enum { W = 64, H = 64 };

static void run(id<MTLDevice> device, const Lut3D *lut, LutParams params, const uint8_t *input, uint8_t *output) {
    NSError *error = nil;
    MTLPixelFormat format = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = lut_make_pipeline(device, format, &error);
    if (!pipeline) {
        printf("FAIL shader: %s\n", error.localizedDescription.UTF8String);
        exit(1);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:W height:H mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> frame = [device newTextureWithDescriptor:d], copy = [device newTextureWithDescriptor:d];
    [frame replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:input bytesPerRow:W * 4];
    id<MTLCommandBuffer> commandBuffer = [[device newCommandQueue] commandBuffer];
    lut_encode(commandBuffer, frame, copy, lut_make_texture(device, lut), pipeline, params);
    [commandBuffer commit];
    [commandBuffer waitUntilCompleted];
    if (commandBuffer.status != MTLCommandBufferStatusCompleted) {
        printf("FAIL GPU: %s\n", commandBuffer.error.localizedDescription.UTF8String);
        exit(1);
    }
    [frame getBytes:output bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
}

static int worst(const uint8_t *a, const uint8_t *b) {
    int max = 0;
    for (int i = 0; i < W * H * 4; i++) if (i % 4 != 3) max = MAX(max, abs(a[i] - b[i]));
    return max;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSData *text = argc > 1 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
        Lut3D lut;
        if (!text || !lut_parse(text.bytes, text.length, &lut)) return printf("FAIL: LUT not readable\n"), 1;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return printf("::warning::GPU test SKIPPED, this machine has no Metal device\n"), 0;

        static uint8_t colors[W * H * 4], greys[W * H * 4], cpu[W * H * 4], gpu[W * H * 4];
        for (int i = 0; i < W * H; i++) {
            for (int c = 0; c < 3; c++) {
                colors[i * 4 + c] = (uint8_t)arc4random_uniform(256);
                greys[i * 4 + c] = (uint8_t)(i % 256);
            }
            colors[i * 4 + 3] = greys[i * 4 + 3] = 255;
        }
        int failed = 0;
        LutParams plain = {0, 0, (float)lut.n}, p3 = {0, 1, (float)lut.n};

        memcpy(cpu, colors, sizeof(cpu));
        lut_apply_rgba8(&lut, cpu, W * H);
        run(device, &lut, plain, colors, gpu);
        int diff = worst(cpu, gpu);
        printf("sRGB frame, random colours: largest GPU/CPU difference %d of 255\n", diff);
        failed |= diff > 3;

        // Grey is the same in sRGB and Display P3, so the P3 path must land close to the plain result.
        memcpy(cpu, greys, sizeof(cpu));
        lut_apply_rgba8(&lut, cpu, W * H);
        run(device, &lut, p3, greys, gpu);
        diff = worst(cpu, gpu);
        printf("P3 frame, greys: largest difference %d of 255\n", diff);
        failed |= diff > 5;

        printf(failed ? "FAILED on %s\n" : "PASSED on %s\n", device.name.UTF8String);
        return failed;
    }
}
