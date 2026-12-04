// LCAppUpdater — Tweaks takeover: scan, enable/disable, delete, rename,
// sign, update sources, check/install updates, import.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.
//
// LiveContainer's tweak system is file-based (verified against
// LCTweaksView.swift + TweakLoader.m): Documents/Tweaks/ holds global
// .dylib/.framework files, subfolders are per-app tweak folders, and
// enable/disable is only a rename adding/removing a ".disabled" suffix.
// This manager reuses the self-update pipeline (GitHub Releases, Mach-O
// validation, atomic replace, ZSign, rollback) for arbitrary tweaks.

#import <Foundation/Foundation.h>
#import "LCUpdaterSelfUpdate.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const LCUpdaterTweakSourcesDefaultsKey; // LCAppUpdaterTweakSources

@interface LCUpdaterTweakItem : NSObject
@property (nonatomic, copy) NSString *relativePath; // "Foo.dylib" or "Folder/Bar.dylib"
@property (nonatomic, copy) NSString *fileName;     // on-disk name, incl. ".disabled"
@property (nonatomic, copy) NSString *displayName;  // file name without ".disabled"
@property (nonatomic, copy) NSString *fullPath;
@property (nonatomic, assign) BOOL isEnabled;
@property (nonatomic, assign) BOOL isFolder;
@property (nonatomic, assign) BOOL isFramework;
@property (nonatomic, assign) BOOL isTweakLoader; // TweakLoader.dylib: no toggle, no update
@property (nonatomic, strong, nullable) NSNumber *size;
@property (nonatomic, strong, nullable) NSDate *modificationDate;
- (BOOL)isGlobal; // relativePath has no "/"
@end

/// One registered update source for a tweak, stored in NSUserDefaults under
/// LCAppUpdaterTweakSources, keyed by the tweak's path relative to the
/// Tweaks root. kind is "github", "direct" or "deb".
@interface LCUpdaterTweakSource : NSObject
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy, nullable) NSString *repo;       // github: "owner/repo"
@property (nonatomic, copy, nullable) NSString *urlString;  // direct/deb: download URL
@property (nonatomic, copy, nullable) NSString *assetName;  // github: .dylib asset, optional
@property (nonatomic, copy) NSString *installedVersion;     // "" = unknown
@property (nonatomic, copy) NSString *installedSHA256;      // "" = unknown
+ (instancetype)sourceWithKind:(NSString *)kind;
- (NSDictionary *)dictionaryValue;
+ (nullable instancetype)fromDictionary:(id)dict;
@end

/// Result of one update check. For github, `releaseInfo` carries the Release.
/// For direct/deb, `downloadedData` (and `extractedDylibPaths` for deb) hold
/// the already-fetched bytes so installing does not download twice.
@interface LCUpdaterTweakUpdateInfo : NSObject
@property (nonatomic, assign) BOOL available;
@property (nonatomic, assign) BOOL unknownInstalled;
@property (nonatomic, copy, nullable) NSString *version;
@property (nonatomic, copy, nullable) NSString *sha256;
@property (nonatomic, strong, nullable) NSNumber *size;
@property (nonatomic, strong, nullable) NSURL *downloadURL;
@property (nonatomic, copy, nullable) NSString *notes;
@property (nonatomic, strong, nullable) NSData *downloadedData;
@property (nonatomic, strong, nullable) NSArray<NSString *> *extractedDylibPaths;
/// Temp dir holding extractedDylibPaths (deb only). The owner of the
/// cached result deletes this when the result is replaced or discarded.
@property (nonatomic, copy, nullable) NSString *extractionTempDir;
/// Identity of the source this check ran against (kind + repo/url + asset).
/// An install must refuse a result whose fingerprint no longer matches
/// the tweak's current source.
@property (nonatomic, copy, nullable) NSString *sourceFingerprint;
@property (nonatomic, strong, nullable) LCUpdaterSelfUpdateInfo *releaseInfo;
@end

@interface LCUpdaterTweakManager : NSObject
+ (instancetype)sharedManager;

/// Update-check results shared by every Tweaks controller (root + folder
/// drill-downs), keyed by relative path. Mutated on the main queue only.
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *sharedUpdateResults;

/// Stable identity of a source (kind + repo/url + asset), used to detect
/// a cached check result that predates a source change.
+ (NSString *)fingerprintForSource:(nullable LCUpdaterTweakSource *)source;

/// Pin a check result while a confirm dialog or install holds it, so a
/// recheck cannot delete its .deb extraction dir mid-flow (#7).
- (void)pinUpdateResult:(LCUpdaterTweakUpdateInfo *)info;
- (void)unpinUpdateResult:(LCUpdaterTweakUpdateInfo *)info;
/// Removes cached result(s) for a path (and, for folders, everything
/// underneath it), deleting extraction temp dirs unless pinned (#6).
- (void)discardCachedUpdateResultsForRelativePath:(NSString *)relativePath;
/// Stores a fresh check result in the shared cache, discarding (pin-aware)
/// whatever it replaces (#8).
- (void)storeUpdateResult:(LCUpdaterTweakUpdateInfo *)info forRelativePath:(NSString *)relativePath;

/// Documents/Tweaks (or the App Group LiveContainer/Tweaks fallback).
- (nullable NSString *)tweaksRootPath;

/// Items directly under the root: tweaks, frameworks and subfolders.
- (NSArray<LCUpdaterTweakItem *> *)scanRootItems;
/// Items inside one subfolder (relative path, e.g. @"YouTube").
- (NSArray<LCUpdaterTweakItem *> *)scanFolderItems:(NSString *)relativeFolderPath;

- (nullable LCUpdaterTweakSource *)sourceForRelativePath:(NSString *)relativePath;
- (void)saveSource:(LCUpdaterTweakSource *)source forRelativePath:(NSString *)relativePath;
- (void)removeSourceForRelativePath:(NSString *)relativePath;

/// Enable/disable = rename adding/removing ".disabled". NO for TweakLoader.
- (BOOL)setItem:(LCUpdaterTweakItem *)item enabled:(BOOL)enabled error:(NSError **)error;
- (BOOL)deleteItem:(LCUpdaterTweakItem *)item error:(NSError **)error;
/// Renames a tweak/framework/folder. For files the new name must keep the
/// same suffix (.dylib/.framework); the enabled state is preserved and any
/// registered source moves to the new path. Returns the new item or nil.
- (nullable LCUpdaterTweakItem *)renameItem:(LCUpdaterTweakItem *)item
                                     toName:(NSString *)name
                                      error:(NSError **)error;

/// Creates a top-level per-app folder under the Tweaks root (1.5.1).
/// Validates the name (non-empty, no "/", no leading "." or "..") and
/// rejects collisions (case-insensitive). Returns the new item or nil.
- (nullable LCUpdaterTweakItem *)createFolderWithName:(NSString *)name
                                               error:(NSError **)error;

/// Signs every enabled .dylib directly in the folder (nil = Tweaks root).
- (void)signAllInFolder:(nullable NSString *)relativeFolderPath
             completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

- (void)checkUpdateForItem:(LCUpdaterTweakItem *)item
                completion:(void (^)(LCUpdaterTweakUpdateInfo * _Nullable info, NSError * _Nullable error))completion;
/// Checks every checkable item (skips frameworks, TweakLoader and tweaks
/// without a registered source). Results keyed by relativePath.
- (void)checkAllUpdatesForItems:(NSArray<LCUpdaterTweakItem *> *)items
                     completion:(void (^)(NSDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *results))completion;

/// Installs an available update (github/direct/deb, incl. multi-dylib debs).
/// On success the registry is updated. `needsRestart` in the completion is
/// YES for global tweaks (restart LiveContainer) and NO for folder tweaks
/// (effective at the next launch of the app using that folder).
- (void)installUpdateForItem:(LCUpdaterTweakItem *)item
                  updateInfo:(LCUpdaterTweakUpdateInfo *)info
                  completion:(void (^)(BOOL success, NSString *message, BOOL needsRestart))completion;

/// Records a plugin self-update in the tweak registry (1.5.10). The
/// self-update replaces LCAppUpdater.dylib directly, bypassing the Tweaks
/// tab's installs, so without this the registry keeps the old
/// installedVersion and the Tweaks tab keeps showing the old version and
/// prompting an update. Updates the recorded version + payload SHA for the
/// plugin's own file (destination must be the file the self-update just
/// wrote) and discards any cached update result for it. Safe to call when
/// no source is bound for the plugin — the payload hash is still noted so
/// a source bound later gets the right hash. May be called from any queue.
- (void)recordPluginSelfUpdateToVersion:(nullable NSString *)version
                                sha256:(nullable NSString *)sha256
                           destination:(nullable NSString *)destination;

/// Downloads a direct/.deb update source once and records the downloaded
/// payload's SHA as the installed SHA (1.5.11, "auto-match SHA"). Binding
/// a URL otherwise records the on-disk file's hash, which was rpath-patched
/// and re-signed at import, so the next check reports a phantom update and
/// the user must reinstall the same version to make the SHA match. The SHA
/// is computed exactly like the update check does (direct: the downloaded
/// .dylib; deb: the extracted .dylib matching the installed file name).
/// On failure nothing is changed. Completion runs on the main queue.
- (void)autoMatchSHAForItem:(LCUpdaterTweakItem *)item
                 completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Imports one validated .dylib into a folder (nil = root): rpath patch is
/// attempted, then the file is signed. Returns the new item; a signing
/// failure still returns the item together with an error.
- (void)importDylibData:(NSData *)data
               fileName:(NSString *)fileName
             intoFolder:(nullable NSString *)relativeFolderPath
             completion:(void (^)(LCUpdaterTweakItem * _Nullable item, NSError * _Nullable error))completion;

/// Downloads a .dylib or .deb from a URL and installs it into a folder.
/// detectedKind is @"direct" or @"deb".
- (void)importFromURL:(NSURL *)url
           intoFolder:(nullable NSString *)relativeFolderPath
           completion:(void (^)(NSArray<LCUpdaterTweakItem *> * _Nullable items, NSString * _Nullable detectedKind, NSError * _Nullable error))completion;

/// Imports a local .dylib or .deb file (e.g. from the document picker).
/// detectedKind is @"direct" or @"deb".
- (void)importLocalFileAtURL:(NSURL *)fileURL
                  intoFolder:(nullable NSString *)relativeFolderPath
                  completion:(void (^)(NSArray<LCUpdaterTweakItem *> * _Nullable items, NSString * _Nullable detectedKind, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
