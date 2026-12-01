//
//  LCStrengthen / switcher module
//  LiveContainer / Gnoix 多任务侧边栏切换器（合并自 LCSwitcher 1.4.11）
//  只保留 LCSwitcher 前缀，和 LG* 网格模块互不冲突。
//

#import "LCSwitcher.h"
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <signal.h>
#import <unistd.h>
#import <CommonCrypto/CommonDigest.h>
#import <mach-o/loader.h>
#import <mach/machine.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

// 由 build.sh 通过 -DLCSTRENGTHEN_VERSION 注入；未注入时使用这里的兜底值。
// 合并后两个模块共用一个版本号，设置页显示的也是它。
#ifndef LCSTRENGTHEN_VERSION
#define LCSTRENGTHEN_VERSION "1.0.0"
#endif
static NSString *const LCSwitcherVersionString = @LCSTRENGTHEN_VERSION;
static NSString *const LCSwitcherMultitaskFullscreenKey = @"LCSwitcher_MultitaskTrueFullscreen";
static NSTimeInterval gLCFullscreenSyncAt = 0.0;

static BOOL LCLoadPersistedMultitaskFullscreen(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:LCSwitcherMultitaskFullscreenKey];
}

static void LCSavePersistedMultitaskFullscreen(BOOL enabled) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:LCSwitcherMultitaskFullscreenKey];
    [defaults synchronize];
}

static NSString *const LCSwitcherMultitaskBlocklistKey = @"LCSwitcher_MultitaskBlocklist";
static NSString *const LCSwitcherMultitaskBlocklistDidChangeNotification = @"LCSwitcherMultitaskBlocklistDidChangeNotification";

static NSUserDefaults *LCBlocklistSharedDefaults(void) {
    Class shared = NSClassFromString(@"LCSharedUtils");
    if (shared && [shared respondsToSelector:NSSelectorFromString(@"appGroupID")]) {
        NSString *gid = [shared performSelector:NSSelectorFromString(@"appGroupID")];
        if ([gid isKindOfClass:[NSString class]] && gid.length) {
            return [[NSUserDefaults alloc] initWithSuiteName:gid];
        }
    }
    return [[NSUserDefaults alloc] initWithSuiteName:@"group.com.kdt.livecontainer.shared"];
}

static NSMutableDictionary<NSString *, NSNumber *> *LCBlocklistMap(void) {
    NSMutableDictionary<NSString *, NSNumber *> *map = [NSMutableDictionary dictionary];
    id standard = [[NSUserDefaults standardUserDefaults] dictionaryForKey:LCSwitcherMultitaskBlocklistKey];
    if ([standard isKindOfClass:[NSDictionary class]]) [map addEntriesFromDictionary:standard];
    // Guest 进程读不到宿主的 standardUserDefaults，屏蔽列表同时写入 AppGroup，
    // 单开被屏蔽应用时才能在这里判断出来并跳过浮窗。
    id shared = [LCBlocklistSharedDefaults() dictionaryForKey:LCSwitcherMultitaskBlocklistKey];
    if ([shared isKindOfClass:[NSDictionary class]]) [map addEntriesFromDictionary:shared];
    return map;
}

static BOOL LCIsFolderMultitaskBlocked(NSString *folderName) {
    if (!folderName.length) return NO;
    NSMutableDictionary<NSString *, NSNumber *> *map = LCBlocklistMap();
    return map[folderName] != nil;
}

static NSInteger LCBlocklistCount(void) {
    NSMutableDictionary<NSString *, NSNumber *> *map = LCBlocklistMap();
    return (NSInteger)map.count;
}

static void LCInstallMultitaskBlocklistHooksIfNeeded(void);

static void LCSetFolderMultitaskBlocked(NSString *folderName, NSString *appPath, BOOL blocked) {
    (void)appPath;
    if (!folderName.length) return;
    NSMutableDictionary<NSString *, NSNumber *> *map = LCBlocklistMap();
    if (blocked) {
        map[folderName] = @YES;
    } else {
        [map removeObjectForKey:folderName];
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:map forKey:LCSwitcherMultitaskBlocklistKey];
    [defaults synchronize];
    NSUserDefaults *sharedDefaults = LCBlocklistSharedDefaults();
    [sharedDefaults setObject:map forKey:LCSwitcherMultitaskBlocklistKey];
    [sharedDefaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:LCSwitcherMultitaskBlocklistDidChangeNotification object:nil];
}

// 拦截/取消启动时必须清掉 LC 的启动目标，否则下次冷启动 LC 会直接拉起这个应用。
static void LCClearLaunchSelectionDefaults(void) {
    NSArray<NSString *> *keys = @[@"selected", @"selectedContainer", @"lastLaunchDataUUID",
                                  @"launchAppUrlScheme", @"GnoixContainerLaunchRequestID",
                                  @"GnoixContainerLaunchRequestTime", @"GnoixSkipGuestLaunchOverlay"];
    NSUserDefaults *standard = [NSUserDefaults standardUserDefaults];
    for (NSString *key in keys) [standard removeObjectForKey:key];
    [standard synchronize];
    NSUserDefaults *shared = LCBlocklistSharedDefaults();
    for (NSString *key in keys) [shared removeObjectForKey:key];
    [shared synchronize];
}

// MARK: - 私有接口声明

@interface NSUserDefaults (LCPrivate)
+ (nullable NSDictionary<NSString *, id> *)guestAppInfo;
+ (nullable NSBundle *)lcMainBundle;
@end

@class LCSwitcherOverlayController;
@class LCSwitcherOverlayWindow;
@class LCSwitcherBeadView;
@class LCSwitcherDrawerView;
@class LCSwitcherHandoffView;

// MARK: - 强制跟随系统旋转 & 画面缩放 Hook 与单应用状态管理

static BOOL gForceAutoRotateEnabled = NO;
static BOOL gOrientationHooksInstalled = NO;
static CGFloat gScreenScale = 1.0;
static BOOL gScaleHooksInstalled = NO;
static BOOL gIsApplyingWindowScale = NO;
static BOOL gIsMultitaskHostMode = NO;
static BOOL gMultitaskHooksInstalled = NO;
static void LCHideLCMultitaskDockWindow(id dockMgr);
static void LCStopHostMultitaskPiPIfNeeded(void);

static BOOL LCIsMultitaskExtensionProcess(void) {
    const char *exePath = _dyld_get_image_name(0);
    if (exePath && strstr(exePath, ".appex/")) {
        return YES;
    }
    NSString *procName = [NSProcessInfo processInfo].processName;
    if ([procName containsString:@"LiveProcess"] || [procName containsString:@"Multitask"]) {
        return YES;
    }
    if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) {
        return YES;
    }
    return NO;
}

static Class LCFindHostClass(NSString *baseName) {
    if (!baseName.length) return Nil;
    Class c = NSClassFromString(baseName);
    if (c) return c;
    c = NSClassFromString([@"LiveContainer." stringByAppendingString:baseName]);
    if (c) return c;
    c = NSClassFromString([@"LiveContainerSwiftUI." stringByAppendingString:baseName]);
    if (c) return c;
    c = NSClassFromString([@"Gnoix." stringByAppendingString:baseName]);
    return c;
}

static id _Nullable LCGnoixBridge(void) {
    Class bridgeCls = NSClassFromString(@"GnoixMultitaskBridge");
    if (!bridgeCls) bridgeCls = NSClassFromString(@"GnoixHostUI.GnoixMultitaskBridge");
    if (!bridgeCls) bridgeCls = NSClassFromString(@"Gnoix.GnoixMultitaskBridge");
    if (bridgeCls && [bridgeCls respondsToSelector:@selector(shared)]) {
        return [bridgeCls valueForKey:@"shared"];
    }
    return nil;
}

static BOOL LCIsLiveContainerHostProcess(void) {
    if (LCIsMultitaskExtensionProcess()) return NO;
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    if ([bundlePath containsString:@"/Documents/Applications/"]) {
        return NO;
    }
    if (LCGnoixBridge() != nil ||
        NSClassFromString(@"DecoratedAppSceneViewController") != nil ||
        NSClassFromString(@"PiPManager") != nil ||
        NSClassFromString(@"LCMultitaskSceneViewController") != nil) {
        return YES;
    }
    return NO;
}

static CFMutableDictionaryRef gOrigShouldAutorotateIMPs = NULL;
static CFMutableDictionaryRef gOrigSupportedOrientationsIMPs = NULL;
static void (*orig_VC_viewWillAppear)(id, SEL, BOOL) = NULL;
static UIInterfaceOrientationMask (*orig_App_supportedInterfaceOrientationsForWindow)(id, SEL, UIWindow *) = NULL;
static UIInterfaceOrientationMask (*orig_Delegate_supportedInterfaceOrientationsForWindow)(id, SEL, UIApplication *, UIWindow *) = NULL;
// 记录这三个方法本体，关闭“跟随系统旋转”时才能原样还原；
// 否则再次打开时 gOrientationHooksInstalled 仍为 YES，viewWillAppear 钩子永远不会重装。
static Method gVCViewWillAppearMethod = NULL;
static Method gAppSupportedOrientationsMethod = NULL;
static Method gDelegateSupportedOrientationsMethod = NULL;
static void (*orig_Window_setFrame)(id, SEL, CGRect) = NULL;

static UIInterfaceOrientationMask LCDesiredAutoRotateMask(void) {
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        return UIInterfaceOrientationMaskAll;
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}


static NSString *LCForceAutoRotateKeyForFolder(NSString *folderName) {
    if (!folderName.length) {
        return @"LCSwitcher_ForceAutoRotate_default";
    }
    return [NSString stringWithFormat:@"LCSwitcher_ForceAutoRotate_%@", folderName];
}

static NSString *const LCSwitcherConfigDidChangeNotification = @"LCSwitcherConfigDidChangeNotification";

static NSString *LCSharedConfigPath(void) {
    NSString *docs = [LCSwitcher realHostDocumentsDirectory];
    if (!docs.length) return nil;
    NSString *dir = [docs stringByAppendingPathComponent:@"MultitaskControl"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"lcswitcher_config.plist"];
}

static NSDictionary *LCLoadSharedConfig(void) {
    NSString *path = LCSharedConfigPath();
    if (path.length) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([dict isKindOfClass:[NSDictionary class]]) {
            return dict;
        }
    }
    return @{};
}

static void LCSaveSharedConfigDict(NSDictionary *updates) {
    NSString *path = LCSharedConfigPath();
    if (!path.length) return;
    NSMutableDictionary *merged = [LCLoadSharedConfig() mutableCopy] ?: [NSMutableDictionary dictionary];
    [merged addEntriesFromDictionary:updates];
    [merged writeToFile:path atomically:YES];
    [[NSNotificationCenter defaultCenter] postNotificationName:LCSwitcherConfigDidChangeNotification object:nil];
}

static NSUInteger LCSharedGridColumns(void) {
    NSNumber *n = LCLoadSharedConfig()[@"gridColumns"];
    if ([n isKindOfClass:[NSNumber class]]) {
        NSUInteger v = n.unsignedIntegerValue;
        if (v == 1 || v == 3 || v == 4 || v == 5 || v == 6) return v;
    }
    // 默认采用精致单列玻璃卡片列表（告别拥挤的 4 列小图标），支持在设置中自由切换 列表 / 3列 / 4列 / 5列
    return 1;
}

static BOOL LCSharedShowAppNames(void) {
    NSNumber *n = LCLoadSharedConfig()[@"showAppNames"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return YES;
}

static NSArray<NSString *> *LCSharedPinnedFolders(void) {
    NSArray *arr = LCLoadSharedConfig()[@"pinnedFolders"];
    return [arr isKindOfClass:[NSArray class]] ? arr : @[];
}

static void LCTogglePinnedFolder(NSString *folderName) {
    if (!folderName.length) return;
    NSMutableArray<NSString *> *pinned = [LCSharedPinnedFolders() mutableCopy];
    if ([pinned containsObject:folderName]) {
        [pinned removeObject:folderName];
    } else {
        [pinned insertObject:folderName atIndex:0];
    }
    LCSaveSharedConfigDict(@{@"pinnedFolders": pinned});
}

static NSString *LCSharedSidebarStyle(void) {
    NSString *s = LCLoadSharedConfig()[@"sidebarStyle"];
    if ([s isEqualToString:@"edgeSwipe"]) return @"edgeSwipe";
    return @"floatingBead";
}

static NSString *LCSharedBeadStyle(void) {
    NSString *s = LCLoadSharedConfig()[@"beadStyle"];
    if (s.length) return s;
    return @"minimalLine";
}

static CGFloat LCSharedCollapsedOpacity(void) {
    NSNumber *n = LCLoadSharedConfig()[@"collapsedOpacity"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return (CGFloat)fmin(fmax(n.doubleValue, 0.4), 1.0);
    }
    return 0.80;
}

// 液态边框大小：0.7–1.6 倍，默认 1.0；滑块写进共享配置，单开/多任务实时共用。
static CGFloat LCSharedBeadScale(void) {
    NSNumber *n = LCLoadSharedConfig()[@"beadScale"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return (CGFloat)fmin(fmax(n.doubleValue, 0.7), 1.6);
    }
    return 1.0;
}

// 常驻显示：默认关闭（闲置 3 秒后半隐）；打开后始终 100% 不透明度。
static BOOL LCSharedBeadAlwaysVisible(void) {
    NSNumber *n = LCLoadSharedConfig()[@"beadAlwaysVisible"];
    return [n isKindOfClass:[NSNumber class]] ? n.boolValue : NO;
}

static BOOL LCSharedShowHiddenApps(void) {
    NSNumber *n = LCLoadSharedConfig()[@"showHiddenApps"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return NO;
}

static BOOL LCSharedDefaultFollowSystemOrientation(void) {
    NSNumber *n = LCLoadSharedConfig()[@"defaultFollowSystemOrientation"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return YES;
}

// URL 查询参数专用编码：URLQueryAllowedCharacterSet 会放行 & = + ? #，
// 文件夹名里含这些字符时会把 bundle-name 参数拆坏，这里只保留 RFC 3986  unreserved 字符。
static NSString *LCPercentEncodeQueryValue(NSString *value) {
    static NSCharacterSet *s_allowed = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_allowed = [NSCharacterSet characterSetWithCharactersInString:
                     @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    if (!value.length) return @"";
    return [value stringByAddingPercentEncodingWithAllowedCharacters:s_allowed] ?: value;
}

static BOOL LCLoadForceAutoRotateForFolder(NSString *folderName) {
    NSString *key = LCForceAutoRotateKeyForFolder(folderName);
    id val = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return val ? [val boolValue] : LCSharedDefaultFollowSystemOrientation();
}

static void LCSaveForceAutoRotateForFolder(NSString *folderName, BOOL enabled) {
    NSString *key = LCForceAutoRotateKeyForFolder(folderName);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:enabled forKey:key];
    [ud synchronize];
    gForceAutoRotateEnabled = enabled;
}

static BOOL hook_VC_shouldAutorotate(id self, SEL _cmd) {
    if (gForceAutoRotateEnabled) {
        return YES;
    }
    if (gOrigShouldAutorotateIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigShouldAutorotateIMPs, m) : NULL;
        if (orig) {
            return ((BOOL (*)(id, SEL))orig)(self, _cmd);
        }
    }
    return YES;
}

static UIInterfaceOrientationMask hook_VC_supportedInterfaceOrientations(id self, SEL _cmd) {
    UIInterfaceOrientationMask original = UIInterfaceOrientationMaskAllButUpsideDown;
    if (gOrigSupportedOrientationsIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigSupportedOrientationsIMPs, m) : NULL;
        if (orig) {
            original = ((UIInterfaceOrientationMask (*)(id, SEL))orig)(self, _cmd);
            if (!gForceAutoRotateEnabled) return original;
            return LCDesiredAutoRotateMask();
        }
    }
    return gForceAutoRotateEnabled ? LCDesiredAutoRotateMask() : original;
}

static UIInterfaceOrientationMask hook_App_supportedInterfaceOrientationsForWindow(id self, SEL _cmd, UIWindow *window) {
    UIInterfaceOrientationMask original = orig_App_supportedInterfaceOrientationsForWindow
        ? orig_App_supportedInterfaceOrientationsForWindow(self, _cmd, window)
        : UIInterfaceOrientationMaskAllButUpsideDown;
    return gForceAutoRotateEnabled ? LCDesiredAutoRotateMask() : original;
}

static UIInterfaceOrientationMask hook_Delegate_supportedInterfaceOrientationsForWindow(id self, SEL _cmd, UIApplication *application, UIWindow *window) {
    UIInterfaceOrientationMask original = orig_Delegate_supportedInterfaceOrientationsForWindow
        ? orig_Delegate_supportedInterfaceOrientationsForWindow(self, _cmd, application, window)
        : UIInterfaceOrientationMaskAllButUpsideDown;
    return gForceAutoRotateEnabled ? LCDesiredAutoRotateMask() : original;
}

static void LCHookVCClassIfNeeded(Class cls) {
    Class overlayCls = NSClassFromString(@"LCSwitcherOverlayController");
    if (!cls || cls == overlayCls) return;
    if (!gOrigShouldAutorotateIMPs) {
        gOrigShouldAutorotateIMPs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    if (!gOrigSupportedOrientationsIMPs) {
        gOrigSupportedOrientationsIMPs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }

    for (Class c = cls; c && [c isSubclassOfClass:[UIViewController class]]; c = class_getSuperclass(c)) {
        if (c == overlayCls) continue;

        Method mShouldRotate = class_getInstanceMethod(c, @selector(shouldAutorotate));
        if (mShouldRotate && method_getImplementation(mShouldRotate) != (IMP)hook_VC_shouldAutorotate) {
            IMP orig = method_setImplementation(mShouldRotate, (IMP)hook_VC_shouldAutorotate);
            if (orig && !CFDictionaryContainsKey(gOrigShouldAutorotateIMPs, mShouldRotate)) {
                CFDictionarySetValue(gOrigShouldAutorotateIMPs, mShouldRotate, orig);
            }
        }

        Method mSupported = class_getInstanceMethod(c, @selector(supportedInterfaceOrientations));
        if (mSupported && method_getImplementation(mSupported) != (IMP)hook_VC_supportedInterfaceOrientations) {
            IMP orig = method_setImplementation(mSupported, (IMP)hook_VC_supportedInterfaceOrientations);
            if (orig && !CFDictionaryContainsKey(gOrigSupportedOrientationsIMPs, mSupported)) {
                CFDictionarySetValue(gOrigSupportedOrientationsIMPs, mSupported, orig);
            }
        }
    }
}

static void hook_VC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gForceAutoRotateEnabled) {
        LCHookVCClassIfNeeded(object_getClass(self));
    }
    if (orig_VC_viewWillAppear) {
        orig_VC_viewWillAppear(self, _cmd, animated);
    }
}

static void LCHookAllActiveViewControllers(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *win in windowScene.windows) {
            NSMutableArray<UIViewController *> *queue = [NSMutableArray array];
            if (win.rootViewController) [queue addObject:win.rootViewController];
            while (queue.count > 0) {
                UIViewController *vc = queue.firstObject;
                [queue removeObjectAtIndex:0];
                LCHookVCClassIfNeeded(object_getClass(vc));
                if (vc.presentedViewController) [queue addObject:vc.presentedViewController];
                for (UIViewController *child in vc.childViewControllers) {
                    [queue addObject:child];
                }
            }
        }
    }
}

static void LCRestoreOrientationMethodEntry(const void *key, const void *value, void *context) {
    Method m = (Method)key;
    IMP orig = (IMP)value;
    if (m && orig) {
        method_setImplementation(m, orig);
    }
}

static void LCRestoreOrientationHooks(void) {
    if (gOrigShouldAutorotateIMPs) {
        CFDictionaryApplyFunction(gOrigShouldAutorotateIMPs, LCRestoreOrientationMethodEntry, NULL);
        CFDictionaryRemoveAllValues(gOrigShouldAutorotateIMPs);
    }
    if (gOrigSupportedOrientationsIMPs) {
        CFDictionaryApplyFunction(gOrigSupportedOrientationsIMPs, LCRestoreOrientationMethodEntry, NULL);
        CFDictionaryRemoveAllValues(gOrigSupportedOrientationsIMPs);
    }
    if (gVCViewWillAppearMethod && orig_VC_viewWillAppear) {
        method_setImplementation(gVCViewWillAppearMethod, (IMP)orig_VC_viewWillAppear);
    }
    if (gAppSupportedOrientationsMethod && orig_App_supportedInterfaceOrientationsForWindow) {
        method_setImplementation(gAppSupportedOrientationsMethod, (IMP)orig_App_supportedInterfaceOrientationsForWindow);
    }
    if (gDelegateSupportedOrientationsMethod && orig_Delegate_supportedInterfaceOrientationsForWindow) {
        method_setImplementation(gDelegateSupportedOrientationsMethod, (IMP)orig_Delegate_supportedInterfaceOrientationsForWindow);
    }
    gVCViewWillAppearMethod = NULL;
    gAppSupportedOrientationsMethod = NULL;
    gDelegateSupportedOrientationsMethod = NULL;
    orig_VC_viewWillAppear = NULL;
    orig_App_supportedInterfaceOrientationsForWindow = NULL;
    orig_Delegate_supportedInterfaceOrientationsForWindow = NULL;
    // 复位安装标记，下次开启时可重新 swizzle（原实现已还原，不会递归）
    gOrientationHooksInstalled = NO;
}

static void LCInstallOrientationHooksIfNeeded(void) {
    // 宿主多任务模式下 LCStrengthen 的网格模块用 viewWillAppear: 做提前挂载；
    // 这里如果也去换同一个 IMP，关闭旋转时的“还原”会把网格的钩子摘掉。
    if (gIsMultitaskHostMode) return;
    if (!gForceAutoRotateEnabled) {
        LCRestoreOrientationHooks();
        return;
    }

    if (!gOrientationHooksInstalled) {
        gOrientationHooksInstalled = YES;

        Method mViewWillAppear = class_getInstanceMethod([UIViewController class], @selector(viewWillAppear:));
        if (mViewWillAppear && method_getImplementation(mViewWillAppear) != (IMP)hook_VC_viewWillAppear) {
            orig_VC_viewWillAppear = (void (*)(id, SEL, BOOL))method_setImplementation(mViewWillAppear, (IMP)hook_VC_viewWillAppear);
            gVCViewWillAppearMethod = mViewWillAppear;
        }

        Class appClass = [UIApplication class];
        Method mAppSupported = class_getInstanceMethod(appClass, @selector(supportedInterfaceOrientationsForWindow:));
        if (mAppSupported && method_getImplementation(mAppSupported) != (IMP)hook_App_supportedInterfaceOrientationsForWindow) {
            orig_App_supportedInterfaceOrientationsForWindow = (UIInterfaceOrientationMask (*)(id, SEL, UIWindow *))method_setImplementation(mAppSupported, (IMP)hook_App_supportedInterfaceOrientationsForWindow);
            gAppSupportedOrientationsMethod = mAppSupported;
        }

        id<UIApplicationDelegate> appDelegate = [UIApplication sharedApplication].delegate;
        if (appDelegate) {
            Class delClass = object_getClass(appDelegate);
            Method mDelSupported = class_getInstanceMethod(delClass, @selector(application:supportedInterfaceOrientationsForWindow:));
            if (mDelSupported && method_getImplementation(mDelSupported) != (IMP)hook_Delegate_supportedInterfaceOrientationsForWindow) {
                orig_Delegate_supportedInterfaceOrientationsForWindow = (UIInterfaceOrientationMask (*)(id, SEL, UIApplication *, UIWindow *))method_setImplementation(mDelSupported, (IMP)hook_Delegate_supportedInterfaceOrientationsForWindow);
                gDelegateSupportedOrientationsMethod = mDelSupported;
            }
        }
    }

    LCHookVCClassIfNeeded([UIViewController class]);
    LCHookVCClassIfNeeded([UINavigationController class]);
    LCHookVCClassIfNeeded([UITabBarController class]);
    LCHookAllActiveViewControllers();
}

static void LCRefreshInterfaceOrientationsNow(void) {
    if (gIsMultitaskHostMode) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gForceAutoRotateEnabled) {
            LCHookAllActiveViewControllers();
        } else {
            LCRestoreOrientationHooks();
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *win in windowScene.windows) {
                UIViewController *vc = win.rootViewController;
                while (vc) {
                    if ([vc respondsToSelector:@selector(setNeedsUpdateOfSupportedInterfaceOrientations)]) {
                        [vc setNeedsUpdateOfSupportedInterfaceOrientations];
                    }
                    vc = vc.presentedViewController;
                }
            }
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [UIViewController attemptRotationToDeviceOrientation];
#pragma clang diagnostic pop
    });
}

static NSString *LCScreenScaleKeyForFolder(NSString *folderName) {
    if (!folderName.length) {
        return @"LCSwitcher_ScreenScale_default";
    }
    return [NSString stringWithFormat:@"LCSwitcher_ScreenScale_%@", folderName];
}

static CGFloat LCLoadScreenScaleForFolder(NSString *folderName) {
    NSNumber *val = [[NSUserDefaults standardUserDefaults] objectForKey:LCScreenScaleKeyForFolder(folderName)];
    if (!val) return 1.0;
    CGFloat s = (CGFloat)val.doubleValue;
    if (s < 0.5 || s > 2.0) return 1.0;
    return s;
}

static void LCSaveScreenScaleForFolder(NSString *folderName, CGFloat scale) {
    CGFloat clamped = MIN(MAX(scale, 0.5), 2.0);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)clamped forKey:LCScreenScaleKeyForFolder(folderName)];
    [ud synchronize];
    gScreenScale = clamped;
}

static BOOL LCShouldScaleWindow(UIWindow *win) {
    if (!win) return NO;
    Class overlayWinCls = NSClassFromString(@"LCSwitcherOverlayWindow");
    if (overlayWinCls && [win isKindOfClass:overlayWinCls]) return NO;
    NSString *clsName = NSStringFromClass([win class]);
    if ([clsName containsString:@"Keyboard"] || [clsName containsString:@"TextEffects"] || [clsName containsString:@"StatusBar"]) {
        return NO;
    }
    return YES;
}

static void LCApplyScaleToWindow(UIWindow *win) {
    if (!LCShouldScaleWindow(win)) return;
    UIWindowScene *ws = win.windowScene;
    CGRect sceneBounds = ws ? ws.coordinateSpace.bounds : [UIScreen mainScreen].bounds;
    if (sceneBounds.size.width <= 0 || sceneBounds.size.height <= 0) return;

    gIsApplyingWindowScale = YES;
    if (fabs(gScreenScale - 1.0) < 0.01) {
        win.transform = CGAffineTransformIdentity;
        win.bounds = CGRectMake(0, 0, sceneBounds.size.width, sceneBounds.size.height);
        win.center = CGPointMake(CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds));
    } else {
        CGFloat scaledW = sceneBounds.size.width / gScreenScale;
        CGFloat scaledH = sceneBounds.size.height / gScreenScale;
        win.bounds = CGRectMake(0, 0, scaledW, scaledH);
        win.center = CGPointMake(CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds));
        win.transform = CGAffineTransformMakeScale(gScreenScale, gScreenScale);
    }
    gIsApplyingWindowScale = NO;
}

static void hook_Window_setFrame(id self, SEL _cmd, CGRect frame) {
    if (orig_Window_setFrame) {
        orig_Window_setFrame(self, _cmd, frame);
    }
    if (!gIsApplyingWindowScale && fabs(gScreenScale - 1.0) >= 0.01 && [self isKindOfClass:[UIWindow class]]) {
        LCApplyScaleToWindow((UIWindow *)self);
    }
}

static void LCInstallScaleHooksIfNeeded(void) {
    // 宿主窗口尺寸由 LC 自己管理，网格模块也依赖宿主视图布局。
    if (gIsMultitaskHostMode) return;
    if (gScaleHooksInstalled) return;
    gScaleHooksInstalled = YES;
    Method mSetFrame = class_getInstanceMethod([UIWindow class], @selector(setFrame:));
    if (mSetFrame && method_getImplementation(mSetFrame) != (IMP)hook_Window_setFrame) {
        orig_Window_setFrame = (void (*)(id, SEL, CGRect))method_setImplementation(mSetFrame, (IMP)hook_Window_setFrame);
    }
}

static void LCApplyScreenScaleNow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gIsMultitaskHostMode) {
            Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
            Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
            UIViewController *activeDVC = nil;
            if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
                id dockMgr = [dockMgrCls valueForKey:@"shared"];
                UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
                for (UIView *sub in [hostView.subviews reverseObjectEnumerator]) {
                    if (sub.hidden) continue;
                    UIResponder *r = sub.nextResponder;
                    if ([r isKindOfClass:[UIViewController class]] && (!dvcCls || [r isKindOfClass:dvcCls])) {
                        activeDVC = (UIViewController *)r;
                        break;
                    }
                }
            }
            if (!activeDVC && dvcCls) {
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                        if (win.hidden || !win.rootViewController) continue;
                        NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
                        while (q.count > 0) {
                            UIViewController *vc = q.firstObject;
                            [q removeObjectAtIndex:0];
                            if ([vc isKindOfClass:dvcCls] && !vc.view.hidden && vc.view.window) {
                                activeDVC = vc;
                            }
                            if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                            [q addObjectsFromArray:vc.childViewControllers];
                        }
                    }
                }
            }
            if (activeDVC) {
                @try {
                    [activeDVC setValue:@(gScreenScale) forKey:@"scaleRatio"];
                    id appSceneVC = [activeDVC valueForKey:@"appSceneVC"];
                    if (appSceneVC) {
                        [appSceneVC setValue:@(gScreenScale) forKey:@"scaleRatio"];
                        UIView *contentView = [appSceneVC valueForKey:@"contentView"];
                        BOOL usesHosting = [[appSceneVC valueForKey:@"usesHostingControllerAPI"] boolValue];
                        if (usesHosting) {
                            contentView.transform = CGAffineTransformMakeScale(gScreenScale, gScreenScale);
                        } else {
                            contentView.layer.sublayerTransform = CATransform3DMakeScale(gScreenScale, gScreenScale, 1.0);
                        }
                        SEL updateSel = NSSelectorFromString(@"updateFrameWithSettingsBlock:");
                        if ([appSceneVC respondsToSelector:updateSel]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(appSceneVC, updateSel, nil);
                        }
                    }
                } @catch (__unused NSException *e) {}
            }
            // 多任务宿主模式下绝不回退缩放 LC 宿主自身的 UIWindow！
            return;
        }

        LCInstallScaleHooksIfNeeded();
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *win in windowScene.windows) {
                LCApplyScaleToWindow(win);
            }
        }
    });
}

// MARK: - LCSwitcherAppInfo 实现

@implementation LCSwitcherAppInfo

- (instancetype)initWithName:(NSString *)name
                  folderName:(NSString *)folderName
                    bundleId:(NSString *)bundleId
                     version:(NSString *)version
                    dataUUID:(NSString *)dataUUID
                     appPath:(NSString *)appPath
                        icon:(nullable UIImage *)icon
                isJITEnabled:(BOOL)isJITEnabled {
    self = [super init];
    if (self) {
        _name = [name copy] ?: @"";
        _folderName = [folderName copy] ?: @"";
        _bundleId = [bundleId copy] ?: @"";
        _version = [version copy] ?: @"";
        _dataUUID = [dataUUID copy] ?: @"";
        _appPath = [appPath copy] ?: @"";
        _icon = icon;
        _isJITEnabled = isJITEnabled;
    }
    return self;
}

@end

// MARK: - 单任务悬浮微珠视图 (LCSwitcherBeadView)

@interface LCSwitcherBeadView : UIView

@property (nonatomic, assign) BOOL isPinnedRight;
@property (nonatomic, copy, nullable) void (^onTap)(void);
@property (nonatomic, copy, nullable) void (^onSwipeToOpen)(void);
@property (nonatomic, copy, nullable) void (^onPanMoved)(CGPoint center);
@property (nonatomic, copy, nullable) void (^onPanEnded)(CGPoint center);
@property (nonatomic, copy, nullable) void (^onUserInteraction)(void);

- (void)resetVisualState;
- (void)applyBeadStyle:(NSString *)style;
- (void)playIntroBreathingEffect;
- (void)stopIntroBreathingEffect;

@end

@implementation LCSwitcherBeadView {
    UIView *_grabberBarView;
    BOOL _didTriggerSwipeOpen;
    BOOL _didPlayIntroBreath;
    NSString *_currentBeadStyle;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _isPinnedRight = YES;
        [self setupUI];
    }
    return self;
}

- (void)setIsPinnedRight:(BOOL)isPinnedRight {
    if (_isPinnedRight != isPinnedRight) {
        _isPinnedRight = isPinnedRight;
        [self setNeedsLayout];
    }
}

- (void)setupUI {
    self.clipsToBounds = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.004];
    self.autoresizingMask = UIViewAutoresizingNone;

    // 极简贴边光条（与多任务折叠微珠 1:1 一致，无厚重毛玻璃灰壳）
    _grabberBarView = [[UIView alloc] initWithFrame:CGRectZero];
    _grabberBarView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.84];
    _grabberBarView.layer.cornerRadius = 2.25;
    _grabberBarView.layer.cornerCurve = kCACornerCurveContinuous;
    _grabberBarView.layer.shadowColor = [UIColor blackColor].CGColor;
    _grabberBarView.layer.shadowOpacity = 0.36;
    _grabberBarView.layer.shadowRadius = 3.5;
    _grabberBarView.layer.shadowOffset = CGSizeZero;
    _grabberBarView.userInteractionEnabled = NO;
    [self addSubview:_grabberBarView];

    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = @"应用切换器";
    self.accessibilityHint = @"轻点打开抽屉，按住可拖动位置";
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap)];
    [self addGestureRecognizer:tap];

    // 普通轻滑仅用于向内呼出抽屉，绝不位移微珠
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [self addGestureRecognizer:pan];

    // 按住 0.5 秒后解锁拖动位移
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPressMove:)];
    longPress.minimumPressDuration = 0.5;
    longPress.cancelsTouchesInView = YES;
    [self addGestureRecognizer:longPress];
}

- (void)applyBeadStyle:(NSString *)style {
    _currentBeadStyle = style.length ? [style copy] : @"minimalLine";
    NSMutableArray<CALayer *> *toRemove = [NSMutableArray array];
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcBeadGrad"]) {
            [toRemove addObject:sub];
        }
    }
    for (CALayer *sub in toRemove) {
        [sub removeFromSuperlayer];
    }
    _grabberBarView.layer.borderWidth = 0.0;

    if ([_currentBeadStyle isEqualToString:@"glassCapsule"]) {
        _grabberBarView.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.62];
        _grabberBarView.layer.cornerRadius = 6.0;
    } else if ([_currentBeadStyle isEqualToString:@"neonGlow"]) {
        _grabberBarView.backgroundColor = [UIColor clearColor];
        _grabberBarView.layer.cornerRadius = 3.0;
        CAGradientLayer *grad = [CAGradientLayer layer];
        grad.name = @"lcBeadGrad";
        grad.frame = CGRectIsEmpty(_grabberBarView.bounds) ? CGRectMake(0, 0, 4.5, 52.0) : _grabberBarView.bounds;
        grad.colors = @[(__bridge id)[UIColor systemCyanColor].CGColor, (__bridge id)[UIColor systemPurpleColor].CGColor];
        grad.startPoint = CGPointMake(0.5, 0.0);
        grad.endPoint = CGPointMake(0.5, 1.0);
        grad.cornerRadius = 3.0;
        [_grabberBarView.layer insertSublayer:grad atIndex:0];
    } else if ([_currentBeadStyle isEqualToString:@"obsidianDot"]) {
        _grabberBarView.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.80];
        _grabberBarView.layer.cornerRadius = 9.0;
    } else if ([_currentBeadStyle isEqualToString:@"auroraPill"]) {
        _grabberBarView.backgroundColor = [UIColor clearColor];
        _grabberBarView.layer.cornerRadius = 5.0;
        CAGradientLayer *grad = [CAGradientLayer layer];
        grad.name = @"lcBeadGrad";
        grad.frame = CGRectIsEmpty(_grabberBarView.bounds) ? CGRectMake(0, 0, 4.5, 52.0) : _grabberBarView.bounds;
        grad.colors = @[
            (__bridge id)[UIColor colorWithRed:0.30 green:0.65 blue:1.0 alpha:0.85].CGColor,
            (__bridge id)[UIColor colorWithRed:0.58 green:0.40 blue:1.0 alpha:0.85].CGColor
        ];
        grad.startPoint = CGPointMake(0.0, 0.0);
        grad.endPoint = CGPointMake(1.0, 1.0);
        grad.cornerRadius = 5.0;
        [_grabberBarView.layer insertSublayer:grad atIndex:0];
    } else {
        // minimalLine（默认：iOS 18+ 侧边实体按键同款黑色边框凸起动效）
        _grabberBarView.backgroundColor = [UIColor clearColor];
        _grabberBarView.layer.shadowOpacity = 0.0;
    }
    [self setNeedsLayout];
}

- (UIBezierPath *)bezelBulgePathForSize:(CGSize)size depth:(CGFloat)depth pinnedRight:(BOOL)right openCurveOnly:(BOOL)openOnly {
    CGFloat w = size.width;
    CGFloat h = size.height;
    CGFloat edgeX = right ? w : 0.0;
    CGFloat peakX = right ? MAX(0.5, w - depth) : MIN(w - 0.5, depth);

    // Apple iOS 18/26 侧边按键同款 C2 连续液态高斯钟形弧线：首尾与屏幕黑边绝对相切，中段饱满圆润
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(edgeX, 0.0)];
    [path addCurveToPoint:CGPointMake(peakX, h * 0.5)
            controlPoint1:CGPointMake(edgeX, h * 0.22)
            controlPoint2:CGPointMake(peakX, h * 0.34)];
    [path addCurveToPoint:CGPointMake(edgeX, h)
            controlPoint1:CGPointMake(peakX, h * 0.66)
            controlPoint2:CGPointMake(edgeX, h * 0.78)];
    if (!openOnly) {
        [path closePath];
    }
    return path;
}

- (void)animateBezelBulgeDepth:(CGFloat)depth duration:(CFTimeInterval)duration {
    CGSize sz = _grabberBarView.bounds.size;
    if (sz.width <= 0 || sz.height <= 0) return;

    UIBezierPath *fillPath = [self bezelBulgePathForSize:sz depth:depth pinnedRight:self.isPinnedRight openCurveOnly:NO];
    UIBezierPath *rimPath = [self bezelBulgePathForSize:sz depth:depth pinnedRight:self.isPinnedRight openCurveOnly:YES];

    void (^morphShape)(CAShapeLayer *, CGPathRef, NSString *) = ^(CAShapeLayer *shape, CGPathRef targetPath, NSString *key) {
        if (!shape) return;
        if (duration > 0.0) {
            CASpringAnimation *anim = [CASpringAnimation animationWithKeyPath:@"path"];
            anim.fromValue = (__bridge id)(shape.presentationLayer ? ((CAShapeLayer *)shape.presentationLayer).path : shape.path);
            anim.toValue = (__bridge id)targetPath;
            anim.damping = 14.0;
            anim.stiffness = 320.0;
            anim.mass = 0.85;
            anim.duration = duration;
            [shape addAnimation:anim forKey:key];
        }
        shape.path = targetPath;
    };

    UIView *glassHost = [_grabberBarView viewWithTag:9093];
    if (glassHost && [glassHost.layer.mask isKindOfClass:[CAShapeLayer class]]) {
        morphShape((CAShapeLayer *)glassHost.layer.mask, fillPath.CGPath, @"bezelGlassMask");
    }
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcBezelShadow"] && [sub isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub, fillPath.CGPath, @"bezelShadow");
        } else if ([sub.name isEqualToString:@"lcBezelBody"] && [sub.mask isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub.mask, fillPath.CGPath, @"bezelBodyMask");
        } else if ([sub.name isEqualToString:@"lcBezelDarkRim"] && [sub isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub, rimPath.CGPath, @"bezelDarkRim");
        } else if ([sub.name isEqualToString:@"lcBezelRimGrad"] && [sub.mask isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub.mask, rimPath.CGPath, @"bezelRimGrad");
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat screenScale = [UIScreen mainScreen].scale;

    // 清理旧版子视图
    UIView *oldInner = [_grabberBarView viewWithTag:9091];
    if (oldInner) [oldInner removeFromSuperview];
    UIView *oldBlur = [_grabberBarView viewWithTag:9092];
    if (oldBlur) [oldBlur removeFromSuperview];

    _grabberBarView.frame = CGRectMake(0, 0, w, h);
    _grabberBarView.backgroundColor = [UIColor clearColor];
    _grabberBarView.layer.cornerRadius = 0.0;

    NSMutableArray<CALayer *> *toDrop = [NSMutableArray array];
    CAShapeLayer *bezelShadow = nil;
    CAGradientLayer *bezelBody = nil;
    CAShapeLayer *bezelDarkRim = nil;
    CAGradientLayer *bezelRimGrad = nil;
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcAuraOuter"] ||
            [sub.name isEqualToString:@"lcAuraCore"] ||
            [sub.name isEqualToString:@"lcBeadGrad"] ||
            [sub.name isEqualToString:@"lcBezelFill"] ||
            [sub.name isEqualToString:@"lcBezelCore"] ||
            [sub.name isEqualToString:@"lcBezelBloom"] ||
            [sub.name isEqualToString:@"lcBezelRim"]) {
            [toDrop addObject:sub];
        } else if ([sub.name isEqualToString:@"lcBezelShadow"]) {
            bezelShadow = (CAShapeLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelBody"]) {
            bezelBody = (CAGradientLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelDarkRim"]) {
            bezelDarkRim = (CAShapeLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelRimGrad"]) {
            bezelRimGrad = (CAGradientLayer *)sub;
        }
    }
    for (CALayer *sub in toDrop) [sub removeFromSuperlayer];

    CGFloat restDepth = 10.5;
    UIBezierPath *fillPath = [self bezelBulgePathForSize:CGSizeMake(w, h) depth:restDepth pinnedRight:self.isPinnedRight openCurveOnly:NO];
    UIBezierPath *rimPath = [self bezelBulgePathForSize:CGSizeMake(w, h) depth:restDepth pinnedRight:self.isPinnedRight openCurveOnly:YES];

    // 根据质感预设选择真实光学毛玻璃材质（经典 UIBlurEffect 严格遵循父容器 CAShapeLayer 遮罩，零矩形外罩，且随黑白背景实时折射）
    BOOL isObsidian = [_currentBeadStyle isEqualToString:@"obsidianDot"];
    UIBlurEffectStyle targetBlurStyle = isObsidian
        ? UIBlurEffectStyleSystemUltraThinMaterialDark
        : ([_currentBeadStyle isEqualToString:@"glassCapsule"] ? UIBlurEffectStyleSystemThinMaterial : UIBlurEffectStyleSystemUltraThinMaterial);

    NSArray *bodyColors = @[
        (__bridge id)[UIColor colorWithWhite:0.50 alpha:0.10].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor
    ];
    UIColor *darkRimColor = [UIColor colorWithWhite:0.0 alpha:0.20];
    NSArray *rimGradColors = @[
        (__bridge id)[UIColor clearColor].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.96].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];

    if ([_currentBeadStyle isEqualToString:@"glassCapsule"]) {
        bodyColors = @[
            (__bridge id)[UIColor colorWithWhite:0.45 alpha:0.14].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.06].CGColor
        ];
        darkRimColor = [UIColor colorWithWhite:0.0 alpha:0.24];
    } else if ([_currentBeadStyle isEqualToString:@"neonGlow"]) {
        bodyColors = @[
            (__bridge id)[UIColor colorWithRed:0.12 green:0.58 blue:0.96 alpha:0.10].CGColor,
            (__bridge id)[UIColor colorWithRed:0.46 green:0.36 blue:0.96 alpha:0.04].CGColor
        ];
        darkRimColor = [UIColor colorWithRed:0.04 green:0.18 blue:0.42 alpha:0.26];
        rimGradColors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithRed:0.14 green:0.74 blue:1.0 alpha:0.90].CGColor,
            (__bridge id)[UIColor colorWithRed:0.58 green:0.88 blue:1.0 alpha:1.0].CGColor,
            (__bridge id)[UIColor colorWithRed:0.48 green:0.38 blue:1.0 alpha:0.90].CGColor,
            (__bridge id)[UIColor clearColor].CGColor
        ];
    } else if (isObsidian) {
        // 烟熏深玻：贴近 iOS 18 硬件实体黑边内凹，白底下极度利落高级
        bodyColors = @[
            (__bridge id)[UIColor colorWithWhite:0.02 alpha:0.72].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.08 alpha:0.48].CGColor
        ];
        darkRimColor = [UIColor colorWithWhite:0.0 alpha:0.40];
        rimGradColors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.55].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
            (__bridge id)[UIColor clearColor].CGColor
        ];
    } else if ([_currentBeadStyle isEqualToString:@"auroraPill"]) {
        // 极光幻彩：真实磨砂折射体 + 极清淡微光内色 + 锐利冷紫极光高光棱边（彻底告别塑料感）
        bodyColors = @[
            (__bridge id)[UIColor colorWithRed:0.34 green:0.32 blue:0.62 alpha:0.08].CGColor,
            (__bridge id)[UIColor colorWithRed:0.60 green:0.46 blue:0.78 alpha:0.03].CGColor
        ];
        darkRimColor = [UIColor colorWithRed:0.14 green:0.12 blue:0.32 alpha:0.26];
        rimGradColors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithRed:0.22 green:0.70 blue:1.0 alpha:0.90].CGColor,
            (__bridge id)[UIColor colorWithRed:0.58 green:0.44 blue:1.0 alpha:0.98].CGColor,
            (__bridge id)[UIColor colorWithRed:0.88 green:0.42 blue:0.82 alpha:0.90].CGColor,
            (__bridge id)[UIColor clearColor].CGColor
        ];
    }

    // Layer 1: 贴边接触微影（极紧致 2pt 阴影，白底托出玻璃立体厚度）
    if (!bezelShadow) {
        bezelShadow = [CAShapeLayer layer];
        bezelShadow.name = @"lcBezelShadow";
        bezelShadow.contentsScale = screenScale;
        bezelShadow.fillColor = [UIColor colorWithWhite:0.0 alpha:0.04].CGColor;
        bezelShadow.shadowColor = [UIColor blackColor].CGColor;
        bezelShadow.shadowOpacity = 0.22;
        bezelShadow.shadowRadius = 2.4;
        bezelShadow.shadowOffset = CGSizeZero;
        [_grabberBarView.layer insertSublayer:bezelShadow atIndex:0];
    }
    bezelShadow.frame = CGRectMake(0, 0, w, h);
    bezelShadow.path = fillPath.CGPath;

    // Layer 2: 真实实时光学毛玻璃折射容器（父容器由精确贝塞尔 CAShapeLayer 裁剪，零矩形痕迹）
    UIView *glassHost = [_grabberBarView viewWithTag:9093];
    if (!glassHost) {
        glassHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
        glassHost.tag = 9093;
        glassHost.userInteractionEnabled = NO;
        glassHost.backgroundColor = [UIColor clearColor];
        UIVisualEffectView *blurV = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:targetBlurStyle]];
        blurV.tag = 9094;
        blurV.frame = glassHost.bounds;
        blurV.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [glassHost addSubview:blurV];
        CAShapeLayer *glassMask = [CAShapeLayer layer];
        glassMask.contentsScale = screenScale;
        glassMask.fillColor = [UIColor whiteColor].CGColor;
        glassHost.layer.mask = glassMask;
        [_grabberBarView addSubview:glassHost];
    }
    glassHost.frame = CGRectMake(0, 0, w, h);
    UIVisualEffectView *blurV = (UIVisualEffectView *)[glassHost viewWithTag:9094];
    if (blurV) {
        blurV.effect = [UIBlurEffect effectWithStyle:targetBlurStyle];
    }
    glassHost.layer.mask.frame = glassHost.bounds;
    ((CAShapeLayer *)glassHost.layer.mask).path = fillPath.CGPath;

    // Layer 3: 轻透表面光泽渐变（叠加于真实毛玻璃之上，提供前 3 秒内部呼吸载体）
    if (!bezelBody) {
        bezelBody = [CAGradientLayer layer];
        bezelBody.name = @"lcBezelBody";
        bezelBody.contentsScale = screenScale;
        CAShapeLayer *bodyMask = [CAShapeLayer layer];
        bodyMask.contentsScale = screenScale;
        bodyMask.fillColor = [UIColor whiteColor].CGColor;
        bezelBody.mask = bodyMask;
        [_grabberBarView.layer addSublayer:bezelBody];
    }
    bezelBody.frame = CGRectMake(0, 0, w, h);
    bezelBody.colors = bodyColors;
    bezelBody.startPoint = self.isPinnedRight ? CGPointMake(1.0, 0.5) : CGPointMake(0.0, 0.5);
    bezelBody.endPoint = self.isPinnedRight ? CGPointMake(0.0, 0.5) : CGPointMake(1.0, 0.5);
    bezelBody.mask.frame = bezelBody.bounds;
    ((CAShapeLayer *)bezelBody.mask).path = fillPath.CGPath;

    // Layer 4: 1.0pt 锐利暗色蚀刻细边（白底勾勒利落玻璃切面，黑底自动隐形）
    if (!bezelDarkRim) {
        bezelDarkRim = [CAShapeLayer layer];
        bezelDarkRim.name = @"lcBezelDarkRim";
        bezelDarkRim.contentsScale = screenScale;
        bezelDarkRim.fillColor = [UIColor clearColor].CGColor;
        bezelDarkRim.lineWidth = 1.05;
        bezelDarkRim.lineCap = kCALineCapRound;
        CAGradientLayer *darkFade = [CAGradientLayer layer];
        darkFade.contentsScale = screenScale;
        darkFade.colors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
            (__bridge id)[UIColor whiteColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
            (__bridge id)[UIColor clearColor].CGColor
        ];
        darkFade.locations = @[@0.04, @0.22, @0.50, @0.78, @0.96];
        darkFade.startPoint = CGPointMake(0.5, 0.0);
        darkFade.endPoint = CGPointMake(0.5, 1.0);
        bezelDarkRim.mask = darkFade;
        [_grabberBarView.layer addSublayer:bezelDarkRim];
    }
    bezelDarkRim.strokeColor = darkRimColor.CGColor;
    bezelDarkRim.frame = CGRectMake(0, 0, w, h);
    bezelDarkRim.mask.frame = bezelDarkRim.bounds;
    bezelDarkRim.path = rimPath.CGPath;

    // Layer 5: 0.9pt Retina 晶体高光棱边（黑底亮白/极光流光，白底与暗边构成双层玻璃倒角）
    if (!bezelRimGrad) {
        bezelRimGrad = [CAGradientLayer layer];
        bezelRimGrad.name = @"lcBezelRimGrad";
        bezelRimGrad.contentsScale = screenScale;
        bezelRimGrad.locations = @[@0.04, @0.24, @0.50, @0.76, @0.96];
        bezelRimGrad.startPoint = CGPointMake(0.5, 0.0);
        bezelRimGrad.endPoint = CGPointMake(0.5, 1.0);
        CAShapeLayer *rimMask = [CAShapeLayer layer];
        rimMask.contentsScale = screenScale;
        rimMask.fillColor = [UIColor clearColor].CGColor;
        rimMask.strokeColor = [UIColor whiteColor].CGColor;
        rimMask.lineWidth = 0.9;
        rimMask.lineCap = kCALineCapRound;
        bezelRimGrad.mask = rimMask;
        [_grabberBarView.layer addSublayer:bezelRimGrad];
    }
    bezelRimGrad.colors = rimGradColors;
    bezelRimGrad.frame = CGRectMake(0, 0, w, h);
    bezelRimGrad.mask.frame = bezelRimGrad.bounds;
    ((CAShapeLayer *)bezelRimGrad.mask).path = rimPath.CGPath;
    [CATransaction commit];

    if (!_didPlayIntroBreath && w > 0 && h > 0 && self.window != nil) {
        _didPlayIntroBreath = YES;
        [self playIntroBreathingEffect];
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window != nil && !_didPlayIntroBreath && _grabberBarView.bounds.size.width > 0) {
        _didPlayIntroBreath = YES;
        [self playIntroBreathingEffect];
    }
}

- (void)playIntroBreathingEffect {
    [self stopIntroBreathingEffect];

    NSArray<CAMediaTimingFunction *> *eases = @[
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]
    ];
    NSArray<NSNumber *> *times = @[@0.0, @0.25, @0.50, @0.75, @1.0];

    // 仅在前 3 秒内对弧线内部渐变体与棱镜高光弧执行 2 个周期的柔和透明度呼吸（每周期 1.5s，3 秒后自动静止）
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcBezelBody"]) {
            CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
            anim.values = @[@1.0, @0.18, @1.0, @0.18, @1.0];
            anim.keyTimes = times;
            anim.timingFunctions = eases;
            anim.duration = 3.0;
            anim.removedOnCompletion = YES;
            [sub addAnimation:anim forKey:@"lcIntroBreath"];
        } else if ([sub.name isEqualToString:@"lcBezelRimGrad"]) {
            CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
            anim.values = @[@1.0, @0.52, @1.0, @0.52, @1.0];
            anim.keyTimes = times;
            anim.timingFunctions = eases;
            anim.duration = 3.0;
            anim.removedOnCompletion = YES;
            [sub addAnimation:anim forKey:@"lcIntroBreath"];
        }
    }
}

- (void)stopIntroBreathingEffect {
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        [sub removeAnimationForKey:@"lcIntroBreath"];
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self stopIntroBreathingEffect];
    [self animateBezelBulgeDepth:18.0 duration:0.26];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [self animateBezelBulgeDepth:10.5 duration:0.36];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [self animateBezelBulgeDepth:10.5 duration:0.36];
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    // 扩展微珠触摸热区，便于单手贴边快速侧滑呼出
    return CGRectContainsPoint(CGRectInset(self.bounds, -24.0, -16.0), point);
}

- (void)handleTap {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onTap) self.onTap();
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    if (self.onUserInteraction) self.onUserInteraction();
    UIView *superview = self.superview;
    if (!superview) return;

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _didTriggerSwipeOpen = NO;
            [self animateBezelBulgeDepth:15.0 duration:0.22];
            break;
        case UIGestureRecognizerStateChanged: {
            if (_didTriggerSwipeOpen) return;
            CGPoint translation = [gesture translationInView:superview];
            CGPoint velocity = [gesture velocityInView:superview];
            CGFloat pull = self.isPinnedRight ? MAX(0.0, -translation.x) : MAX(0.0, translation.x);
            CGFloat dynamicDepth = MIN(10.5 + pull * 0.78, 26.0);
            [self animateBezelBulgeDepth:dynamicDepth duration:0.0];
            BOOL swipedInward = self.isPinnedRight
                ? (translation.x < -14.0 || velocity.x < -120.0)
                : (translation.x > 14.0 || velocity.x > 120.0);
            if (swipedInward) {
                _didTriggerSwipeOpen = YES;
                [self animateBezelBulgeDepth:10.5 duration:0.32];
                if (self.onSwipeToOpen) {
                    self.onSwipeToOpen();
                } else if (self.onTap) {
                    self.onTap();
                }
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            _didTriggerSwipeOpen = NO;
            [self animateBezelBulgeDepth:10.5 duration:0.36];
            break;
        default:
            break;
    }
}

- (void)handleLongPressMove:(UILongPressGestureRecognizer *)gesture {
    if (self.onUserInteraction) self.onUserInteraction();
    UIView *superview = self.superview;
    if (!superview) return;
    CGPoint loc = [gesture locationInView:superview];

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            [UIView animateWithDuration:0.16 animations:^{
                self.transform = CGAffineTransformMakeScale(1.18, 1.12);
                self.alpha = 1.0;
            }];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            self.center = loc;
            if (self.onPanMoved) self.onPanMoved(loc);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.5 options:0 animations:^{
                self.transform = CGAffineTransformIdentity;
            } completion:nil];
            if (self.onPanEnded) self.onPanEnded(self.center);
            break;
        }
        default:
            break;
    }
}

- (void)resetVisualState {
    self.transform = CGAffineTransformIdentity;
    self.alpha = 1.0;
}

@end

// MARK: - 无缝平滑交接过渡视图 (LCSwitcherHandoffView)

@interface LCSwitcherHandoffView : UIView

- (void)configureWithAppName:(NSString *)appName icon:(nullable UIImage *)icon status:(NSString *)status;
- (void)updateStatus:(NSString *)status;
- (void)showWithCompletion:(nullable void (^)(void))completion;

@end

@implementation LCSwitcherHandoffView {
    UIVisualEffectView *_blurView;
    UIView *_dimView;
    UIView *_cardView;
    UIImageView *_iconImageView;
    UILabel *_titleLabel;
    UILabel *_statusLabel;
    UIActivityIndicatorView *_spinner;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setupUI];
    }
    return self;
}

- (void)setupUI {
    self.alpha = 0.0;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIBlurEffect *blurEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _blurView = [[UIVisualEffectView alloc] initWithEffect:blurEffect];
    _blurView.frame = self.bounds;
    _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:_blurView];

    _dimView = [[UIView alloc] initWithFrame:self.bounds];
    _dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    [self addSubview:_dimView];

    _cardView = [[UIView alloc] init];
    _cardView.translatesAutoresizingMaskIntoConstraints = NO;
    _cardView.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
    _cardView.layer.cornerRadius = 24.0;
    _cardView.layer.cornerCurve = kCACornerCurveContinuous;
    _cardView.layer.borderWidth = 0.8;
    _cardView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    _cardView.layer.shadowColor = [UIColor blackColor].CGColor;
    _cardView.layer.shadowOpacity = 0.45;
    _cardView.layer.shadowRadius = 24.0;
    _cardView.layer.shadowOffset = CGSizeMake(0, 8);
    [self addSubview:_cardView];

    _iconImageView = [[UIImageView alloc] init];
    _iconImageView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconImageView.contentMode = UIViewContentModeScaleAspectFill;
    _iconImageView.layer.cornerRadius = 18.0;
    _iconImageView.layer.cornerCurve = kCACornerCurveContinuous;
    _iconImageView.clipsToBounds = YES;
    _iconImageView.layer.borderWidth = 0.5;
    _iconImageView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    [_cardView addSubview:_iconImageView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightBold];
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 1;
    [_cardView addSubview:_titleLabel];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.color = [UIColor whiteColor];
    _spinner.hidesWhenStopped = NO;
    [_cardView addSubview:_spinner];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statusLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    _statusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.numberOfLines = 1;
    [_cardView addSubview:_statusLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_cardView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_cardView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_cardView.widthAnchor constraintEqualToConstant:240.0],

        [_iconImageView.topAnchor constraintEqualToAnchor:_cardView.topAnchor constant:28.0],
        [_iconImageView.centerXAnchor constraintEqualToAnchor:_cardView.centerXAnchor],
        [_iconImageView.widthAnchor constraintEqualToConstant:72.0],
        [_iconImageView.heightAnchor constraintEqualToConstant:72.0],

        [_titleLabel.topAnchor constraintEqualToAnchor:_iconImageView.bottomAnchor constant:16.0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:_cardView.leadingAnchor constant:16.0],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:_cardView.trailingAnchor constant:-16.0],

        [_spinner.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:16.0],
        [_spinner.centerXAnchor constraintEqualToAnchor:_cardView.centerXAnchor],

        [_statusLabel.topAnchor constraintEqualToAnchor:_spinner.bottomAnchor constant:12.0],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_cardView.leadingAnchor constant:16.0],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:_cardView.trailingAnchor constant:-16.0],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:_cardView.bottomAnchor constant:-24.0]
    ]];
}

- (void)configureWithAppName:(NSString *)appName icon:(nullable UIImage *)icon status:(NSString *)status {
    _titleLabel.text = appName;
    _iconImageView.image = icon ?: [UIImage systemImageNamed:@"app.fill"];
    _statusLabel.text = status;
    [_spinner startAnimating];
}

- (void)updateStatus:(NSString *)status {
    UILabel *lbl = _statusLabel;
    [UIView transitionWithView:lbl duration:0.15 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
        lbl.text = status;
    } completion:nil];
}

- (void)showWithCompletion:(nullable void (^)(void))completion {
    UIView *card = _cardView;
    card.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.alpha = 1.0;
        card.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        if (completion) completion();
    }];
}

@end

// MARK: - 画中画管理器 (LCPictureInPictureManager)

@interface LCPictureInPictureManager : NSObject <AVPictureInPictureControllerDelegate>

@property (nonatomic, strong, nullable) AVPictureInPictureController *pipController;
@property (nonatomic, strong, nullable) AVPictureInPictureVideoCallViewController *videoCallVC;
@property (nonatomic, strong, nullable) UIView *wrapperView;
@property (nonatomic, strong, nullable) UIWindow *sourceWindow;
@property (nonatomic, strong, nullable) UIView *capturedView;
@property (nonatomic, assign) CGRect savedFrame;
@property (nonatomic, assign) UIViewAutoresizing savedAutoresizingMask;
@property (nonatomic, assign) CGAffineTransform savedTransform;
@property (nonatomic, copy, nullable) void (^onPiPStateChanged)(BOOL active);

+ (instancetype)sharedManager;
- (BOOL)isPiPActive;
- (void)togglePiPWithCompletion:(nullable void (^)(BOOL active, NSString * _Nullable errorMessage))completion;
- (void)stopPiP;

@end

@implementation LCPictureInPictureManager

+ (instancetype)sharedManager {
    static LCPictureInPictureManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LCPictureInPictureManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self selector:@selector(handleAppWillTerminate) name:UIApplicationWillTerminateNotification object:nil];
        [center addObserver:self selector:@selector(handleAppDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)handleAppDidEnterBackground {
    // 如果 controller 还残留但 PiP 并未真正激活，说明上一轮关闭没有走完清理；
    // 进后台时立刻回收，避免系统把这个空会话重新拉起来。
    if (self.pipController && !self.pipController.isPictureInPictureActive) {
        [self cleanupAndRestore];
    }
}

- (void)handleAppWillTerminate {
    if (self.pipController) {
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = NO;
        self.pipController.delegate = nil;
        if (self.pipController.isPictureInPictureActive) {
            [self.pipController stopPictureInPicture];
        }
    }
    [self cleanupAndRestore];
}

- (BOOL)isPiPActive {
    if (gIsMultitaskHostMode) {
        id gnoix = LCGnoixBridge();
        if (gnoix) {
            @try { return [[gnoix valueForKey:@"isFocusedInPiP"] boolValue]; } @catch (__unused NSException *e) {}
        }
        Class pipCls = NSClassFromString(@"PiPManager");
        if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
            id pipMgr = [pipCls valueForKey:@"shared"];
            if (pipMgr) {
                @try {
                    return [[pipMgr valueForKey:@"isPiP"] boolValue];
                } @catch (__unused NSException *e) {}
            }
        }
    }
    return self.pipController && self.pipController.isPictureInPictureActive;
}

- (nullable UIWindow *)findPrimaryTargetWindow {
    Class overlayWinCls = NSClassFromString(@"LCSwitcherOverlayWindow");
    UIWindow *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *win in ws.windows) {
            if (overlayWinCls && [win isKindOfClass:overlayWinCls]) continue;
            if (win.hidden || !win.rootViewController) continue;
            NSString *clsName = NSStringFromClass([win class]);
            if ([clsName containsString:@"Keyboard"] || [clsName containsString:@"TextEffects"] || [clsName containsString:@"StatusBar"]) continue;
            if (win.isKeyWindow) return win;
            if (!fallback) fallback = win;
        }
    }
    return fallback;
}

- (void)togglePiPWithCompletion:(nullable void (^)(BOOL active, NSString * _Nullable errorMessage))completion {
    if (gIsMultitaskHostMode) {
        id gnoix = LCGnoixBridge();
        if (gnoix) {
            SEL toggleSel = NSSelectorFromString(@"toggleFocusedPiP");
            if ([gnoix respondsToSelector:toggleSel]) {
                ((void (*)(id, SEL))objc_msgSend)(gnoix, toggleSel);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    BOOL activeNow = NO;
                    @try { activeNow = [[gnoix valueForKey:@"isFocusedInPiP"] boolValue]; } @catch (__unused NSException *e) {}
                    if (completion) completion(activeNow, nil);
                });
                return;
            }
        }
        Class pipCls = NSClassFromString(@"PiPManager");
        if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
            id pipMgr = [pipCls valueForKey:@"shared"];
            if (pipMgr) {
                BOOL activeNow = NO;
                @try { activeNow = [[pipMgr valueForKey:@"isPiP"] boolValue]; } @catch (__unused NSException *e) {}
                if (activeNow) {
                    [pipMgr performSelector:NSSelectorFromString(@"stopPiP")];
                    if (completion) completion(NO, nil);
                    return;
                }
                Class dvcCls = NSClassFromString(@"DecoratedAppSceneViewController");
                UIViewController *activeDVC = nil;
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                        if (win.hidden || !win.rootViewController || !dvcCls) continue;
                        NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
                        while (q.count > 0) {
                            UIViewController *vc = q.firstObject;
                            [q removeObjectAtIndex:0];
                            if ([vc isKindOfClass:dvcCls] && !vc.view.hidden && vc.view.window) activeDVC = vc;
                            if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                            [q addObjectsFromArray:vc.childViewControllers];
                        }
                    }
                }
                if (activeDVC) {
                    id appSceneVC = [activeDVC valueForKey:@"appSceneVC"];
                    if (appSceneVC && [pipMgr respondsToSelector:NSSelectorFromString(@"startPiPWithVC:")]) {
                        [pipMgr performSelector:NSSelectorFromString(@"startPiPWithVC:") withObject:appSceneVC];
                        if (completion) completion(YES, nil);
                        return;
                    }
                }
            }
        }
        // 多任务宿主模式下绝不回退截取宿主 LC 的 UIWindow！
        if (completion) completion(NO, @"未找到活跃的多任务子进程窗口");
        return;
    }

    if ([self isPiPActive]) {
        [self stopPiP];
        if (completion) completion(NO, nil);
        return;
    }

    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        if (completion) completion(NO, @"当前设备或容器不支持画中画");
        return;
    }

    // 上一次会话可能停在“已创建 controller 但没真正激活”（启动被拒/延迟中再次点击）。
    // 必须先清理旧会话，否则旧 videoCallVC 被覆盖后其 view 上仍挂着 bounds KVO，释放即崩。
    if (self.pipController || self.videoCallVC) {
        [self cleanupAndRestore];
    }

    UIWindow *targetWin = [self findPrimaryTargetWindow];
    if (!targetWin || !targetWin.rootViewController.view) {
        if (completion) completion(NO, @"未找到可投屏的应用窗口");
        return;
    }

    NSError *audioErr = nil;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionMixWithOthers error:&audioErr];
    [[AVAudioSession sharedInstance] setActive:YES error:&audioErr];

    CGSize sourceSize = targetWin.bounds.size;
    if (sourceSize.width < 10 || sourceSize.height < 10) {
        sourceSize = CGSizeMake(320.0, 480.0);
    }

    AVPictureInPictureVideoCallViewController *vc = [[AVPictureInPictureVideoCallViewController alloc] init];
    vc.preferredContentSize = sourceSize;

    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, sourceSize.width, sourceSize.height)];
    wrapper.layer.anchorPoint = CGPointZero;
    wrapper.layer.position = CGPointZero;
    [vc.view addSubview:wrapper];

    AVPictureInPictureControllerContentSource *contentSource = [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:targetWin contentViewController:vc];
    AVPictureInPictureController *controller = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
    // 绝不能让系统在 App 进入后台/被划掉时自动重启 PiP：
    // 上一轮刚关闭、内容视图已归还时自动重启会得到一个没有内容的黑屏 PiP 窗口。
    controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    controller.delegate = self;
    SEL controlsSel = NSSelectorFromString(@"setControlsStyle:");
    if ([controller respondsToSelector:controlsSel]) {
        @try {
            [controller setValue:@(1) forKey:@"controlsStyle"];
        } @catch (__unused NSException *e) {}
    }

    self.sourceWindow = targetWin;
    self.videoCallVC = vc;
    self.wrapperView = wrapper;
    self.pipController = controller;

    [vc.view addObserver:self forKeyPath:@"bounds" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // 期间可能已被 stopPiP / 新会话替换，旧 block 不能再启动
        if (self.pipController != controller) {
            if (completion) completion(NO, nil);
            return;
        }
        [controller startPictureInPicture];
        if (completion) completion(YES, nil);
    });
}

- (void)stopPiP {
    AVPictureInPictureController *controller = self.pipController;
    if (!controller) {
        [self cleanupAndRestore];
        return;
    }
    controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    if (controller.isPictureInPictureActive) {
        [controller stopPictureInPicture];
    } else {
        [self cleanupAndRestore];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if ([keyPath isEqualToString:@"bounds"] && object == self.videoCallVC.view && self.wrapperView) {
        CGRect rect = self.videoCallVC.view.bounds;
        if (rect.size.width > 1.0 && rect.size.height > 1.0) {
            CGFloat baseW = MAX(self.wrapperView.bounds.size.width, 1.0);
            CGFloat baseH = MAX(self.wrapperView.bounds.size.height, 1.0);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.wrapperView.transform = CGAffineTransformMakeScale(rect.size.width / baseW, rect.size.height / baseH);
            });
        }
    }
}

- (void)cleanupAndRestore {
    AVPictureInPictureController *controller = self.pipController;
    if (controller) {
        // 先摘掉 delegate，避免 stop 触发的回调再次进入 cleanup。
        controller.delegate = nil;
        if (controller.isPictureInPictureActive) {
            [controller stopPictureInPicture];
        }
    }

    if (self.videoCallVC) {
        @try {
            [self.videoCallVC.view removeObserver:self forKeyPath:@"bounds"];
        } @catch (__unused NSException *e) {}
    }

    UIWindow *win = self.sourceWindow;
    UIView *view = self.capturedView;
    if (win && view) {
        view.transform = self.savedTransform;
        view.autoresizingMask = self.savedAutoresizingMask;
        view.frame = win.bounds;
        if (view.superview != win) {
            [win addSubview:view];
        }
    }

    self.wrapperView.transform = CGAffineTransformIdentity;
    self.wrapperView = nil;
    self.videoCallVC = nil;
    self.pipController = nil;
    self.capturedView = nil;
    self.sourceWindow = nil;

    if (self.onPiPStateChanged) {
        self.onPiPStateChanged(NO);
    }
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pictureInPictureController != self.pipController) return;
        UIWindow *win = self.sourceWindow;
        UIView *contentView = win.rootViewController.view;
        if (!win || !contentView || !self.wrapperView || !self.videoCallVC) return;

        self.capturedView = contentView;
        self.savedFrame = contentView.frame;
        self.savedAutoresizingMask = contentView.autoresizingMask;
        self.savedTransform = contentView.transform;

        CGSize size = win.bounds.size;
        if (size.width < 10 || size.height < 10) size = CGSizeMake(320.0, 480.0);
        self.wrapperView.frame = CGRectMake(0, 0, size.width, size.height);
        contentView.transform = CGAffineTransformIdentity;
        contentView.frame = CGRectMake(0, 0, size.width, size.height);
        [self.wrapperView addSubview:contentView];
        self.videoCallVC.preferredContentSize = size;

        if (self.onPiPStateChanged) {
            self.onPiPStateChanged(YES);
        }
    });
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pictureInPictureController != self.pipController) return;
        [self cleanupAndRestore];
    });
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    NSLog(@"[LCSwitcher] ❌ 画中画启动失败: %@", error.localizedDescription);
    if (pictureInPictureController != self.pipController) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pictureInPictureController != self.pipController) return;
        [self cleanupAndRestore];
    });
}

@end

// MARK: - 单任务侧边抽屉面板视图 (LCSwitcherDrawerView)


// MARK: - 弧形轮盘 (LCSwitcherWheelView)
// 抽屉「展示样式 = 轮盘」时替代列表：图标沿大圆弧排布，纵向拖动旋转，
// 焦点位放大并显示名称；索引取模，应用多少都能一直转。

@interface LCWheelItem : NSObject
@property (nonatomic, strong) LCSwitcherAppInfo *app;
@property (nonatomic) BOOL foreground;
@property (nonatomic) BOOL running;
@property (nonatomic) BOOL pinned;
@end

@implementation LCWheelItem
@end

@interface LCSwitcherWheelView : UIView
@property (nonatomic, copy, nullable) void (^onSelectApp)(LCSwitcherAppInfo *app);
@property (nonatomic, copy, nullable) void (^onLongPressApp)(LCSwitcherAppInfo *app);
- (void)setItems:(NSArray<LCWheelItem *> *)items;
@end

@implementation LCSwitcherWheelView {
    NSArray<LCWheelItem *> *_items;
    NSMutableArray<UIView *> *_nodes;
    NSMutableArray<UIImageView *> *_icons;
    NSMutableArray<UILabel *> *_labels;
    NSMutableArray<UIView *> *_dots;
    CGFloat _position;      // 连续索引（可以小于 0 或大于 count，取模后使用）
    CGFloat _velocity;
    CGFloat _target;
    NSTimer *_ticker;
    NSInteger _lastFocus;
    UISelectionFeedbackGenerator *_selection;
    CGFloat _stepAngle;
    CGFloat _radius;
}

static const NSInteger LCWheelSpan = 3;      // 焦点两侧各显示 3 个
static const NSInteger LCWheelNodeCount = 7;

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
        self.accessibilityLabel = @"应用轮盘";
        _stepAngle = 0.30;   // ≈17°，窄条里也能看出弧线
        _selection = [UISelectionFeedbackGenerator new];
        [self buildNodes];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
        [self addGestureRecognizer:tap];
        UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        press.minimumPressDuration = 0.5;
        press.cancelsTouchesInView = YES;
        [self addGestureRecognizer:press];
    }
    return self;
}

- (void)dealloc {
    [_ticker invalidate];
}

- (void)buildNodes {
    _nodes = [NSMutableArray arrayWithCapacity:LCWheelNodeCount];
    _icons = [NSMutableArray arrayWithCapacity:LCWheelNodeCount];
    _labels = [NSMutableArray arrayWithCapacity:LCWheelNodeCount];
    _dots = [NSMutableArray arrayWithCapacity:LCWheelNodeCount];
    for (NSInteger i = 0; i < LCWheelNodeCount; i++) {
        UIView *node = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 76, 96)];
        node.userInteractionEnabled = NO;

        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(10, 0, 56, 56)];
        icon.contentMode = UIViewContentModeScaleAspectFill;
        icon.clipsToBounds = YES;
        icon.layer.cornerRadius = 13.0;
        icon.layer.cornerCurve = kCACornerCurveContinuous;
        icon.layer.borderWidth = 0.5;
        icon.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        [node addSubview:icon];

        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(54, 46, 9, 9)];
        dot.backgroundColor = [UIColor colorWithRed:0.19 green:0.88 blue:0.47 alpha:1.0];
        dot.layer.cornerRadius = 4.5;
        dot.layer.borderWidth = 1.0;
        dot.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.35].CGColor;
        dot.hidden = YES;
        [node addSubview:dot];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(-12, 60, 100, 34)];
        label.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 2;
        label.hidden = YES;
        [node addSubview:label];

        node.hidden = YES;
        [self addSubview:node];
        [_nodes addObject:node];
        [_icons addObject:icon];
        [_labels addObject:label];
        [_dots addObject:dot];
    }
}

- (void)setItems:(NSArray<LCWheelItem *> *)items {
    _items = items ?: @[];
    [_ticker invalidate];
    _ticker = nil;
    _velocity = 0;
    _position = 0;
    _lastFocus = NSNotFound;
    for (UIView *node in _nodes) node.hidden = _items.count == 0;
    [self setNeedsLayout];
    [self layoutNodes];
    [self updateAccessibilityValue];
}

- (NSInteger)normalizedIndex:(NSInteger)index count:(NSInteger)count {
    if (count <= 0) return 0;
    NSInteger value = index % count;
    return value < 0 ? value + count : value;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutNodes];
}

- (void)layoutNodes {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    NSInteger count = (NSInteger)_items.count;
    if (count <= 0 || w <= 1.0 || h <= 1.0) return;

    // 1.5.1 的弧形：圆心在画布右侧外，焦点在左侧
    _radius = 260.0;
    CGFloat centerX = 64.0 + _radius;
    CGFloat centerY = h * 0.46;
    NSInteger focus = (NSInteger)lround(_position);
    CGFloat fractional = _position - (CGFloat)focus;

    for (NSInteger slot = 0; slot < LCWheelNodeCount; slot++) {
        NSInteger k = slot - LCWheelSpan;
        CGFloat delta = (CGFloat)k - fractional;
        if (fabs(delta) > (CGFloat)LCWheelSpan + 0.5) {
            _nodes[slot].hidden = YES;
            continue;
        }
        NSInteger idx = [self normalizedIndex:focus + k count:count];
        LCWheelItem *item = _items[idx];
        UIView *node = _nodes[slot];
        UIImageView *icon = _icons[slot];
        UILabel *label = _labels[slot];
        UIView *dot = _dots[slot];

        node.hidden = NO;
        node.tag = idx;

        CGFloat angle = delta * _stepAngle;
        CGFloat x = centerX - _radius * cos(angle);
        CGFloat y = centerY + _radius * sin(angle);

        CGFloat closeness = MAX(0.0, 1.0 - fabs(delta) / 3.4);
        CGFloat scale = 0.55 + 0.57 * closeness * closeness;
        node.center = CGPointMake(x, y);
        node.transform = CGAffineTransformMakeScale(scale, scale);
        node.alpha = 0.22 + 0.78 * closeness;
        node.layer.zPosition = 100.0 - fabs(delta);

        UIImage *image = item.app.icon ?: [UIImage systemImageNamed:@"app.fill"];
        if (icon.image != image) icon.image = image;
        icon.alpha = item.running ? 1.0 : 0.9;
        BOOL isFocus = fabs(delta) < 0.35;
        CGFloat labelWidth = MIN(180.0, MAX(120.0, w - 20.0));
        label.frame = CGRectMake((76.0 - labelWidth) * 0.5, 58.0, labelWidth, 30.0);
        label.hidden = !isFocus;
        label.text = item.app.name;
        label.alpha = isFocus ? 1.0 : 0.0;
        dot.hidden = !item.running;
        dot.backgroundColor = item.foreground
            ? [UIColor colorWithRed:0.19 green:0.88 blue:0.47 alpha:1.0]
            : [UIColor colorWithRed:0.30 green:0.72 blue:1.0 alpha:1.0];
        icon.layer.borderColor = item.foreground
            ? [UIColor colorWithRed:0.36 green:0.95 blue:0.58 alpha:0.95].CGColor
            : [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        icon.layer.borderWidth = item.foreground ? 2.5 : (isFocus ? 1.2 : 0.5);
    }
    [self updateAccessibilityValue];
}

- (NSInteger)focusIndex {
    NSInteger count = (NSInteger)_items.count;
    if (count <= 0) return 0;
    return [self normalizedIndex:(NSInteger)lround(_position) count:count];
}

- (void)updateAccessibilityValue {
    NSInteger count = (NSInteger)_items.count;
    if (count <= 0) {
        self.accessibilityValue = @"没有应用";
        return;
    }
    LCWheelItem *item = _items[[self focusIndex]];
    self.accessibilityValue = [NSString stringWithFormat:@"%@，第 %ld 个，共 %ld 个",
                               item.app.name ?: @"应用", (long)([self focusIndex] + 1), (long)count];
}

- (void)emitFocusFeedbackIfNeeded {
    NSInteger focus = [self focusIndex];
    if (focus == _lastFocus) return;
    _lastFocus = focus;
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        [_selection selectionChanged];
    }
}

- (void)startTicker {
    [_ticker invalidate];
    __weak typeof(self) weakSelf = self;
    _ticker = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { [timer invalidate]; return; }
        [strongSelf tickSpring];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_ticker forMode:NSRunLoopCommonModes];
}

- (void)tickSpring {
    CGFloat dt = 1.0 / 60.0;
    CGFloat stiffness = 190.0;
    CGFloat damping = 26.0;
    CGFloat accel = (_target - _position) * stiffness - _velocity * damping;
    _velocity += accel * dt;
    _position += _velocity * dt;
    if (fabs(_target - _position) < 0.0015 && fabs(_velocity) < 0.05) {
        _position = _target;
        [_ticker invalidate];
        _ticker = nil;
    }
    [self layoutNodes];
    [self emitFocusFeedbackIfNeeded];
}

- (void)animateToIndex:(NSInteger)index {
    NSInteger count = (NSInteger)_items.count;
    if (count <= 0) return;
    CGFloat current = _position;
    NSInteger focus = (NSInteger)lround(current);
    NSInteger delta = index - [self normalizedIndex:focus count:count];
    if (delta > count / 2) delta -= count;
    if (delta < -(count / 2)) delta += count;
    _target = current + (CGFloat)delta;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        _position = _target;
        [self layoutNodes];
        [self emitFocusFeedbackIfNeeded];
        return;
    }
    [self startTicker];
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    if (_items.count <= 0) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [_ticker invalidate];
        _ticker = nil;
        _velocity = 0;
    }
    CGPoint translation = [gesture translationInView:self];
    CGFloat pointsPerStep = MAX(_radius * _stepAngle, 24.0);
    _position -= translation.y / pointsPerStep;
    [gesture setTranslation:CGPointZero inView:self];

    if (gesture.state == UIGestureRecognizerStateEnded ||
        gesture.state == UIGestureRecognizerStateCancelled) {
        CGFloat velocity = -[gesture velocityInView:self].y / pointsPerStep;
        if (UIAccessibilityIsReduceMotionEnabled()) {
            _position = round(_position);
            [self layoutNodes];
            [self emitFocusFeedbackIfNeeded];
            return;
        }
        _target = round(_position + velocity * 0.18);
        [self startTicker];
    } else {
        [self layoutNodes];
        [self emitFocusFeedbackIfNeeded];
    }
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
    CGPoint point = [gesture locationInView:self];
    for (UIView *node in _nodes) {
        if (node.hidden) continue;
        if (!CGRectContainsPoint(node.frame, point)) continue;
        NSInteger idx = node.tag;
        if (idx == [self focusIndex]) {
            LCWheelItem *item = _items[idx];
            if (self.onSelectApp) self.onSelectApp(item.app);
        } else {
            [self animateToIndex:idx];
        }
        return;
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    CGPoint point = [gesture locationInView:self];
    for (UIView *node in _nodes) {
        if (node.hidden) continue;
        if (!CGRectContainsPoint(node.frame, point)) continue;
        LCWheelItem *item = _items[node.tag];
        if (self.onLongPressApp) self.onLongPressApp(item.app);
        return;
    }
}

- (void)accessibilityIncrement {
    [self animateToIndex:[self normalizedIndex:[self focusIndex] + 1 count:(NSInteger)_items.count]];
}

- (void)accessibilityDecrement {
    [self animateToIndex:[self normalizedIndex:[self focusIndex] - 1 count:(NSInteger)_items.count]];
}

@end

@interface LCSwitcherDrawerView : UIView

@property (nonatomic, copy, nullable) void (^onSelectApp)(LCSwitcherAppInfo *app);
@property (nonatomic, copy, nullable) void (^onLongPressApp)(LCSwitcherAppInfo *app);
@property (nonatomic, copy, nullable) void (^onReturnHome)(void);
@property (nonatomic, copy, nullable) void (^onLongPressHome)(void);
@property (nonatomic, copy, nullable) void (^onToggleAutoRotate)(BOOL enabled);
@property (nonatomic, copy, nullable) void (^onChangeScreenScale)(CGFloat scale);
@property (nonatomic, copy, nullable) void (^onTogglePiP)(void);
@property (nonatomic, copy, nullable) void (^onToggleTrueFullscreen)(void);
@property (nonatomic, copy, nullable) void (^onOpenSettings)(void);
@property (nonatomic, copy, nullable) void (^onClose)(void);
@property (nonatomic, copy, nullable) void (^onUserInteraction)(void);

- (void)reloadWithApps:(NSArray<LCSwitcherAppInfo *> *)apps runningFolder:(NSString *)runningFolder foregroundUUID:(nullable NSString *)foregroundUUID runningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs;
- (void)playEntranceWaveFromRight:(BOOL)fromRight;
- (void)setAutoRotateEnabled:(BOOL)enabled;
- (void)setAutoRotateRowHidden:(BOOL)hidden;
- (void)setScreenScale:(CGFloat)scale;
- (void)setPiPActive:(BOOL)active;
- (void)setTrueFullscreenActive:(BOOL)active;

@end

// 隐藏应用角标：黑底 + 划线眼睛，放在图标左上角，和右上角的前台/后台状态点、置顶图钉互不冲突
static void LCAddHiddenAppBadge(UIView *hostView, UIView *iconView, CGFloat chipSize) {
    if (!hostView || !iconView || chipSize < 8.0) return;

    UIView *chip = [[UIView alloc] init];
    chip.translatesAutoresizingMaskIntoConstraints = NO;
    chip.userInteractionEnabled = NO;
    chip.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
    chip.layer.cornerRadius = chipSize * 0.5;
    chip.layer.borderWidth = 0.5;
    chip.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:chipSize * 0.52
                                                                                       weight:UIImageSymbolWeightBold];
    UIImageView *glyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"eye.slash.fill" withConfiguration:cfg]];
    glyph.translatesAutoresizingMaskIntoConstraints = NO;
    glyph.userInteractionEnabled = NO;
    glyph.tintColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    [chip addSubview:glyph];
    [hostView addSubview:chip];

    [NSLayoutConstraint activateConstraints:@[
        [chip.widthAnchor constraintEqualToConstant:chipSize],
        [chip.heightAnchor constraintEqualToConstant:chipSize],
        [chip.centerXAnchor constraintEqualToAnchor:iconView.leadingAnchor constant:chipSize * 0.5],
        [chip.centerYAnchor constraintEqualToAnchor:iconView.topAnchor constant:chipSize * 0.5],
        [glyph.centerXAnchor constraintEqualToAnchor:chip.centerXAnchor],
        [glyph.centerYAnchor constraintEqualToAnchor:chip.centerYAnchor]
    ]];
}

@interface LCSwitcherDrawerView ()
- (CGPoint)wheelCenterInSelf;
- (void)applyWheelChrome:(BOOL)wheel;
- (void)applyWheelControls:(BOOL)wheel;
@end

@implementation LCSwitcherDrawerView {
    UIView *_contentContainerView;
    UIVisualEffectView *_blurView;
    CAGradientLayer *_glassSheenLayer;
    CAGradientLayer *_borderGradientLayer;
    CAShapeLayer *_borderMaskLayer;
    UIView *_controlsPanel;
    UIStackView *_controlsStack;
    UIView *_scalePopoverBar;
    BOOL _isScalePopoverOpen;
    UIView *_bottomDockContainer;
    UIStackView *_bottomButtonsStack;
    UIButton *_homeActionButton;
    UIButton *_scaleActionButton;
    UILabel *_scaleActionTitleLabel;
    UIButton *_pipActionButton;
    UILabel *_pipActionTitleLabel;
    UIButton *_fullscreenActionButton;
    UILabel *_fullscreenActionTitleLabel;
    UIButton *_rotateActionButton;
    UILabel *_rotateActionTitleLabel;
    UIButton *_settingsActionButton;
    BOOL _isAutoRotateOn;
    UIButton *_scaleValueBadge;
    UISlider *_scaleSlider;
    UIScrollView *_scrollView;
    UIStackView *_stackView;
    LCSwitcherWheelView *_wheelView;
    UIView *_blurClipView;
    UIView *_blurVMaskView;
    CALayer *_blurRingMask;
    UIView *_wheelGlowView;
    UIView *_wheelBackdrop;
    UIImageView *_arcMaskView;
    CGSize _ringMaskSize;
    CGPoint _ringMaskCenter;
    CAGradientLayer *_blurHMask;
    CAGradientLayer *_blurVMask;
    UIColor *_glassBaseColor;
    UIVisualEffectView *_dockBlurView;
    NSLayoutConstraint *_dockHeightConstraint;
    BOOL _wheelChrome;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setupUI];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _contentContainerView.frame = self.bounds;
    _glassSheenLayer.frame = _contentContainerView.bounds;
    _borderGradientLayer.frame = _contentContainerView.bounds;
    CGRect borderRect = CGRectInset(_contentContainerView.bounds, 0.5, 0.5);
    _borderMaskLayer.path = [UIBezierPath bezierPathWithRoundedRect:borderRect cornerRadius:31.5].CGPath;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:32.0].CGPath;
    _blurClipView.frame = _contentContainerView.bounds;
    _blurVMaskView.frame = _blurClipView.bounds;
    _blurHMask.frame = _blurClipView.bounds;
    _blurVMask.frame = _blurVMaskView.bounds;

    if (_wheelChrome) {
        [self updateArcMaskImage];
        _arcMaskView.frame = _blurClipView.bounds;
        _blurClipView.maskView = _arcMaskView;
        _blurClipView.layer.mask = nil;
    } else {
        _blurClipView.maskView = nil;
    }

    _contentContainerView.backgroundColor = _wheelChrome ? UIColor.clearColor : _glassBaseColor;
    _contentContainerView.layer.cornerRadius = _wheelChrome ? 0.0 : 32.0;
    _blurClipView.hidden = NO;
    _wheelGlowView.hidden = YES;
    _wheelBackdrop.hidden = !_wheelChrome;

    if (_wheelChrome) {
        CGPoint center = [self wheelCenterInSelf];
        _wheelBackdrop.frame = self.bounds;
        [_contentContainerView sendSubviewToBack:_wheelBackdrop];
        CGFloat glowSize = 620.0;
        _wheelGlowView.frame = CGRectMake(center.x - glowSize * 0.5,
                                          center.y - glowSize * 0.5,
                                          glowSize, glowSize);
        if ([_wheelGlowView.layer.sublayers.firstObject isKindOfClass:[CAGradientLayer class]]) {
            ((CAGradientLayer *)_wheelGlowView.layer.sublayers.firstObject).frame = _wheelGlowView.bounds;
        }
    }
    if (_wheelChrome) {
        // 用 transform 把底部 Dock 挪到右侧竖排位置：Auto Layout 只改 center/bounds，
        // 不会覆盖 transform，所以每次布局重算一次位移即可。
        [_bottomDockContainer.superview layoutIfNeeded];
        CGRect dockRect = [self convertRect:_bottomDockContainer.bounds fromView:_bottomDockContainer];
        CGFloat targetCenterY = CGRectGetHeight(self.bounds) * 0.46;
        CGFloat targetRight = CGRectGetWidth(self.bounds) - 10.0;
        CGFloat dx = targetRight - CGRectGetMaxX(dockRect);
        CGFloat dy = targetCenterY - CGRectGetMidY(dockRect);
        _bottomDockContainer.transform = CGAffineTransformMakeTranslation(dx, dy);
    } else {
        _bottomDockContainer.transform = CGAffineTransformIdentity;
    }

    CGFloat wheelHeight;
    if (_wheelChrome) {
        // 贴边轮盘：竖向功能栏约 208pt，上面都留给轮盘
        wheelHeight = MAX(200.0, CGRectGetHeight(self.bounds) - 244.0);
    } else {
        CGFloat controlsTop = _controlsPanel.frame.origin.y > 40.0 ? _controlsPanel.frame.origin.y : CGRectGetHeight(self.bounds) - 88.0;
        wheelHeight = MAX(120.0, controlsTop - 14.0);
    }
    CGFloat wheelWidth = MAX(0.0, CGRectGetWidth(self.bounds) - 8.0);
    _wheelView.frame = CGRectMake(4.0, 6.0, wheelWidth, wheelHeight);
    [CATransaction commit];
}

- (void)setupUI {
    // 外层不裁剪以完整渲染浮动柔影；所有内容放入内层 32pt 连续圆角玻璃容器
    self.clipsToBounds = NO;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingNone;
    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.42;
    self.layer.shadowRadius = 32.0;
    self.layer.shadowOffset = CGSizeMake(0, 14);

    _contentContainerView = [[UIView alloc] initWithFrame:self.bounds];
    _contentContainerView.clipsToBounds = YES;
    // 原先是写死的深色底（0.06/0.07/0.11 @24%），浅色模式下像蒙了一层灰。
    // 现在按明暗模式取值；打开“降低透明度”时改用不透明底，避免文字糊在壁纸上。
    _glassBaseColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        BOOL dark = traits.userInterfaceStyle == UIUserInterfaceStyleDark;
        if (UIAccessibilityIsReduceTransparencyEnabled()) {
            return dark ? [UIColor colorWithWhite:0.10 alpha:0.98] : [UIColor colorWithWhite:0.97 alpha:0.98];
        }
        return dark ? [UIColor colorWithRed:0.06 green:0.07 blue:0.11 alpha:0.24]
                    : [UIColor colorWithWhite:1.0 alpha:0.42];
    }];
    _contentContainerView.backgroundColor = _glassBaseColor;
    _contentContainerView.layer.cornerRadius = 32.0;
    _contentContainerView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_contentContainerView];

    UIBlurEffect *blurEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _blurView = [[UIVisualEffectView alloc] initWithEffect:blurEffect];
    _blurView.frame = _contentContainerView.bounds;
    _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_contentContainerView addSubview:_blurView];

    // 贴边轮盘用：左右 + 上下双向渐隐的模糊带。外层做横向淡出（左边缘不再有硬线），
    // 内层做纵向淡出（上下各留 26%，比之前更柔）。
    _blurClipView = [[UIView alloc] initWithFrame:_contentContainerView.bounds];
    _blurClipView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _blurClipView.userInteractionEnabled = NO;
    [_contentContainerView addSubview:_blurClipView];
    [_blurView removeFromSuperview];

    _blurVMaskView = [[UIView alloc] initWithFrame:_blurClipView.bounds];
    _blurVMaskView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _blurVMaskView.userInteractionEnabled = NO;
    [_blurClipView addSubview:_blurVMaskView];

    _blurView.frame = _blurVMaskView.bounds;
    _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_blurVMaskView addSubview:_blurView];

    _blurHMask = [CAGradientLayer layer];
    _blurHMask.colors = @[
        (__bridge id)[UIColor clearColor].CGColor,
        (__bridge id)[UIColor blackColor].CGColor,
        (__bridge id)[UIColor blackColor].CGColor
    ];
    _blurHMask.locations = @[@0.0, @0.82, @1.0];
    _blurHMask.startPoint = CGPointMake(0.0, 0.5);
    _blurHMask.endPoint = CGPointMake(1.0, 0.5);

    _blurRingMask = [CALayer layer];
    _blurRingMask.contentsGravity = kCAGravityResize;

    _blurVMask = [CAGradientLayer layer];
    _blurVMask.colors = @[
        (__bridge id)[UIColor clearColor].CGColor,
        (__bridge id)[UIColor blackColor].CGColor,
        (__bridge id)[UIColor blackColor].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];
    _blurVMask.locations = @[@0.0, @0.30, @0.70, @1.0];
    _blurVMask.startPoint = CGPointMake(0.5, 0.0);
    _blurVMask.endPoint = CGPointMake(0.5, 1.0);

    // Liquid Glass 顶部斜向漫反射高光层
    _glassSheenLayer = [CAGradientLayer layer];
    _glassSheenLayer.colors = @[
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.03].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];
    _glassSheenLayer.locations = @[@0.0, @0.32, @1.0];
    _glassSheenLayer.startPoint = CGPointMake(0.05, 0.0);
    _glassSheenLayer.endPoint = CGPointMake(0.95, 1.0);
    [_contentContainerView.layer addSublayer:_glassSheenLayer];

    // 1. 全出血通透滚动列表：上下直接以外层 32pt 玻璃边界裁剪，绝无任何内部横线截断边界
    _scrollView = [[UIScrollView alloc] init];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.contentInset = UIEdgeInsetsMake(14.0, 0.0, 76.0, 0.0);
    [_contentContainerView addSubview:_scrollView];

    _arcMaskView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _arcMaskView.contentMode = UIViewContentModeScaleToFill;
    _arcMaskView.userInteractionEnabled = NO;

    _wheelBackdrop = [[UIView alloc] initWithFrame:CGRectZero];
    _wheelBackdrop.backgroundColor = UIColor.clearColor;
    _wheelBackdrop.hidden = YES;
    UITapGestureRecognizer *backdropTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleWheelBackdropTap)];
    [_wheelBackdrop addGestureRecognizer:backdropTap];
    [_contentContainerView addSubview:_wheelBackdrop];

    _wheelGlowView = [[UIView alloc] initWithFrame:CGRectZero];
    _wheelGlowView.userInteractionEnabled = NO;
    _wheelGlowView.hidden = YES;
    CAGradientLayer *glow = [CAGradientLayer layer];
    glow.type = kCAGradientLayerRadial;
    glow.colors = @[
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.42].CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.30].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];
    glow.locations = @[@0.0, @0.55, @1.0];
    glow.startPoint = CGPointMake(0.5, 0.5);
    glow.endPoint = CGPointMake(1.0, 0.5);
    [_wheelGlowView.layer addSublayer:glow];
    _wheelGlowView.tag = 8801;
    [_contentContainerView addSubview:_wheelGlowView];

    _wheelView = [[LCSwitcherWheelView alloc] initWithFrame:CGRectZero];
    _wheelView.hidden = YES;
    __weak typeof(self) weakWheelSelf = self;
    _wheelView.onSelectApp = ^(LCSwitcherAppInfo *app) {
        __strong typeof(weakWheelSelf) strongSelf = weakWheelSelf;
        if (strongSelf.onSelectApp && app) strongSelf.onSelectApp(app);
    };
    _wheelView.onLongPressApp = ^(LCSwitcherAppInfo *app) {
        __strong typeof(weakWheelSelf) strongSelf = weakWheelSelf;
        if (strongSelf.onLongPressApp && app) strongSelf.onLongPressApp(app);
    };
    [_contentContainerView addSubview:_wheelView];

    _stackView = [[UIStackView alloc] init];
    _stackView.translatesAutoresizingMaskIntoConstraints = NO;
    _stackView.axis = UILayoutConstraintAxisVertical;
    _stackView.spacing = 8.0;
    _stackView.alignment = UIStackViewAlignmentFill;
    _stackView.distribution = UIStackViewDistributionFill;
    [_scrollView addSubview:_stackView];

    [self setupControlsPanel];
    [_contentContainerView addSubview:_controlsPanel];

    // 外圈方向性高光折射边框（左上受光最亮，右下柔和回光，置于最顶层）
    _borderGradientLayer = [CAGradientLayer layer];
    _borderGradientLayer.colors = @[
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.24].CGColor
    ];
    _borderGradientLayer.locations = @[@0.0, @0.48, @1.0];
    _borderGradientLayer.startPoint = CGPointMake(0.0, 0.0);
    _borderGradientLayer.endPoint = CGPointMake(1.0, 1.0);
    _borderMaskLayer = [CAShapeLayer layer];
    _borderMaskLayer.fillColor = [UIColor clearColor].CGColor;
    _borderMaskLayer.strokeColor = [UIColor whiteColor].CGColor;
    _borderMaskLayer.lineWidth = 1.0;
    _borderGradientLayer.mask = _borderMaskLayer;
    [_contentContainerView.layer addSublayer:_borderGradientLayer];

    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:_contentContainerView.topAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:_contentContainerView.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:_contentContainerView.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:_contentContainerView.bottomAnchor],

        [_controlsPanel.leadingAnchor constraintEqualToAnchor:_contentContainerView.leadingAnchor constant:11.0],
        [_controlsPanel.trailingAnchor constraintEqualToAnchor:_contentContainerView.trailingAnchor constant:-11.0],
        [_controlsPanel.bottomAnchor constraintEqualToAnchor:_contentContainerView.bottomAnchor constant:-11.0],

        [_stackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_stackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:12.0],
        [_stackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-12.0],
        [_stackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [_stackView.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-24.0]
    ]];
}

- (void)handleClose {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onClose) self.onClose();
}

- (void)handleReturnHome {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onReturnHome) self.onReturnHome();
}

- (UIButton *)createBottomActionButtonWithSymbol:(NSString *)symbolName
                                           title:(NSString *)title
                                           tint:(UIColor *)tintColor
                                      titleLabel:(UILabel * __strong *)outTitleLabel
                                          action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor clearColor];
    btn.layer.cornerRadius = 15.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.borderWidth = 0.0;
    btn.accessibilityLabel = title;
    [btn addTarget:self action:@selector(handleTileTouchDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(handleTileTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbolName withConfiguration:cfg]];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.userInteractionEnabled = NO;
    iv.tintColor = tintColor;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    [btn addSubview:iv];

    if (outTitleLabel) *outTitleLabel = nil;

    [NSLayoutConstraint activateConstraints:@[
        [btn.heightAnchor constraintEqualToConstant:38.0],
        [iv.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [iv.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [iv.widthAnchor constraintEqualToConstant:19.0],
        [iv.heightAnchor constraintEqualToConstant:19.0]
    ]];
    return btn;
}

- (void)setupControlsPanel {
    _isScalePopoverOpen = NO;

    _controlsPanel = [[UIView alloc] init];
    _controlsPanel.translatesAutoresizingMaskIntoConstraints = NO;
    _controlsPanel.backgroundColor = [UIColor clearColor];

    _controlsStack = [[UIStackView alloc] init];
    _controlsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _controlsStack.axis = UILayoutConstraintAxisVertical;
    _controlsStack.spacing = 8.0;
    _controlsStack.alignment = UIStackViewAlignmentFill;
    _controlsStack.distribution = UIStackViewDistributionFill;
    [_controlsPanel addSubview:_controlsStack];

    [NSLayoutConstraint activateConstraints:@[
        [_controlsStack.topAnchor constraintEqualToAnchor:_controlsPanel.topAnchor],
        [_controlsStack.leadingAnchor constraintEqualToAnchor:_controlsPanel.leadingAnchor],
        [_controlsStack.trailingAnchor constraintEqualToAnchor:_controlsPanel.trailingAnchor],
        [_controlsStack.bottomAnchor constraintEqualToAnchor:_controlsPanel.bottomAnchor]
    ]];

    // 1. 悬浮液态玻璃缩放胶囊（默认隐藏，点击底部“缩放”按钮后轻盈弹开）
    _scalePopoverBar = [[UIView alloc] init];
    _scalePopoverBar.translatesAutoresizingMaskIntoConstraints = NO;
    _scalePopoverBar.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.14 alpha:0.68];
    _scalePopoverBar.layer.cornerRadius = 18.0;
    _scalePopoverBar.layer.cornerCurve = kCACornerCurveContinuous;
    _scalePopoverBar.layer.borderWidth = 0.6;
    _scalePopoverBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _scalePopoverBar.clipsToBounds = YES;
    _scalePopoverBar.hidden = YES;
    _scalePopoverBar.alpha = 0.0;
    UIVisualEffectView *scaleBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    scaleBlur.frame = _scalePopoverBar.bounds;
    scaleBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_scalePopoverBar addSubview:scaleBlur];
    [_controlsStack addArrangedSubview:_scalePopoverBar];

    UILabel *minLbl = [[UILabel alloc] init];
    minLbl.translatesAutoresizingMaskIntoConstraints = NO;
    minLbl.text = @"50%";
    minLbl.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightMedium];
    minLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.5];
    [_scalePopoverBar addSubview:minLbl];

    _scaleSlider = [[UISlider alloc] init];
    _scaleSlider.translatesAutoresizingMaskIntoConstraints = NO;
    _scaleSlider.minimumValue = 0.50f;
    _scaleSlider.maximumValue = 2.00f;
    _scaleSlider.value = 1.00f;
    _scaleSlider.continuous = YES;
    _scaleSlider.minimumTrackTintColor = [UIColor colorWithRed:0.55 green:0.62 blue:1.0 alpha:1.0];
    _scaleSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [_scaleSlider addTarget:self action:@selector(handleScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [_scaleSlider addTarget:self action:@selector(handleScaleSliderTouchEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [_scalePopoverBar addSubview:_scaleSlider];

    _scaleValueBadge = [UIButton buttonWithType:UIButtonTypeSystem];
    _scaleValueBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [_scaleValueBadge setTitle:@"100%" forState:UIControlStateNormal];
    [_scaleValueBadge setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _scaleValueBadge.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _scaleValueBadge.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    _scaleValueBadge.layer.cornerRadius = 7.0;
    _scaleValueBadge.layer.cornerCurve = kCACornerCurveContinuous;
    [_scaleValueBadge addTarget:self action:@selector(handleResetScaleTapped) forControlEvents:UIControlEventTouchUpInside];
    [_scalePopoverBar addSubview:_scaleValueBadge];

    // 快捷缩放预设胶囊（75% · 85% · 100% · 125%）
    UIStackView *presetStack = [[UIStackView alloc] init];
    presetStack.translatesAutoresizingMaskIntoConstraints = NO;
    presetStack.axis = UILayoutConstraintAxisHorizontal;
    presetStack.spacing = 6.0;
    presetStack.distribution = UIStackViewDistributionFillEqually;
    [_scalePopoverBar addSubview:presetStack];

    NSArray<NSNumber *> *presets = @[@(0.75), @(0.85), @(1.00), @(1.25)];
    for (NSNumber *p in presets) {
        UIButton *pBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        pBtn.tag = (NSInteger)llround(p.doubleValue * 100.0);
        [pBtn setTitle:[NSString stringWithFormat:@"%ld%%", (long)pBtn.tag] forState:UIControlStateNormal];
        [pBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.90] forState:UIControlStateNormal];
        pBtn.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
        pBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        pBtn.layer.cornerRadius = 7.0;
        pBtn.layer.cornerCurve = kCACornerCurveContinuous;
        [pBtn addTarget:self action:@selector(handleScalePresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [presetStack addArrangedSubview:pBtn];
    }

    [NSLayoutConstraint activateConstraints:@[
        [_scalePopoverBar.heightAnchor constraintEqualToConstant:70.0],
        [minLbl.leadingAnchor constraintEqualToAnchor:_scalePopoverBar.leadingAnchor constant:10.0],
        [minLbl.topAnchor constraintEqualToAnchor:_scalePopoverBar.topAnchor constant:12.0],
        [_scaleValueBadge.trailingAnchor constraintEqualToAnchor:_scalePopoverBar.trailingAnchor constant:-8.0],
        [_scaleValueBadge.centerYAnchor constraintEqualToAnchor:minLbl.centerYAnchor],
        [_scaleValueBadge.widthAnchor constraintEqualToConstant:44.0],
        [_scaleValueBadge.heightAnchor constraintEqualToConstant:22.0],
        [_scaleSlider.leadingAnchor constraintEqualToAnchor:minLbl.trailingAnchor constant:6.0],
        [_scaleSlider.trailingAnchor constraintEqualToAnchor:_scaleValueBadge.leadingAnchor constant:-8.0],
        [_scaleSlider.centerYAnchor constraintEqualToAnchor:minLbl.centerYAnchor],

        [presetStack.leadingAnchor constraintEqualToAnchor:_scalePopoverBar.leadingAnchor constant:8.0],
        [presetStack.trailingAnchor constraintEqualToAnchor:_scalePopoverBar.trailingAnchor constant:-8.0],
        [presetStack.bottomAnchor constraintEqualToAnchor:_scalePopoverBar.bottomAnchor constant:-7.0],
        [presetStack.heightAnchor constraintEqualToConstant:24.0]
    ]];

    // 2. 悬浮液态玻璃胶囊底部 Dock（主页 · 缩放 · 画中画 · 全屏/旋转 · 设置）
    _bottomDockContainer = [[UIView alloc] init];
    _bottomDockContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomDockContainer.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.12 alpha:0.62];
    _bottomDockContainer.layer.cornerRadius = 22.0;
    _bottomDockContainer.layer.cornerCurve = kCACornerCurveContinuous;
    _bottomDockContainer.layer.borderWidth = 0.65;
    _bottomDockContainer.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _bottomDockContainer.clipsToBounds = YES;
    UIVisualEffectView *dockBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    _dockBlurView = dockBlur;
    dockBlur.frame = _bottomDockContainer.bounds;
    dockBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_bottomDockContainer addSubview:dockBlur];
    [_controlsStack addArrangedSubview:_bottomDockContainer];

    _bottomButtonsStack = [[UIStackView alloc] init];
    _bottomButtonsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomButtonsStack.axis = UILayoutConstraintAxisHorizontal;
    _bottomButtonsStack.spacing = 4.0;
    _bottomButtonsStack.alignment = UIStackViewAlignmentCenter;
    _bottomButtonsStack.distribution = UIStackViewDistributionFillEqually;
    [_bottomDockContainer addSubview:_bottomButtonsStack];

    _dockHeightConstraint = [_bottomDockContainer.heightAnchor constraintEqualToConstant:48.0];
    [NSLayoutConstraint activateConstraints:@[
        _dockHeightConstraint,
        [_bottomButtonsStack.leadingAnchor constraintEqualToAnchor:_bottomDockContainer.leadingAnchor constant:6.0],
        [_bottomButtonsStack.trailingAnchor constraintEqualToAnchor:_bottomDockContainer.trailingAnchor constant:-6.0],
        [_bottomButtonsStack.topAnchor constraintEqualToAnchor:_bottomDockContainer.topAnchor constant:5.0],
        [_bottomButtonsStack.bottomAnchor constraintEqualToAnchor:_bottomDockContainer.bottomAnchor constant:-5.0]
    ]];

    _homeActionButton = [self createBottomActionButtonWithSymbol:@"house.fill"
                                                           title:@"主页"
                                                           tint:[UIColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0]
                                                      titleLabel:nil
                                                          action:@selector(handleReturnHome)];
    UILongPressGestureRecognizer *homeLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleHomeLongPress:)];
    homeLP.minimumPressDuration = 0.5;
    [_homeActionButton addGestureRecognizer:homeLP];
    [_bottomButtonsStack addArrangedSubview:_homeActionButton];

    _scaleActionButton = [self createBottomActionButtonWithSymbol:@"arrow.up.left.and.arrow.down.right"
                                                            title:@"缩放"
                                                            tint:[UIColor colorWithRed:0.68 green:0.65 blue:1.0 alpha:1.0]
                                                       titleLabel:&_scaleActionTitleLabel
                                                           action:@selector(handleToggleScalePopover)];
    UILongPressGestureRecognizer *scaleLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleScaleLongPress:)];
    scaleLP.minimumPressDuration = 0.6;
    [_scaleActionButton addGestureRecognizer:scaleLP];
    [_bottomButtonsStack addArrangedSubview:_scaleActionButton];

    _pipActionButton = [self createBottomActionButtonWithSymbol:@"pip.enter"
                                                          title:@"画中画"
                                                          tint:[UIColor colorWithRed:0.42 green:0.90 blue:0.92 alpha:1.0]
                                                     titleLabel:&_pipActionTitleLabel
                                                         action:@selector(handlePiPRowTapped)];
    [_bottomButtonsStack addArrangedSubview:_pipActionButton];

    _fullscreenActionButton = [self createBottomActionButtonWithSymbol:@"viewfinder"
                                                                 title:@"全屏"
                                                                 tint:[UIColor colorWithRed:1.0 green:0.76 blue:0.35 alpha:1.0]
                                                            titleLabel:&_fullscreenActionTitleLabel
                                                                action:@selector(handleTrueFullscreenTapped)];
    [_bottomButtonsStack addArrangedSubview:_fullscreenActionButton];

    _rotateActionButton = [self createBottomActionButtonWithSymbol:@"rotate.right.fill"
                                                             title:@"旋转"
                                                             tint:[UIColor colorWithRed:0.50 green:0.90 blue:0.62 alpha:1.0]
                                                        titleLabel:&_rotateActionTitleLabel
                                                            action:@selector(handleRotateButtonTapped)];
    [_bottomButtonsStack addArrangedSubview:_rotateActionButton];

    _settingsActionButton = [self createBottomActionButtonWithSymbol:@"slider.horizontal.3"
                                                               title:@"微珠"
                                                               tint:[UIColor colorWithRed:0.78 green:0.84 blue:1.0 alpha:1.0]
                                                          titleLabel:nil
                                                              action:@selector(handleOpenSettingsTapped)];
    [_bottomButtonsStack addArrangedSubview:_settingsActionButton];
}

- (void)handleOpenSettingsTapped {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onOpenSettings) self.onOpenSettings();
}

- (void)handleToggleScalePopover {
    if (self.onUserInteraction) self.onUserInteraction();
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    _isScalePopoverOpen = !_isScalePopoverOpen;
    BOOL expand = _isScalePopoverOpen;
    if (expand) _scalePopoverBar.hidden = NO;
    [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self->_scalePopoverBar.alpha = expand ? 1.0 : 0.0;
        self->_scaleActionButton.backgroundColor = expand ? [[UIColor systemIndigoColor] colorWithAlphaComponent:0.35] : [UIColor clearColor];
        self->_scrollView.contentInset = UIEdgeInsetsMake(14.0, 0.0, expand ? 154.0 : 76.0, 0.0);
        [self layoutIfNeeded];
    } completion:^(BOOL finished) {
        if (!self->_isScalePopoverOpen) {
            self->_scalePopoverBar.hidden = YES;
        }
    }];
}

- (void)handleRotateButtonTapped {
    if (self.onUserInteraction) self.onUserInteraction();
    _isAutoRotateOn = !_isAutoRotateOn;
    [self setAutoRotateEnabled:_isAutoRotateOn];
    if (self.onToggleAutoRotate) {
        self.onToggleAutoRotate(_isAutoRotateOn);
    }
}

- (void)setAutoRotateEnabled:(BOOL)enabled {
    _isAutoRotateOn = enabled;
    _rotateActionButton.backgroundColor = enabled ? [[UIColor systemGreenColor] colorWithAlphaComponent:0.30] : [UIColor clearColor];
    _rotateActionTitleLabel.text = enabled ? @"旋转中" : @"旋转";
}

- (void)setAutoRotateRowHidden:(BOOL)hidden {
    _rotateActionButton.hidden = hidden;
    _fullscreenActionButton.hidden = !hidden;
    _pipActionButton.hidden = !hidden;
}

- (void)handleHomeLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onLongPressHome) self.onLongPressHome();
}

- (void)handleTrueFullscreenTapped {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onToggleTrueFullscreen) self.onToggleTrueFullscreen();
}

- (void)setTrueFullscreenActive:(BOOL)active {
    _fullscreenActionButton.backgroundColor = active ? [[UIColor systemOrangeColor] colorWithAlphaComponent:0.30] : [UIColor clearColor];
    _fullscreenActionTitleLabel.text = active ? @"退出全屏" : @"全屏";
}

- (void)handleScaleSliderChanged:(UISlider *)sender {
    if (self.onUserInteraction) self.onUserInteraction();
    CGFloat stepped = round((double)sender.value * 20.0) / 20.0;
    if (fabs(stepped - 1.0) < 0.03) stepped = 1.0;
    [self updateScaleBadge:stepped];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(stepped);
    }
}

- (void)handleScaleSliderTouchEnded:(UISlider *)sender {
    CGFloat stepped = round((double)sender.value * 20.0) / 20.0;
    if (fabs(stepped - 1.0) < 0.03) stepped = 1.0;
    sender.value = (float)stepped;
    [self updateScaleBadge:stepped];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(stepped);
    }
}

- (void)handleScalePresetTapped:(UIButton *)sender {
    if (self.onUserInteraction) self.onUserInteraction();
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    CGFloat val = (CGFloat)sender.tag / 100.0;
    _scaleSlider.value = (float)val;
    [self updateScaleBadge:val];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(val);
    }
}

- (void)handleResetScaleTapped {
    if (self.onUserInteraction) self.onUserInteraction();
    _scaleSlider.value = 1.0f;
    [self updateScaleBadge:1.0];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(1.0);
    }
}

- (void)setScreenScale:(CGFloat)scale {
    CGFloat clamped = MIN(MAX(scale, 0.5), 2.0);
    _scaleSlider.value = (float)clamped;
    [self updateScaleBadge:clamped];
}

- (void)updateScaleBadge:(CGFloat)scale {
    NSInteger pct = (NSInteger)llround(scale * 100.0);
    NSString *pctStr = [NSString stringWithFormat:@"%ld%%", (long)pct];
    [_scaleValueBadge setTitle:pctStr forState:UIControlStateNormal];
    BOOL isDefault = (pct == 100);
    _scaleActionTitleLabel.text = isDefault ? @"缩放" : pctStr;
    _scaleValueBadge.backgroundColor = isDefault ? [UIColor colorWithWhite:1.0 alpha:0.15] : [[UIColor systemIndigoColor] colorWithAlphaComponent:0.45];
}

- (void)handlePiPRowTapped {
    if (self.onUserInteraction) self.onUserInteraction();
    if (self.onTogglePiP) self.onTogglePiP();
}

- (void)setPiPActive:(BOOL)active {
    _pipActionButton.backgroundColor = active ? [[UIColor systemTealColor] colorWithAlphaComponent:0.32] : [UIColor clearColor];
    _pipActionTitleLabel.text = active ? @"退出画中画" : @"画中画";
}

// 环形遮罩用径向渐变图：内圈 230pt 起、260pt 最实、372pt 完全淡出，
// 这样模糊只贴着轮盘一圈，且没有硬边。
- (void)updateArcMaskImage {
    CGSize size = _blurClipView.bounds.size;
    if (size.width < 2.0 || size.height < 2.0) return;
    CGPoint center = [self wheelCenterInSelf];
    if (CGSizeEqualToSize(size, _ringMaskSize) && CGPointEqualToPoint(center, _ringMaskCenter) &&
        _arcMaskView.image) {
        return;
    }
    _ringMaskSize = size;
    _ringMaskCenter = center;

    CGFloat inner = 206.0;
    CGFloat outer = 360.0;
    CGFloat sweep = 1.12;
    UIBezierPath *band = [UIBezierPath bezierPath];
    [band addArcWithCenter:center radius:outer startAngle:M_PI - sweep endAngle:M_PI + sweep clockwise:YES];
    [band addArcWithCenter:center radius:inner startAngle:M_PI + sweep endAngle:M_PI - sweep clockwise:NO];
    [band closePath];

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGContextSaveGState(cg);
        [band addClip];
        CGFloat locations[5] = { 0.0, inner / outer, (inner + 34.0) / outer, 0.88, 1.0 };
        NSArray *colors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:0 alpha:0.96].CGColor,
            (__bridge id)[UIColor colorWithWhite:0 alpha:0.90].CGColor,
            (__bridge id)[UIColor clearColor].CGColor,
        ];
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locations);
        if (gradient) {
            CGContextDrawRadialGradient(cg, gradient, center, 0.0, center, outer, 0);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(space);
        CGContextRestoreGState(cg);
    }];
    _arcMaskView.image = image;
}

- (void)updateBlurRingMask {
    CGSize size = _blurClipView.bounds.size;
    if (size.width < 2.0 || size.height < 2.0) return;
    CGPoint center = [self wheelCenterInSelf];
    if (CGSizeEqualToSize(size, _ringMaskSize) && CGPointEqualToPoint(center, _ringMaskCenter) &&
        _blurRingMask.contents) {
        return;
    }
    _ringMaskSize = size;
    _ringMaskCenter = center;
    CGFloat inner = 230.0;
    CGFloat outer = 372.0;

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGFloat locations[5] = { 0.0, (inner - 24.0) / outer, inner / outer, 0.90, 1.0 };
        NSArray *colors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:0 alpha:0.92].CGColor,
            (__bridge id)[UIColor colorWithWhite:0 alpha:0.88].CGColor,
            (__bridge id)[UIColor clearColor].CGColor,
        ];
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locations);
        if (gradient) {
            CGContextDrawRadialGradient(cg, gradient, center, 0.0, center, outer, 0);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(space);
    }];
    _blurRingMask.frame = _blurClipView.bounds;
    _blurRingMask.contents = (id)image.CGImage;
    _blurRingMask.contentsScale = image.scale;
}

- (CGPoint)wheelCenterInSelf {
    CGRect frame = _wheelView.frame;
    return CGPointMake(CGRectGetMinX(frame) + 64.0 + 260.0,
                       CGRectGetMinY(frame) + CGRectGetHeight(frame) * 0.46);
}

- (void)applyWheelChrome:(BOOL)wheel {
    _wheelChrome = wheel;
    _contentContainerView.layer.cornerRadius = wheel ? 0.0 : 32.0;
    _contentContainerView.backgroundColor = wheel ? UIColor.clearColor : _glassBaseColor;
    self.layer.shadowOpacity = wheel ? 0.0 : 0.42;
    _borderGradientLayer.hidden = wheel;
    _blurView.hidden = NO;
    _blurClipView.hidden = NO;
    // 轮盘模式不再用毛玻璃：改用独立的径向渐变光晕，避免遮罩错位和残留
    _blurClipView.hidden = NO;
    _blurVMaskView.layer.mask = nil;
    _wheelGlowView.hidden = YES;
}

- (void)applyWheelControls:(BOOL)wheel {
    if (wheel) {
        _bottomDockContainer.backgroundColor = UIColor.clearColor;
        _bottomDockContainer.layer.borderWidth = 0.0;
        _dockBlurView.hidden = YES;
        _bottomButtonsStack.axis = UILayoutConstraintAxisVertical;
        _bottomButtonsStack.alignment = UIStackViewAlignmentTrailing;
        _bottomButtonsStack.distribution = UIStackViewDistributionFill;
        _bottomButtonsStack.spacing = 8.0;
        _dockHeightConstraint.constant = 5.0 * 44.0 + 4.0 * 8.0;
        _pipActionButton.hidden = NO;
        _rotateActionButton.hidden = YES;
    } else {
        _bottomDockContainer.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.12 alpha:0.62];
        _bottomDockContainer.layer.borderWidth = 0.65;
        _dockBlurView.hidden = NO;
        _bottomButtonsStack.axis = UILayoutConstraintAxisHorizontal;
        _bottomButtonsStack.alignment = UIStackViewAlignmentCenter;
        _bottomButtonsStack.distribution = UIStackViewDistributionFillEqually;
        _bottomButtonsStack.spacing = 4.0;
        _dockHeightConstraint.constant = 48.0;
        _pipActionButton.hidden = NO;
        _rotateActionButton.hidden = NO;
    }
    [self setNeedsLayout];
}

- (void)handleWheelBackdropTap {
    if (self.onClose) self.onClose();
}

- (void)handleScaleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self handlePiPRowTapped];
    }
}

- (void)reloadWithApps:(NSArray<LCSwitcherAppInfo *> *)apps runningFolder:(NSString *)runningFolder foregroundUUID:(nullable NSString *)foregroundUUID runningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs {
    for (UIView *sub in [_stackView.arrangedSubviews copy]) {
        [_stackView removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }

    // 隐藏应用过滤：开启「显示隐藏应用」时全部显示；
    // 关闭时仍保留正在运行（前台/后台）的隐藏应用，避免切走后无法切回。
    const BOOL showHiddenApps = LCSharedShowHiddenApps();
    NSMutableArray<LCSwitcherAppInfo *> *visibleApps = [NSMutableArray arrayWithCapacity:apps.count];
    for (LCSwitcherAppInfo *candidate in apps) {
        if (candidate.isHidden && !showHiddenApps) {
            BOOL hiddenIsRunning = NO;
            if (gIsMultitaskHostMode) {
                hiddenIsRunning = (foregroundUUID.length > 0 && [candidate.dataUUID isEqualToString:foregroundUUID]) ||
                                  (candidate.dataUUID.length > 0 && [runningUUIDs containsObject:candidate.dataUUID]);
            } else {
                hiddenIsRunning = runningFolder.length > 0 && [candidate.folderName isEqualToString:runningFolder];
            }
            if (!hiddenIsRunning) continue;
        }
        [visibleApps addObject:candidate];
    }

    // 排序优先级（参考 LCGridLayout）：前台运行 → 后台运行 → 用户置顶收藏 → 其余应用；
    // 同一优先级内按名称做确定性兜底，避免 comparator 返回 NSOrderedSame 时顺序随机。
    NSArray<NSString *> *pinnedFolders = LCSharedPinnedFolders();
    NSArray<LCSwitcherAppInfo *> *orderedApps = visibleApps;
    if (visibleApps.count > 1) {
        orderedApps = [visibleApps sortedArrayUsingComparator:^NSComparisonResult(LCSwitcherAppInfo *a, LCSwitcherAppInfo *b) {
            int rankA = 3;
            int rankB = 3;
            if (gIsMultitaskHostMode) {
                if (foregroundUUID.length && [a.dataUUID isEqualToString:foregroundUUID]) rankA = 0;
                else if ([runningUUIDs containsObject:a.dataUUID]) rankA = 1;
                else if ([pinnedFolders containsObject:a.folderName]) rankA = 2;

                if (foregroundUUID.length && [b.dataUUID isEqualToString:foregroundUUID]) rankB = 0;
                else if ([runningUUIDs containsObject:b.dataUUID]) rankB = 1;
                else if ([pinnedFolders containsObject:b.folderName]) rankB = 2;
            } else {
                if (runningFolder.length && [a.folderName isEqualToString:runningFolder]) rankA = 0;
                else if ([pinnedFolders containsObject:a.folderName]) rankA = 2;

                if (runningFolder.length && [b.folderName isEqualToString:runningFolder]) rankB = 0;
                else if ([pinnedFolders containsObject:b.folderName]) rankB = 2;
            }
            if (rankA != rankB) return rankA < rankB ? NSOrderedAscending : NSOrderedDescending;
            if (rankA == 2 && rankB == 2) {
                NSUInteger idxA = [pinnedFolders indexOfObject:a.folderName];
                NSUInteger idxB = [pinnedFolders indexOfObject:b.folderName];
                if (idxA != idxB) return idxA < idxB ? NSOrderedAscending : NSOrderedDescending;
            }
            NSComparisonResult nameResult = [(a.name ?: @"") localizedStandardCompare:(b.name ?: @"")];
            if (nameResult != NSOrderedSame) return nameResult;
            return [(a.folderName ?: @"") compare:(b.folderName ?: @"")];
        }];
    }

    const NSUInteger columns = LCSharedGridColumns();
    const BOOL showNames = LCSharedShowAppNames();

    if (columns == 6) {
        NSMutableArray<LCWheelItem *> *items = [NSMutableArray arrayWithCapacity:orderedApps.count];
        for (LCSwitcherAppInfo *app in orderedApps) {
            LCWheelItem *item = [LCWheelItem new];
            item.app = app;
            if (gIsMultitaskHostMode) {
                item.foreground = foregroundUUID.length > 0 && app.dataUUID.length > 0 &&
                                  [app.dataUUID isEqualToString:foregroundUUID];
                item.running = item.foreground ||
                               (app.dataUUID.length > 0 && [runningUUIDs containsObject:app.dataUUID]);
            } else {
                item.foreground = runningFolder.length > 0 && [app.folderName isEqualToString:runningFolder];
                item.running = item.foreground;
            }
            item.pinned = [pinnedFolders containsObject:app.folderName];
            [items addObject:item];
        }
        _scrollView.hidden = YES;
        _wheelView.hidden = NO;
        [self applyWheelChrome:YES];
        [self applyWheelControls:YES];
        [_wheelView setItems:items];
        return;
    }
    _scrollView.hidden = NO;
    _wheelView.hidden = YES;
    [self applyWheelChrome:NO];
    [self applyWheelControls:NO];
    NSUInteger count = orderedApps.count;

    if (columns == 1) {
        // 精致单列液态玻璃卡片列表（VisionOS / iOS 26 悬浮侧边栏质感）
        _stackView.spacing = 7.0;
        for (NSUInteger i = 0; i < count; i++) {
            LCSwitcherAppInfo *app = orderedApps[i];
            BOOL isForeground = NO;
            BOOL isRunning = NO;
            if (gIsMultitaskHostMode) {
                isForeground = (foregroundUUID.length > 0 && app.dataUUID.length > 0 && [app.dataUUID isEqualToString:foregroundUUID]);
                isRunning = isForeground || (app.dataUUID.length > 0 && [runningUUIDs containsObject:app.dataUUID]);
            } else {
                isForeground = (runningFolder.length > 0 && [app.folderName isEqualToString:runningFolder]);
                isRunning = isForeground;
            }
            BOOL isPinned = [pinnedFolders containsObject:app.folderName];
            UIView *rowCard = [self createGlassListRowWithApp:app isForeground:isForeground isRunning:isRunning isPinned:isPinned];
            [_stackView addArrangedSubview:rowCard];
        }
    } else {
        _stackView.spacing = 11.0;
        for (NSUInteger i = 0; i < count; i += columns) {
            UIStackView *rowStack = [[UIStackView alloc] init];
            rowStack.axis = UILayoutConstraintAxisHorizontal;
            rowStack.spacing = (columns == 5) ? 5.0 : 8.0;
            rowStack.alignment = UIStackViewAlignmentTop;
            rowStack.distribution = UIStackViewDistributionFillEqually;

            for (NSUInteger c = 0; c < columns; c++) {
                NSUInteger idx = i + c;
                if (idx < count) {
                    LCSwitcherAppInfo *app = orderedApps[idx];
                    BOOL isForeground = NO;
                    BOOL isRunning = NO;
                    if (gIsMultitaskHostMode) {
                        isForeground = (foregroundUUID.length > 0 && app.dataUUID.length > 0 && [app.dataUUID isEqualToString:foregroundUUID]);
                        isRunning = isForeground || (app.dataUUID.length > 0 && [runningUUIDs containsObject:app.dataUUID]);
                    } else {
                        isForeground = (runningFolder.length > 0 && [app.folderName isEqualToString:runningFolder]);
                        isRunning = isForeground;
                    }
                    BOOL isPinned = [pinnedFolders containsObject:app.folderName];
                    UIView *tile = [self createAppTileWithApp:app isForeground:isForeground isRunning:isRunning isPinned:isPinned columns:columns showName:showNames];
                    [rowStack addArrangedSubview:tile];
                } else {
                    UIView *spacer = [[UIView alloc] init];
                    spacer.userInteractionEnabled = NO;
                    [rowStack addArrangedSubview:spacer];
                }
            }
            [_stackView addArrangedSubview:rowStack];
        }
    }
}

- (void)playEntranceWaveFromRight:(BOOL)fromRight {
    NSArray<UIView *> *rows = _stackView.arrangedSubviews;
    CGFloat dx = fromRight ? 34.0 : -34.0;
    for (NSUInteger i = 0; i < rows.count; i++) {
        UIView *row = rows[i];
        row.alpha = 0.0;
        row.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(0.84, 0.84),
            CGAffineTransformMakeTranslation(dx, 8.0)
        );
        NSTimeInterval delay = MIN(i * 0.026, 0.20);
        [UIView animateWithDuration:0.46
                              delay:delay
             usingSpringWithDamping:0.68
              initialSpringVelocity:0.85
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut
                         animations:^{
            row.alpha = 1.0;
            row.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (UIView *)createGlassListRowWithApp:(LCSwitcherAppInfo *)app isForeground:(BOOL)isForeground isRunning:(BOOL)isRunning isPinned:(BOOL)isPinned {
    UIButton *card = [UIButton buttonWithType:UIButtonTypeCustom];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.borderWidth = 0.55;
    if (isForeground) {
        card.backgroundColor = [UIColor colorWithRed:0.14 green:0.80 blue:0.44 alpha:0.16];
        card.layer.borderColor = [UIColor colorWithRed:0.30 green:0.94 blue:0.56 alpha:0.36].CGColor;
    } else if (isRunning) {
        card.backgroundColor = [UIColor colorWithRed:0.22 green:0.66 blue:1.0 alpha:0.12];
        card.layer.borderColor = [UIColor colorWithRed:0.44 green:0.82 blue:1.0 alpha:0.26].CGColor;
    } else {
        card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    }
    card.layer.cornerRadius = 18.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;

    UIImage *rawIcon = app.icon ?: [UIImage systemImageNamed:@"app.fill"];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:rawIcon];
    iconView.alpha = isRunning ? 1.0 : 0.92;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 10.5;
    iconView.layer.cornerCurve = kCACornerCurveContinuous;
    iconView.clipsToBounds = YES;
    iconView.layer.borderWidth = 0.5;
    iconView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    [card addSubview:iconView];

    UIStackView *textStack = [[UIStackView alloc] init];
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 2.0;
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;

    UILabel *nameLabel = [[UILabel alloc] init];
    nameLabel.text = app.name;
    nameLabel.font = [UIFont systemFontOfSize:14.0 weight:(isForeground ? UIFontWeightBold : UIFontWeightSemibold)];
    nameLabel.textColor = isRunning ? [UIColor whiteColor] : [UIColor colorWithWhite:1.0 alpha:0.90];
    nameLabel.numberOfLines = 1;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    UILabel *subLabel = [[UILabel alloc] init];
    if (isForeground) {
        subLabel.text = @"前台运行中";
        subLabel.textColor = [UIColor colorWithRed:0.35 green:0.95 blue:0.56 alpha:0.95];
    } else if (isRunning) {
        subLabel.text = @"后台运行中";
        subLabel.textColor = [UIColor colorWithRed:0.46 green:0.84 blue:1.0 alpha:0.92];
    } else if (isPinned) {
        subLabel.text = @"已置顶 · 轻点启动";
        subLabel.textColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.36 alpha:0.88];
    } else {
        subLabel.text = @"轻点启动";
        subLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    }
    subLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    subLabel.numberOfLines = 1;

    [textStack addArrangedSubview:nameLabel];
    [textStack addArrangedSubview:subLabel];
    [card addSubview:textStack];

    UIView *trailingView = nil;
    if (isForeground || isRunning) {
        UIView *dot = [[UIView alloc] init];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.userInteractionEnabled = NO;
        UIColor *dotColor = isForeground
            ? [UIColor colorWithRed:0.24 green:0.94 blue:0.48 alpha:1.0]
            : [UIColor colorWithRed:0.36 green:0.80 blue:1.0 alpha:1.0];
        dot.backgroundColor = dotColor;
        dot.layer.cornerRadius = 4.5;
        dot.layer.shadowColor = dotColor.CGColor;
        dot.layer.shadowRadius = 5.0;
        dot.layer.shadowOpacity = 0.9;
        dot.layer.shadowOffset = CGSizeZero;
        if (isForeground) {
            // 前台活跃应用呼吸脉冲光效
            CABasicAnimation *pulseScale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            pulseScale.fromValue = @0.92;
            pulseScale.toValue = @1.32;
            pulseScale.duration = 1.15;
            pulseScale.autoreverses = YES;
            pulseScale.repeatCount = HUGE_VALF;
            pulseScale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [dot.layer addAnimation:pulseScale forKey:@"lcBreathScale"];

            CABasicAnimation *pulseOpacity = [CABasicAnimation animationWithKeyPath:@"opacity"];
            pulseOpacity.fromValue = @1.0;
            pulseOpacity.toValue = @0.55;
            pulseOpacity.duration = 1.15;
            pulseOpacity.autoreverses = YES;
            pulseOpacity.repeatCount = HUGE_VALF;
            [dot.layer addAnimation:pulseOpacity forKey:@"lcBreathOpacity"];
        }
        [card addSubview:dot];
        [NSLayoutConstraint activateConstraints:@[
            [dot.widthAnchor constraintEqualToConstant:9.0],
            [dot.heightAnchor constraintEqualToConstant:9.0]
        ]];
        trailingView = dot;
    } else if (isPinned) {
        UIImageSymbolConfiguration *pinCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
        UIImageView *pinIv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"pin.fill" withConfiguration:pinCfg]];
        pinIv.translatesAutoresizingMaskIntoConstraints = NO;
        pinIv.userInteractionEnabled = NO;
        pinIv.tintColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.34 alpha:0.90];
        [card addSubview:pinIv];
        trailingView = pinIv;
    } else {
        UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
        UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg]];
        chev.translatesAutoresizingMaskIntoConstraints = NO;
        chev.userInteractionEnabled = NO;
        chev.tintColor = [UIColor colorWithWhite:1.0 alpha:0.30];
        [card addSubview:chev];
        trailingView = chev;
    }

    [NSLayoutConstraint activateConstraints:@[
        [card.heightAnchor constraintEqualToConstant:56.0],
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10.0],
        [iconView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:38.0],
        [iconView.heightAnchor constraintEqualToConstant:38.0],

        [textStack.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:11.0],
        [textStack.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:trailingView.leadingAnchor constant:-8.0],

        [trailingView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-13.0],
        [trailingView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor]
    ]];

    if (app.isHidden) {
        LCAddHiddenAppBadge(card, iconView, 13.0);
    }

    objc_setAssociatedObject(card, "LCAppInfoObject", app, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [card addTarget:self action:@selector(handleTileTouchDown:) forControlEvents:UIControlEventTouchDown];
    [card addTarget:self action:@selector(handleTileTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [card addTarget:self action:@selector(handleAppCardTapped:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *cardLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleAppCardLongPressed:)];
    cardLP.minimumPressDuration = 0.35;
    [card addGestureRecognizer:cardLP];
    return card;
}

- (UIView *)createAppTileWithApp:(LCSwitcherAppInfo *)app isForeground:(BOOL)isForeground isRunning:(BOOL)isRunning isPinned:(BOOL)isPinned columns:(NSUInteger)columns showName:(BOOL)showName {
    UIButton *tile = [UIButton buttonWithType:UIButtonTypeCustom];
    tile.translatesAutoresizingMaskIntoConstraints = NO;
    tile.backgroundColor = [UIColor clearColor];

    CGFloat iconSide = (columns == 5) ? 38.0 : (columns == 3 ? 48.0 : 44.0);
    UIImage *rawIcon = app.icon ?: [UIImage systemImageNamed:@"app.fill"];
    UIImageView *iconView = [[UIImageView alloc] init];
    // 全彩原生图标展示（告别灰白图标），通过右上角发光状态点区分前台/后台运行态
    iconView.image = rawIcon;
    iconView.alpha = isRunning ? 1.0 : 0.90;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = (columns == 5) ? 9.5 : 12.0;
    iconView.layer.cornerCurve = kCACornerCurveContinuous;
    iconView.clipsToBounds = YES;
    iconView.layer.borderWidth = isForeground ? 1.4 : 0.0;
    if (isForeground) {
        iconView.layer.borderColor = [UIColor colorWithRed:0.20 green:0.90 blue:0.44 alpha:0.95].CGColor;
    }
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    [tile addSubview:iconView];

    if (isForeground || isRunning) {
        UIView *statusDot = [[UIView alloc] init];
        statusDot.translatesAutoresizingMaskIntoConstraints = NO;
        statusDot.userInteractionEnabled = NO;
        statusDot.backgroundColor = isForeground
            ? [UIColor colorWithRed:0.20 green:0.90 blue:0.42 alpha:1.0]
            : [UIColor colorWithRed:0.35 green:0.78 blue:1.0 alpha:1.0];
        statusDot.layer.cornerRadius = 4.5;
        statusDot.layer.borderWidth = 1.4;
        statusDot.layer.borderColor = [UIColor colorWithWhite:0.08 alpha:0.9].CGColor;
        [tile addSubview:statusDot];

        [NSLayoutConstraint activateConstraints:@[
            [statusDot.topAnchor constraintEqualToAnchor:iconView.topAnchor constant:-2.0],
            [statusDot.trailingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:2.0],
            [statusDot.widthAnchor constraintEqualToConstant:9.0],
            [statusDot.heightAnchor constraintEqualToConstant:9.0]
        ]];
    } else if (isPinned) {
        UIImageSymbolConfiguration *pinCfg = [UIImageSymbolConfiguration configurationWithPointSize:7.5 weight:UIImageSymbolWeightBold];
        UIImageView *pinBadge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"pin.fill" withConfiguration:pinCfg]];
        pinBadge.translatesAutoresizingMaskIntoConstraints = NO;
        pinBadge.userInteractionEnabled = NO;
        pinBadge.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.28 alpha:0.95];
        [tile addSubview:pinBadge];
        [NSLayoutConstraint activateConstraints:@[
            [pinBadge.topAnchor constraintEqualToAnchor:iconView.topAnchor constant:-2.0],
            [pinBadge.trailingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:2.0],
            [pinBadge.widthAnchor constraintEqualToConstant:11.0],
            [pinBadge.heightAnchor constraintEqualToConstant:11.0]
        ]];
    }

    if (app.isHidden) {
        LCAddHiddenAppBadge(tile, iconView, MAX(10.0, iconSide * 0.28));
    }

    if (showName) {
        UILabel *nameLabel = [[UILabel alloc] init];
        nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        nameLabel.userInteractionEnabled = NO;
        nameLabel.text = app.name;
        nameLabel.font = [UIFont systemFontOfSize:(columns == 5 ? 9.5 : 10.5) weight:(isForeground ? UIFontWeightSemibold : UIFontWeightRegular)];
        nameLabel.textColor = isRunning ? [UIColor colorWithWhite:1.0 alpha:(isForeground ? 1.0 : 0.88)] : [UIColor colorWithWhite:1.0 alpha:0.52];
        nameLabel.textAlignment = NSTextAlignmentCenter;
        nameLabel.numberOfLines = 1;
        nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [tile addSubview:nameLabel];

        [NSLayoutConstraint activateConstraints:@[
            [iconView.topAnchor constraintEqualToAnchor:tile.topAnchor constant:2.0],
            [iconView.centerXAnchor constraintEqualToAnchor:tile.centerXAnchor],
            [iconView.widthAnchor constraintEqualToConstant:iconSide],
            [iconView.heightAnchor constraintEqualToConstant:iconSide],

            [nameLabel.topAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:4.0],
            [nameLabel.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor constant:1.0],
            [nameLabel.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-1.0],
            [nameLabel.bottomAnchor constraintEqualToAnchor:tile.bottomAnchor constant:-2.0]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [iconView.topAnchor constraintEqualToAnchor:tile.topAnchor constant:3.0],
            [iconView.centerXAnchor constraintEqualToAnchor:tile.centerXAnchor],
            [iconView.widthAnchor constraintEqualToConstant:iconSide],
            [iconView.heightAnchor constraintEqualToConstant:iconSide],
            [iconView.bottomAnchor constraintEqualToAnchor:tile.bottomAnchor constant:-3.0]
        ]];
    }

    objc_setAssociatedObject(tile, "LCAppInfoObject", app, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [tile addTarget:self action:@selector(handleTileTouchDown:) forControlEvents:UIControlEventTouchDown];
    [tile addTarget:self action:@selector(handleTileTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [tile addTarget:self action:@selector(handleAppCardTapped:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *tileLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleAppCardLongPressed:)];
    tileLP.minimumPressDuration = 0.35;
    [tile addGestureRecognizer:tileLP];
    return tile;
}

- (void)handleTileTouchDown:(UIButton *)sender {
    [UIView animateWithDuration:0.10 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.91, 0.91);
    }];
}

- (void)handleTileTouchUp:(UIButton *)sender {
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.5 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        sender.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)handleAppCardTapped:(UIButton *)sender {
    if (self.onUserInteraction) self.onUserInteraction();
    LCSwitcherAppInfo *app = objc_getAssociatedObject(sender, "LCAppInfoObject");
    if (app && self.onSelectApp) {
        self.onSelectApp(app);
    }
}

- (void)handleAppCardLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (self.onUserInteraction) self.onUserInteraction();
    LCSwitcherAppInfo *app = objc_getAssociatedObject(gesture.view, "LCAppInfoObject");
    if (app && self.onLongPressApp) {
        self.onLongPressApp(app);
    }
}

@end

// MARK: - GitHub 版本检测与自动更新

static NSString *const LCSwitcherUpdateReleaseAPI = @"https://api.github.com/repos/wdlaoshu/LCStrengthen/releases/latest";
static NSString *const LCSwitcherUpdateAttemptKey = @"LCSwitcherUpdateLastAttempt";
static NSString *const LCSwitcherUpdateSuccessKey = @"LCSwitcherUpdateLastSuccess";
static NSString *const LCSwitcherUpdateSkippedKey = @"LCSwitcherUpdateSkippedVersion";
static NSTimeInterval const LCSwitcherUpdateRefreshInterval = 6.0 * 60.0 * 60.0;
static NSTimeInterval const LCSwitcherUpdateRetryInterval = 15.0 * 60.0;

static BOOL LCSwitcherVersionIsValid(NSString *version) {
    if (![version isKindOfClass:[NSString class]] || !version.length) return NO;
    NSArray<NSString *> *parts = [version componentsSeparatedByString:@"."];
    if (parts.count != 3) return NO;
    for (NSString *part in parts) {
        if (!part.length || part.length > 9) return NO;
        for (NSUInteger i = 0; i < part.length; i++) {
            unichar c = [part characterAtIndex:i];
            if (c < '0' || c > '9') return NO;
        }
    }
    return YES;
}

static BOOL LCSwitcherVersionIsNewer(NSString *candidate, NSString *current) {
    if (!LCSwitcherVersionIsValid(candidate) || !LCSwitcherVersionIsValid(current)) return NO;
    NSArray<NSString *> *a = [candidate componentsSeparatedByString:@"."];
    NSArray<NSString *> *b = [current componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < 3; i++) {
        NSInteger x = a[i].integerValue;
        NSInteger y = b[i].integerValue;
        if (x != y) return x > y;
    }
    return NO;
}

static NSString *LCSwitcherSHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

// 只接受单个 arm64 动态库，且 install name 必须指向 LCStrengthen.dylib。
static BOOL LCSwitcherDataIsDylib(NSData *data) {
    if (data.length < sizeof(struct mach_header_64) || data.length > 32 * 1024 * 1024) return NO;
    const struct mach_header_64 *header = (const struct mach_header_64 *)data.bytes;
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64 || header->filetype != MH_DYLIB) return NO;

    NSUInteger offset = sizeof(struct mach_header_64);
    if (header->ncmds > 10000 || header->sizeofcmds > data.length - offset) return NO;
    NSUInteger commandsEnd = offset + header->sizeofcmds;
    BOOL hasInstallName = NO;

    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (offset + sizeof(struct load_command) > commandsEnd) return NO;
        const struct load_command *command = (const struct load_command *)((const uint8_t *)data.bytes + offset);
        if (command->cmdsize < sizeof(struct load_command) || command->cmdsize > commandsEnd - offset) return NO;
        if (command->cmd == LC_ID_DYLIB && command->cmdsize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dylib = (const struct dylib_command *)command;
            NSUInteger nameOffset = dylib->dylib.name.offset;
            if (nameOffset < command->cmdsize) {
                const char *name = (const char *)command + nameOffset;
                if (memchr(name, 0, command->cmdsize - nameOffset) && strstr(name, "LCStrengthen")) {
                    hasInstallName = YES;
                }
            }
        }
        offset += command->cmdsize;
    }
    return hasInstallName;
}

static NSString *LCUpdateRegularPath(NSString *path) {
    if (!path.length) return nil;
    NSString *resolved = [path stringByResolvingSymlinksInPath];
    struct stat st;
    if (lstat(resolved.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) {
        return resolved;
    }
    return nil;
}

// 自动更新只允许替换 LC 真正加载的全局 Tweaks 目录内的插件。
// 注意：宿主开启「Load Tweaks to LiveContainer Itself」后，目录通常是
// <app group>/LiveContainer/Tweaks，而不是 Documents/Tweaks；
// 以 LC 自己导出的 LC_GLOBAL_TWEAKS_FOLDER 为准，避免路径判断直接失败。
static NSString *LCSwitcherInstalledDylibPath(void) {
    NSString *tweaksDirectory = nil;
    const char *envFolder = getenv("LC_GLOBAL_TWEAKS_FOLDER");
    if (envFolder && envFolder[0]) {
        tweaksDirectory = [[NSString stringWithUTF8String:envFolder] stringByResolvingSymlinksInPath];
    }

    NSString *loadedPath = nil;
    Dl_info info;
    if (dladdr((__bridge void *)[LCSwitcher class], &info) != 0 && info.dli_fname) {
        loadedPath = LCUpdateRegularPath([NSString stringWithUTF8String:info.dli_fname]);
    }
    if (loadedPath &&
        [loadedPath.lastPathComponent hasPrefix:@"LCStrengthen"] &&
        [loadedPath.lastPathComponent hasSuffix:@".dylib"]) {
        NSString *loadedDirectory = loadedPath.stringByDeletingLastPathComponent;
        if (tweaksDirectory) {
            if ([loadedDirectory isEqualToString:tweaksDirectory]) return loadedPath;
        } else if ([loadedPath containsString:@"/Tweaks/"]) {
            return loadedPath;
        }
    }

    if (tweaksDirectory) {
        NSString *candidate = LCUpdateRegularPath([tweaksDirectory stringByAppendingPathComponent:@"LCStrengthen.dylib"]);
        if (candidate) return candidate;
    }

    // 兼容没有 LC_GLOBAL_TWEAKS_FOLDER 的旧版 LC
    NSString *documents = [LCSwitcher realHostDocumentsDirectory];
    if (documents.length) {
        NSString *candidate = LCUpdateRegularPath([[documents stringByAppendingPathComponent:@"Tweaks"] stringByAppendingPathComponent:@"LCStrengthen.dylib"]);
        if (candidate) return candidate;
    }
    return nil;
}

static UIViewController *LCSwitcherUpdateTopViewController(void) {
    UIWindow *keyWindow = nil;
    UIWindow *fallbackWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || !window.rootViewController) continue;
            if (window.isKeyWindow) { keyWindow = window; break; }
            if (!fallbackWindow) fallbackWindow = window;
        }
        if (keyWindow) break;
    }
    UIWindow *window = keyWindow ?: fallbackWindow;
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) {
        controller = controller.presentedViewController;
    }
    return controller;
}

static void LCSwitcherPresentUpdateAlert(NSString *title, NSString *message, NSArray<UIAlertAction *> *actions) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *presenter = LCSwitcherUpdateTopViewController();
        if (!presenter) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        for (UIAlertAction *action in actions) {
            [alert addAction:action];
        }
        [presenter presentViewController:alert animated:YES completion:nil];
    });
}

static UIAlertAction *LCSwitcherUpdateOKAction(void) {
    return [UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil];
}

@interface LCSwitcherUpdateChecker : NSObject
@property (nonatomic, strong) NSURLSession *session;
+ (instancetype)sharedChecker;
+ (void)scheduleAutomaticCheckIfNeeded;
- (void)checkForUpdatesUserInitiated:(BOOL)userInitiated completion:(nullable void (^)(void))completion;
@end

@interface LCSwitcherUpdateChecker ()
- (nullable NSDictionary<NSString *, NSString *> *)releaseFromJSON:(id)json;
- (void)promptForRelease:(NSDictionary<NSString *, NSString *> *)release;
- (void)downloadAndInstallRelease:(NSDictionary<NSString *, NSString *> *)release;
- (UIAlertController *)presentProgressAlertWithMessage:(NSString *)message;
- (void)finishProgress:(UIAlertController *)progress title:(NSString *)title message:(NSString *)message;
- (nullable NSString *)saveDownloadedDataForManualInstall:(NSData *)data release:(NSDictionary<NSString *, NSString *> *)release;
- (void)installUpdateData:(NSData *)data
                  release:(NSDictionary<NSString *, NSString *> *)release
                 progress:(UIAlertController *)progress;
@end

@implementation LCSwitcherUpdateChecker {
    BOOL _busy;
}

+ (instancetype)sharedChecker {
    static LCSwitcherUpdateChecker *checker = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        checker = [[LCSwitcherUpdateChecker alloc] init];
    });
    return checker;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 25.0;
        configuration.timeoutIntervalForResource = 120.0;
        _session = [NSURLSession sessionWithConfiguration:configuration];
    }
    return self;
}

+ (void)scheduleAutomaticCheckIfNeeded {
    // 只允许 LC 宿主主进程做自动更新：客态进程替换共享 dylib 会造成签名/加载竞态。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (LCIsMultitaskExtensionProcess() || ![LCSwitcher isContainerGuestRunning] || !LCIsLiveContainerHostProcess()) return;
        // 多任务舞台已经铺开时，宿主窗口可能被客态窗口盖住；此时不弹自动更新提示，避免出现看不见却拦截触摸的弹窗。
        if (gIsMultitaskHostMode) return;

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        NSTimeInterval attempt = [defaults doubleForKey:LCSwitcherUpdateAttemptKey];
        NSTimeInterval success = [defaults doubleForKey:LCSwitcherUpdateSuccessKey];
        NSTimeInterval interval = (success >= attempt) ? LCSwitcherUpdateRefreshInterval : LCSwitcherUpdateRetryInterval;
        if (attempt > 0 && now >= attempt && now - attempt < interval) return;
        [[self sharedChecker] checkForUpdatesUserInitiated:NO completion:nil];
    });
}

- (void)checkForUpdatesUserInitiated:(BOOL)userInitiated completion:(nullable void (^)(void))completion {
    __block BOOL finished = NO;
    void (^finishCheck)(void) = ^{
        if (finished) return;
        finished = YES;
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    };

    if (LCIsMultitaskExtensionProcess()) {
        finishCheck();
        return;
    }
    if (!LCIsLiveContainerHostProcess()) {
        if (userInitiated) {
            LCSwitcherPresentUpdateAlert(@"无法检查更新",
                                         @"请在 LiveContainer 主界面（不是沙盒应用内）检查更新。",
                                         @[LCSwitcherUpdateOKAction()]);
        }
        finishCheck();
        return;
    }

    @synchronized (self) {
        if (_busy) {
            if (userInitiated) {
                LCSwitcherPresentUpdateAlert(@"正在检查", @"上一次检查还没有结束，请稍候。", @[LCSwitcherUpdateOKAction()]);
            }
            finishCheck();
            return;
        }
        _busy = YES;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:[NSDate date].timeIntervalSince1970 forKey:LCSwitcherUpdateAttemptKey];
    [defaults synchronize];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LCSwitcherUpdateReleaseAPI]];
    request.timeoutInterval = 25.0;
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"LCSwitcher" forHTTPHeaderField:@"User-Agent"];

    __weak typeof(self) weakSelf = self;
    [[_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            finishCheck();
            return;
        }

        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSDictionary *release = nil;
        NSString *failure = nil;

        if (error) {
            failure = error.localizedDescription;
        } else if (status != 200) {
            failure = [NSString stringWithFormat:@"GitHub 返回状态码 %ld", (long)status];
        } else {
            NSError *jsonError = nil;
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
            release = [strongSelf releaseFromJSON:json];
            if (!release) failure = jsonError.localizedDescription ?: @"发布信息不完整或缺少有效资源。";
        }

        @synchronized (strongSelf) { strongSelf->_busy = NO; }
        finishCheck();

        if (!release) {
            if (userInitiated) {
                LCSwitcherPresentUpdateAlert(@"检查更新失败", failure ?: @"请稍后重试。", @[LCSwitcherUpdateOKAction()]);
            }
            return;
        }

        [defaults setDouble:[NSDate date].timeIntervalSince1970 forKey:LCSwitcherUpdateSuccessKey];
        [defaults synchronize];

        if (!LCSwitcherVersionIsNewer(release[@"version"], LCSwitcherVersionString)) {
            if (userInitiated) {
                LCSwitcherPresentUpdateAlert(@"已是最新版本",
                                             [NSString stringWithFormat:@"当前 v%@ 已是最新版本。", LCSwitcherVersionString],
                                             @[LCSwitcherUpdateOKAction()]);
            }
            return;
        }

        NSString *skipped = [defaults stringForKey:LCSwitcherUpdateSkippedKey];
        if (!userInitiated && [skipped isEqualToString:release[@"version"]]) return;

        [strongSelf promptForRelease:release];
    }] resume];
}

- (nullable NSDictionary<NSString *, NSString *> *)releaseFromJSON:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSString *tag = json[@"tag_name"];
    if (![tag isKindOfClass:[NSString class]] || !tag.length) return nil;
    NSString *version = ([tag hasPrefix:@"v"] || [tag hasPrefix:@"V"]) ? [tag substringFromIndex:1] : tag;
    if (!LCSwitcherVersionIsValid(version)) return nil;

    id body = json[@"body"];
    NSString *notes = [body isKindOfClass:[NSString class]] ? body : @"";
    notes = [notes stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    notes = [notes stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (notes.length > 1800) {
        NSRange range = [notes rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 1800)];
        notes = [[notes substringWithRange:range] stringByAppendingString:@"\n…（完整说明见 GitHub Release）"];
    }
    if (!notes.length) notes = @"此版本未提供更新说明。";

    id assets = json[@"assets"];
    if (![assets isKindOfClass:[NSArray class]]) return nil;
    for (id asset in assets) {
        if (![asset isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = asset[@"name"];
        if (![name hasPrefix:@"LCStrengthen"] || ![name hasSuffix:@".dylib"]) continue;
        NSString *downloadURL = asset[@"browser_download_url"];
        NSString *digest = asset[@"digest"];
        if (![downloadURL isKindOfClass:[NSString class]] || !downloadURL.length) continue;
        if (![digest isKindOfClass:[NSString class]] || ![digest hasPrefix:@"sha256:"] || digest.length != 71) continue;
        NSURL *url = [NSURL URLWithString:downloadURL];
        if (!url || ![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:@"github.com"]) continue;
        return @{
            @"version": version,
            @"tag": tag,
            @"notes": notes,
            @"url": downloadURL,
            @"digest": digest
        };
    }
    return nil;
}

- (void)promptForRelease:(NSDictionary<NSString *, NSString *> *)release {
    NSString *title = [NSString stringWithFormat:@"发现新版本 %@", release[@"tag"]];
    NSString *message = [NSString stringWithFormat:@"当前版本 v%@\n\n%@", LCSwitcherVersionString, release[@"notes"]];
    __weak typeof(self) weakSelf = self;

    UIAlertAction *install = [UIAlertAction actionWithTitle:@"立即更新" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        [weakSelf downloadAndInstallRelease:release];
    }];
    UIAlertAction *skip = [UIAlertAction actionWithTitle:@"跳过此版本" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:release[@"version"] forKey:LCSwitcherUpdateSkippedKey];
        [defaults synchronize];
    }];
    UIAlertAction *later = [UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil];

    LCSwitcherPresentUpdateAlert(title, message, @[install, skip, later]);
}

- (void)downloadAndInstallRelease:(NSDictionary<NSString *, NSString *> *)release {
    // 用户刚点完「立即更新」，系统还在收起确认框；等它 dismiss 完再弹进度框，
    // 否则会撞上 "already presenting" 导致进度框弹不出来。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        UIAlertController *progress = [strongSelf presentProgressAlertWithMessage:@"正在下载更新…"];
        if (!progress) return;

        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:release[@"url"]]];
        request.timeoutInterval = 90.0;
        [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Accept"];
        [request setValue:@"LCSwitcher" forHTTPHeaderField:@"User-Agent"];

        [[strongSelf->_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;

        if (error || status != 200 || !data.length) {
            NSString *reason = error.localizedDescription ?: [NSString stringWithFormat:@"下载失败（HTTP %ld）", (long)status];
            [strongSelf finishProgress:progress title:@"更新失败" message:reason];
            return;
        }

        NSString *expected = [(NSString *)release[@"digest"] substringFromIndex:@"sha256:".length].lowercaseString;
        NSString *actual = LCSwitcherSHA256Hex(data);
        if (![actual isEqualToString:expected]) {
            [strongSelf finishProgress:progress title:@"更新失败" message:@"SHA-256 校验不通过，已拒绝安装。"];
            return;
        }
        if (!LCSwitcherDataIsDylib(data)) {
            [strongSelf finishProgress:progress title:@"更新失败" message:@"下载的文件不是有效的 arm64 LCStrengthen.dylib。"];
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            progress.message = @"正在签名并替换插件…";
            [strongSelf installUpdateData:data release:release progress:progress];
        });
        }] resume];
    });
}

- (UIAlertController *)presentProgressAlertWithMessage:(NSString *)message {
    UIViewController *presenter = LCSwitcherUpdateTopViewController();
    if (!presenter) return nil;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"正在更新 LCSwitcher"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [presenter presentViewController:alert animated:NO completion:nil];
    return alert;
}

- (void)finishProgress:(UIAlertController *)progress title:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        [progress dismissViewControllerAnimated:YES completion:^{
            LCSwitcherPresentUpdateAlert(title, message ?: @"", @[LCSwitcherUpdateOKAction()]);
        }];
    });
}

- (nullable NSString *)saveDownloadedDataForManualInstall:(NSData *)data release:(NSDictionary<NSString *, NSString *> *)release {
    NSString *documents = [LCSwitcher realHostDocumentsDirectory];
    if (!documents.length) return nil;
    NSString *filename = [NSString stringWithFormat:@"LCSwitcher-%@.dylib", release[@"version"] ?: @"update"];
    NSString *path = [documents stringByAppendingPathComponent:filename];
    return [data writeToFile:path options:NSDataWritingAtomic error:nil] ? path : nil;
}

- (void)installUpdateData:(NSData *)data
                  release:(NSDictionary<NSString *, NSString *> *)release
                 progress:(UIAlertController *)progress {
    NSString *destination = LCSwitcherInstalledDylibPath();
    if (!destination) {
        const char *envFolder = getenv("LC_GLOBAL_TWEAKS_FOLDER");
        NSString *folderText = (envFolder && envFolder[0]) ? [NSString stringWithUTF8String:envFolder] : @"(未设置)";
        NSString *loadedText = @"(未知)";
        Dl_info info;
        if (dladdr((__bridge void *)[LCSwitcher class], &info) != 0 && info.dli_fname) {
            loadedText = [NSString stringWithUTF8String:info.dli_fname];
        }
        NSLog(@"[LCSwitcher] 自动更新找不到目标插件，TWEAKS=%@ LOADED=%@", folderText, loadedText);
        [self finishProgress:progress
                        title:@"无法自动替换"
                      message:[NSString stringWithFormat:@"没有在 LC 的 Tweaks 目录找到 LCStrengthen.dylib。\nLC_GLOBAL_TWEAKS_FOLDER：%@\n当前加载路径：%@\n\n请确认插件是通过 LiveContainer Tweaks 页面导入并启用的；TrollFools/越狱注入方式请手动更新。", folderText, loadedText]];
        return;
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    struct stat info;
    if (lstat(destination.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) {
        [self finishProgress:progress title:@"更新失败" message:@"原插件不是普通文件，未进行替换。"];
        return;
    }

    // 在 Tweaks 的隐藏子目录里暂存并签名，避免半成品以 .dylib 形式被 LC 当成第二个插件；
    // 只有签名/校验全部通过后才原子 rename 覆盖正式文件，任何一步失败旧版本都完好无损。
    NSString *stagingDirectory = [[destination stringByDeletingLastPathComponent] stringByAppendingPathComponent:@".lcstrengthen-switcher-update"];
    if (![fileManager createDirectoryAtPath:stagingDirectory withIntermediateDirectories:YES attributes:nil error:nil]) {
        [self finishProgress:progress title:@"更新失败" message:@"无法创建临时更新目录。"];
        return;
    }
    NSString *temporary = [stagingDirectory stringByAppendingPathComponent:@"LCStrengthen-update.dylib"];

    NSError *writeError = nil;
    if (![data writeToFile:temporary options:NSDataWritingAtomic error:&writeError]) {
        [fileManager removeItemAtPath:stagingDirectory error:nil];
        [self finishProgress:progress title:@"更新失败" message:[NSString stringWithFormat:@"写入临时文件失败：%@", writeError.localizedDescription ?: @"未知错误"]];
        return;
    }
    chmod(temporary.fileSystemRepresentation, MAX(info.st_mode & 0777, 0755));
    if (![[NSData dataWithContentsOfFile:temporary] isEqualToData:data]) {
        [fileManager removeItemAtPath:stagingDirectory error:nil];
        [self finishProgress:progress title:@"更新失败" message:@"写入后校验失败，旧版本未被修改。"];
        return;
    }

    Class utils = NSClassFromString(@"LCUtils");
    Class shared = NSClassFromString(@"LCSharedUtils");
    SEL signSelector = NSSelectorFromString(@"signFilesWithZSignWithURLs:completionHandler:");
    SEL certificateSelector = NSSelectorFromString(@"certificateData");
    SEL passwordSelector = NSSelectorFromString(@"certificatePassword");

    BOOL signerReady = utils && [utils respondsToSelector:signSelector] &&
                       [utils respondsToSelector:certificateSelector] &&
                       shared && [shared respondsToSelector:passwordSelector];
    if (signerReady) {
        @try {
            id certificate = ((id (*)(id, SEL))objc_msgSend)(utils, certificateSelector);
            id password = ((id (*)(id, SEL))objc_msgSend)(shared, passwordSelector);
            signerReady = [certificate isKindOfClass:[NSData class]] && [certificate length] > 0 &&
                          [password isKindOfClass:[NSString class]] && [password length] > 0;
        } @catch (__unused NSException *exception) {
            signerReady = NO;
        }
    }

    __weak typeof(self) weakSelf = self;
    __block BOOL completionDelivered = NO;

    // 安全策略：签名成功才覆盖；签名不可用/失败时保留旧插件，只把新文件存到 Documents 让用户手动导入。
    // 直接替换成未签名文件会导致 LC 无法加载/切换该模块，反而把插件弄坏。
    void (^finishInstall)(BOOL, NSError *) = ^(BOOL signedOK, NSError *signError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || completionDelivered) return;
            completionDelivered = YES;

            if (!signedOK) {
                // 当前环境拿不到 ZSign 时，用户本来就要手动签名。
                // 这里直接备份旧文件、删掉旧 dylib，把新版本放到 Tweaks 里，
                // 避免 LC 导入时再报「已经存在同名项目」。
                NSError *replaceError = nil;
                NSString *backupPath = nil;
                NSFileManager *fm = fileManager;
                NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                if (documents.length) {
                    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
                    formatter.dateFormat = @"yyyyMMdd-HHmmss";
                    NSString *stamp = [formatter stringFromDate:[NSDate date]];
                    NSString *candidate = [documents stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"LCSwitcher_backup_%@.dylib", stamp]];
                    if ([fm copyItemAtPath:destination toPath:candidate error:nil]) {
                        backupPath = candidate;
                    }
                }

                BOOL removed = [fm removeItemAtPath:destination error:&replaceError];
                BOOL replaced = NO;
                if (removed) {
                    replaced = (rename(temporary.fileSystemRepresentation, destination.fileSystemRepresentation) == 0);
                    if (!replaced) {
                        NSError *copyError = nil;
                        replaced = [data writeToFile:destination options:NSDataWritingAtomic error:&copyError];
                        if (!replaced) replaceError = copyError;
                    }
                }
                [fm removeItemAtPath:stagingDirectory error:nil];

                if (!replaced) {
                    NSString *saved = [strongSelf saveDownloadedDataForManualInstall:data release:release];
                    NSString *path = saved ?: @"（保存失败，请直接到 Releases 下载）";
                    [strongSelf finishProgress:progress
                                            title:@"替换失败，需要手动处理"
                                          message:[NSString stringWithFormat:@"自动删除/替换旧插件失败：%@\n\n新版本已保存到：\n%@\n\n请到 LiveContainer → Tweaks 页面左滑删除旧的 LCStrengthen.dylib，再导入上面的文件并签名，然后完全退出重开 LC。", replaceError.localizedDescription ?: @"未知错误", path]];
                    return;
                }

                NSString *backupText = backupPath.length
                    ? [NSString stringWithFormat:@"旧版本已备份到：\n%@\n\n", backupPath]
                    : @"";
                [strongSelf finishProgress:progress
                                        title:@"需要手动签名"
                                      message:[NSString stringWithFormat:@"新版本已替换到 Tweaks，但当前环境没有自动签名。\n\n%@请打开 LiveContainer → Tweaks：\n1. 点击右上角签名按钮\n2. 选中 LCStrengthen.dylib 完成签名\n3. 完全退出并重新打开 LC\n\n签名完成前，新版本不会被加载。", backupText]];
                return;
            }
