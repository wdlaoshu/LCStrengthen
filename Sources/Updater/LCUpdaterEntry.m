// LCAppUpdater — floating-button preference, legacy cleanup, and fallback gesture.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterEntry.h"
#import "LCUpdaterCore.h"
#import "LCUpdaterModel.h"
#import "LCUpdaterUI.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

NSString * const LCUpdaterShowFloatingButtonDefaultsKey = @"LCAppUpdaterShowFloatingButton";

static NSString * const LCUpdaterLegacyEntryBundleIdentifier = @"com.lcappupdater.entry";
static NSString * const LCUpdaterLegacyEntryFolderName = @"LCAppUpdater.app";
static NSString * const LCUpdaterLegacyEntryDataUUID = @"LCAppUpdaterData";

static BOOL LCUpdaterIsLegacyEntryIdentifier(id value) {
    NSString *text = LCSafeString(value);
    if (text.length == 0) {
        return NO;
    }
    if ([text caseInsensitiveCompare:LCUpdaterLegacyEntryBundleIdentifier] == NSOrderedSame) {
        return YES;
    }
    if ([text caseInsensitiveCompare:LCUpdaterLegacyEntryFolderName] == NSOrderedSame) {
        return YES;
    }
    NSString *last = text.lastPathComponent;
    return last.length && [last caseInsensitiveCompare:LCUpdaterLegacyEntryFolderName] == NSOrderedSame;
}

void LCUpdaterClearLegacyFloatingButtonPreference(void) {
    // Delete the stale key so no old NO can ever take effect again.
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:LCUpdaterShowFloatingButtonDefaultsKey];
}

void LCUpdaterRemoveLegacyEntryApp(void) {
    NSString *home = LCUpdaterHomePath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundlePath = [[home stringByAppendingPathComponent:@"Documents/Applications"]
        stringByAppendingPathComponent:LCUpdaterLegacyEntryFolderName];
    NSString *dataPath = [[home stringByAppendingPathComponent:@"Documents/Data/Application"]
        stringByAppendingPathComponent:LCUpdaterLegacyEntryDataUUID];
    [fm removeItemAtPath:bundlePath error:nil];
    [fm removeItemAtPath:dataPath error:nil];
}

void LCUpdaterClearStaleEntrySelection(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (LCUpdaterIsLegacyEntryIdentifier([defaults stringForKey:@"selected"])) {
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults removeObjectForKey:@"launchAppUrlScheme"];
    }
}

// ---------------------------------------------------------------------------
// Fallback entry: long-press LiveContainer's bottom bar to reopen the plugin.
//
// Why two mechanisms exist (user-confirmed on device: long-press did nothing):
//  1. UITabBar recognizer (original): only works if LC's host UI actually uses
//     a UITabBar. If LC uses a SwiftUI TabView or a custom bottom bar there is
//     no UITabBar instance to attach to, so nothing was ever attached.
//  2. Window-level recognizer (new, 1.3.0): attached to each normal UIWindow.
//     Its delegate only lets it begin when the touch is inside the bottom
//     ~100pt band (the tab-bar band — LC's app grid sits above it), so it works
//     whatever the bottom bar is made of. cancelsTouchesInView = NO and the
//     delegate allows simultaneous recognition, so the tab bar's own touches
//     still work; the handler only fires once, on Began.
// Recovery if both fail: the floating button is the primary entry; if it was
// turned off too, delete LCAppUpdater.dylib from Documents/Tweaks and
// re-import it — the button defaults back to ON (see README, Troubleshooting).
// ---------------------------------------------------------------------------

static BOOL LCUpdaterFallbackTabBarFoundValue = NO;
static BOOL LCUpdaterFallbackWindowAttachedValue = NO;
static NSTimeInterval LCUpdaterFallbackLastAttachTime = 0;

BOOL LCUpdaterFallbackTabBarFound(void) { return LCUpdaterFallbackTabBarFoundValue; }
BOOL LCUpdaterFallbackWindowAttached(void) { return LCUpdaterFallbackWindowAttachedValue; }

@interface LCUpdaterTabBarFallback : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)sharedFallback;
+ (void)handleLongPress:(UILongPressGestureRecognizer *)hold;
+ (void)handleWindowLongPress:(UILongPressGestureRecognizer *)hold;
@end

@implementation LCUpdaterTabBarFallback
+ (instancetype)sharedFallback {
    static LCUpdaterTabBarFallback *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[LCUpdaterTabBarFallback alloc] init]; });
    return instance;
}
+ (void)handleLongPress:(UILongPressGestureRecognizer *)hold {
    if (hold.state != UIGestureRecognizerStateBegan || !LCUpdaterIsHostUI()) {
        return;
    }
    [[LCUpdaterUI sharedUI] presentManager];
}
+ (void)handleWindowLongPress:(UILongPressGestureRecognizer *)hold {
    if (hold.state != UIGestureRecognizerStateBegan || !LCUpdaterIsHostUI()) {
        return;
    }
    UIView *view = hold.view;
    if (![view isKindOfClass:[UIWindow class]]) {
        return;
    }
    // Bottom ~100pt band only: the tab-bar band. Anything higher is app
    // content and must never open the plugin.
    CGPoint point = [hold locationInView:view];
    if (point.y < CGRectGetHeight(view.bounds) - 100.0) {
        return;
    }
    [[LCUpdaterUI sharedUI] presentManager];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // Let the tab bar's own tap/long-press handling run alongside ours;
    // otherwise the tab item can swallow the touch and this never fires.
    (void)gestureRecognizer; (void)otherGestureRecognizer;
    return YES;
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if ([gestureRecognizer.view isKindOfClass:[UIWindow class]] &&
        [gestureRecognizer isKindOfClass:[UILongPressGestureRecognizer class]]) {
        CGPoint point = [(UILongPressGestureRecognizer *)gestureRecognizer locationInView:gestureRecognizer.view];
        // Reject early so a long-press on app content never even begins.
        return point.y >= CGRectGetHeight(gestureRecognizer.view.bounds) - 100.0;
    }
    return YES;
}
@end

static void LCAttachLongPressToTabBar(UIView *view) {
    if (!view) {
        return;
    }
    if ([view isKindOfClass:[UITabBar class]]) {
        static const void *kFlag = &kFlag;
        if (!objc_getAssociatedObject(view, kFlag)) {
            UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:[LCUpdaterTabBarFallback class] action:@selector(handleLongPress:)];
            hold.minimumPressDuration = 0.65;
            hold.cancelsTouchesInView = NO;
            hold.delegate = [LCUpdaterTabBarFallback sharedFallback];
            [view addGestureRecognizer:hold];
            objc_setAssociatedObject(view, kFlag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        LCUpdaterFallbackTabBarFoundValue = YES;
    }
    for (UIView *child in view.subviews) {
        LCAttachLongPressToTabBar(child);
    }
}

static void LCAttachWindowFallbackToWindow(UIWindow *window) {
    static const void *kWindowFlag = &kWindowFlag;
    if (objc_getAssociatedObject(window, kWindowFlag)) {
        LCUpdaterFallbackWindowAttachedValue = YES;
        return;
    }
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:[LCUpdaterTabBarFallback class] action:@selector(handleWindowLongPress:)];
    hold.minimumPressDuration = 0.65;
    hold.cancelsTouchesInView = NO;
    hold.delegate = [LCUpdaterTabBarFallback sharedFallback];
    [window addGestureRecognizer:hold];
    objc_setAssociatedObject(window, kWindowFlag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LCUpdaterFallbackWindowAttachedValue = YES;
}

void LCUpdaterAttachFallbackGestures(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCUpdaterAttachFallbackGestures();
        });
        return;
    }
    // Throttle: this is now also called from the overlay visibility path,
    // which runs often. Re-scanning more than once every 2s buys nothing —
    // a tab bar that appears later is picked up on the next call after the
    // window, and the associated-object flags prevent duplicate recognizers.
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - LCUpdaterFallbackLastAttachTime < 2.0) {
        return;
    }
    LCUpdaterFallbackLastAttachTime = now;
    UIWindowScene *scene = LCUpdaterActiveScene();
    if (!scene) {
        return;
    }
    for (UIWindow *window in scene.windows) {
        if (window.hidden || window.windowLevel != UIWindowLevelNormal) {
            continue;
        }
        LCAttachWindowFallbackToWindow(window);
        LCAttachLongPressToTabBar(window);
    }
}
