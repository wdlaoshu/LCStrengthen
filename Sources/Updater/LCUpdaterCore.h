// LCAppUpdater — constructor, host-UI detection, and lifecycle.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Returns YES only when running inside LiveContainer's own host UI
/// (not a guest app and not LiveProcess). Conservative: missing LC APIs → NO.
BOOL LCUpdaterIsHostUI(void);

/// Active foreground window scene, or nil.
UIWindowScene * _Nullable LCUpdaterActiveScene(void);

/// Top-most view controller in the host's normal-level window.
UIViewController * _Nullable LCUpdaterHostTopViewController(void);

/// LiveContainer URL scheme (`livecontainer`, `livecontainer2`, …).
NSString *LCUpdaterHostURLScheme(void);

/// App Group container path (without the `LiveContainer` suffix), or nil.
NSString * _Nullable LCUpdaterAppGroupPath(void);

/// LC home directory (`LC_HOME_PATH` / `$HOME`).
NSString *LCUpdaterHomePath(void);

@interface LCUpdaterCore : NSObject
+ (instancetype)sharedCore;
- (void)start;
- (void)refreshInBackground;
@end

NS_ASSUME_NONNULL_END
