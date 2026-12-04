// LCAppUpdater — Tweaks takeover: scan, enable/disable, delete, rename,
// sign, update sources, check/install updates, import.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterTweaks.h"
#import "LCUpdaterCore.h"
#import "LCUpdaterDeb.h"
#import "LCUpdaterLocalization.h"
#import "LCUpdaterMachO.h"
#import "LCUpdaterModel.h"
#import "LCUpdaterService.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/message.h>
#import <sys/stat.h>
#import <unistd.h>

NSString * const LCUpdaterTweakSourcesDefaultsKey = @"LCAppUpdaterTweakSources";

typedef id (*LCTweakIdImp)(id, SEL);
typedef void (*LCTweakSignFilesImp)(id, SEL, NSArray *, void (^)(BOOL, NSError *));

static NSError *LCTweakError(NSString *message) {
    return [NSError errorWithDomain:@"LCAppUpdater.Tweaks" code:1 userInfo:@{NSLocalizedDescriptionKey: message ?: LCLocalized(@"未知错误")}];
}

// ---------------------------------------------------------------------------
// rpath patch (best-effort)
// ---------------------------------------------------------------------------
// Signatures verified against LiveContainer's LCMachOUtils.h:
//   NSString *LCParseMachO(const char *path, bool readOnly,
//                          LCParseMachOCallback callback);
//   void LCPatchAddRPath(const char *path, struct mach_header_64 *header);
// Both are resolved from the host binary at runtime. If LiveContainer ever
// stops exporting them, patching is skipped silently — the file still
// imports and signs; only CydiaSubstrate-linked tweaks might then fail to
// load, exactly as with a manual import through LC's Tweaks page.

typedef void (^LCTweakParseMachOCallback)(const char *path, struct mach_header_64 *header, int fd, void *filePtr);
typedef NSString * (*LCTweakParseMachOImp)(const char *, bool, LCTweakParseMachOCallback);
typedef void (*LCTweakPatchAddRPathImp)(const char *, struct mach_header_64 *);

static void LCTweakTryPatchRPath(NSString *path) {
    LCTweakParseMachOImp parse = (LCTweakParseMachOImp)dlsym(RTLD_DEFAULT, "LCParseMachO");
    LCTweakPatchAddRPathImp patch = (LCTweakPatchAddRPathImp)dlsym(RTLD_DEFAULT, "LCPatchAddRPath");
    if (!parse || !patch) {
        return;
    }
    @try {
        parse(path.fileSystemRepresentation, false, ^(const char *p, struct mach_header_64 *header, int fd, void *filePtr) {
            if (p && header) {
                patch(p, header);
            }
        });
    } @catch (NSException *exception) {
        // Patching is best-effort; never fail an import over it.
    }
}

// ---------------------------------------------------------------------------
// LCUpdaterTweakItem
// ---------------------------------------------------------------------------

@implementation LCUpdaterTweakItem
- (BOOL)isGlobal {
    return [self.relativePath rangeOfString:@"/"].location == NSNotFound;
}
@end

// ---------------------------------------------------------------------------
// LCUpdaterTweakSource
// ---------------------------------------------------------------------------

@implementation LCUpdaterTweakSource
+ (instancetype)sourceWithKind:(NSString *)kind {
    LCUpdaterTweakSource *source = [[LCUpdaterTweakSource alloc] init];
    source.kind = kind.length ? kind : @"github";
    source.installedVersion = @"";
    source.installedSHA256 = @"";
    return source;
}
- (NSDictionary *)dictionaryValue {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"kind"] = self.kind ?: @"github";
    if (self.repo.length) {
        dict[@"repo"] = self.repo;
    }
    if (self.urlString.length) {
        dict[@"url"] = self.urlString;
    }
    if (self.assetName.length) {
        dict[@"assetName"] = self.assetName;
    }
    dict[@"installedVersion"] = self.installedVersion ?: @"";
    dict[@"installedSHA256"] = self.installedSHA256 ?: @"";
    return dict;
}
+ (nullable instancetype)fromDictionary:(id)dict {
    NSDictionary *d = LCSafeDictionary(dict);
    if (!d) {
        return nil;
    }
    NSString *kind = LCSafeString(d[@"kind"]);
    if (![kind isEqualToString:@"github"] && ![kind isEqualToString:@"direct"] && ![kind isEqualToString:@"deb"]) {
        return nil;
    }
    LCUpdaterTweakSource *source = [[LCUpdaterTweakSource alloc] init];
    source.kind = kind;
    source.repo = LCSafeString(d[@"repo"]);
    source.urlString = LCSafeString(d[@"url"]);
    source.assetName = LCSafeString(d[@"assetName"]);
    source.installedVersion = LCSafeString(d[@"installedVersion"]) ?: @"";
    source.installedSHA256 = LCSafeString(d[@"installedSHA256"]) ?: @"";
    return source;
}
@end

@implementation LCUpdaterTweakUpdateInfo
@end

// ---------------------------------------------------------------------------
// LCUpdaterTweakManager
// ---------------------------------------------------------------------------

@implementation LCUpdaterTweakManager {
    NSMutableDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *_sharedUpdateResults;
    // Results held by an open confirm dialog or a running install (#7).
    // A recheck may replace the cache entry, but a pinned result's
    // extraction dir must survive until the confirm/install releases it.
    NSMutableSet<LCUpdaterTweakUpdateInfo *> *_pinnedUpdateResults;
}

+ (instancetype)sharedManager {
    static LCUpdaterTweakManager *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCUpdaterTweakManager alloc] init];
    });
    return instance;
}

- (NSMutableDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *)sharedUpdateResults {
    if (!_sharedUpdateResults) {
        _sharedUpdateResults = [NSMutableDictionary dictionary];
    }
    return _sharedUpdateResults;
}

- (NSMutableSet<LCUpdaterTweakUpdateInfo *> *)pinnedUpdateResults {
    if (!_pinnedUpdateResults) {
        _pinnedUpdateResults = [NSMutableSet set];
    }
    return _pinnedUpdateResults;
}

- (void)pinUpdateResult:(LCUpdaterTweakUpdateInfo *)info {
    if (info) {
        [[self pinnedUpdateResults] addObject:info];
    }
}

- (void)unpinUpdateResult:(LCUpdaterTweakUpdateInfo *)info {
    if (info) {
        [[self pinnedUpdateResults] removeObject:info];
    }
}

/// Removes the cached result(s) for a path — and, for folders, every
/// result underneath it — deleting extraction temp dirs unless the result
/// is pinned by an in-flight confirm/install (#6, #7). All cache removal
/// must go through here (or the UI's discard helper, which delegates).
- (void)discardCachedUpdateResultsForRelativePath:(NSString *)relativePath {
    if (!relativePath.length) {
        return;
    }
    NSString *childPrefix = [relativePath stringByAppendingString:@"/"];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *key in self.sharedUpdateResults) {
        if ([key isEqualToString:relativePath] || [key hasPrefix:childPrefix]) {
            [keys addObject:key];
        }
    }
    for (NSString *key in keys) {
        LCUpdaterTweakUpdateInfo *old = self.sharedUpdateResults[key];
        if (old.extractionTempDir.length && ![[self pinnedUpdateResults] containsObject:old]) {
            [[NSFileManager defaultManager] removeItemAtPath:old.extractionTempDir error:nil];
        }
        [self.sharedUpdateResults removeObjectForKey:key];
    }
}

/// Stores a fresh check result, discarding (pin-aware) whatever it
/// replaces (#8: results live in the shared cache independently of the
/// initiating controller's lifetime).
- (void)storeUpdateResult:(LCUpdaterTweakUpdateInfo *)info forRelativePath:(NSString *)relativePath {
    if (!info || !relativePath.length) {
        return;
    }
    [self discardCachedUpdateResultsForRelativePath:relativePath];
    self.sharedUpdateResults[relativePath] = info;
}

+ (NSString *)fingerprintForSource:(LCUpdaterTweakSource *)source {
    if (!source) {
        return @"";
    }
    return [NSString stringWithFormat:@"%@|%@|%@|%@",
            LCSafeString(source.kind), LCSafeString(source.repo),
            LCSafeString(source.urlString), LCSafeString(source.assetName)];
}

// Original payload hashes, keyed by relative path. The registry's
// installedSHA256 means "hash of the downloaded payload" (that's what
// direct/.deb checks compare against), NOT the hash of the file on disk
// after rpath patching + signing. Imports record the payload hash here
// so a later source save uses it instead of hashing the patched file.
static NSString * const LCUpdaterTweakOriginalSHA256DefaultsKey = @"LCAppUpdaterTweakOriginalPayloadSHA256";

- (nullable NSString *)originalPayloadHashForRelativePath:(NSString *)relativePath {
    if (!relativePath.length) {
        return nil;
    }
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:LCUpdaterTweakOriginalSHA256DefaultsKey];
    if (![value isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSString *sha = LCSafeString(value[relativePath]);
    return sha.length ? sha : nil;
}

- (void)noteOriginalPayloadHash:(NSString *)sha forRelativePath:(NSString *)relativePath {
    if (!sha.length || !relativePath.length) {
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *all = [[defaults objectForKey:LCUpdaterTweakOriginalSHA256DefaultsKey] mutableCopy];
    if (!all) {
        all = [NSMutableDictionary dictionary];
    }
    all[relativePath] = sha;
    [defaults setObject:all forKey:LCUpdaterTweakOriginalSHA256DefaultsKey];
}

- (void)migrateOriginalHashesFromPrefix:(NSString *)oldPrefix toPrefix:(NSString *)newPrefix {
    if (!oldPrefix.length || [oldPrefix isEqualToString:newPrefix]) {
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *all = [[defaults objectForKey:LCUpdaterTweakOriginalSHA256DefaultsKey] mutableCopy];
    if (!all) {
        return;
    }
    NSString *childPrefix = [oldPrefix stringByAppendingString:@"/"];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *key in all) {
        if ([key isEqualToString:oldPrefix] || [key hasPrefix:childPrefix]) {
            [keys addObject:key];
        }
    }
    if (keys.count == 0) {
        return;
    }
    for (NSString *key in keys) {
        NSString *rest = [key isEqualToString:oldPrefix] ? @"" : [key substringFromIndex:childPrefix.length];
        NSString *newKey = rest.length ? [newPrefix stringByAppendingFormat:@"/%@", rest] : newPrefix;
        all[newKey] = all[key];
        [all removeObjectForKey:key];
    }
    [defaults setObject:all forKey:LCUpdaterTweakOriginalSHA256DefaultsKey];
}

- (void)removeOriginalHashesWithPrefix:(NSString *)prefix {
    if (!prefix.length) {
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *all = [[defaults objectForKey:LCUpdaterTweakOriginalSHA256DefaultsKey] mutableCopy];
    if (!all) {
        return;
    }
    NSString *childPrefix = [prefix stringByAppendingString:@"/"];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *key in all) {
        if ([key isEqualToString:prefix] || [key hasPrefix:childPrefix]) {
            [keys addObject:key];
        }
    }
    if (keys.count == 0) {
        return;
    }
    for (NSString *key in keys) {
        [all removeObjectForKey:key];
    }
    [defaults setObject:all forKey:LCUpdaterTweakOriginalSHA256DefaultsKey];
}

- (nullable NSString *)tweaksRootPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = [LCUpdaterHomePath() stringByAppendingPathComponent:@"Documents/Tweaks"];
    if ([fm fileExistsAtPath:home]) {
        return home;
    }
    NSString *group = LCUpdaterAppGroupPath();
    if (group.length) {
        NSString *groupTweaks = [[group stringByAppendingPathComponent:@"LiveContainer"] stringByAppendingPathComponent:@"Tweaks"];
        if ([fm fileExistsAtPath:groupTweaks]) {
            return groupTweaks;
        }
    }
    return home;
}

- (nullable LCUpdaterTweakItem *)itemForFileName:(NSString *)fileName
                                        fullPath:(NSString *)fullPath
                                    relativePath:(NSString *)relativePath {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:fullPath isDirectory:&isDirectory]) {
        return nil;
    }
    LCUpdaterTweakItem *item = [[LCUpdaterTweakItem alloc] init];
    item.fileName = fileName;
    item.fullPath = fullPath;
    item.relativePath = relativePath;
    item.isEnabled = ![fileName hasSuffix:@".disabled"];
    NSString *base = item.isEnabled ? fileName : [fileName substringToIndex:fileName.length - @".disabled".length];
    item.displayName = base;
    item.isFramework = isDirectory && [base.lowercaseString hasSuffix:@".framework"];
    item.isFolder = isDirectory && !item.isFramework;
    item.isTweakLoader = !isDirectory && [base isEqualToString:@"TweakLoader.dylib"];
    if (!isDirectory) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:fullPath error:nil];
        item.size = LCSafeNumber(attributes[NSFileSize]);
        item.modificationDate = LCSafeDate(attributes[NSFileModificationDate]);
    }
    return item;
}

- (NSArray<LCUpdaterTweakItem *> *)scanItemsInDirectory:(NSString *)directory
                                          relativePrefix:(NSString *)prefix {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:directory error:&error];
    if (!names) {
        return @[];
    }
    NSMutableArray<LCUpdaterTweakItem *> *items = [NSMutableArray array];
    for (NSString *fileName in names) {
        if ([fileName hasPrefix:@"."]) {
            continue;
        }
        NSString *fullPath = [directory stringByAppendingPathComponent:fileName];
        NSString *relativePath = prefix.length
            ? [prefix stringByAppendingFormat:@"/%@", fileName]
            : fileName;
        LCUpdaterTweakItem *item = [self itemForFileName:fileName fullPath:fullPath relativePath:relativePath];
        if (item) {
            [items addObject:item];
        }
    }
    [items sortUsingComparator:^NSComparisonResult(LCUpdaterTweakItem *a, LCUpdaterTweakItem *b) {
        return [a.displayName caseInsensitiveCompare:b.displayName];
    }];
    return items;
}

- (NSArray<LCUpdaterTweakItem *> *)scanRootItems {
    NSString *root = [self tweaksRootPath];
    if (!root.length) {
        return @[];
    }
    return [self scanItemsInDirectory:root relativePrefix:@""];
}

- (NSArray<LCUpdaterTweakItem *> *)scanFolderItems:(NSString *)relativeFolderPath {
    NSString *root = [self tweaksRootPath];
    if (!root.length || !relativeFolderPath.length) {
        return @[];
    }
    NSString *directory = [root stringByAppendingPathComponent:relativeFolderPath];
    return [self scanItemsInDirectory:directory relativePrefix:relativeFolderPath];
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

- (NSDictionary *)loadRegistry {
    NSDictionary *registry = [[NSUserDefaults standardUserDefaults] dictionaryForKey:LCUpdaterTweakSourcesDefaultsKey];
    return registry ?: @{};
}

- (void)saveRegistry:(NSDictionary *)registry {
    [[NSUserDefaults standardUserDefaults] setObject:registry forKey:LCUpdaterTweakSourcesDefaultsKey];
}

- (nullable LCUpdaterTweakSource *)sourceForRelativePath:(NSString *)relativePath {
    if (!relativePath.length) {
        return nil;
    }
    return [LCUpdaterTweakSource fromDictionary:[self loadRegistry][relativePath]];
}

- (void)saveSource:(LCUpdaterTweakSource *)source forRelativePath:(NSString *)relativePath {
    if (!source || !relativePath.length) {
        return;
    }
    // Fill in the installed hash from the file on disk when unknown, so a
    // later direct/.deb check has something to compare against.
    // Prefer the recorded ORIGINAL payload hash: the on-disk file was
    // rpath-patched and re-signed at import, so its hash differs from the
    // downloaded payload and would report a phantom update immediately.
    if (!source.installedSHA256.length) {
        NSString *stashed = [self originalPayloadHashForRelativePath:relativePath];
        if (stashed.length) {
            source.installedSHA256 = stashed;
        } else {
            NSString *root = [self tweaksRootPath];
            NSString *path = root.length ? [root stringByAppendingPathComponent:relativePath] : nil;
            NSData *data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
            if (data.length) {
                source.installedSHA256 = LCSHA256HexOfData(data);
            }
        }
    }
    NSMutableDictionary *registry = [[self loadRegistry] mutableCopy];
    registry[relativePath] = [source dictionaryValue];
    [self saveRegistry:registry];
}

- (void)removeSourceForRelativePath:(NSString *)relativePath {
    if (!relativePath.length) {
        return;
    }
    NSMutableDictionary *registry = [[self loadRegistry] mutableCopy];
    [registry removeObjectForKey:relativePath];
    [self saveRegistry:registry];
}

- (void)migrateRegistryFromPrefix:(NSString *)oldPrefix toPrefix:(NSString *)newPrefix {
    if (!oldPrefix.length || [oldPrefix isEqualToString:newPrefix]) {
        return;
    }
    NSMutableDictionary *registry = [[self loadRegistry] mutableCopy];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSString *childPrefix = [oldPrefix stringByAppendingString:@"/"];
    for (NSString *key in registry) {
        if ([key isEqualToString:oldPrefix] || [key hasPrefix:childPrefix]) {
            [keys addObject:key];
        }
    }
    if (keys.count == 0) {
        return;
    }
    for (NSString *key in keys) {
        NSString *rest = [key isEqualToString:oldPrefix] ? @"" : [key substringFromIndex:childPrefix.length];
        NSString *newKey = rest.length ? [newPrefix stringByAppendingFormat:@"/%@", rest] : newPrefix;
        registry[newKey] = registry[key];
        [registry removeObjectForKey:key];
    }
    [self saveRegistry:registry];
}

- (void)removeRegistryKeysWithPrefix:(NSString *)prefix {
    if (!prefix.length) {
        return;
    }
    NSMutableDictionary *registry = [[self loadRegistry] mutableCopy];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSString *childPrefix = [prefix stringByAppendingString:@"/"];
    for (NSString *key in registry) {
        if ([key isEqualToString:prefix] || [key hasPrefix:childPrefix]) {
            [keys addObject:key];
        }
    }
    for (NSString *key in keys) {
        [registry removeObjectForKey:key];
    }
    if (keys.count > 0) {
        [self saveRegistry:registry];
    }
}

// ---------------------------------------------------------------------------
// File operations
// ---------------------------------------------------------------------------

- (BOOL)setItem:(LCUpdaterTweakItem *)item enabled:(BOOL)enabled error:(NSError **)error {
    if (!item) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"未知错误"));
        }
        return NO;
    }
    if (item.isTweakLoader) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"TweakLoader.dylib 是 LiveContainer 自带的加载器，不能停用。"));
        }
        return NO;
    }
    if (item.isEnabled == enabled) {
        return YES;
    }
    NSString *newFileName = enabled
        ? item.displayName
        : [item.displayName stringByAppendingString:@".disabled"];
    NSString *newPath = [[item.fullPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:newFileName];
    NSError *moveError = nil;
    if (![[NSFileManager defaultManager] moveItemAtPath:item.fullPath toPath:newPath error:&moveError]) {
        if (error) {
            *error = moveError ?: LCTweakError(LCLocalized(@"未知错误"));
        }
        return NO;
    }
    NSString *parentPrefix = [item.relativePath stringByDeletingLastPathComponent];
    NSString *newRelativePath = [parentPrefix isEqualToString:@""]
        ? newFileName
        : [parentPrefix stringByAppendingFormat:@"/%@", newFileName];
    [self migrateRegistryFromPrefix:item.relativePath toPrefix:newRelativePath];
    // Same as rename: the original-payload hash stash must follow the
    // enable/disable rename, or a later saved source falls back to the
    // patched on-disk hash and reports a phantom update.
    [self migrateOriginalHashesFromPrefix:item.relativePath toPrefix:newRelativePath];
    [self discardCachedUpdateResultsForRelativePath:item.relativePath];
    return YES;
}

- (BOOL)deleteItem:(LCUpdaterTweakItem *)item error:(NSError **)error {
    if (!item) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"未知错误"));
        }
        return NO;
    }
    if (item.isTweakLoader) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"TweakLoader.dylib 是 LiveContainer 自带的加载器，不能删除。"));
        }
        return NO;
    }
    NSError *removeError = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:item.fullPath error:&removeError]) {
        if (error) {
            *error = removeError ?: LCTweakError(LCLocalized(@"未知错误"));
        }
        return NO;
    }
    [self removeRegistryKeysWithPrefix:item.relativePath];
    [self removeOriginalHashesWithPrefix:item.relativePath];
    [self discardCachedUpdateResultsForRelativePath:item.relativePath];
    return YES;
}

/// 1.5.1: create a top-level per-app folder (LiveContainer's own
/// Tweaks page has this; the plugin's tab did not).
- (nullable LCUpdaterTweakItem *)createFolderWithName:(NSString *)name
                                               error:(NSError **)error {
    NSString *trimmed = [LCSafeString(name) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [trimmed containsString:@"/"] ||
        [trimmed hasPrefix:@"."] || [trimmed isEqualToString:@".."]) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"请输入有效的文件夹名称（不能为空，不能包含 /，不能以 . 开头）。"));
        }
        return nil;
    }
    NSString *root = [self tweaksRootPath];
    if (!root.length) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"找不到 Tweaks 文件夹。"));
        }
        return nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *listError = nil;
    NSArray<NSString *> *existing = [fm contentsOfDirectoryAtPath:root error:&listError];
    for (NSString *item in existing ?: @[]) {
        if ([item caseInsensitiveCompare:trimmed] == NSOrderedSame) {
            if (error) {
                *error = LCTweakError(LCLocalizedFormat(@"已存在同名文件或文件夹：%@。", trimmed));
            }
            return nil;
        }
    }
    NSString *path = [root stringByAppendingPathComponent:trimmed];
    NSError *createError = nil;
    if (![fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:&createError]) {
        if (error) {
            *error = createError ?: LCTweakError(LCLocalized(@"创建文件夹失败。"));
        }
        return nil;
    }
    LCUpdaterTweakItem *item = [[LCUpdaterTweakItem alloc] init];
    item.relativePath = trimmed;
    item.fileName = trimmed;
    item.displayName = trimmed;
    item.fullPath = path;
    item.isEnabled = YES;
    item.isFolder = YES;
    return item;
}

- (nullable LCUpdaterTweakItem *)renameItem:(LCUpdaterTweakItem *)item
                                     toName:(NSString *)name
                                      error:(NSError **)error {
    NSString *clean = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!item || clean.length == 0 || [clean rangeOfString:@"/"].location != NSNotFound) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"请输入有效的新名称（不能包含 /）。"));
        }
        return nil;
    }
    if (item.isTweakLoader) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"TweakLoader.dylib 是 LiveContainer 自带的加载器，不能重命名。"));
        }
        return nil;
    }
    if (!item.isFolder) {
        NSString *requiredSuffix = item.isFramework ? @".framework" : @".dylib";
        if (![clean.lowercaseString hasSuffix:requiredSuffix]) {
            if (error) {
                *error = LCTweakError(LCLocalizedFormat(@"新名称必须以 %@ 结尾。", requiredSuffix));
            }
            return nil;
        }
    }
    NSString *newFileName = item.isEnabled ? clean : [clean stringByAppendingString:@".disabled"];
    if ([newFileName isEqualToString:item.fileName]) {
        return item;
    }
    NSString *newPath = [[item.fullPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:newFileName];
    if ([[NSFileManager defaultManager] fileExistsAtPath:newPath]) {
        if (error) {
            *error = LCTweakError(LCLocalized(@"已存在同名文件。"));
        }
        return nil;
    }
    NSError *moveError = nil;
    if (![[NSFileManager defaultManager] moveItemAtPath:item.fullPath toPath:newPath error:&moveError]) {
        if (error) {
            *error = moveError ?: LCTweakError(LCLocalized(@"未知错误"));
        }
        return nil;
    }
    NSString *parentPrefix = [item.relativePath stringByDeletingLastPathComponent];
    NSString *newRelativePath = [parentPrefix isEqualToString:@""]
        ? newFileName
        : [parentPrefix stringByAppendingFormat:@"/%@", newFileName];
    [self migrateRegistryFromPrefix:item.relativePath toPrefix:newRelativePath];
    [self migrateOriginalHashesFromPrefix:item.relativePath toPrefix:newRelativePath];
    [self discardCachedUpdateResultsForRelativePath:item.relativePath];
    return [self itemForFileName:newFileName fullPath:newPath relativePath:newRelativePath];
}

// ---------------------------------------------------------------------------
// Signing (same LCUtils selectors as self-update)
// ---------------------------------------------------------------------------

- (void)signFileURLs:(NSArray<NSURL *> *)urls
          completion:(void (^)(BOOL success, NSString * _Nullable message))completion {
    void (^done)(BOOL, NSString *) = ^(BOOL ok, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(ok, message);
            }
        });
    };
    Class utils = NSClassFromString(@"LCUtils");
    Class shared = NSClassFromString(@"LCSharedUtils");
    SEL signSel = NSSelectorFromString(@"signFilesWithZSignWithURLs:completionHandler:");
    SEL certSel = NSSelectorFromString(@"certificateData");
    SEL passSel = NSSelectorFromString(@"certificatePassword");
    BOOL canSign = utils && shared && [utils respondsToSelector:signSel] && [utils respondsToSelector:certSel] && [shared respondsToSelector:passSel];
    NSData *cert = canSign ? ((LCTweakIdImp)objc_msgSend)(utils, certSel) : nil;
    NSString *pass = canSign ? LCSafeString(((LCTweakIdImp)objc_msgSend)(shared, passSel)) : nil;
    BOOL readyToSign = canSign && [cert isKindOfClass:[NSData class]] && cert.length > 0 && pass.length > 0;
    if (!readyToSign) {
        done(NO, LCLocalized(@"当前 LiveContainer 没有可用的签名证书或 ZSign 接口。请先在 LC 中配置证书。"));
        return;
    }
    @try {
        ((LCTweakSignFilesImp)objc_msgSend)(utils, signSel, urls, ^(BOOL success, NSError *signError) {
            if (success) {
                done(YES, nil);
            } else {
                done(NO, signError.localizedDescription ?: LCLocalized(@"签名失败。"));
            }
        });
    } @catch (NSException *exception) {
        done(NO, LCLocalized(@"LC 签名接口执行异常。"));
    }
}

- (void)signAllInFolder:(NSString *)relativeFolderPath
             completion:(void (^)(BOOL, NSString *))completion {
    NSArray<LCUpdaterTweakItem *> *items = relativeFolderPath.length
        ? [self scanFolderItems:relativeFolderPath]
        : [self scanRootItems];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (LCUpdaterTweakItem *item in items) {
        if (item.isFolder || item.isFramework || !item.isEnabled) {
            continue;
        }
        if (![item.displayName.lowercaseString hasSuffix:@".dylib"]) {
            continue;
        }
        [urls addObject:[NSURL fileURLWithPath:item.fullPath]];
    }
    if (urls.count == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(YES, LCLocalized(@"当前文件夹里没有需要签名的插件。"));
            }
        });
        return;
    }
    [self signFileURLs:urls completion:^(BOOL success, NSString *message) {
        if (completion) {
            completion(success, success
                ? LCLocalizedFormat(@"已签名 %lu 个插件。", (unsigned long)urls.count)
                : message);
        }
    }];
}

// ---------------------------------------------------------------------------
// Update checks
// ---------------------------------------------------------------------------

- (void)checkUpdateForItem:(LCUpdaterTweakItem *)item
                completion:(void (^)(LCUpdaterTweakUpdateInfo *, NSError *))completion {
    // Stamp every result with the source it was checked against, so an
    // install can refuse a result that predates a source change.
    __block LCUpdaterTweakSource *source = nil;
    void (^done)(LCUpdaterTweakUpdateInfo *, NSError *) = ^(LCUpdaterTweakUpdateInfo *info, NSError *error) {
        if (info) {
            info.sourceFingerprint = [LCUpdaterTweakManager fingerprintForSource:source];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!info || error) {
                [self discardCachedUpdateResultsForRelativePath:item.relativePath];
            }
            if (completion) {
                completion(info, error);
            }
        });
    };
    if (!item || item.isFolder) {
        done(nil, LCTweakError(LCLocalized(@"未知错误")));
        return;
    }
    if (item.isTweakLoader) {
        done(nil, LCTweakError(LCLocalized(@"TweakLoader.dylib 是 LiveContainer 自带的加载器，不参与更新检查。")));
        return;
    }
    if (item.isFramework) {
        done(nil, LCTweakError(LCLocalized(@"Framework 暂不支持更新检查。")));
        return;
    }
    source = [self sourceForRelativePath:item.relativePath];
    if (!source) {
        done(nil, LCTweakError(LCLocalized(@"未给这个插件设置更新源。")));
        return;
    }
    if ([source.kind isEqualToString:@"github"]) {
        NSString *installed = source.installedVersion ?: @"";
        [[LCUpdaterSelfUpdate sharedUpdater] fetchLatestReleaseForRepo:source.repo
                                                             assetName:source.assetName
                                                    preferredAssetName:item.displayName
                                                      installedVersion:installed
                                                            completion:^(LCUpdaterSelfUpdateInfo *info, NSError *error) {
            if (error || !info) {
                done(nil, error ?: LCTweakError(LCLocalized(@"无法获取 GitHub Releases。")));
                return;
            }
            LCUpdaterTweakUpdateInfo *result = [[LCUpdaterTweakUpdateInfo alloc] init];
            result.available = info.isNewer;
            // 1.5.11: one repo can hold several tweaks under one tag. If
            // the tag is newer but this asset's bytes are unchanged
            // (GitHub's digest matches the recorded payload SHA), there is
            // nothing to install for this tweak.
            if (result.available && info.assetSHA256.length && source.installedSHA256.length &&
                [info.assetSHA256 isEqualToString:source.installedSHA256]) {
                result.available = NO;
            }
            result.unknownInstalled = installed.length == 0;
            result.version = info.version;
            result.size = info.size;
            result.downloadURL = info.apiAssetURL ?: info.browserDownloadURL;
            result.notes = info.notes;
            result.releaseInfo = info;
            done(result, nil);
        }];
        return;
    }
    if ([source.kind isEqualToString:@"direct"] || [source.kind isEqualToString:@"deb"]) {
        NSURL *url = LCSafeURL(source.urlString, nil);
        if (!url) {
            done(nil, LCTweakError(LCLocalized(@"不是有效的 URL。")));
            return;
        }
        [[LCUpdaterSelfUpdate sharedUpdater] downloadDataFromURL:url accept:@"*/*" completion:^(NSData *data, NSInteger status, NSError *error) {
            if (error || status >= 400 || !data.length) {
                done(nil, error ?: LCTweakError(LCLocalizedFormat(@"下载失败（HTTP %ld）。", (long)status)));
                return;
            }
            if ([source.kind isEqualToString:@"direct"]) {
                if (!LCUpdaterDataIsMachODylib(data)) {
                    done(nil, LCTweakError(LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。")));
                    return;
                }
                NSString *sha = LCSHA256HexOfData(data);
                LCUpdaterTweakUpdateInfo *result = [[LCUpdaterTweakUpdateInfo alloc] init];
                result.unknownInstalled = source.installedSHA256.length == 0;
                result.available = result.unknownInstalled || ![sha isEqualToString:source.installedSHA256];
                result.sha256 = sha;
                result.size = @(data.length);
                result.downloadURL = url;
                result.downloadedData = data;
                done(result, nil);
                return;
            }
            // deb: extract and compare the dylib matching the installed file.
            NSError *debError = nil;
            NSArray<NSString *> *extracted = LCUpdaterDebExtractDylibs(data, &debError);
            if (!extracted) {
                done(nil, debError ?: LCTweakError(LCLocalized(@"无法解包 .deb 文件。")));
                return;
            }
            NSString *wanted = [item.displayName lowercaseString];
            NSString *match = nil;
            for (NSString *path in extracted) {
                if ([[path lastPathComponent].lowercaseString isEqualToString:wanted]) {
                    match = path;
                    break;
                }
            }
            if (!match && extracted.count == 1) {
                match = extracted.firstObject;
            }
            if (!match) {
                NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
                [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
                done(nil, LCTweakError(LCLocalized(@"这个 .deb 里没有与已安装文件同名的 .dylib。")));
                return;
            }
            NSData *dylibData = [NSData dataWithContentsOfFile:match];
            if (!dylibData.length || !LCUpdaterDataIsMachODylib(dylibData)) {
                NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
                [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
                done(nil, LCTweakError(LCLocalized(@"这个 .deb 里的 .dylib 不是有效的 arm64 Mach-O 插件。")));
                return;
            }
            NSString *sha = LCSHA256HexOfData(dylibData);
            LCUpdaterTweakUpdateInfo *result = [[LCUpdaterTweakUpdateInfo alloc] init];
            result.unknownInstalled = source.installedSHA256.length == 0;
            result.available = result.unknownInstalled || ![sha isEqualToString:source.installedSHA256];
            result.sha256 = sha;
            result.size = @(dylibData.length);
            result.downloadURL = url;
            result.downloadedData = data;
            result.extractedDylibPaths = extracted;
            NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
            if (result.available) {
                // Kept until the install runs (which removes it) or the
                // cached result is replaced/discarded by the UI.
                result.extractionTempDir = tempDir;
            } else {
                // Nothing to install from this extraction: delete it now
                // instead of leaking one temp dir per unchanged check.
                [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
                result.extractedDylibPaths = nil;
            }
            done(result, nil);
        }];
        return;
    }
    done(nil, LCTweakError(LCLocalized(@"未知的更新源类型。")));
}

- (void)checkAllUpdatesForItems:(NSArray<LCUpdaterTweakItem *> *)items
                     completion:(void (^)(NSDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *))completion {
    dispatch_group_t group = dispatch_group_create();
    NSMutableDictionary<NSString *, LCUpdaterTweakUpdateInfo *> *results = [NSMutableDictionary dictionary];
    for (LCUpdaterTweakItem *item in items) {
        if (item.isFolder || item.isFramework || item.isTweakLoader) {
            continue;
        }
        if (![self sourceForRelativePath:item.relativePath]) {
            continue;
        }
        dispatch_group_enter(group);
        [self checkUpdateForItem:item completion:^(LCUpdaterTweakUpdateInfo *info, NSError *error) {
            if (info) {
                @synchronized (results) {
                    results[item.relativePath] = info;
                }
            }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (completion) {
            completion(results);
        }
    });
}

// ---------------------------------------------------------------------------
// Install
// ---------------------------------------------------------------------------

- (void)recordInstalledSource:(LCUpdaterTweakSource *)source
                relativePath:(NSString *)relativePath
                     version:(NSString *)version
                       sha256:(NSString *)sha256 {
    // The payload hash is recorded even when there is no source to update
    // (#3): a .deb import that replaces an existing dylib passes source:nil,
    // but a source saved for that tweak afterwards must still use the
    // payload hash, not the patched on-disk hash.
    if (sha256.length) {
        [self noteOriginalPayloadHash:sha256 forRelativePath:relativePath];
    }
    if (!source) {
        return;
    }
    if (version.length) {
        source.installedVersion = version;
    }
    if (sha256.length) {
        source.installedSHA256 = sha256;
    }
    [self saveSource:source forRelativePath:relativePath];
}

- (void)recordPluginSelfUpdateToVersion:(NSString *)version
                                 sha256:(NSString *)sha256
                            destination:(NSString *)destination {
    // The cached-result discard mutates sharedUpdateResults, which is
    // main-queue only; the registry writes are UserDefaults (thread-safe)
    // but ride along so the whole record is one main-queue step.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self recordPluginSelfUpdateToVersion:version sha256:sha256 destination:destination];
        });
        return;
    }
    NSString *root = [self tweaksRootPath];
    if (!destination.length || !root.length) { return; }
    NSString *prefix = [root stringByAppendingString:@"/"];
    if (![destination hasPrefix:prefix]) { return; }
    NSString *relativePath = [destination substringFromIndex:prefix.length];
    // The plugin itself is a top-level (global) tweak. A nested path
    // would mean the install went somewhere the Tweaks tab does not list
    // as the plugin itself; record nothing rather than a wrong entry.
    if (!relativePath.length || [relativePath rangeOfString:@"/"].location != NSNotFound) { return; }
    LCUpdaterTweakSource *source = [self sourceForRelativePath:relativePath];
    [self recordInstalledSource:source relativePath:relativePath version:version sha256:sha256];
    // Drop any cached "update available" result from a check that ran
    // before this self-update, so the Tweaks tab cannot keep showing the
    // stale badge until the next manual recheck.
    [self discardCachedUpdateResultsForRelativePath:relativePath];
}

- (void)autoMatchSHAForItem:(LCUpdaterTweakItem *)item
                 completion:(void (^)(BOOL, NSString *))completion {
    void (^done)(BOOL, NSString *) = ^(BOOL ok, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(ok, message);
            }
        });
    };
    if (!item || item.isFolder || item.isFramework || item.isTweakLoader) {
        done(NO, LCLocalized(@"未知错误"));
        return;
    }
    LCUpdaterTweakSource *source = [self sourceForRelativePath:item.relativePath];
    if (!source || (![source.kind isEqualToString:@"direct"] && ![source.kind isEqualToString:@"deb"])) {
        done(NO, LCLocalized(@"不是直链或 .deb 更新源。"));
        return;
    }
    NSURL *url = LCSafeURL(source.urlString, nil);
    if (!url) {
        done(NO, LCLocalized(@"不是有效的 URL。"));
        return;
    }
    [[LCUpdaterSelfUpdate sharedUpdater] downloadDataFromURL:url accept:@"*/*" completion:^(NSData *data, NSInteger status, NSError *error) {
        if (error || status >= 400 || !data.length) {
            done(NO, error.localizedDescription ?: LCLocalizedFormat(@"下载失败（HTTP %ld）。", (long)status));
            return;
        }
        NSString *sha = nil;
        if ([source.kind isEqualToString:@"direct"]) {
            if (!LCUpdaterDataIsMachODylib(data)) {
                done(NO, LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。"));
                return;
            }
            sha = LCSHA256HexOfData(data);
        } else {
            // deb: mirror the update check — hash the extracted .dylib
            // matching the installed file name, not the .deb itself.
            NSError *debError = nil;
            NSArray<NSString *> *extracted = LCUpdaterDebExtractDylibs(data, &debError);
            if (!extracted) {
                NSString *message = debError.localizedDescription;
                done(NO, message.length ? message : LCLocalized(@"无法解包 .deb 文件。"));
                return;
            }
            NSString *wanted = [item.displayName lowercaseString];
            NSString *match = nil;
            for (NSString *path in extracted) {
                if ([[path lastPathComponent].lowercaseString isEqualToString:wanted]) {
                    match = path;
                    break;
                }
            }
            if (!match && extracted.count == 1) {
                match = extracted.firstObject;
            }
            NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
            if (!match) {
                [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
                done(NO, LCLocalized(@"这个 .deb 里没有与已安装文件同名的 .dylib。"));
                return;
            }
            NSData *dylibData = [NSData dataWithContentsOfFile:match];
            [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
            if (!dylibData.length || !LCUpdaterDataIsMachODylib(dylibData)) {
                done(NO, LCLocalized(@"这个 .deb 里的 .dylib 不是有效的 arm64 Mach-O 插件。"));
                return;
            }
            sha = LCSHA256HexOfData(dylibData);
        }
        // Record on the main queue (sharedUpdateResults is main-only).
        // version:nil keeps the recorded version; only the SHA is matched.
        // The payload hash is also noted, so a source saved later for this
        // tweak uses it instead of the patched on-disk hash.
        dispatch_async(dispatch_get_main_queue(), ^{
            LCUpdaterTweakSource *current = [self sourceForRelativePath:item.relativePath];
            if (current) {
                [self recordInstalledSource:current relativePath:item.relativePath version:nil sha256:sha];
            }
            [self discardCachedUpdateResultsForRelativePath:item.relativePath];
            done(YES, nil);
        });
    }];
}

- (void)installUpdateForItem:(LCUpdaterTweakItem *)item
                  updateInfo:(LCUpdaterTweakUpdateInfo *)info
                  completion:(void (^)(BOOL, NSString *, BOOL))completion {
    void (^done)(BOOL, NSString *, BOOL) = ^(BOOL ok, NSString *message, BOOL restart) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(ok, message, restart);
            }
        });
    };
    if (!item || !info || !info.available) {
        done(NO, LCLocalized(@"没有可安装的新版本。请先检查更新。"), NO);
        return;
    }
    BOOL needsRestart = item.isGlobal;
    LCUpdaterTweakSource *source = [self sourceForRelativePath:item.relativePath];
    if ([source.kind isEqualToString:@"github"]) {
        NSURL *assetURL = info.downloadURL;
        if (!assetURL) {
            done(NO, LCLocalized(@"无法获取 GitHub Releases。"), NO);
            return;
        }
        NSString *accept = info.releaseInfo.apiAssetURL ? @"application/octet-stream" : @"*/*";
        [[LCUpdaterSelfUpdate sharedUpdater] downloadDataFromURL:assetURL accept:accept completion:^(NSData *data, NSInteger status, NSError *error) {
            if (error || status >= 400 || !data.length) {
                done(NO, error.localizedDescription ?: LCLocalizedFormat(@"下载失败（HTTP %ld）。", (long)status), NO);
                return;
            }
            if (!LCUpdaterDataIsMachODylib(data)) {
                done(NO, LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。"), NO);
                return;
            }
            if (info.releaseInfo.size && info.releaseInfo.size.longLongValue > 0 &&
                (int64_t)data.length != info.releaseInfo.size.longLongValue) {
                done(NO, LCLocalized(@"下载大小与 GitHub Release 声明的不一致，已取消替换。"), NO);
                return;
            }
            NSString *sha = LCSHA256HexOfData(data);
            if (info.releaseInfo.assetSHA256.length &&
                [sha caseInsensitiveCompare:info.releaseInfo.assetSHA256] != NSOrderedSame) {
                done(NO, LCLocalized(@"下载内容与 GitHub Release 声明的 SHA-256 不一致，已取消替换。"), NO);
                return;
            }
            [[LCUpdaterSelfUpdate sharedUpdater] installDylibData:data
                                                    toDestination:item.fullPath
                                                     versionLabel:info.version
                                                     needsRestart:needsRestart
                                                       completion:^(BOOL success, NSString *message, BOOL restart) {
                if (success) {
                    [self recordInstalledSource:source relativePath:item.relativePath version:info.version sha256:sha];
                }
                done(success, message, restart);
            }];
        }];
        return;
    }
    if ([source.kind isEqualToString:@"direct"]) {
        NSData *data = info.downloadedData;
        if (!data.length) {
            done(NO, LCLocalized(@"没有可安装的新版本。请先检查更新。"), NO);
            return;
        }
        [[LCUpdaterSelfUpdate sharedUpdater] installDylibData:data
                                                toDestination:item.fullPath
                                                 versionLabel:nil
                                                 needsRestart:needsRestart
                                                   completion:^(BOOL success, NSString *message, BOOL restart) {
            if (success) {
                [self recordInstalledSource:source relativePath:item.relativePath version:nil sha256:info.sha256];
            }
            done(success, message, restart);
        }];
        return;
    }
    if ([source.kind isEqualToString:@"deb"]) {
        NSArray<NSString *> *extracted = info.extractedDylibPaths;
        if (extracted.count == 0) {
            done(NO, LCLocalized(@"没有可安装的新版本。请先检查更新。"), NO);
            return;
        }
        NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
        NSString *folder = [item.relativePath stringByDeletingLastPathComponent];
        NSString *root = [self tweaksRootPath];
        // Install every extracted dylib into the same folder, one by one.
        // The selected item's path is the install target for a single
        // dylib (#4); multi-dylib debs keep basename mapping.
        [self installExtractedDylibs:extracted
                              folder:folder
                                root:root
                              source:source
                  targetRelativePath:item.relativePath
                       needsRestart:needsRestart
                               index:0
                             success:0
                               error:nil
                          completion:^(NSUInteger installedCount, NSError *installError) {
            [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
            if (installError) {
                done(NO, installError.localizedDescription, NO);
                return;
            }
            NSString *message = installedCount == 1
                ? LCLocalizedFormat(@"已更新到 %@ 并完成签名。", LCLocalized(@"新版本"))
                : LCLocalizedFormat(@"已更新 %lu 个插件并完成签名。", (unsigned long)installedCount);
            if (!needsRestart) {
                message = [message stringByAppendingString:LCLocalized(@"下次启动对应 App 时生效。")];
            } else {
                message = [message stringByAppendingString:LCLocalized(@"请重启 LiveContainer 后生效。")];
            }
            done(YES, message, needsRestart);
        }];
        return;
    }
    done(NO, LCTweakError(LCLocalized(@"未知的更新源类型。")).localizedDescription, NO);
}

// Recursive installer for the dylibs extracted from one .deb.
// targetRelativePath (nil for imports): when updating one selected tweak
// from a single-dylib .deb, install to that item's actual path (#4).
- (void)installExtractedDylibs:(NSArray<NSString *> *)paths
                        folder:(NSString *)folder
                          root:(NSString *)root
                        source:(LCUpdaterTweakSource *)source
            targetRelativePath:(nullable NSString *)targetRelativePath
                 needsRestart:(BOOL)needsRestart
                         index:(NSUInteger)index
                       success:(NSUInteger)successCount
                         error:(NSError *)error
                    completion:(void (^)(NSUInteger installedCount, NSError * _Nullable error))completion {
    if (error || index >= paths.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(successCount, error);
            }
        });
        return;
    }
    NSString *path = paths[index];
    NSString *fileName = [path lastPathComponent];
    // A .deb must never replace LiveContainer's own loader, even though
    // the row/update-check protection never sees this path.
    if ([fileName.lowercaseString isEqualToString:@"tweakloader.dylib"]) {
        [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount error:LCTweakError(LCLocalized(@"TweakLoader.dylib 是 LiveContainer 自带的加载器，不能通过 .deb 安装。")) completion:completion];
        return;
    }
    NSString *relativePath = [folder isEqualToString:@""]
        ? fileName
        : [folder stringByAppendingFormat:@"/%@", fileName];
    NSString *destination = [root stringByAppendingPathComponent:relativePath];
    NSString *installDestination = destination;
    NSString *installRelativePath = relativePath;
    // #4: when updating one selected tweak from a single-dylib .deb,
    // install to the selected item's actual path. The basename rule below
    // gets it wrong when both Foo.dylib and Foo.dylib.disabled exist (it
    // always picks the disabled copy) and when the item was renamed (it
    // installs the archive's original name beside the renamed file).
    BOOL targetUsed = NO;
    if (index == 0 && paths.count == 1 && targetRelativePath.length > 0) {
        NSString *targetBase = [targetRelativePath lastPathComponent].lowercaseString;
        NSString *targetStem = [targetBase hasSuffix:@".disabled"]
            ? [targetBase substringToIndex:targetBase.length - 9] : targetBase;
        BOOL targetIsDylib = [targetStem hasSuffix:@".dylib"];
        BOOL targetIsLoader = [targetStem isEqualToString:@"tweakloader.dylib"];
        NSString *targetDestination = (targetIsDylib && !targetIsLoader)
            ? [root stringByAppendingPathComponent:targetRelativePath] : nil;
        if (targetDestination.length &&
            [[NSFileManager defaultManager] fileExistsAtPath:targetDestination]) {
            installDestination = targetDestination;
            installRelativePath = targetRelativePath;
            targetUsed = YES;
        }
    }
    if (!targetUsed) {
        // Preserve the enabled state: if the installed file is disabled
        // (Foo.dylib.disabled), replace that file instead of installing an
        // enabled Foo.dylib beside it.
        NSString *disabledDestination = [destination stringByAppendingString:@".disabled"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:disabledDestination]) {
            installDestination = disabledDestination;
            installRelativePath = [relativePath stringByAppendingString:@".disabled"];
        }
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || !LCUpdaterDataIsMachODylib(data)) {
        [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount error:LCTweakError(LCLocalized(@"这个 .deb 里的 .dylib 不是有效的 arm64 Mach-O 插件。")) completion:completion];
        return;
    }
    NSString *sha = LCSHA256HexOfData(data);
    if ([[NSFileManager defaultManager] fileExistsAtPath:installDestination]) {
        [[LCUpdaterSelfUpdate sharedUpdater] installDylibData:data
                                                toDestination:installDestination
                                                 versionLabel:nil
                                                 needsRestart:needsRestart
                                                   completion:^(BOOL ok, NSString *message, BOOL restart) {
            if (!ok) {
                [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount error:LCTweakError(message) completion:completion];
                return;
            }
            [self recordInstalledSource:source relativePath:installRelativePath version:nil sha256:sha];
            [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount + 1 error:nil completion:completion];
        }];
    } else {
        [self importDylibData:data fileName:fileName intoFolder:folder.length ? folder : nil completion:^(LCUpdaterTweakItem *newItem, NSError *importError) {
            if (!newItem) {
                [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount error:importError completion:completion];
                return;
            }
            [self recordInstalledSource:source relativePath:relativePath version:nil sha256:sha];
            // The file is imported even when signing failed: count it,
            // but carry the error so the caller reports the unsigned file
            // instead of claiming a clean success.
            [self installExtractedDylibs:paths folder:folder root:root source:source targetRelativePath:targetRelativePath needsRestart:needsRestart index:index + 1 success:successCount + 1 error:importError completion:completion];
        }];
    }
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

- (void)importDylibData:(NSData *)data
               fileName:(NSString *)fileName
             intoFolder:(NSString *)relativeFolderPath
             completion:(void (^)(LCUpdaterTweakItem *, NSError *))completion {
    void (^done)(LCUpdaterTweakItem *, NSError *) = ^(LCUpdaterTweakItem *item, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(item, error);
            }
        });
    };
    if (!LCUpdaterIsHostUI()) {
        done(nil, LCTweakError(LCLocalized(@"请在 LiveContainer 主界面中导入插件。")));
        return;
    }
    if (!data.length || !LCUpdaterDataIsMachODylib(data)) {
        done(nil, LCTweakError(LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。")));
        return;
    }
    NSString *root = [self tweaksRootPath];
    if (!root.length) {
        done(nil, LCTweakError(LCLocalized(@"找不到 Tweaks 文件夹。")));
        return;
    }
    NSString *directory = relativeFolderPath.length ? [root stringByAppendingPathComponent:relativeFolderPath] : root;
    NSError *dirError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&dirError]) {
        done(nil, dirError ?: LCTweakError(LCLocalized(@"未知错误")));
        return;
    }
    NSString *destination = [directory stringByAppendingPathComponent:fileName];
    if ([[NSFileManager defaultManager] fileExistsAtPath:destination]) {
        done(nil, LCTweakError(LCLocalized(@"已存在同名文件。")));
        return;
    }
    NSError *writeError = nil;
    if (![data writeToFile:destination options:NSDataWritingAtomic error:&writeError]) {
        done(nil, writeError ?: LCTweakError(LCLocalized(@"无法写入临时文件。")));
        return;
    }
    chmod(destination.fileSystemRepresentation, 0755);
    LCTweakTryPatchRPath(destination);
    NSString *relativePath = relativeFolderPath.length
        ? [relativeFolderPath stringByAppendingFormat:@"/%@", fileName]
        : fileName;
    // Record the ORIGINAL payload hash now: the file on disk has just been
    // rpath-patched and is about to be re-signed, so hashing it later
    // would not match the downloaded payload (see saveSource:).
    [self noteOriginalPayloadHash:LCSHA256HexOfData(data) forRelativePath:relativePath];
    LCUpdaterTweakItem *item = [self itemForFileName:fileName fullPath:destination relativePath:relativePath];
    [self signFileURLs:@[[NSURL fileURLWithPath:destination]] completion:^(BOOL success, NSString *message) {
        if (success) {
            done(item, nil);
        } else {
            // The file is imported; only signing failed, like a manual
            // import through LC's Tweaks page (LC signs before launch).
            done(item, LCTweakError(LCLocalizedFormat(@"已导入，但签名失败：%@", message ?: LCLocalized(@"签名失败。"))));
        }
    }];
}

- (void)importFromURL:(NSURL *)url
           intoFolder:(NSString *)relativeFolderPath
           completion:(void (^)(NSArray<LCUpdaterTweakItem *> *, NSString *, NSError *))completion {
    void (^done)(NSArray<LCUpdaterTweakItem *> *, NSString *, NSError *) = ^(NSArray<LCUpdaterTweakItem *> *items, NSString *kind, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(items, kind, error);
            }
        });
    };
    if (!url) {
        done(nil, nil, LCTweakError(LCLocalized(@"不是有效的 URL。")));
        return;
    }
    NSString *suffix = [url.path.lowercaseString copy];
    NSString *kind = nil;
    if ([suffix hasSuffix:@".deb"]) {
        kind = @"deb";
    } else if ([suffix hasSuffix:@".dylib"]) {
        kind = @"direct";
    } else {
        done(nil, nil, LCTweakError(LCLocalized(@"只支持 .dylib 和 .deb 链接。")));
        return;
    }
    [[LCUpdaterSelfUpdate sharedUpdater] downloadDataFromURL:url accept:@"*/*" completion:^(NSData *data, NSInteger status, NSError *error) {
        if (error || status >= 400 || !data.length) {
            done(nil, kind, error ?: LCTweakError(LCLocalizedFormat(@"下载失败（HTTP %ld）。", (long)status)));
            return;
        }
        if ([kind isEqualToString:@"direct"]) {
            NSString *fileName = [url.lastPathComponent copy];
            [self importDylibData:data fileName:fileName intoFolder:relativeFolderPath completion:^(LCUpdaterTweakItem *item, NSError *importError) {
                if (!item) {
                    done(nil, kind, importError);
                    return;
                }
                // An import that also failed to sign still counts as
                // imported; surface the signing problem alongside it.
                done(@[item], kind, importError);
            }];
            return;
        }
        NSError *debError = nil;
        NSArray<NSString *> *extracted = LCUpdaterDebExtractDylibs(data, &debError);
        if (!extracted) {
            done(nil, kind, debError ?: LCTweakError(LCLocalized(@"无法解包 .deb 文件。")));
            return;
        }
        NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
        NSString *root = [self tweaksRootPath];
        NSString *folder = relativeFolderPath ?: @"";
        [self installExtractedDylibs:extracted
                              folder:folder
                                root:root
                              source:nil
                  targetRelativePath:nil
                       needsRestart:NO
                               index:0
                             success:0
                               error:nil
                          completion:^(NSUInteger installedCount, NSError *installError) {
            [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
            if (installError && installedCount == 0) {
                done(nil, kind, installError);
                return;
            }
            // Re-scan the folder for the items that were actually installed.
            NSArray<LCUpdaterTweakItem *> *items = folder.length
                ? [self scanFolderItems:folder]
                : [self scanRootItems];
            NSMutableArray<LCUpdaterTweakItem *> *installed = [NSMutableArray array];
            for (NSString *path in extracted) {
                NSString *name = [path lastPathComponent];
                for (LCUpdaterTweakItem *item in items) {
                    if ([item.displayName isEqualToString:name]) {
                        [installed addObject:item];
                    }
                }
            }
            done(installed, kind, installError);
        }];
    }];
}

/// Imports a .framework bundle directory: copies the whole bundle,
/// validates its executable is a real arm64 Mach-O, then attempts the
/// same rpath patch + ZSign flow as a .dylib import. A signing failure
/// still returns the item together with an error, so the UI never
/// claims a clean success for an unsigned framework.
- (void)importFrameworkAtURL:(NSURL *)fileURL
                  intoFolder:(NSString *)relativeFolderPath
                  completion:(void (^)(LCUpdaterTweakItem *, NSError *))completion {
    void (^done)(LCUpdaterTweakItem *, NSError *) = ^(LCUpdaterTweakItem *item, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(item, error);
            }
        });
    };
    if (!LCUpdaterIsHostUI()) {
        done(nil, LCTweakError(LCLocalized(@"请在 LiveContainer 主界面中导入插件。")));
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:fileURL.path isDirectory:&isDirectory] || !isDirectory) {
        done(nil, LCTweakError(LCLocalized(@"不是有效的 .framework 文件夹。")));
        return;
    }
    NSString *bundleName = fileURL.lastPathComponent;
    NSString *root = [self tweaksRootPath];
    if (!root.length) {
        done(nil, LCTweakError(LCLocalized(@"找不到 Tweaks 文件夹。")));
        return;
    }
    NSString *directory = relativeFolderPath.length ? [root stringByAppendingPathComponent:relativeFolderPath] : root;
    NSError *dirError = nil;
    if (![fm createDirectoryAtPath:directory
       withIntermediateDirectories:YES
                        attributes:nil
                             error:&dirError]) {
        done(nil, dirError ?: LCTweakError(LCLocalized(@"未知错误")));
        return;
    }
    NSString *destination = [directory stringByAppendingPathComponent:bundleName];
    if ([fm fileExistsAtPath:destination]) {
        done(nil, LCTweakError(LCLocalized(@"已存在同名文件。")));
        return;
    }
    // The executable is CFBundleExecutable from Info.plist, or the file
    // named like the bundle when the plist is missing.
    NSString *executableName = nil;
    NSDictionary *infoPlist = [NSDictionary dictionaryWithContentsOfFile:[fileURL.path stringByAppendingPathComponent:@"Info.plist"]];
    if ([infoPlist isKindOfClass:[NSDictionary class]]) {
        executableName = LCSafeString(infoPlist[@"CFBundleExecutable"]);
    }
    if (!executableName.length) {
        executableName = [bundleName stringByDeletingPathExtension];
    }
    // #5: CFBundleExecutable comes from the package itself, so it must be
    // a plain file name. A ".." or "sub/dir" value would make the reads
    // below — and the chmod/patch/sign after the copy — touch files
    // outside the framework.
    if ([executableName containsString:@"/"] ||
        [executableName isEqualToString:@"."] ||
        [executableName isEqualToString:@".."]) {
        done(nil, LCTweakError(LCLocalized(@"这个 .framework 的可执行文件名无效。")));
        return;
    }
    NSString *executablePath = [fileURL.path stringByAppendingPathComponent:executableName];
    // The executable may itself be a symlink: resolve it and require the
    // target to stay inside the source framework before reading it.
    NSString *canonicalSource = [executablePath stringByResolvingSymlinksInPath];
    NSString *canonicalFramework = [fileURL.path stringByResolvingSymlinksInPath];
    if (![canonicalSource hasPrefix:[canonicalFramework stringByAppendingString:@"/"]]) {
        done(nil, LCTweakError(LCLocalized(@"这个 .framework 的可执行文件指向了包外位置，已取消导入。")));
        return;
    }
    NSData *executableData = [NSData dataWithContentsOfFile:canonicalSource];
    if (!executableData.length || !LCUpdaterDataIsMachODylib(executableData)) {
        done(nil, LCTweakError(LCLocalized(@"这个 .framework 里没有有效的 arm64 Mach-O 可执行文件。")));
        return;
    }
    NSError *copyError = nil;
    if (![fm copyItemAtPath:fileURL.path toPath:destination error:&copyError]) {
        done(nil, copyError ?: LCTweakError(LCLocalized(@"无法写入临时文件。")));
        return;
    }
    NSString *destinationExecutable = [destination stringByAppendingPathComponent:executableName];
    // Same check on the copied bundle: a symlinked executable must resolve
    // inside it before anything modifies it. Never chmod/patch/sign a
    // file outside the copied bundle.
    NSString *canonicalDestination = [destinationExecutable stringByResolvingSymlinksInPath];
    NSString *canonicalBundle = [destination stringByResolvingSymlinksInPath];
    if (![canonicalDestination hasPrefix:[canonicalBundle stringByAppendingString:@"/"]]) {
        [[NSFileManager defaultManager] removeItemAtPath:destination error:nil];
        done(nil, LCTweakError(LCLocalized(@"这个 .framework 的可执行文件指向了包外位置，已取消导入。")));
        return;
    }
    chmod(destinationExecutable.fileSystemRepresentation, 0755);
    LCTweakTryPatchRPath(destinationExecutable);
    NSString *relativePath = relativeFolderPath.length
        ? [relativeFolderPath stringByAppendingFormat:@"/%@", bundleName]
        : bundleName;
    LCUpdaterTweakItem *item = [self itemForFileName:bundleName fullPath:destination relativePath:relativePath];
    [self signFileURLs:@[[NSURL fileURLWithPath:destinationExecutable]] completion:^(BOOL success, NSString *message) {
        if (success) {
            done(item, nil);
        } else {
            done(item, LCTweakError(LCLocalizedFormat(@"已导入，但签名失败：%@", message ?: LCLocalized(@"签名失败。"))));
        }
    }];
}

- (void)importLocalFileAtURL:(NSURL *)fileURL
                  intoFolder:(NSString *)relativeFolderPath
                  completion:(void (^)(NSArray<LCUpdaterTweakItem *> *, NSString *, NSError *))completion {
    void (^done)(NSArray<LCUpdaterTweakItem *> *, NSString *, NSError *) = ^(NSArray<LCUpdaterTweakItem *> *items, NSString *kind, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(items, kind, error);
            }
        });
    };
    if (!fileURL.isFileURL) {
        done(nil, nil, LCTweakError(LCLocalized(@"不是有效的本地文件。")));
        return;
    }
    NSString *suffix = [fileURL.path.lowercaseString copy];
    NSString *kind = nil;
    if ([suffix hasSuffix:@".deb"]) {
        kind = @"deb";
    } else if ([suffix hasSuffix:@".dylib"]) {
        kind = @"direct";
    } else if ([suffix hasSuffix:@".framework"]) {
        kind = @"framework";
    } else {
        done(nil, nil, LCTweakError(LCLocalized(@"只支持 .dylib、.deb 和 .framework 文件。")));
        return;
    }
    if ([kind isEqualToString:@"framework"]) {
        [self importFrameworkAtURL:fileURL intoFolder:relativeFolderPath completion:^(LCUpdaterTweakItem *item, NSError *importError) {
            if (!item) {
                done(nil, kind, importError);
                return;
            }
            done(@[item], kind, importError);
        }];
        return;
    }
    NSData *data = [NSData dataWithContentsOfURL:fileURL];
    if (!data.length) {
        done(nil, kind, LCTweakError(LCLocalized(@"无法读取这个文件。")));
        return;
    }
    if ([kind isEqualToString:@"direct"]) {
        [self importDylibData:data fileName:fileURL.lastPathComponent intoFolder:relativeFolderPath completion:^(LCUpdaterTweakItem *item, NSError *importError) {
            if (!item) {
                done(nil, kind, importError);
                return;
            }
            done(@[item], kind, importError);
        }];
        return;
    }
    NSError *debError = nil;
    NSArray<NSString *> *extracted = LCUpdaterDebExtractDylibs(data, &debError);
    if (!extracted) {
        done(nil, kind, debError ?: LCTweakError(LCLocalized(@"无法解包 .deb 文件。")));
        return;
    }
    NSString *tempDir = [[extracted.firstObject stringByDeletingLastPathComponent] copy];
    NSString *root = [self tweaksRootPath];
    NSString *folder = relativeFolderPath ?: @"";
    [self installExtractedDylibs:extracted
                          folder:folder
                            root:root
                          source:nil
              targetRelativePath:nil
                   needsRestart:NO
                           index:0
                         success:0
                           error:nil
                      completion:^(NSUInteger installedCount, NSError *installError) {
        [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
        if (installError && installedCount == 0) {
            done(nil, kind, installError);
            return;
        }
        NSArray<LCUpdaterTweakItem *> *items = folder.length
            ? [self scanFolderItems:folder]
            : [self scanRootItems];
        NSMutableArray<LCUpdaterTweakItem *> *installed = [NSMutableArray array];
        for (NSString *path in extracted) {
            NSString *name = [path lastPathComponent];
            for (LCUpdaterTweakItem *item in items) {
                if ([item.displayName isEqualToString:name]) {
                    [installed addObject:item];
                }
            }
        }
        done(installed, kind, installError);
    }];
}

@end
