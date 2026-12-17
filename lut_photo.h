// Removes a photo's HDR gain map and bakes in the LUT. Separate from the hooks so test_photo.m can run it on a Mac.
#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import "lut_core.h"

static const double kLutPhotoQuality = 0.95;

// CPU on purpose: iOS refuses GPU work from an app in the background, and a photo may finish there.
static inline CGImageRef lut_create_image(const Lut3D *lut, CGImageRef source) {
    if (!lut || !source) return NULL;
    CGColorSpaceRef sourceSpace = CGImageGetColorSpace(source);
    if (sourceSpace && CGColorSpaceUsesITUR_2100TF(sourceSpace)) return NULL;  // true HDR pixels, not an SDR base

    size_t width = CGImageGetWidth(source), height = CGImageGetHeight(source);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, srgb, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(srgb);
    if (!context) return NULL;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), source);  // also converts Display P3 to sRGB

    uint8_t *pixels = (uint8_t *)CGBitmapContextGetData(context);
    size_t rowBytes = CGBitmapContextGetBytesPerRow(context);
    dispatch_apply(height, DISPATCH_APPLY_AUTO, ^(size_t y) {
        lut_apply_rgba8(lut, pixels + y * rowBytes, width);
    });
    CGImageRef result = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return result;
}

static inline BOOL lut_is_photo_type(CFStringRef type) {
    return type && (CFEqual(type, CFSTR("public.jpeg")) || CFEqual(type, CFSTR("public.heic")));
}

// The converted file in the same format, or nil if any step failed.
static inline NSData *lut_encode_photo(const Lut3D *lut, CGImageSourceRef source) {
    // Decoding right away makes a broken photo fail here, instead of turning into a black picture later.
    NSDictionary *decodeNow = @{(__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES};
    CGImageRef original = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)decodeNow);
    CGImageRef image = lut_create_image(lut, original);
    CGImageRelease(original);
    if (!image) return nil;

    // Date, location, camera and orientation come along. The gain map is separate data and is not copied.
    NSDictionary *oldProperties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:oldProperties ?: @{}];
    NSString *exifKey = (__bridge NSString *)kCGImagePropertyExifDictionary;
    NSMutableDictionary *exif = [NSMutableDictionary dictionaryWithDictionary:properties[exifKey] ?: @{}];
    exif[(__bridge NSString *)kCGImagePropertyExifColorSpace] = @1;  // sRGB
    properties[exifKey] = exif;
    properties[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @(kLutPhotoQuality);

    NSMutableData *output = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)output, CGImageSourceGetType(source), 1, NULL);
    BOOL ok = NO;
    if (destination) {
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        ok = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    return ok ? output : nil;
}
