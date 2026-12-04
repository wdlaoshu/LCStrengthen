// LCAppUpdater — self-update of the host dylib from GitHub Releases.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>
#import "LCUpdaterMachO.h"

// LCStrengthen 合并：更新通道统一由 LGUpdateChecker 负责，这里整体停用。
#define LCUPDATER_SELF_UPDATE_DISABLED 1

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const LCUpdaterSelfUpdateRepoDefaultsKey; // LCAppUpdaterSelfUpdateRepo
FOUNDATION_EXPORT NSString * const LCUpdaterSelfUpdateDefaultRepo;     // wdlaoshu/LCAppUpdater
FOUNDATION_EXPORT NSString * const LCUpdaterSelfUpdateDidChangeNotification;

@interface LCUpdaterSelfUpdateInfo : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *tagName;
@property (nonatomic, copy, nullable) NSString *notes;
@property (nonatomic, strong, nullable) NSURL *browserDownloadURL;
@property (nonatomic, strong, nullable) NSURL *apiAssetURL;
@property (nonatomic, strong, nullable) NSNumber *size;
@property (nonatomic, assign) BOOL isNewer;
/// SHA-256 of the chosen asset, from the release asset's `digest`
/// ("sha256:<hex>") when GitHub provides it; nil otherwise. The Tweaks
/// check uses it to tell a re-tagged identical asset from a real update
/// (1.5.11, multi-tweak repos share one tag).
@property (nonatomic, copy, nullable) NSString *assetSHA256;
@end

@interface LCUpdaterSelfUpdate : NSObject
+ (instancetype)sharedUpdater;

@property (atomic, strong, nullable, readonly) LCUpdaterSelfUpdateInfo *latestInfo;
@property (nonatomic, copy, readonly) NSString *installedVersion;
@property (nonatomic, copy) NSString *repositoryFullName;

- (nullable NSString *)installedDylibPath;

/// Raw download through the same session (token + redirect handling) used
/// for self-update. Completion runs on an arbitrary queue.
- (void)downloadDataFromURL:(NSURL *)url
                     accept:(nullable NSString *)accept
                 completion:(void (^)(NSData * _Nullable data, NSInteger status, NSError * _Nullable error))completion;

/// Find the newest applicable Release for one `.dylib` in an arbitrary
/// GitHub repo. The asset is resolved by exact `assetName`, then by the
/// tweak's own `preferredAssetName`, then by a single distinct .dylib in
/// the scanned history. Stable Releases win over pre-releases; a
/// pre-release is used only when no stable Release contains the asset.
/// The release history is scanned newest-first, up to 500 entries.
/// Successful pages are reused for up to 60 seconds and concurrent page
/// requests for the same repository/token are coalesced.
/// isNewer is computed against `installedVersion`; an empty installed
/// version means "unknown — the selected Release is available".
- (void)fetchLatestReleaseForRepo:(NSString *)repo
                        assetName:(nullable NSString *)assetName
               preferredAssetName:(nullable NSString *)preferredAssetName
                 installedVersion:(nullable NSString *)installedVersion
                       completion:(void (^)(LCUpdaterSelfUpdateInfo * _Nullable info, NSError * _Nullable error))completion;

/// Unique .dylib asset names across a repo's scanned Release history, for
/// the asset picker in the update-source editor. An empty array means no
/// .dylib asset was found. Completion runs on the main queue.
- (void)fetchDylibAssetNamesForRepo:(NSString *)repo
                         completion:(void (^)(NSArray<NSString *> * _Nullable names, NSError * _Nullable error))completion;

/// Generalized single-file install: the caller downloads and validates the
/// bytes; this backs up, atomically replaces, signs with LC's certificate
/// and rolls back on signing failure — the same pipeline as self-update.
/// `versionLabel` is only used in the success message. `needsRestart` says
/// whether the tweak runs in LiveContainer itself (restart to take effect)
/// or only in guest apps (effective at the next guest launch).
- (void)installDylibData:(NSData *)data
           toDestination:(NSString *)destination
            versionLabel:(nullable NSString *)version
            needsRestart:(BOOL)needsRestart
              completion:(void (^)(BOOL success, NSString *message, BOOL needsRestart))completion;

- (void)checkForUpdateWithCompletion:(void (^)(LCUpdaterSelfUpdateInfo * _Nullable info, NSError * _Nullable error))completion;
- (void)checkForUpdateForced:(BOOL)force
                  completion:(nullable void (^)(LCUpdaterSelfUpdateInfo * _Nullable info, NSError * _Nullable error))completion;

- (void)installLatestWithProgress:(nullable void (^)(int64_t received, int64_t expected))progress
                       completion:(void (^)(BOOL success, NSString *message, BOOL needsRestart))completion;

- (BOOL)restartLiveContainer:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
