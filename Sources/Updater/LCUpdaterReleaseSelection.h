// LCAppUpdater — pure GitHub Release/.dylib selection.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCUpdaterReleaseSelection : NSObject
@property (nonatomic, strong, readonly) NSDictionary<NSString *, id> *releaseJSON;
@property (nonatomic, strong, readonly) NSDictionary<NSString *, id> *asset;
@property (nonatomic, copy, readonly) NSString *assetName;
@property (nonatomic, assign, readonly, getter=isPrerelease) BOOL prerelease;
@end

/// Unique .dylib asset names in Release order. Draft releases are skipped.
NSArray<NSString *> *LCUpdaterDylibAssetNamesInReleases(NSArray<NSDictionary *> *releases);

/// Find the newest applicable Release for one .dylib.
///
/// `explicitAssetName` is an exact match and has no fallback. When it is nil,
/// `preferredAssetName` is matched case-insensitively. If that also misses and
/// `allowSingleAssetFallback` is YES, the only distinct .dylib name in the
/// supplied history may be used. Stable Releases win over pre-releases; a
/// pre-release is returned only when no stable Release contains the asset.
LCUpdaterReleaseSelection * _Nullable LCUpdaterSelectReleaseForDylib(
    NSArray<NSDictionary *> *releases,
    NSString * _Nullable explicitAssetName,
    NSString * _Nullable preferredAssetName,
    BOOL allowSingleAssetFallback);

NS_ASSUME_NONNULL_END
