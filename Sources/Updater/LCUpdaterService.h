// LCAppUpdater — installed apps, JSON / GitHub sources, and install trigger.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import <Foundation/Foundation.h>
#import "LCUpdaterModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface LCUpdaterService : NSObject
+ (instancetype)sharedService;

@property (atomic, strong, nullable, readonly) LCUpdaterSnapshot *latestSnapshot;

- (NSArray<LCInstalledApp *> *)scanInstalledApps;

/// Data-container folders for an app (Documents/Data/Application/<UUID>),
/// matched by LCContainerInfo.plist's appIdentifier and by the app's
/// LCDataUUID. Empty when the app has no data on disk.
- (NSArray<NSString *> *)dataContainerPathsForApp:(LCInstalledApp *)app;

/// Uninstalls an installed app: deletes the .app bundle, and when
/// deleteData is YES also its data containers. Keychain items are NOT
/// removed — LCUtils.removeAppKeychain is Swift-only and not callable
/// from ObjC; the result message says so.
- (void)uninstallInstalledApp:(LCInstalledApp *)app deleteData:(BOOL)deleteData completion:(void (^)(BOOL success, NSString *message))completion;

- (NSArray<NSURL *> *)jsonSourceURLs;
- (nullable NSError *)addJSONSourceURLString:(NSString *)raw;
- (void)removeJSONSourceURL:(NSURL *)url;

- (NSArray<LCGitHubRepo *> *)gitHubRepos;
- (nullable NSError *)addGitHubRepoFromInput:(NSString *)input;
- (void)removeGitHubRepo:(LCGitHubRepo *)repo;
- (void)saveGitHubRepo:(LCGitHubRepo *)repo;

/// Manual app bindings (1.5.1): an installed app with no automatic
/// bundle-ID match can be bound to a source. Stored in NSUserDefaults
/// under LCAppUpdaterAppBindings, keyed by lowercase bundle ID; value
/// {kind: github|json, repo (github fullName) | url (JSON source URL),
/// sourceName, appName}. A binding only overrides matching — the bound
/// source must still exist in the snapshot library, otherwise the app
/// simply stays unmatched.
- (nullable NSDictionary *)appBindingForBundleIdentifier:(NSString *)bundleIdentifier;
- (void)saveAppBinding:(NSDictionary *)binding forBundleIdentifier:(NSString *)bundleIdentifier;
- (void)removeAppBindingForBundleIdentifier:(NSString *)bundleIdentifier;

/// Resolve a binding to a library source app, or nil when there is no
/// binding or the bound source is gone.
- (nullable LCSourceApp *)boundSourceAppForInstalledApp:(LCInstalledApp *)app
                                              inLibrary:(NSArray<LCSourceApp *> *)library;

- (nullable NSString *)gitHubToken;
- (void)setGitHubToken:(nullable NSString *)token;
/// Optional GitHub account name (1.5.9): only used to check that the token
/// belongs to the expected user. Public username, not a credential.
- (nullable NSString *)gitHubAccount;
- (void)setGitHubAccount:(nullable NSString *)account;

/// Auto-detect: GitHub repo URL / `owner/repo` → GitHub source; otherwise JSON.
- (nullable NSError *)addSourceFromInput:(NSString *)input;

- (void)refreshAllWithCompletion:(void (^)(LCUpdaterSnapshot *snapshot))completion;

/// 1.5.17: like refreshAllWithCompletion:, but a source whose shared cache
/// file is younger than the TTL (15 min) is not re-fetched. This is what the
/// launch/foreground refresh and source-list changes use, so opening the
/// plugin or LiveContainer no longer re-downloads every source.
- (void)refreshAllIfNeededWithCompletion:(void (^)(LCUpdaterSnapshot *snapshot))completion;

/// 1.5.17: builds a snapshot from the caches already on disk (no network)
/// and installs it when nothing is loaded yet — instant first paint after a
/// relaunch, offline included. Runs off the main thread; completion is on
/// the main queue.
- (void)loadCachedSnapshotWithCompletion:(void (^ _Nullable)(LCUpdaterSnapshot * _Nullable snapshot))completion;

/// Reload only one source (network + cache fallback) and merge its status into
/// the latest snapshot, instead of re-fetching every source. If there is no
/// latest snapshot yet, this falls back to a full refresh.
- (void)refreshSingleSourceWithStatus:(LCSourceStatus *)status
                           completion:(void (^)(LCUpdaterSnapshot *snapshot))completion;

/// Fetch a source once WITHOUT adding it, for the Add Source preview.
/// On success returns a short human-readable preview (name + app/version count).
- (void)previewSourceFromInput:(NSString *)input
                    completion:(void (^)(NSString * _Nullable title, NSString * _Nullable detail, NSError * _Nullable error))completion;

/// Validate the stored GitHub token via api.github.com/user + /rate_limit.
/// valid=NO with a 401 error means the token is invalid/revoked; remaining/limit
/// come from /rate_limit (60/hour unauthenticated, 5000/hour with a token).
- (void)checkGitHubTokenWithCompletion:(void (^)(BOOL valid, NSString * _Nullable login, NSInteger remaining, NSInteger limit, NSDate * _Nullable resetDate, NSError * _Nullable error))completion;

/// Dismiss-aware install is handled by the UI. This posts
/// `InstallAppNotification` and/or opens `livecontainer://install?url=…`.
- (void)triggerInstallOfURL:(NSURL *)downloadURL preferURLScheme:(BOOL)preferURLScheme;

+ (BOOL)inputLooksLikeGitHubRepo:(NSString *)input;
@end

NS_ASSUME_NONNULL_END
