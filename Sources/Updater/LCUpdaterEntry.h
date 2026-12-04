// LCAppUpdater — floating-button preference, legacy cleanup, and fallback gesture.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const LCUpdaterShowFloatingButtonDefaultsKey; // LCAppUpdaterShowFloatingButton

#ifdef __cplusplus
extern "C" {
#endif

/// Delete the old virtual Apps-list entry and its data container.
void LCUpdaterRemoveLegacyEntryApp(void);

/// If a previous launch left `selected` pointing at our entry, clear it.
void LCUpdaterClearStaleEntrySelection(void);

/// Attach a long-press on the host tab bar as a fallback entry.
void LCUpdaterAttachFallbackGestures(void);

/// Deletes the stale pre-1.3.0 floating-button switch. The switch itself
/// was removed long ago; the key is still cleared so an old "off" cannot
/// confuse anything. The pill was removed entirely in 1.5.17.
void LCUpdaterClearLegacyFloatingButtonPreference(void);

/// Diagnostic state for the long-press fallback entry (Settings shows this).
/// tabBarFound = a real UITabBar was found and got a recognizer; windowAttached
/// = the window-level fallback recognizer (bottom ~100pt band) is installed.
/// At least one of the two must be YES for "long-press the bottom bar" to work.
BOOL LCUpdaterFallbackTabBarFound(void);
BOOL LCUpdaterFallbackWindowAttached(void);

/// Entry point since 1.5.18: long-press on LiveContainer's tab bar. The
/// Apps-page floating pill and the 1.5.17 nav-bar button were both removed;
/// the Sources page itself is now the grid overlay (LCUpdaterSourceGrid.m).

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
