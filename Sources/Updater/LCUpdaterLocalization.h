// LCAppUpdater — runtime localization helpers.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL LCUpdaterUsesEnglish(void);
FOUNDATION_EXPORT NSString * const LCUpdaterLanguageDefaultsKey; // LCAppUpdaterLanguage
FOUNDATION_EXPORT NSString *LCLocalized(NSString *key);
FOUNDATION_EXPORT NSString *LCLocalizedFormat(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

NS_ASSUME_NONNULL_END
