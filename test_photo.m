// Runs on a Mac (GitHub Actions): builds a JPEG like Indigo's (SDR + HDR gain map + camera data), converts it with the
// code the dylib uses, and checks the result.
// clang -fobjc-arc -framework Foundation -framework CoreGraphics -framework ImageIO test_photo.m -o test_photo && ./test_photo LUT.cube
#import "lut_photo.h"

enum { W = 64, H = 48 };
static int failures = 0;
static void check(BOOL ok, NSString *what) {
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) failures++;
}

static NSString *key(CFStringRef k) { return (__bridge NSString *)k; }

static void center_pixel(CGImageRef image, uint8_t out[4]) {
    static uint8_t px[W * H * 4];
    memset(px, 0, sizeof(px));
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(px, W, H, 8, W * 4, srgb, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGContextDrawImage(context, CGRectMake(0, 0, W, H), image);
    CGContextRelease(context);
    CGColorSpaceRelease(srgb);
    memcpy(out, px + (H / 2 * W + W / 2) * 4, 4);
}

static BOOL has_gain_map(NSData *photo) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
    NSDictionary *map = CFBridgingRelease(
        CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap));
    CFRelease(source);
    return map != nil;
}

static NSData *make_photo(CFStringRef spaceName, CFStringRef type) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(spaceName), srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, W, H, 8, 0, space, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGFloat rgba[4] = {180 / 255.0, 120 / 255.0, 60 / 255.0, 1};
    CGColorRef color = CGColorCreate(srgb, rgba);
    CGContextSetFillColorWithColor(context, color);
    CGContextFillRect(context, CGRectMake(0, 0, W, H));
    CGImageRef image = CGBitmapContextCreateImage(context);

    NSDictionary *properties = @{
        key(kCGImagePropertyOrientation): @6,
        key(kCGImagePropertyExifDictionary): @{key(kCGImagePropertyExifDateTimeOriginal): @"2026:12:17 13:00:00"},
        key(kCGImagePropertyGPSDictionary): @{key(kCGImagePropertyGPSLatitude): @12.5, key(kCGImagePropertyGPSLatitudeRef): @"N"},
        key(kCGImageDestinationLossyCompressionQuality): @1.0,
    };
    NSMutableData *map = [NSMutableData dataWithLength:(W / 2) * (H / 2)];
    memset(map.mutableBytes, 200, map.length);
    NSDictionary *gainMap = @{
        key(kCGImageAuxiliaryDataInfoData): map,
        key(kCGImageAuxiliaryDataInfoDataDescription): @{
            @"Width": @(W / 2), @"Height": @(H / 2), @"BytesPerRow": @(W / 2), @"PixelFormat": @(0x4C303038),  // 'L008'
        },
    };
    NSMutableData *photo = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)photo, type, 1, NULL);
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
    CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, (__bridge CFDictionaryRef)gainMap);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    CGColorRelease(color);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    CGColorSpaceRelease(srgb);
    return ok ? photo : nil;
}

static void test(const Lut3D *lut, CFStringRef space, CFStringRef type) {
    printf("--- %s, %s\n", ((__bridge NSString *)type).UTF8String, ((__bridge NSString *)space).UTF8String);
    NSData *photo = make_photo(space, type);
    if (!photo) {
        printf("::warning::could not make this test photo, skipped\n");
        return;
    }
    if (!has_gain_map(photo)) printf("::warning::test photo has no gain map, so its removal is not proven here\n");

    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
    check(lut_is_photo_type(CGImageSourceGetType(source)), @"recognised as a photo");
    NSData *result = lut_encode_photo(lut, source);
    CFRelease(source);
    check(result != nil, @"converted");
    if (!result) return;

    check(!has_gain_map(result), @"HDR gain map is gone");
    source = CGImageSourceCreateWithData((__bridge CFDataRef)result, NULL);
    check(CFEqual(CGImageSourceGetType(source), type), @"same file format");
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    check([p[key(kCGImagePropertyOrientation)] intValue] == 6, @"orientation kept");
    check([p[key(kCGImagePropertyExifDictionary)][key(kCGImagePropertyExifDateTimeOriginal)] isEqual:@"2026:12:17 13:00:00"], @"date kept");
    check(fabs([p[key(kCGImagePropertyGPSDictionary)][key(kCGImagePropertyGPSLatitude)] doubleValue] - 12.5) < 0.001, @"location kept");

    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    check(CGImageGetWidth(image) == W && CGImageGetHeight(image) == H, @"same size");
    uint8_t got[4], want[4] = {180, 120, 60, 255};
    center_pixel(image, got);
    lut_apply_rgba8(lut, want, 1);
    int diff = MAX(MAX(abs(got[0] - want[0]), abs(got[1] - want[1])), abs(got[2] - want[2]));
    check(diff <= 5, [NSString stringWithFormat:@"colour is the LUT's: got %d,%d,%d want %d,%d,%d",
                                                got[0], got[1], got[2], want[0], want[1], want[2]]);
    CGImageRelease(image);
    CFRelease(source);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSData *text = argc > 1 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
        Lut3D lut;
        if (!text || !lut_parse((const char *)text.bytes, text.length, &lut)) {
            printf("FAIL: LUT not readable\n");
            return 1;
        }
        test(&lut, kCGColorSpaceSRGB, CFSTR("public.jpeg"));
        test(&lut, kCGColorSpaceDisplayP3, CFSTR("public.jpeg"));
        test(&lut, kCGColorSpaceDisplayP3, CFSTR("public.heic"));
        check(!lut_is_photo_type(CFSTR("com.adobe.raw-image")), @"RAW (DNG) is left alone");
        printf("%s\n", failures ? "FAILED" : "PASSED");
        return failures ? 1 : 0;
    }
}
