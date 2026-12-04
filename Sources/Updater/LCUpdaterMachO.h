// LCAppUpdater — strict Mach-O dylib validation, Foundation only.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// YES when `data` is a thin arm64 MH_DYLIB or a fat binary containing an
/// in-bounds arm64 MH_DYLIB slice. HTML/JSON and other Mach-O types return NO.
BOOL LCUpdaterDataIsMachODylib(NSData *data);

NS_ASSUME_NONNULL_END
