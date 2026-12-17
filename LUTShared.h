// Shared by IndigoLUT.m and IndigoLUTPreview.m: the embedded LUT and the draggable on-screen button.
// Each file first defines LUT_BUTTON_CLASS (two loaded dylibs must not share a class name), LUT_KEY and LUT_ROW.
#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach-o/getsect.h>
#import <mach-o/ldsyms.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import "lut_core.h"

#define LOG(fmt, ...) NSLog(@"[IndigoLUT] " fmt, ##__VA_ARGS__)
#define LUT_CHANGED_NOTE @"IndigoLUTChanged"

// The original is stored before the swap: another thread may enter the hook the moment it is installed.
static inline BOOL lut_hook(Class cls, SEL sel, IMP hook, IMP *orig) {
    Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!method) {
        LOG("%@ not found, not hooked", NSStringFromSelector(sel));
        return NO;
    }
    *orig = method_getImplementation(method);
    method_setImplementation(method, hook);
    return YES;
}
#define LUT_HOOK(cls, sel, name) lut_hook(cls, sel, (IMP)hook_##name, (IMP *)&orig_##name)

// LUT.cube is linked into each dylib as the __TEXT,__lut section. NULL if it is missing or not usable.
static inline const Lut3D *lut_shared(void) {
    static Lut3D lut;
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unsigned long size = 0;
        const uint8_t *text = getsectiondata(&_mh_dylib_header, "__TEXT", "__lut", &size);
        ok = text && lut_parse((const char *)text, size, &lut);
        LOG("Embedded LUT: %@", ok ? [NSString stringWithFormat:@"size %d", lut.n] : @"MISSING OR INVALID");
    });
    return ok ? &lut : NULL;
}

@interface LUT_BUTTON_CLASS : UIButton
@end

static LUT_BUTTON_CLASS *g_button;  // main thread only

// Each dylib provides these two.
static NSString *lut_button_title(UIColor **color);
static void lut_button_tapped(void);

static inline void lut_refresh_button(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIColor *color = nil;
        NSString *title = lut_button_title(&color);
        [g_button setTitle:title forState:UIControlStateNormal];
        g_button.backgroundColor = [color colorWithAlphaComponent:0.75];
    });
}

static inline CGPoint lut_clamp(CGPoint center, CGSize size, CGRect area) {
    CGFloat halfW = size.width / 2, halfH = size.height / 2;
    return CGPointMake(MIN(MAX(center.x, halfW), MAX(area.size.width - halfW, halfW)),
                       MIN(MAX(center.y, halfH), MAX(area.size.height - halfH, halfH)));
}

@implementation LUT_BUTTON_CLASS
- (void)tapped {
    lut_button_tapped();
    lut_refresh_button();
}
- (void)dragged:(UIPanGestureRecognizer *)pan {
    CGPoint move = [pan translationInView:self.superview];
    [pan setTranslation:CGPointZero inView:self.superview];
    self.center = lut_clamp(CGPointMake(self.center.x + move.x, self.center.y + move.y), self.bounds.size, self.superview.bounds);
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(self.center) forKey:LUT_KEY @"Center"];
    }
}
@end

static inline void lut_show_button(UIWindow *window) {
    if (!window || window.windowLevel != UIWindowLevelNormal) return;  // not keyboards or alerts
    if (!g_button) {
        g_button = [LUT_BUTTON_CLASS buttonWithType:UIButtonTypeCustom];
        g_button.frame = CGRectMake(0, 0, 92, 44);
        g_button.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        g_button.titleLabel.adjustsFontSizeToFitWidth = YES;
        g_button.layer.cornerRadius = 10;
        g_button.layer.borderWidth = 0.5;
        g_button.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.4].CGColor;
        [g_button addTarget:g_button action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
        [g_button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:g_button action:@selector(dragged:)]];
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:LUT_KEY @"Center"];
        g_button.center = saved ? CGPointFromString(saved)
                                : CGPointMake(54, window.bounds.size.height * 0.42 + LUT_ROW * 52);
        lut_refresh_button();
    }
    if (g_button.superview != window) [window addSubview:g_button];
    g_button.center = lut_clamp(g_button.center, g_button.bounds.size, window.bounds);
    [window bringSubviewToFront:g_button];
}

// Every screen that appears puts the button back on top.
static void (*orig_viewDidAppear)(UIViewController *self, SEL _cmd, BOOL animated);
static void hook_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    orig_viewDidAppear(self, _cmd, animated);
    lut_show_button(self.viewIfLoaded.window);
}

// Two independent triggers, so the button does not depend on how the app builds its screens.
static inline void lut_install_button(void) {
    LUT_HOOK(UIViewController.class, @selector(viewDidAppear:), viewDidAppear);
    [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        lut_show_button(note.object);
    }];
}
