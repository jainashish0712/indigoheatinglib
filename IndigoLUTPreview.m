// IndigoLUTPreview.dylib: shows LUT.cube live in the viewfinder. Button: "VIEW". Saved photos are not affected.
//
// Just before the app sends a finished viewfinder frame to the screen, one extra GPU pass re-draws it through the LUT.
// With IndigoLUT.dylib also loaded, the preview follows its "LUT" button. Anything unexpected leaves the frame as it was.
#define LUT_BUTTON_CLASS IndigoLUTPreviewButton
#define LUT_KEY @"IndigoLUTPreview"
#define LUT_ROW 1
#import "LUTShared.h"
#import "lut_gpu.h"
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>

enum { kMinViewfinderSide = 480 };  // pixels; smaller Metal layers are icons or histograms, not the viewfinder
enum { StateWaiting, StateLive, StateHDR, StateError };

static atomic_bool g_enabled = true;
static atomic_int g_state = StateWaiting;
static atomic_int g_step = 0;  // how far a frame has come: 0 none seen, 1 seen, 2 caught but locked
static char kFrameKey, kLayerKey, kGuessKey, kCopyKey, kHadHDRKey;

static void set_state(int state) {
    if (atomic_exchange(&g_state, state) != state) lut_refresh_button();
}

static void reached_step(int step) {
    if (atomic_load(&g_step) < step) {
        atomic_store(&g_step, step);
        lut_refresh_button();
    }
}

static BOOL save_lut_on(void) {
    static bool (*isOn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ isOn = (bool (*)(void))dlsym(RTLD_DEFAULT, "IndigoLUTIsOn"); });
    return isOn ? isOn() : YES;  // preview dylib used on its own
}

static BOOL preview_active(void) { return atomic_load(&g_enabled) && save_lut_on(); }

// ---------------------------------------------------------------------------------------------------------------------
// GPU pass
// ---------------------------------------------------------------------------------------------------------------------

// Guarded by @synchronized(kLutShader).
static id<MTLTexture> g_lutTexture;
static id<MTLTexture> g_copy;
static id<MTLRenderPipelineState> g_pipeline;
static MTLPixelFormat g_pipelineFormat = MTLPixelFormatInvalid;
static BOOL g_preparing;

// Compiles off the render thread, so the viewfinder does not stall. Frames pass through unchanged until it is ready.
static void prepare(id<MTLDevice> device, MTLPixelFormat format) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLTexture> lutTexture = lut_make_texture(device, lut_shared());
        id<MTLRenderPipelineState> pipeline = lut_make_pipeline(device, format, &error);
        @synchronized (kLutShader) {
            g_lutTexture = lutTexture;
            g_pipeline = pipeline;
            g_pipelineFormat = format;  // also after a failure, so it is not retried on every frame
            g_preparing = NO;
        }
        LOG("Preview for pixel format %lu: %@", (unsigned long)format,
            pipeline && lutTexture ? @"ready" : (error.localizedDescription ?: @"LUT not usable"));
    });
}

static BOOL is_srgb_format(MTLPixelFormat format) {
    return format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB ||
           format == MTLPixelFormatBGR10_XR_sRGB || format == MTLPixelFormatBGRA10_XR_sRGB;
}

static void draw_lut(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> frame, CAMetalLayer *layer) {
    if (frame.framebufferOnly) {
        reached_step(2);
        return;
    }

    CGColorSpaceRef space = layer.colorspace;
    if (space && CGColorSpaceUsesITUR_2100TF(space)) {  // HLG or PQ signal, which the LUT cannot read
        if (atomic_load(&g_state) == StateWaiting) set_state(StateHDR);
        return;
    }

    id<MTLTexture> lutTexture, copy;
    id<MTLRenderPipelineState> pipeline;
    @synchronized (kLutShader) {
        if (g_pipelineFormat != frame.pixelFormat) {
            if (!g_preparing) {
                g_preparing = YES;
                prepare(frame.device, frame.pixelFormat);
            }
            return;
        }
        if (g_copy.width != frame.width || g_copy.height != frame.height || g_copy.pixelFormat != frame.pixelFormat) {
            MTLTextureDescriptor *descriptor =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:frame.pixelFormat width:frame.width
                                                                  height:frame.height mipmapped:NO];
            descriptor.storageMode = MTLStorageModePrivate;
            descriptor.usage = MTLTextureUsageShaderRead;
            g_copy = [frame.device newTextureWithDescriptor:descriptor];
        }
        lutTexture = g_lutTexture;
        pipeline = g_pipeline;
        copy = g_copy;
    }
    if (!lutTexture || !pipeline || !copy) {
        set_state(StateError);
        return;
    }

    NSString *spaceName = space ? CFBridgingRelease(CGColorSpaceCopyName(space)) : nil;
    LutParams params = {
        .isLinear = is_srgb_format(frame.pixelFormat) || [spaceName containsString:@"Linear"],
        .isP3 = [spaceName containsString:@"P3"],
        .size = (float)lutTexture.width,
    };
    lut_encode(commandBuffer, frame, copy, lutTexture, pipeline, params);
    // Keeps the copy alive until the GPU is done, even if a resize replaces g_copy meanwhile.
    objc_setAssociatedObject(commandBuffer, &kCopyKey, copy, OBJC_ASSOCIATION_RETAIN);
    set_state(StateLive);
}

// ---------------------------------------------------------------------------------------------------------------------
// Metal hooks. commit is the last moment to add to a command buffer; the two ways below find out which one to use.
// ---------------------------------------------------------------------------------------------------------------------

static _Atomic(const void *) g_last_texture = NULL;  // compared only: keeping a drawable would stall the viewfinder
static __weak CAMetalLayer *g_last_layer;
static atomic_bool g_present_seen = false;

static void mark_frame(id commandBuffer, id<MTLTexture> frame, CAMetalLayer *layer, NSNumber *guess) {
    objc_setAssociatedObject(commandBuffer, &kFrameKey, frame, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(commandBuffer, &kLayerKey, layer, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(commandBuffer, &kGuessKey, guess, OBJC_ASSOCIATION_RETAIN);
}

// Way 1, certain: the app tells the command buffer to show the frame.
static void mark(id commandBuffer, id drawable) {
    if (!preview_active() || ![drawable respondsToSelector:@selector(texture)] || ![drawable respondsToSelector:@selector(layer)]) return;
    id<MTLTexture> frame = [(id<CAMetalDrawable>)drawable texture];
    if (MIN(frame.width, frame.height) < kMinViewfinderSide) return;
    atomic_store(&g_present_seen, true);
    mark_frame(commandBuffer, frame, [(id<CAMetalDrawable>)drawable layer], nil);
}

// Way 2, only while way 1 has never been seen (an app may show the frame itself): the command buffer that draws into it.
static id (*orig_render)(id, SEL, MTLRenderPassDescriptor *);
static id hook_render(id self, SEL _cmd, MTLRenderPassDescriptor *pass) {
    if (!atomic_load(&g_present_seen) && preview_active()) {
        id<MTLTexture> target = pass.colorAttachments[0].resolveTexture ?: pass.colorAttachments[0].texture;
        if (target && (__bridge const void *)target == atomic_load(&g_last_texture)) {
            mark_frame(self, target, g_last_layer, @YES);
        }
    }
    return orig_render(self, _cmd, pass);
}

static void (*orig_present)(id, SEL, id);
static void hook_present(id self, SEL _cmd, id drawable) {
    mark(self, drawable);
    orig_present(self, _cmd, drawable);
}

static void (*orig_presentAtTime)(id, SEL, id, CFTimeInterval);
static void hook_presentAtTime(id self, SEL _cmd, id drawable, CFTimeInterval time) {
    mark(self, drawable);
    orig_presentAtTime(self, _cmd, drawable, time);
}

static void (*orig_presentAfter)(id, SEL, id, CFTimeInterval);
static void hook_presentAfter(id self, SEL _cmd, id drawable, CFTimeInterval duration) {
    mark(self, drawable);
    orig_presentAfter(self, _cmd, drawable, duration);
}

static void (*orig_commit)(id, SEL);
static void hook_commit(id self, SEL _cmd) {
    id<MTLTexture> frame = objc_getAssociatedObject(self, &kFrameKey);
    if (frame) {
        CAMetalLayer *layer = objc_getAssociatedObject(self, &kLayerKey);
        BOOL guess = objc_getAssociatedObject(self, &kGuessKey) != nil;
        mark_frame(self, nil, nil, nil);
        if (!guess || !atomic_load(&g_present_seen)) {
            atomic_store(&g_last_texture, NULL);  // once per frame
            draw_lut(self, frame, layer);
        }
    }
    orig_commit(self, _cmd);
}

// The real class differs per GPU, so it is taken from a live command buffer instead of a hard-coded name.
static void install_command_buffer_hooks(id<MTLDevice> device) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLCommandBuffer> sample = [[device newCommandQueue] commandBuffer];
        Class cls = object_getClass(sample);
        LUT_HOOK(cls, @selector(commit), commit);
        LUT_HOOK(cls, @selector(renderCommandEncoderWithDescriptor:), render);
        LUT_HOOK(cls, @selector(presentDrawable:), present);
        LUT_HOOK(cls, @selector(presentDrawable:atTime:), presentAtTime);
        LUT_HOOK(cls, @selector(presentDrawable:afterMinimumDuration:), presentAfter);
        LOG("Viewfinder hooks installed on %@", NSStringFromClass(cls));
    });
}

// Indigo's viewfinder asks for HDR brightness. The LUT's result is SDR, so that is off while the preview is on and
// handed back afterwards.
static void pause_hdr(CAMetalLayer *layer, BOOL pause) {
    if (@available(iOS 16.0, *)) {
        if (pause && layer.wantsExtendedDynamicRangeContent) {
            layer.wantsExtendedDynamicRangeContent = NO;
            objc_setAssociatedObject(layer, &kHadHDRKey, @YES, OBJC_ASSOCIATION_RETAIN);
        } else if (!pause && objc_getAssociatedObject(layer, &kHadHDRKey)) {
            layer.wantsExtendedDynamicRangeContent = YES;
            objc_setAssociatedObject(layer, &kHadHDRKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
    }
}

static id (*orig_nextDrawable)(CAMetalLayer *, SEL);
static id hook_nextDrawable(CAMetalLayer *self, SEL _cmd) {
    CGSize size = self.drawableSize;
    if (MIN(size.width, size.height) < kMinViewfinderSide) return orig_nextDrawable(self, _cmd);
    BOOL active = preview_active();
    pause_hdr(self, active);
    if (!active) return orig_nextDrawable(self, _cmd);

    if (self.device) install_command_buffer_hooks(self.device);
    if (self.framebufferOnly) self.framebufferOnly = NO;  // otherwise the frame cannot be copied
    id<CAMetalDrawable> drawable = orig_nextDrawable(self, _cmd);
    if (drawable) {
        g_last_layer = self;
        atomic_store(&g_last_texture, (__bridge const void *)drawable.texture);
        reached_step(1);
    }
    return drawable;
}

// ---------------------------------------------------------------------------------------------------------------------
// Button
// ---------------------------------------------------------------------------------------------------------------------

static NSString *lut_button_title(UIColor **color) {
    *color = UIColor.blackColor;
    if (!atomic_load(&g_enabled)) return @"VIEW OFF";
    if (!save_lut_on()) return @"VIEW –";  // follows the LUT button, which is off
    switch (atomic_load(&g_state)) {
        case StateLive:
            *color = [UIColor colorWithRed:0 green:0.45 blue:0.2 alpha:1];
            return @"VIEW ON";
        case StateHDR:
            return @"VIEW HDR";
        case StateError:
            *color = UIColor.redColor;
            return @"VIEW ERR";
        default:
            return [NSString stringWithFormat:@"VIEW … %d", atomic_load(&g_step)];  // no frame changed yet
    }
}

static void lut_button_tapped(void) {
    BOOL enabled = !atomic_load(&g_enabled);
    atomic_store(&g_state, StateWaiting);
    atomic_store(&g_enabled, enabled);
    [NSUserDefaults.standardUserDefaults setBool:!enabled forKey:LUT_KEY @"Off"];
}

__attribute__((constructor)) static void indigo_lut_preview_init(void) {
    @autoreleasepool {
        atomic_store(&g_enabled, ![NSUserDefaults.standardUserDefaults boolForKey:LUT_KEY @"Off"]);
        LUT_HOOK(CAMetalLayer.class, @selector(nextDrawable), nextDrawable);
        lut_install_button();
        [NSNotificationCenter.defaultCenter addObserverForName:LUT_CHANGED_NOTE object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            atomic_store(&g_state, StateWaiting);
            lut_refresh_button();
        }];
        LOG("Preview loaded, %@", atomic_load(&g_enabled) ? @"ON" : @"OFF");
    }
}
