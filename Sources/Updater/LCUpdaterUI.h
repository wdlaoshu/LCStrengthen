// LCAppUpdater — host overlay and source/update manager UI.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCUpdaterModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface LCUpdaterUI : NSObject <UITabBarControllerDelegate>
+ (instancetype)sharedUI;
- (void)installOverlay;
- (void)removeOverlay;
- (void)reloadOverlayPreference;
- (void)updateBadgeWithSnapshot:(nullable LCUpdaterSnapshot *)snapshot;
- (void)presentManager;

/// 1.5.19: present just the Sources page (the "软件源" tab content) in its
/// own sheet. Used by the grid overlay's header button.
- (void)presentSourcesPage;
@end

NS_ASSUME_NONNULL_END
