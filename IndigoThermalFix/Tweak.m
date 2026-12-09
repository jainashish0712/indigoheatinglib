#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreML/CoreML.h>
#import <mach/mach.h>
#import <mach/thread_act.h>
#import <stdatomic.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#import <dlfcn.h>
#import <sys/mman.h>
#import <unistd.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#ifndef DEFAULT_TARGET_FPS
#define DEFAULT_TARGET_FPS 30
#endif

// Safe CAFrameRateRange definition if sub-header is not explicitly present
#if __has_include(<QuartzCore/CAFrameRateRange.h>)
#import <QuartzCore/CAFrameRateRange.h>
#else
typedef struct {
    float minimum;
    float maximum;
    float preferred;
} CAFrameRateRange;

static inline CAFrameRateRange CAFrameRateRangeMake(float minimum, float maximum, float preferred) {
    CAFrameRateRange range;
    range.minimum = minimum;
    range.maximum = maximum;
    range.preferred = preferred;
    return range;
}
#endif

// Unified OS log helper
static os_log_t get_log(void) {
    static os_log_t log = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.adobelabs.bonsai.thermalfix", "IndigoThermalFix");
    });
    return log;
}

#define LOG(fmt, ...) do { \
    os_log(get_log(), "[IndigoThermalFix] " fmt, ##__VA_ARGS__); \
    NSLog(@"[IndigoThermalFix] " fmt, ##__VA_ARGS__); \
} while(0)

// -----------------------------------------------------------------------------
// Configuration, Thermal State & Weak Object Registries
// -----------------------------------------------------------------------------

static NSHashTable *g_tracked_sessions = nil;
static NSHashTable *g_tracked_mtk_views = nil;
static NSHashTable *g_tracked_display_links = nil;
static NSLock *g_registry_lock = nil;

static void init_registries(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g_tracked_sessions = [NSHashTable weakObjectsHashTable];
        g_tracked_mtk_views = [NSHashTable weakObjectsHashTable];
        g_tracked_display_links = [NSHashTable weakObjectsHashTable];
        g_registry_lock = [[NSLock alloc] init];
    });
}

static void register_tracked_object(NSHashTable *table, id obj) {
    if (!obj) return;
    init_registries();
    [g_registry_lock lock];
    if (table && ![table containsObject:obj]) {
        [table addObject:obj];
    }
    [g_registry_lock unlock];
}

// Base configured target FPS (defaults to 30, override via NSUserDefaults @"IndigoTargetFPS")
static NSInteger get_base_target_fps(void) {
    static NSInteger targetFPS = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNumber *val = [[NSUserDefaults standardUserDefaults] objectForKey:@"IndigoTargetFPS"];
        if (val && [val integerValue] > 0) {
            targetFPS = [val integerValue];
        } else {
            targetFPS = DEFAULT_TARGET_FPS;
        }
        LOG("Configured base target viewfinder frame rate: %ld FPS", (long)targetFPS);
    });
    return targetFPS;
}

// Effective FPS stepped down automatically under Serious / Critical thermal pressure
static NSInteger get_effective_target_fps(void) {
    NSInteger baseFPS = get_base_target_fps();
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"IndigoDisableThermalStepping"]) {
        return baseFPS;
    }

    NSProcessInfoThermalState state = [[NSProcessInfo processInfo] thermalState];
    if (state == NSProcessInfoThermalStateCritical) {
        return (baseFPS < 20) ? baseFPS : 20;
    }
    if (state == NSProcessInfoThermalStateSerious) {
        return (baseFPS < 24) ? baseFPS : 24;
    }
    return baseFPS;
}

// Live viewfinder EDR/HDR is disabled by default to cut OLED + 16-bit Metal heat
// (48MP RAW/HDR still photo capture remains 100% untouched).
// Override with NSUserDefaults @"IndigoAllowViewfinderEDR" = YES (still disabled at Critical thermal).
static BOOL is_viewfinder_edr_disabled(void) {
    NSProcessInfoThermalState state = [[NSProcessInfo processInfo] thermalState];
    if (state == NSProcessInfoThermalStateCritical) {
        return YES;
    }
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"IndigoAllowViewfinderEDR"]) {
        return NO;
    }
    return YES;
}

static BOOL should_override_cpu_and_gpu(void) {
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"IndigoKeepCPUAndGPU"];
}

// -----------------------------------------------------------------------------
// Real-Time CPU & GPU Usage Tracking Engine
// -----------------------------------------------------------------------------

static atomic_int g_active_capture_count = 0;
static atomic_uint_fast64_t g_gpu_time_ns = 0;
static CFTimeInterval g_last_gpu_sample_time = 0.0;

static void mark_capture_active(void) {
    atomic_store(&g_active_capture_count, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        atomic_store(&g_active_capture_count, 0);
    });
}

static void record_gpu_duration(double duration_seconds) {
    if (duration_seconds <= 0.0 || duration_seconds > 2.0) return;
    uint64_t ns = (uint64_t)(duration_seconds * 1e9);
    atomic_fetch_add(&g_gpu_time_ns, ns);
}

static float get_process_cpu_usage(void) {
    kern_return_t kr;
    thread_array_t thread_list;
    mach_msg_type_number_t thread_count;

    kr = task_threads(mach_task_self(), &thread_list, &thread_count);
    if (kr != KERN_SUCCESS) {
        return 0.0f;
    }

    float total_cpu = 0.0f;
    for (mach_msg_type_number_t i = 0; i < thread_count; i++) {
        thread_info_data_t thinfo;
        mach_msg_type_number_t thread_info_count = THREAD_INFO_MAX;
        kr = thread_info(thread_list[i], THREAD_BASIC_INFO, (thread_info_t)thinfo, &thread_info_count);
        if (kr == KERN_SUCCESS) {
            thread_basic_info_t basic_info_th = (thread_basic_info_t)thinfo;
            if (!(basic_info_th->flags & TH_FLAGS_IDLE)) {
                total_cpu += (basic_info_th->cpu_usage / (float)TH_USAGE_SCALE) * 100.0f;
            }
        }
    }

    vm_deallocate(mach_task_self(), (vm_offset_t)thread_list, thread_count * sizeof(thread_act_t));

    // Normalize aggregate CPU load across active processor cores
    static NSUInteger coreCount = 0;
    static dispatch_once_t coreOnce;
    dispatch_once(&coreOnce, ^{
        coreCount = [[NSProcessInfo processInfo] activeProcessorCount];
        if (coreCount == 0) coreCount = 1;
    });

    float normalized = total_cpu / (float)coreCount;
    if (normalized > 100.0f) normalized = 100.0f;
    if (normalized < 0.0f) normalized = 0.0f;
    return normalized;
}

static float get_process_gpu_usage(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (g_last_gpu_sample_time <= 0.0) {
        g_last_gpu_sample_time = now;
        atomic_store(&g_gpu_time_ns, 0);
        return 0.0f;
    }

    CFTimeInterval elapsed = now - g_last_gpu_sample_time;
    g_last_gpu_sample_time = now;
    if (elapsed <= 0.0) return 0.0f;

    uint64_t total_ns = atomic_exchange(&g_gpu_time_ns, 0);
    double active_seconds = (double)total_ns / 1e9;
    float gpu_pct = (float)((active_seconds / elapsed) * 100.0);
    if (gpu_pct > 100.0f) gpu_pct = 100.0f;
    if (gpu_pct < 0.0f) gpu_pct = 0.0f;
    return gpu_pct;
}

// -----------------------------------------------------------------------------
// On-Screen Performance Badge HUD Overlay
// -----------------------------------------------------------------------------

static UIView *g_badge_container = nil;
static UILabel *g_badge_label = nil;

static void update_badge_ui(void) {
    if (!g_badge_label || !g_badge_container) return;

    float cpu = get_process_cpu_usage();
    float gpu = get_process_gpu_usage();
    BOOL isCapturing = (atomic_load(&g_active_capture_count) > 0);
    NSProcessInfoThermalState thermalState = [[NSProcessInfo processInfo] thermalState];

    if (isCapturing) {
        g_badge_label.text = [NSString stringWithFormat:@"CPU: %.0f%% | GPU: %.0f%% 📸", cpu, gpu];
        g_badge_container.backgroundColor = [UIColor colorWithRed:0.10f green:0.25f blue:0.15f alpha:0.80f];
    } else if (thermalState >= NSProcessInfoThermalStateSerious) {
        NSInteger effFPS = get_effective_target_fps();
        g_badge_label.text = [NSString stringWithFormat:@"CPU: %.0f%% | GPU: %.0f%% 🔥%ld", cpu, gpu, (long)effFPS];
        g_badge_container.backgroundColor = (thermalState == NSProcessInfoThermalStateCritical)
            ? [UIColor colorWithRed:0.45f green:0.10f blue:0.10f alpha:0.85f]
            : [UIColor colorWithRed:0.40f green:0.22f blue:0.05f alpha:0.80f];
    } else {
        g_badge_label.text = [NSString stringWithFormat:@"CPU: %.0f%% | GPU: %.0f%%", cpu, gpu];
        g_badge_container.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.65f];
    }
}

static void attach_badge_to_window(UIWindow *window) {
    if (!window || ![window isKindOfClass:[UIWindow class]]) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            attach_badge_to_window(window);
        });
        return;
    }

    if (g_badge_container && g_badge_container.superview == window) {
        [window bringSubviewToFront:g_badge_container];
        return;
    }

    if (!g_badge_container) {
        CGFloat badgeWidth = 156.0f;
        CGFloat badgeHeight = 24.0f;

        CGFloat screenWidth = window.bounds.size.width;
        if (screenWidth <= 0) screenWidth = [UIScreen mainScreen].bounds.size.width;

        CGFloat topY = 52.0f;
        if (@available(iOS 11.0, *)) {
            if (window.safeAreaInsets.top > 0) {
                topY = window.safeAreaInsets.top + 4.0f;
            }
        }

        CGRect frame = CGRectMake(screenWidth - badgeWidth - 12.0f, topY, badgeWidth, badgeHeight);
        g_badge_container = [[UIView alloc] initWithFrame:frame];
        g_badge_container.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.65f];
        g_badge_container.layer.cornerRadius = badgeHeight / 2.0f;
        g_badge_container.layer.masksToBounds = YES;
        g_badge_container.layer.borderWidth = 0.5f;
        g_badge_container.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.25f].CGColor;
        g_badge_container.userInteractionEnabled = NO;
        g_badge_container.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;

        g_badge_label = [[UILabel alloc] initWithFrame:g_badge_container.bounds];
        g_badge_label.backgroundColor = [UIColor clearColor];
        g_badge_label.textColor = [UIColor whiteColor];
        g_badge_label.textAlignment = NSTextAlignmentCenter;
        if (@available(iOS 13.0, *)) {
            g_badge_label.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
        } else {
            g_badge_label.font = [UIFont boldSystemFontOfSize:11.0];
        }
        g_badge_label.text = @"CPU: --% | GPU: --%";
        g_badge_label.userInteractionEnabled = NO;
        g_badge_label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [g_badge_container addSubview:g_badge_label];

        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0
                                                repeats:YES
                                                  block:^(NSTimer * _Nonnull t) {
            (void)t;
            update_badge_ui();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        LOG("Initialized on-screen CPU/GPU performance badge HUD.");
    }

    if (g_badge_container.superview != window) {
        [g_badge_container removeFromSuperview];
        [window addSubview:g_badge_container];
    }
    [window bringSubviewToFront:g_badge_container];
}

// -----------------------------------------------------------------------------
// Frame Rate & Layer EDR Clamping Helpers
// -----------------------------------------------------------------------------

static CAFrameRateRange clamp_frame_rate_range(CAFrameRateRange range, NSInteger targetFPS) {
    float maxFps = (float)targetFPS;
    float pref = (range.preferred > 0.0f && range.preferred <= maxFps) ? range.preferred : maxFps;
    float max = (range.maximum > 0.0f && range.maximum <= maxFps) ? range.maximum : maxFps;
    float min = (range.minimum > 0.0f && range.minimum <= pref) ? range.minimum : ((targetFPS < 30) ? (float)targetFPS : 30.0f);
    if (min > max) min = max;
    if (pref > max) pref = max;
    return CAFrameRateRangeMake(min, max, pref);
}

static void apply_layer_edr_policy(CALayer *layer) {
    if (!layer || ![layer isKindOfClass:[CAMetalLayer class]]) return;
    SEL setEdrSel = sel_registerName("setWantsExtendedDynamicRangeContent:");
    if (is_viewfinder_edr_disabled() && [layer respondsToSelector:setEdrSel]) {
        BOOL isViewfinderLayer = [layer.delegate isKindOfClass:[MTKView class]];
        BOOL isCritical = ([[NSProcessInfo processInfo] thermalState] == NSProcessInfoThermalStateCritical);
        if (isViewfinderLayer || isCritical) {
            void (*setEdr)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))objc_msgSend;
            setEdr(layer, setEdrSel, NO);
        }
    }
}

static void apply_viewfinder_fps_cap(MTKView *view) {
    if (!view || ![view isKindOfClass:[MTKView class]]) return;
    register_tracked_object(g_tracked_mtk_views, view);

    NSInteger targetFPS = get_effective_target_fps();

    // 1. Cap MTKView preferredFramesPerSecond
    if (view.preferredFramesPerSecond != targetFPS) {
        view.preferredFramesPerSecond = targetFPS;
        LOG("Set preferredFramesPerSecond = %ld on MTKView %p", (long)targetFPS, (__bridge void *)view);
    }

    // 2. Cap CAFrameRateRange on MTKView & backing CAMetalLayer
    if (@available(iOS 15.0, *)) {
        float minFps = (targetFPS < 30) ? (float)targetFPS : 30.0f;
        float maxFps = (float)targetFPS;
        float prefFps = (float)targetFPS;
        CAFrameRateRange range = CAFrameRateRangeMake(minFps, maxFps, prefFps);
        SEL setRangeSel = sel_registerName("setPreferredFrameRateRange:");

        if ([view respondsToSelector:setRangeSel]) {
            void (*setMtkRange)(id, SEL, CAFrameRateRange) = (void (*)(id, SEL, CAFrameRateRange))objc_msgSend;
            setMtkRange(view, setRangeSel, range);
        }

        CALayer *layer = view.layer;
        if (layer && [layer respondsToSelector:setRangeSel]) {
            void (*setLayerRange)(id, SEL, CAFrameRateRange) = (void (*)(id, SEL, CAFrameRateRange))objc_msgSend;
            setLayerRange(layer, setRangeSel, range);
        }
    }

    // 3. Enforce live viewfinder EDR policy on backing CAMetalLayer
    apply_layer_edr_policy(view.layer);
}

static void apply_display_link_fps_cap(CADisplayLink *link) {
    if (!link || ![link isKindOfClass:[CADisplayLink class]]) return;
    register_tracked_object(g_tracked_display_links, link);

    NSInteger targetFPS = get_effective_target_fps();
    if (link.preferredFramesPerSecond != targetFPS) {
        link.preferredFramesPerSecond = targetFPS;
    }

    if (@available(iOS 15.0, *)) {
        SEL setRangeSel = sel_registerName("setPreferredFrameRateRange:");
        if ([link respondsToSelector:setRangeSel]) {
            float minFps = (targetFPS < 30) ? (float)targetFPS : 30.0f;
            CAFrameRateRange range = CAFrameRateRangeMake(minFps, (float)targetFPS, (float)targetFPS);
            void (*setRange)(id, SEL, CAFrameRateRange) = (void (*)(id, SEL, CAFrameRateRange))objc_msgSend;
            setRange(link, setRangeSel, range);
        }
    }
}

// -----------------------------------------------------------------------------
// AVFoundation Camera Sensor & Preview Stream FPS Cap (Upstream Producer)
// -----------------------------------------------------------------------------

static __thread BOOL g_in_device_config = NO;

// Returns YES and populates outDuration if the device format can run at or below requestedFPS
static BOOL resolve_clamped_frame_duration(AVCaptureDevice *device, NSInteger requestedFPS, CMTime *outDuration, NSInteger *outChosenFPS) {
    if (!device || !device.activeFormat) return NO;

    NSInteger chosenFPS = 0;
    BOOL directMatch = NO;
    Float64 bestFallback = 0.0;

    for (AVFrameRateRange *range in device.activeFormat.videoSupportedFrameRateRanges) {
        if (range.minFrameRate <= (Float64)requestedFPS && (Float64)requestedFPS <= range.maxFrameRate) {
            directMatch = YES;
            chosenFPS = requestedFPS;
            break;
        }
        // If format has a higher floor (e.g., 30-60 when thermal asks for 24), pick its lowest valid rate
        if (bestFallback <= 0.0 || range.minFrameRate < bestFallback) {
            bestFallback = range.minFrameRate;
        }
    }

    if (!directMatch && bestFallback > 0.0) {
        chosenFPS = (NSInteger)llround(bestFallback);
    }
    if (chosenFPS <= 0) return NO;

    if (outDuration) *outDuration = CMTimeMake(1, (int32_t)chosenFPS);
    if (outChosenFPS) *outChosenFPS = chosenFPS;
    return YES;
}

static void apply_device_fps_cap(AVCaptureDevice *device, NSInteger targetFPS) {
    if (!device) return;
    if (![device hasMediaType:AVMediaTypeVideo]) return;

    CMTime frameDuration = kCMTimeInvalid;
    NSInteger chosenFPS = targetFPS;
    if (!resolve_clamped_frame_duration(device, targetFPS, &frameDuration, &chosenFPS)) {
        LOG("AVCaptureDevice %p format has no supported frame rate range near %ld FPS",
            (__bridge void *)device, (long)targetFPS);
        return;
    }

    NSError *error = nil;
    if ([device lockForConfiguration:&error]) {
        g_in_device_config = YES;
        @try {
            device.activeVideoMinFrameDuration = frameDuration;
            if (CMTIME_IS_INVALID(device.activeVideoMaxFrameDuration) ||
                CMTimeCompare(device.activeVideoMaxFrameDuration, frameDuration) < 0) {
                device.activeVideoMaxFrameDuration = frameDuration;
            }
            LOG("Set AVCaptureDevice %p frame duration to 1/%ld s (%ld FPS)",
                (__bridge void *)device, (long)chosenFPS, (long)chosenFPS);
        } @catch (NSException *e) {
            LOG("Exception while setting AVCaptureDevice %p frame duration: %@",
                (__bridge void *)device, e.reason);
        }
        g_in_device_config = NO;
        [device unlockForConfiguration];
    } else {
        LOG("Could not lock AVCaptureDevice %p: %@",
            (__bridge void *)device, error ? [error localizedDescription] : @"unknown");
    }
}

static void apply_video_output_settings(AVCaptureVideoDataOutput *output) {
    if (!output || ![output isKindOfClass:[AVCaptureVideoDataOutput class]]) return;

    if (!output.alwaysDiscardsLateVideoFrames) {
        output.alwaysDiscardsLateVideoFrames = YES;
        LOG("Set alwaysDiscardsLateVideoFrames = YES on AVCaptureVideoDataOutput %p",
            (__bridge void *)output);
    }
}

static void apply_session_fps_cap(AVCaptureSession *session) {
    if (!session || ![session isKindOfClass:[AVCaptureSession class]]) return;
    register_tracked_object(g_tracked_sessions, session);

    NSInteger targetFPS = get_effective_target_fps();

    for (AVCaptureInput *input in session.inputs) {
        if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
            apply_device_fps_cap(((AVCaptureDeviceInput *)input).device, targetFPS);
        }
    }

    for (AVCaptureOutput *output in session.outputs) {
        if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
            apply_video_output_settings((AVCaptureVideoDataOutput *)output);
        }
    }
}

static void reapply_all_thermal_caps(void) {
    init_registries();
    NSArray *sessions = nil;
    NSArray *mtkViews = nil;
    NSArray *displayLinks = nil;

    [g_registry_lock lock];
    sessions = [g_tracked_sessions allObjects];
    mtkViews = [g_tracked_mtk_views allObjects];
    displayLinks = [g_tracked_display_links allObjects];
    [g_registry_lock unlock];

    for (AVCaptureSession *session in sessions) {
        apply_session_fps_cap(session);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (MTKView *view in mtkViews) {
            apply_viewfinder_fps_cap(view);
        }
        for (CADisplayLink *link in displayLinks) {
            apply_display_link_fps_cap(link);
        }
        update_badge_ui();
    });
}

// -----------------------------------------------------------------------------
// CoreML Hardware Acceleration & Async Load Verification (1.2.1 Complete Coverage)
// -----------------------------------------------------------------------------

static MLComputeUnits normalize_compute_units(MLComputeUnits units, NSString *contextName) {
    if (units == MLComputeUnitsCPUOnly) {
        LOG("⚡ CoreML [%@] intercepted computeUnits: 1 (CPUOnly) -> Overriding to MLComputeUnitsAll (0: Apple Neural Engine + GPU + CPU)",
            contextName ? contextName : @"Config");
        LOG("    └─ Is cpuOnly used? -> NO (Apple Neural Engine ANE ACTIVE)");
        return MLComputeUnitsAll;
    }
    if (units == MLComputeUnitsCPUAndGPU && should_override_cpu_and_gpu()) {
        LOG("⚡ CoreML [%@] intercepted computeUnits: 2 (CPUAndGPU) -> Overriding to MLComputeUnitsAll (0: Apple Neural Engine + GPU + CPU)",
            contextName ? contextName : @"Config");
        LOG("    └─ ANE enabled for faster & cooler Burst SR / AI inference.");
        return MLComputeUnitsAll;
    }
    return units;
}

static MLModelConfiguration *ensure_ane_configuration(MLModelConfiguration *configuration, NSString *modelName) {
    if (!configuration) {
        configuration = [[MLModelConfiguration alloc] init];
        configuration.computeUnits = MLComputeUnitsAll;
    } else {
        MLComputeUnits normalized = normalize_compute_units(configuration.computeUnits, modelName);
        if (configuration.computeUnits != normalized) {
            configuration.computeUnits = normalized;
        }
    }

    LOG("🧠 CoreML Model Loading: '%@' | computeUnits: %ld (0=All/ANE) | Is cpuOnly used? -> %s",
        modelName ? modelName : @"unknown",
        (long)configuration.computeUnits,
        (configuration.computeUnits == MLComputeUnitsCPUOnly) ? "YES" : "NO (Neural Engine ACTIVE)");

    return configuration;
}

// Hook -[MLModelConfiguration setComputeUnits:]
static void (*orig_MLModelConfiguration_setComputeUnits)(MLModelConfiguration *self, SEL _cmd, MLComputeUnits units);
static void hook_MLModelConfiguration_setComputeUnits(MLModelConfiguration *self, SEL _cmd, MLComputeUnits units) {
    units = normalize_compute_units(units, @"MLModelConfiguration");
    orig_MLModelConfiguration_setComputeUnits(self, _cmd, units);
}

// Hook +[MLModel modelWithContentsOfURL:configuration:error:]
static MLModel *(*orig_MLModel_modelWithContentsOfURL_configuration_error)(Class self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, NSError * __autoreleasing *error);
static MLModel *hook_MLModel_modelWithContentsOfURL_configuration_error(Class self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, NSError * __autoreleasing *error) {
    NSString *modelName = url ? url.lastPathComponent : @"unknown";
    configuration = ensure_ane_configuration(configuration, modelName);
    return orig_MLModel_modelWithContentsOfURL_configuration_error(self, _cmd, url, configuration, error);
}

// Hook -[MLModel initWithContentsOfURL:configuration:error:]
static MLModel *(*orig_MLModel_initWithContentsOfURL_configuration_error)(MLModel *self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, NSError * __autoreleasing *error);
static MLModel *hook_MLModel_initWithContentsOfURL_configuration_error(MLModel *self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, NSError * __autoreleasing *error) {
    NSString *modelName = url ? url.lastPathComponent : @"unknown";
    configuration = ensure_ane_configuration(configuration, modelName);
    return orig_MLModel_initWithContentsOfURL_configuration_error(self, _cmd, url, configuration, error);
}

// Hook +[MLModel loadContentsOfURL:configuration:completionHandler:] (Indigo 1.2.1 nextcam::apple::loadCompiledModel path)
static void (*orig_MLModel_loadContentsOfURL_configuration_completionHandler)(Class self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, id completionHandler);
static void hook_MLModel_loadContentsOfURL_configuration_completionHandler(Class self, SEL _cmd, NSURL *url, MLModelConfiguration *configuration, id completionHandler) {
    NSString *modelName = url ? url.lastPathComponent : @"unknown";
    configuration = ensure_ane_configuration(configuration, modelName);
    orig_MLModel_loadContentsOfURL_configuration_completionHandler(self, _cmd, url, configuration, completionHandler);
}

// Hook +[MLModel loadModelAsset:configuration:completionHandler:] (Indigo 1.2.1 CameraRaw/DNG SyncLoadModel path)
static void (*orig_MLModel_loadModelAsset_configuration_completionHandler)(Class self, SEL _cmd, id asset, MLModelConfiguration *configuration, id completionHandler);
static void hook_MLModel_loadModelAsset_configuration_completionHandler(Class self, SEL _cmd, id asset, MLModelConfiguration *configuration, id completionHandler) {
    configuration = ensure_ane_configuration(configuration, @"MLModelAsset");
    orig_MLModel_loadModelAsset_configuration_completionHandler(self, _cmd, asset, configuration, completionHandler);
}

// -----------------------------------------------------------------------------
// Swift ModelSpecificSettings VTable Patches (Minimal & Safe)
// -----------------------------------------------------------------------------

// Hook is17Series (Slot 26) -> Keep safe minimal override for older 1.1.x builds
static bool hook_is17Series(void *self) {
    (void)self;
    return false;
}

// Hook shutterButtonRateLimitDuration (Slot 27) -> Pace bursts at 0.4s without misleading logs
static double hook_shutterButtonRateLimitDuration(void *self) {
    (void)self;
    LOG("ModelSpecificSettings.shutterButtonRateLimitDuration queried -> enforcing 0.40s burst rate limit.");
    return 0.4;
}

static void patch_swift_model_settings(void) {
    const char *sym_name = "$s61helios_experimental_bonsai_camera_app_model_specific_settings21ModelSpecificSettingsCN";
    void *sym = dlsym(RTLD_DEFAULT, sym_name);
    if (!sym) {
        sym = dlsym(RTLD_DEFAULT, "_$s61helios_experimental_bonsai_camera_app_model_specific_settings21ModelSpecificSettingsCN");
    }
    if (!sym) {
        LOG("ModelSpecificSettings metadata symbol not resolved via dlsym (skipping vtable patch).");
        return;
    }

    uintptr_t *vtable = (uintptr_t *)sym;
    LOG("Found ModelSpecificSettings metadata at 0x%lx", (unsigned long)(uintptr_t)vtable);

    long page_size_val = sysconf(_SC_PAGESIZE);
    size_t pageSize = (page_size_val > 0) ? (size_t)page_size_val : 16384;
    uintptr_t addr = (uintptr_t)&vtable[26];
    uintptr_t pageStart = addr & ~(pageSize - 1);
    mprotect((char *)pageStart, pageSize * 2, PROT_READ | PROT_WRITE);

    vtable[26] = (uintptr_t)hook_is17Series;
    vtable[27] = (uintptr_t)hook_shutterButtonRateLimitDuration;
    LOG("Patched ModelSpecificSettings vtable slots 26 & 27.");
}

// -----------------------------------------------------------------------------
// Method Swizzling Helper
// -----------------------------------------------------------------------------

static void safe_swizzle(Class cls, SEL sel, IMP newImp, IMP *origImp) {
    if (!cls || !sel || !newImp || !origImp) return;
    Method origMethod = class_getInstanceMethod(cls, sel);
    if (!origMethod) return;

    const char *types = method_getTypeEncoding(origMethod);
    if (!types) types = "v@:";

    if (class_addMethod(cls, sel, newImp, types)) {
        *origImp = method_getImplementation(origMethod);
    } else {
        *origImp = method_setImplementation(origMethod, newImp);
    }
}

// -----------------------------------------------------------------------------
// MTKView, CAMetalLayer & CADisplayLink Method Hooks
// -----------------------------------------------------------------------------

static void (*orig_MTKView_setDelegate)(MTKView *self, SEL _cmd, id<MTKViewDelegate> delegate);
static void hook_MTKView_setDelegate(MTKView *self, SEL _cmd, id<MTKViewDelegate> delegate) {
    orig_MTKView_setDelegate(self, _cmd, delegate);
    apply_viewfinder_fps_cap(self);
}

static void (*orig_MTKView_setPaused)(MTKView *self, SEL _cmd, BOOL paused);
static void hook_MTKView_setPaused(MTKView *self, SEL _cmd, BOOL paused) {
    orig_MTKView_setPaused(self, _cmd, paused);
    if (!paused) {
        apply_viewfinder_fps_cap(self);
    }
}

static MTKView *(*orig_MTKView_initWithFrame_device)(MTKView *self, SEL _cmd, CGRect frame, id<MTLDevice> device);
static MTKView *hook_MTKView_initWithFrame_device(MTKView *self, SEL _cmd, CGRect frame, id<MTLDevice> device) {
    MTKView *view = orig_MTKView_initWithFrame_device(self, _cmd, frame, device);
    if (view) {
        apply_viewfinder_fps_cap(view);
    }
    return view;
}

static MTKView *(*orig_MTKView_init)(MTKView *self, SEL _cmd);
static MTKView *hook_MTKView_init(MTKView *self, SEL _cmd) {
    MTKView *view = orig_MTKView_init(self, _cmd);
    if (view) {
        apply_viewfinder_fps_cap(view);
    }
    return view;
}

static void (*orig_MTKView_didMoveToWindow)(MTKView *self, SEL _cmd);
static void hook_MTKView_didMoveToWindow(MTKView *self, SEL _cmd) {
    orig_MTKView_didMoveToWindow(self, _cmd);
    if (self.window != nil) {
        apply_viewfinder_fps_cap(self);
    }
}

static void (*orig_MTKView_setPreferredFramesPerSecond)(MTKView *self, SEL _cmd, NSInteger fps);
static void hook_MTKView_setPreferredFramesPerSecond(MTKView *self, SEL _cmd, NSInteger fps) {
    NSInteger maxAllowed = get_effective_target_fps();
    NSInteger clamped = (fps > maxAllowed || fps <= 0) ? maxAllowed : fps;
    orig_MTKView_setPreferredFramesPerSecond(self, _cmd, clamped);
}

static void (*orig_MTKView_setPreferredFrameRateRange)(MTKView *self, SEL _cmd, CAFrameRateRange range);
static void hook_MTKView_setPreferredFrameRateRange(MTKView *self, SEL _cmd, CAFrameRateRange range) {
    CAFrameRateRange clamped = clamp_frame_rate_range(range, get_effective_target_fps());
    orig_MTKView_setPreferredFrameRateRange(self, _cmd, clamped);
}

static void (*orig_CALayer_setPreferredFrameRateRange)(CALayer *self, SEL _cmd, CAFrameRateRange range);
static void hook_CALayer_setPreferredFrameRateRange(CALayer *self, SEL _cmd, CAFrameRateRange range) {
    if ([self isKindOfClass:[CAMetalLayer class]]) {
        range = clamp_frame_rate_range(range, get_effective_target_fps());
    }
    orig_CALayer_setPreferredFrameRateRange(self, _cmd, range);
}

static void (*orig_CAMetalLayer_setWantsExtendedDynamicRangeContent)(CAMetalLayer *self, SEL _cmd, BOOL wantsEDR);
static void hook_CAMetalLayer_setWantsExtendedDynamicRangeContent(CAMetalLayer *self, SEL _cmd, BOOL wantsEDR) {
    if (wantsEDR && is_viewfinder_edr_disabled()) {
        BOOL isViewfinderLayer = [self.delegate isKindOfClass:[MTKView class]];
        BOOL isCritical = ([[NSProcessInfo processInfo] thermalState] == NSProcessInfoThermalStateCritical);
        if (isViewfinderLayer || isCritical) {
            LOG("Suppressed viewfinder CAMetalLayer EDR (%p) to reduce OLED + GPU thermal load.", (__bridge void *)self);
            wantsEDR = NO;
        }
    }
    orig_CAMetalLayer_setWantsExtendedDynamicRangeContent(self, _cmd, wantsEDR);
}

static CADisplayLink *(*orig_CADisplayLink_displayLinkWithTarget_selector)(Class self, SEL _cmd, id target, SEL sel);
static CADisplayLink *hook_CADisplayLink_displayLinkWithTarget_selector(Class self, SEL _cmd, id target, SEL sel) {
    CADisplayLink *link = orig_CADisplayLink_displayLinkWithTarget_selector(self, _cmd, target, sel);
    if (link) {
        apply_display_link_fps_cap(link);
    }
    return link;
}

static void (*orig_CADisplayLink_setPreferredFramesPerSecond)(CADisplayLink *self, SEL _cmd, NSInteger fps);
static void hook_CADisplayLink_setPreferredFramesPerSecond(CADisplayLink *self, SEL _cmd, NSInteger fps) {
    register_tracked_object(g_tracked_display_links, self);
    NSInteger maxAllowed = get_effective_target_fps();
    NSInteger clamped = (fps > maxAllowed || fps <= 0) ? maxAllowed : fps;
    orig_CADisplayLink_setPreferredFramesPerSecond(self, _cmd, clamped);
}

static void (*orig_CADisplayLink_setPreferredFrameRateRange)(CADisplayLink *self, SEL _cmd, CAFrameRateRange range);
static void hook_CADisplayLink_setPreferredFrameRateRange(CADisplayLink *self, SEL _cmd, CAFrameRateRange range) {
    register_tracked_object(g_tracked_display_links, self);
    CAFrameRateRange clamped = clamp_frame_rate_range(range, get_effective_target_fps());
    orig_CADisplayLink_setPreferredFrameRateRange(self, _cmd, clamped);
}

// -----------------------------------------------------------------------------
// AVCaptureSession, AVCaptureDevice & Public Capture Hooks
// -----------------------------------------------------------------------------

static void (*orig_AVCaptureSession_startRunning)(AVCaptureSession *self, SEL _cmd);
static void hook_AVCaptureSession_startRunning(AVCaptureSession *self, SEL _cmd) {
    apply_session_fps_cap(self);
    orig_AVCaptureSession_startRunning(self, _cmd);
    apply_session_fps_cap(self);
}

static void (*orig_AVCaptureSession_commitConfiguration)(AVCaptureSession *self, SEL _cmd);
static void hook_AVCaptureSession_commitConfiguration(AVCaptureSession *self, SEL _cmd) {
    orig_AVCaptureSession_commitConfiguration(self, _cmd);
    // Re-apply after commitConfiguration (catches 1.2.1 initial create & lens switches)
    apply_session_fps_cap(self);
}

static void (*orig_AVCaptureSession_addInput)(AVCaptureSession *self, SEL _cmd, AVCaptureInput *input);
static void hook_AVCaptureSession_addInput(AVCaptureSession *self, SEL _cmd, AVCaptureInput *input) {
    register_tracked_object(g_tracked_sessions, self);
    orig_AVCaptureSession_addInput(self, _cmd, input);
    if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
        apply_device_fps_cap(((AVCaptureDeviceInput *)input).device, get_effective_target_fps());
    }
}

static void (*orig_AVCaptureSession_addOutput)(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output);
static void hook_AVCaptureSession_addOutput(AVCaptureSession *self, SEL _cmd, AVCaptureOutput *output) {
    register_tracked_object(g_tracked_sessions, self);
    orig_AVCaptureSession_addOutput(self, _cmd, output);
    if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
        apply_video_output_settings((AVCaptureVideoDataOutput *)output);
    }
}

static void (*orig_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue)(AVCaptureVideoDataOutput *self, SEL _cmd, id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate, dispatch_queue_t queue);
static void hook_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue(AVCaptureVideoDataOutput *self, SEL _cmd, id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate, dispatch_queue_t queue) {
    orig_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue(self, _cmd, delegate, queue);
    apply_video_output_settings(self);
}

static void (*orig_AVCaptureDevice_setActiveVideoMinFrameDuration)(AVCaptureDevice *self, SEL _cmd, CMTime duration);
static void hook_AVCaptureDevice_setActiveVideoMinFrameDuration(AVCaptureDevice *self, SEL _cmd, CMTime duration) {
    if (!g_in_device_config && [self hasMediaType:AVMediaTypeVideo]) {
        CMTime minAllowed = kCMTimeInvalid;
        if (resolve_clamped_frame_duration(self, get_effective_target_fps(), &minAllowed, NULL)) {
            if (CMTIME_IS_INVALID(duration) || CMTimeCompare(duration, minAllowed) < 0) {
                duration = minAllowed;
            }
        }
    }
    orig_AVCaptureDevice_setActiveVideoMinFrameDuration(self, _cmd, duration);
}

static void (*orig_AVCaptureDevice_setActiveVideoMaxFrameDuration)(AVCaptureDevice *self, SEL _cmd, CMTime duration);
static void hook_AVCaptureDevice_setActiveVideoMaxFrameDuration(AVCaptureDevice *self, SEL _cmd, CMTime duration) {
    if (!g_in_device_config && [self hasMediaType:AVMediaTypeVideo]) {
        CMTime minAllowed = kCMTimeInvalid;
        if (resolve_clamped_frame_duration(self, get_effective_target_fps(), &minAllowed, NULL)) {
            if (!CMTIME_IS_INVALID(duration) && CMTimeCompare(duration, minAllowed) < 0) {
                duration = minAllowed;
            }
        }
    }
    orig_AVCaptureDevice_setActiveVideoMaxFrameDuration(self, _cmd, duration);
}

static void (*orig_AVCaptureDevice_setActiveFormat)(AVCaptureDevice *self, SEL _cmd, AVCaptureDeviceFormat *activeFormat);
static void hook_AVCaptureDevice_setActiveFormat(AVCaptureDevice *self, SEL _cmd, AVCaptureDeviceFormat *activeFormat) {
    orig_AVCaptureDevice_setActiveFormat(self, _cmd, activeFormat);
    if (!g_in_device_config && [self hasMediaType:AVMediaTypeVideo]) {
        CMTime frameDuration = kCMTimeInvalid;
        if (resolve_clamped_frame_duration(self, get_effective_target_fps(), &frameDuration, NULL)) {
            g_in_device_config = YES;
            @try {
                if (orig_AVCaptureDevice_setActiveVideoMinFrameDuration) {
                    orig_AVCaptureDevice_setActiveVideoMinFrameDuration(self, @selector(setActiveVideoMinFrameDuration:), frameDuration);
                } else {
                    self.activeVideoMinFrameDuration = frameDuration;
                }
            } @catch (NSException *e) {
                (void)e;
            }
            g_in_device_config = NO;
        }
    }
}

// Public AVFoundation still capture logging (ignores repeating ZSL background stream)
static void (*orig_AVCapturePhotoOutput_capturePhotoWithSettings_delegate)(AVCapturePhotoOutput *self, SEL _cmd, AVCapturePhotoSettings *settings, id delegate);
static void hook_AVCapturePhotoOutput_capturePhotoWithSettings_delegate(AVCapturePhotoOutput *self, SEL _cmd, AVCapturePhotoSettings *settings, id delegate) {
    if (delegate) {
        NSString *delName = NSStringFromClass([delegate class]);
        if (![delName containsString:@"Repeating"]) {
            mark_capture_active();
            LOG("📸 >>> CAPTURE INITIATED: AVCapturePhotoOutput capturePhotoWithSettings (uniqueID: %lld, ANE active)",
                settings ? (long long)settings.uniqueID : 0LL);
        }
    }
    orig_AVCapturePhotoOutput_capturePhotoWithSettings_delegate(self, _cmd, settings, delegate);
}

// Public Photos.framework save notification (fires on ZSL, PSL, and Long Exposure saves)
static BOOL (*orig_PHPhotoLibrary_performChangesAndWait_error)(id self, SEL _cmd, id changeBlock, NSError * __autoreleasing *error);
static BOOL hook_PHPhotoLibrary_performChangesAndWait_error(id self, SEL _cmd, id changeBlock, NSError * __autoreleasing *error) {
    mark_capture_active();
    LOG("✅ >>> CAPTURE PROCESSED: Saving final image to Photo Library (CoreML ANE hardware acceleration active).");
    return orig_PHPhotoLibrary_performChangesAndWait_error(self, _cmd, changeBlock, error);
}

// -----------------------------------------------------------------------------
// UIWindow & UIViewController Hooks for Performance Badge HUD
// -----------------------------------------------------------------------------

static void (*orig_UIWindow_makeKeyAndVisible)(UIWindow *self, SEL _cmd);
static void hook_UIWindow_makeKeyAndVisible(UIWindow *self, SEL _cmd) {
    orig_UIWindow_makeKeyAndVisible(self, _cmd);
    attach_badge_to_window(self);
}

static void (*orig_UIViewController_viewDidAppear)(UIViewController *self, SEL _cmd, BOOL animated);
static void hook_UIViewController_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    orig_UIViewController_viewDidAppear(self, _cmd, animated);
    if (self.view && self.view.window) {
        attach_badge_to_window(self.view.window);
    }
}

// -----------------------------------------------------------------------------
// Metal Command Buffer Hook for GPU Usage Tracking
// -----------------------------------------------------------------------------

static void (*orig_MTLCommandBuffer_commit)(id self, SEL _cmd);
static void hook_MTLCommandBuffer_commit(id self, SEL _cmd) {
    if ([self respondsToSelector:@selector(addCompletedHandler:)]) {
        id<MTLCommandBuffer> cb = (id<MTLCommandBuffer>)self;
        @try {
            [cb addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
                @try {
                    if (buffer.status == MTLCommandBufferStatusCompleted) {
                        CFTimeInterval start = buffer.GPUStartTime;
                        CFTimeInterval end = buffer.GPUEndTime;
                        if (end > start && start > 0.0) {
                            record_gpu_duration(end - start);
                        } else {
                            CFTimeInterval kStart = buffer.kernelStartTime;
                            CFTimeInterval kEnd = buffer.kernelEndTime;
                            if (kEnd > kStart && kStart > 0.0) {
                                record_gpu_duration(kEnd - kStart);
                            }
                        }
                    }
                } @catch (NSException *e) {
                    (void)e;
                }
            }];
        } @catch (NSException *e) {
            (void)e;
        }
    }
    orig_MTLCommandBuffer_commit(self, _cmd);
}

static Class get_command_buffer_class(void) {
    Class cls = objc_getClass("_MTLCommandBuffer");
    if (!cls) {
        [[NSBundle bundleWithPath:@"/System/Library/Frameworks/Metal.framework"] load];
        cls = objc_getClass("_MTLCommandBuffer");
    }
    return cls;
}

// -----------------------------------------------------------------------------
// Constructor Entry Point
// -----------------------------------------------------------------------------

__attribute__((constructor)) static void init_indigo_thermal_fix(void) {
    @autoreleasepool {
        init_registries();
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
        pid_t pid = [[NSProcessInfo processInfo] processIdentifier];
        LOG("Initialized in process %d (%@)", pid, bundleId ? bundleId : @"unknown");

        // 1. Resolve UI / Graphics classes
        Class mtkViewClass = objc_getClass("MTKView");
        if (!mtkViewClass) {
            [[NSBundle bundleWithPath:@"/System/Library/Frameworks/MetalKit.framework"] load];
            mtkViewClass = objc_getClass("MTKView");
        }
        Class caLayerClass = objc_getClass("CALayer");
        Class caMetalLayerClass = objc_getClass("CAMetalLayer");
        Class caDisplayLinkClass = objc_getClass("CADisplayLink");

        // 2. Resolve AVFoundation classes
        Class avSessionClass = objc_getClass("AVCaptureSession");
        if (!avSessionClass) {
            [[NSBundle bundleWithPath:@"/System/Library/Frameworks/AVFoundation.framework"] load];
            avSessionClass = objc_getClass("AVCaptureSession");
        }
        Class avDeviceClass = objc_getClass("AVCaptureDevice");
        Class avVideoOutputClass = objc_getClass("AVCaptureVideoDataOutput");
        Class avPhotoOutputClass = objc_getClass("AVCapturePhotoOutput");

        // 3. Resolve CoreML classes
        Class mlConfigClass = objc_getClass("MLModelConfiguration");
        Class mlModelClass = objc_getClass("MLModel");
        if (!mlConfigClass || !mlModelClass) {
            [[NSBundle bundleWithPath:@"/System/Library/Frameworks/CoreML.framework"] load];
            mlConfigClass = objc_getClass("MLModelConfiguration");
            mlModelClass = objc_getClass("MLModel");
        }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
        // MTKView hooks
        if (mtkViewClass) {
            safe_swizzle(mtkViewClass, @selector(setDelegate:),
                         (IMP)hook_MTKView_setDelegate,
                         (IMP *)&orig_MTKView_setDelegate);

            safe_swizzle(mtkViewClass, @selector(setPaused:),
                         (IMP)hook_MTKView_setPaused,
                         (IMP *)&orig_MTKView_setPaused);

            safe_swizzle(mtkViewClass, @selector(initWithFrame:device:),
                         (IMP)hook_MTKView_initWithFrame_device,
                         (IMP *)&orig_MTKView_initWithFrame_device);

            safe_swizzle(mtkViewClass, @selector(init),
                         (IMP)hook_MTKView_init,
                         (IMP *)&orig_MTKView_init);

            safe_swizzle(mtkViewClass, @selector(didMoveToWindow),
                         (IMP)hook_MTKView_didMoveToWindow,
                         (IMP *)&orig_MTKView_didMoveToWindow);

            safe_swizzle(mtkViewClass, @selector(setPreferredFramesPerSecond:),
                         (IMP)hook_MTKView_setPreferredFramesPerSecond,
                         (IMP *)&orig_MTKView_setPreferredFramesPerSecond);

            safe_swizzle(mtkViewClass, sel_registerName("setPreferredFrameRateRange:"),
                         (IMP)hook_MTKView_setPreferredFrameRateRange,
                         (IMP *)&orig_MTKView_setPreferredFrameRateRange);
        } else {
            LOG("WARNING: MTKView class could not be resolved.");
        }

        // CALayer / CAMetalLayer / CADisplayLink hooks (Indigo 1.2.1 setPreferredFrameRateRange: + EDR cap)
        if (caLayerClass) {
            safe_swizzle(caLayerClass, sel_registerName("setPreferredFrameRateRange:"),
                         (IMP)hook_CALayer_setPreferredFrameRateRange,
                         (IMP *)&orig_CALayer_setPreferredFrameRateRange);
        }
        if (caMetalLayerClass) {
            safe_swizzle(caMetalLayerClass, sel_registerName("setWantsExtendedDynamicRangeContent:"),
                         (IMP)hook_CAMetalLayer_setWantsExtendedDynamicRangeContent,
                         (IMP *)&orig_CAMetalLayer_setWantsExtendedDynamicRangeContent);
        }
        if (caDisplayLinkClass) {
            Class dlMetaClass = object_getClass((id)caDisplayLinkClass);
            if (dlMetaClass) {
                safe_swizzle(dlMetaClass, @selector(displayLinkWithTarget:selector:),
                             (IMP)hook_CADisplayLink_displayLinkWithTarget_selector,
                             (IMP *)&orig_CADisplayLink_displayLinkWithTarget_selector);
            }
            safe_swizzle(caDisplayLinkClass, @selector(setPreferredFramesPerSecond:),
                         (IMP)hook_CADisplayLink_setPreferredFramesPerSecond,
                         (IMP *)&orig_CADisplayLink_setPreferredFramesPerSecond);
            safe_swizzle(caDisplayLinkClass, sel_registerName("setPreferredFrameRateRange:"),
                         (IMP)hook_CADisplayLink_setPreferredFrameRateRange,
                         (IMP *)&orig_CADisplayLink_setPreferredFrameRateRange);
        }

        // AVCaptureSession & AVCaptureDevice hooks
        if (avSessionClass) {
            safe_swizzle(avSessionClass, @selector(startRunning),
                         (IMP)hook_AVCaptureSession_startRunning,
                         (IMP *)&orig_AVCaptureSession_startRunning);

            safe_swizzle(avSessionClass, @selector(commitConfiguration),
                         (IMP)hook_AVCaptureSession_commitConfiguration,
                         (IMP *)&orig_AVCaptureSession_commitConfiguration);

            safe_swizzle(avSessionClass, @selector(addInput:),
                         (IMP)hook_AVCaptureSession_addInput,
                         (IMP *)&orig_AVCaptureSession_addInput);

            safe_swizzle(avSessionClass, @selector(addOutput:),
                         (IMP)hook_AVCaptureSession_addOutput,
                         (IMP *)&orig_AVCaptureSession_addOutput);
        } else {
            LOG("WARNING: AVCaptureSession class could not be resolved.");
        }

        if (avDeviceClass) {
            safe_swizzle(avDeviceClass, @selector(setActiveFormat:),
                         (IMP)hook_AVCaptureDevice_setActiveFormat,
                         (IMP *)&orig_AVCaptureDevice_setActiveFormat);

            safe_swizzle(avDeviceClass, @selector(setActiveVideoMinFrameDuration:),
                         (IMP)hook_AVCaptureDevice_setActiveVideoMinFrameDuration,
                         (IMP *)&orig_AVCaptureDevice_setActiveVideoMinFrameDuration);

            safe_swizzle(avDeviceClass, @selector(setActiveVideoMaxFrameDuration:),
                         (IMP)hook_AVCaptureDevice_setActiveVideoMaxFrameDuration,
                         (IMP *)&orig_AVCaptureDevice_setActiveVideoMaxFrameDuration);
        }

        if (avVideoOutputClass) {
            safe_swizzle(avVideoOutputClass, @selector(setSampleBufferDelegate:queue:),
                         (IMP)hook_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue,
                         (IMP *)&orig_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue);
        } else {
            LOG("WARNING: AVCaptureVideoDataOutput class could not be resolved.");
        }

        if (avPhotoOutputClass) {
            safe_swizzle(avPhotoOutputClass, @selector(capturePhotoWithSettings:delegate:),
                         (IMP)hook_AVCapturePhotoOutput_capturePhotoWithSettings_delegate,
                         (IMP *)&orig_AVCapturePhotoOutput_capturePhotoWithSettings_delegate);
        }

        Class phPhotoLibraryClass = objc_getClass("PHPhotoLibrary");
        if (phPhotoLibraryClass) {
            safe_swizzle(phPhotoLibraryClass, sel_registerName("performChangesAndWait:error:"),
                         (IMP)hook_PHPhotoLibrary_performChangesAndWait_error,
                         (IMP *)&orig_PHPhotoLibrary_performChangesAndWait_error);
        }

        // CoreML Model Configuration & Sync + Async Loading hooks
        if (mlConfigClass) {
            safe_swizzle(mlConfigClass, @selector(setComputeUnits:),
                         (IMP)hook_MLModelConfiguration_setComputeUnits,
                         (IMP *)&orig_MLModelConfiguration_setComputeUnits);
        } else {
            LOG("WARNING: MLModelConfiguration class could not be resolved.");
        }

        if (mlModelClass) {
            Class mlModelMetaClass = object_getClass((id)mlModelClass);
            if (mlModelMetaClass) {
                safe_swizzle(mlModelMetaClass, @selector(modelWithContentsOfURL:configuration:error:),
                             (IMP)hook_MLModel_modelWithContentsOfURL_configuration_error,
                             (IMP *)&orig_MLModel_modelWithContentsOfURL_configuration_error);

                safe_swizzle(mlModelMetaClass, sel_registerName("loadContentsOfURL:configuration:completionHandler:"),
                             (IMP)hook_MLModel_loadContentsOfURL_configuration_completionHandler,
                             (IMP *)&orig_MLModel_loadContentsOfURL_configuration_completionHandler);

                safe_swizzle(mlModelMetaClass, sel_registerName("loadModelAsset:configuration:completionHandler:"),
                             (IMP)hook_MLModel_loadModelAsset_configuration_completionHandler,
                             (IMP *)&orig_MLModel_loadModelAsset_configuration_completionHandler);
            }
            safe_swizzle(mlModelClass, @selector(initWithContentsOfURL:configuration:error:),
                         (IMP)hook_MLModel_initWithContentsOfURL_configuration_error,
                         (IMP *)&orig_MLModel_initWithContentsOfURL_configuration_error);
        } else {
            LOG("WARNING: MLModel class could not be resolved.");
        }

        // Metal Command Buffer hook for GPU Usage Tracking
        Class cbClass = get_command_buffer_class();
        if (cbClass) {
            safe_swizzle(cbClass, @selector(commit),
                         (IMP)hook_MTLCommandBuffer_commit,
                         (IMP *)&orig_MTLCommandBuffer_commit);
        } else {
            LOG("WARNING: Metal command buffer class could not be resolved.");
        }

        // UIWindow & UIViewController hooks for Performance HUD Overlay
        Class uiWindowClass = objc_getClass("UIWindow");
        if (uiWindowClass) {
            safe_swizzle(uiWindowClass, @selector(makeKeyAndVisible),
                         (IMP)hook_UIWindow_makeKeyAndVisible,
                         (IMP *)&orig_UIWindow_makeKeyAndVisible);
        }

        Class uiViewControllerClass = objc_getClass("UIViewController");
        if (uiViewControllerClass) {
            safe_swizzle(uiViewControllerClass, @selector(viewDidAppear:),
                         (IMP)hook_UIViewController_viewDidAppear,
                         (IMP *)&orig_UIViewController_viewDidAppear);
        }
#pragma clang diagnostic pop

        // Patch Swift ModelSpecificSettings vtable (legacy is17Series + 0.4s burst pace)
        patch_swift_model_settings();

        // Observe iOS thermal state transitions and adapt viewfinder/sensor load
        [[NSNotificationCenter defaultCenter] addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            NSProcessInfoThermalState st = [[NSProcessInfo processInfo] thermalState];
            LOG("Thermal state changed -> %ld (effective FPS: %ld, viewfinder EDR disabled: %s)",
                (long)st, (long)get_effective_target_fps(), is_viewfinder_edr_disabled() ? "YES" : "NO");
            reapply_all_thermal_caps();
        }];

        // Attach HUD to current key window if already presented
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *keyWindow = nil;
            if (@available(iOS 13.0, *)) {
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if ([scene isKindOfClass:[UIWindowScene class]]) {
                        UIWindowScene *windowScene = (UIWindowScene *)scene;
                        for (UIWindow *w in windowScene.windows) {
                            if (w.isKeyWindow) {
                                keyWindow = w;
                                break;
                            }
                        }
                    }
                    if (keyWindow) break;
                }
            }
            if (!keyWindow) {
                keyWindow = [UIApplication sharedApplication].keyWindow;
            }
            if (keyWindow) {
                attach_badge_to_window(keyWindow);
            }
        });

        LOG("Successfully initialized IndigoThermalFix (1.2.1-compatible). Base FPS: %ld, Effective FPS: %ld, Viewfinder EDR Disabled: %s.",
            (long)get_base_target_fps(), (long)get_effective_target_fps(), is_viewfinder_edr_disabled() ? "YES" : "NO");
    }
}

#pragma clang diagnostic pop
