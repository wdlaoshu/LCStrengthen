// LCAppUpdater — installed apps, JSON / GitHub sources, and install trigger.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterService.h"
#import "LCUpdaterCore.h"
#import "LCUpdaterLocalization.h"
#import <UIKit/UIKit.h>

@interface LCUpdaterService ()
@property (atomic, strong, nullable, readwrite) LCUpdaterSnapshot *latestSnapshot;

// Declared here because the cache fast path (defined near the top) uses
// helpers that are defined further down the file.
- (NSArray<LCSourceApp *> *)appsFromCachedJSONSourceData:(NSData *)data
                                                     url:(NSURL *)url
                                                  status:(LCSourceStatus *)status;
- (void)prepareStatus:(LCSourceStatus *)status forGitHubRepo:(LCGitHubRepo *)repo;
- (NSArray<LCSourceApp *> *)applyGitHubReleases:(NSArray *)releases
                                           repo:(LCGitHubRepo *)repo
                                      installed:(NSArray<LCInstalledApp *> *)installed
                                         status:(LCSourceStatus *)status;
- (LCUpdaterSnapshot *)buildSnapshotForced:(BOOL)forced;
- (void)runBuildForced:(BOOL)forced;
@end

static NSString * const kUserAgent = @"LCAppUpdater/1.0 (LiveContainer; iOS)";
static const NSTimeInterval kRequestTimeout = 25.0;
/// 1.5.17: a source whose cache file is younger than this is not re-fetched
/// unless the user explicitly refreshes. The cache file is shared with
/// LiveContainer's own Sources page (same directory, same file name), so a
/// refresh done on either side counts for both.
static const NSTimeInterval kSourceCacheTTL = 15 * 60;

@implementation LCUpdaterService {
    NSURLSession *_session;
    NSObject *_persistLock;
    dispatch_queue_t _refreshStateQueue;
    BOOL _refreshing;
    // 1.5.17: a forced refresh requested while a cache-respecting build runs.
    BOOL _refreshingForced;
    BOOL _pendingForced;
    NSMutableArray *_refreshWaiters;
}

+ (instancetype)sharedService {
    static LCUpdaterService *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCUpdaterService alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = kRequestTimeout;
        config.timeoutIntervalForResource = 60.0;
        config.HTTPAdditionalHeaders = @{@"User-Agent": kUserAgent};
        _session = [NSURLSession sessionWithConfiguration:config];
        _persistLock = [[NSObject alloc] init];
        _refreshStateQueue = dispatch_queue_create("com.lcappupdater.refresh", DISPATCH_QUEUE_SERIAL);
        _refreshWaiters = [NSMutableArray array];
    }
    return self;
}

#pragma mark - Icons

static UIImage *LCIconFromInfo(NSString *bundlePath, NSDictionary *info) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSDictionary *icons = LCSafeDictionary(info[@"CFBundleIcons"]);
    NSDictionary *primary = LCSafeDictionary(icons[@"CFBundlePrimaryIcon"]);
    NSArray *files = LCSafeArray(primary[@"CFBundleIconFiles"]);
    for (id file in files) {
        NSString *name = LCSafeString(file);
        if (name.length) {
            [candidates addObject:name];
        }
    }
    NSArray *legacy = LCSafeArray(info[@"CFBundleIconFiles"]);
    for (id file in legacy) {
        NSString *name = LCSafeString(file);
        if (name.length) {
            [candidates addObject:name];
        }
    }
    NSString *iconFile = LCSafeString(info[@"CFBundleIconFile"]);
    if (iconFile.length) {
        [candidates addObject:iconFile];
    }
    [candidates addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon", @"Icon"]];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@2x.png", @"@3x.png", @".png", @"@2x~iphone.png", @""];
    for (NSString *name in candidates) {
        for (NSString *suffix in suffixes) {
            NSString *fileName = name;
            if (suffix.length && ![name.pathExtension isEqualToString:@"png"]) {
                fileName = [name stringByAppendingString:suffix];
            }
            NSString *path = [bundlePath stringByAppendingPathComponent:fileName];
            if ([fm fileExistsAtPath:path]) {
                UIImage *image = [UIImage imageWithContentsOfFile:path];
                if (image) {
                    return image;
                }
            }
        }
    }
    return nil;
}

static UIImage *LCLoadAppIcon(NSString *bundlePath, NSDictionary *info) {
    BOOL dark = NO;
    if (@available(iOS 13.0, *)) {
        dark = UITraitCollection.currentTraitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    }
    NSString *preferred = [bundlePath stringByAppendingPathComponent:dark ? @"LCAppIconDark.png" : @"LCAppIconLight.png"];
    UIImage *image = [UIImage imageWithContentsOfFile:preferred];
    if (image) {
        return image;
    }
    NSString *other = [bundlePath stringByAppendingPathComponent:dark ? @"LCAppIconLight.png" : @"LCAppIconDark.png"];
    image = [UIImage imageWithContentsOfFile:other];
    if (image) {
        return image;
    }
    return LCIconFromInfo(bundlePath, info);
}

#pragma mark - Installed apps

- (NSArray<LCInstalledApp *> *)scanInstalledApps {
    NSMutableArray<LCInstalledApp *> *list = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *home = LCUpdaterHomePath();
    NSMutableArray<NSDictionary *> *roots = [NSMutableArray array];
    [roots addObject:@{@"path": [home stringByAppendingPathComponent:@"Documents/Applications"], @"shared": @NO}];
    NSString *group = LCUpdaterAppGroupPath();
    if (group.length) {
        NSString *shared = [[group stringByAppendingPathComponent:@"LiveContainer"] stringByAppendingPathComponent:@"Applications"];
        [roots addObject:@{@"path": shared, @"shared": @YES}];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSDictionary *rootInfo in roots) {
        NSString *root = LCSafeString(rootInfo[@"path"]);
        BOOL shared = [rootInfo[@"shared"] boolValue];
        NSArray *entries = [fm contentsOfDirectoryAtPath:root error:nil];
        if (![entries isKindOfClass:[NSArray class]]) {
            continue;
        }
        for (NSString *entry in entries) {
            if (![entry isKindOfClass:[NSString class]] || ![entry hasSuffix:@".app"]) {
                continue;
            }
            if ([entry hasPrefix:@"."] || [entry containsString:@"/"]) {
                continue;
            }
            NSString *folder = [root stringByAppendingPathComponent:entry];
            NSString *canonical = folder.stringByStandardizingPath.stringByResolvingSymlinksInPath;
            if ([seen containsObject:canonical]) {
                continue;
            }
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"Info.plist"]];
            NSDictionary *lc = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"LCAppInfo.plist"]];
            if (!LCSafeDictionary(info)) {
                continue;
            }
            [seen addObject:canonical];
            NSDictionary *lcInfo = LCSafeDictionary(lc) ?: @{};
            NSString *bundle = nil;
            if ([lcInfo[@"doUseLCBundleId"] respondsToSelector:@selector(boolValue)] && [lcInfo[@"doUseLCBundleId"] boolValue]) {
                bundle = LCSafeString(lcInfo[@"LCOrignalBundleIdentifier"]);
            }
            if (bundle.length == 0) {
                bundle = LCSafeString(info[@"CFBundleIdentifier"]);
            }
            if (bundle.length == 0) {
                continue;
            }
            NSString *version = LCSafeString(info[@"CFBundleShortVersionString"]);
            if (version.length == 0) {
                version = LCSafeString(info[@"CFBundleVersion"]);
            }
            if (version.length == 0) {
                version = @"Unknown";
            }
            NSString *name = LCSafeString(info[@"CFBundleDisplayName"]);
            if (name.length == 0) {
                name = LCSafeString(info[@"CFBundleName"]);
            }
            if (name.length == 0) {
                name = entry.stringByDeletingPathExtension;
            }
            LCInstalledApp *app = [[LCInstalledApp alloc] init];
            app.displayName = name;
            app.bundleIdentifier = bundle;
            app.version = version;
            app.buildVersion = LCSafeString(info[@"CFBundleVersion"]);
            app.folderName = entry;
            app.bundlePath = folder;
            app.remark = LCSafeString(lcInfo[@"remark"]);
            app.isShared = shared;
            app.isHidden = [lcInfo[@"isHidden"] respondsToSelector:@selector(boolValue)] ? [lcInfo[@"isHidden"] boolValue] : NO;
            app.isLocked = [lcInfo[@"isLocked"] respondsToSelector:@selector(boolValue)] ? [lcInfo[@"isLocked"] boolValue] : NO;
            app.icon = LCLoadAppIcon(folder, info);
            [list addObject:app];
        }
    }
    [list sortUsingComparator:^NSComparisonResult(LCInstalledApp *a, LCInstalledApp *b) {
        NSComparisonResult r = [a.displayName localizedStandardCompare:b.displayName];
        if (r != NSOrderedSame) {
            return r;
        }
        return [a.folderName compare:b.folderName];
    }];
    return list;
}

/// Roots that hold per-app data containers (UUID-named folders).
- (NSArray<NSString *> *)dataContainerRoots {
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *home = LCUpdaterHomePath();
    [roots addObject:[home stringByAppendingPathComponent:@"Documents/Data/Application"]];
    NSString *group = LCUpdaterAppGroupPath();
    if (group.length) {
        [roots addObject:[[group stringByAppendingPathComponent:@"LiveContainer"] stringByAppendingPathComponent:@"Data/Application"]];
    }
    return roots;
}

- (NSArray<NSString *> *)dataContainerPathsForApp:(LCInstalledApp *)app {
    if (!app.bundleIdentifier.length) {
        return @[];
    }
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    // The app's own data UUID, from LCAppInfo.plist in the .app folder.
    NSDictionary *lc = [NSDictionary dictionaryWithContentsOfFile:[app.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
    NSString *dataUUID = LCSafeString(LCSafeDictionary(lc)[@"LCDataUUID"]);
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in [self dataContainerRoots]) {
        NSArray *entries = [fm contentsOfDirectoryAtPath:root error:nil];
        if (![entries isKindOfClass:[NSArray class]]) {
            continue;
        }
        for (NSString *entry in entries) {
            if (![entry isKindOfClass:[NSString class]] || [entry hasPrefix:@"."] || [entry containsString:@"/"]) {
                continue;
            }
            NSString *folder = [root stringByAppendingPathComponent:entry];
            NSString *canonical = folder.stringByStandardizingPath.stringByResolvingSymlinksInPath;
            if ([seen containsObject:canonical]) {
                continue;
            }
            BOOL match = NO;
            if (dataUUID.length && [entry isEqualToString:dataUUID]) {
                match = YES;
            } else {
                NSDictionary *container = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"LCContainerInfo.plist"]];
                if ([LCSafeString(LCSafeDictionary(container)[@"appIdentifier"]) isEqualToString:app.bundleIdentifier]) {
                    match = YES;
                }
            }
            if (match) {
                [seen addObject:canonical];
                [found addObject:folder];
            }
        }
    }
    return found;
}

- (void)uninstallInstalledApp:(LCInstalledApp *)app deleteData:(BOOL)deleteData completion:(void (^)(BOOL success, NSString *message))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSError *error = nil;
        if (![fm removeItemAtPath:app.bundlePath error:&error]) {
            NSString *message = error.localizedDescription ?: LCLocalized(@"无法删除应用文件。");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, message); });
            return;
        }
        NSMutableArray<NSString *> *failed = [NSMutableArray array];
        if (deleteData) {
            for (NSString *path in [self dataContainerPathsForApp:app]) {
                NSError *dataError = nil;
                if (![fm removeItemAtPath:path error:&dataError]) {
                    [failed addObject:path.lastPathComponent];
                }
            }
        }
        // Refresh the snapshot so the list no longer shows the app; LC's
        // own app list still refreshes on next open.
        [self refreshAllWithCompletion:^(LCUpdaterSnapshot *snapshot) {
            (void)snapshot;
        }];
        NSString *message;
        if (failed.count) {
            message = LCLocalizedFormat(@"应用已卸载，但以下数据目录删除失败：%@。钥匙串里的残留项无法从插件中清除。", [failed componentsJoinedByString:@"、"]);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, message); });
            return;
        }
        message = deleteData
            ? LCLocalized(@"应用及数据已卸载。钥匙串里的残留项无法从插件中清除；LiveContainer 的应用列表在下次打开时刷新。")
            : LCLocalized(@"应用已卸载，数据已保留。LiveContainer 的应用列表在下次打开时刷新。");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, message); });
    });
}

#pragma mark - Persistence

- (NSUserDefaults *)defaults {
    return [NSUserDefaults standardUserDefaults];
}

- (NSArray<NSURL *> *)jsonSourceURLs {
    NSArray *stored = LCSafeArray([[self defaults] arrayForKey:LCUpdaterJSONSourceDefaultsKey]);
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in stored ?: @[]) {
        NSString *text = LCSafeString(item);
        NSURL *url = LCSafeURL(text, nil);
        if (!url) {
            continue;
        }
        NSString *key = url.absoluteString;
        if ([seen containsObject:key]) {
            continue;
        }
        [seen addObject:key];
        [urls addObject:url];
    }
    return urls;
}

- (void)persistJSONSourceURLs:(NSArray<NSURL *> *)urls {
    @synchronized (_persistLock) {
        NSMutableArray<NSString *> *strings = [NSMutableArray array];
        for (NSURL *url in urls) {
            if ([url isKindOfClass:[NSURL class]] && url.absoluteString.length) {
                [strings addObject:url.absoluteString];
            }
        }
        [[self defaults] setObject:strings forKey:LCUpdaterJSONSourceDefaultsKey];
        [[self defaults] synchronize];
    }
}

- (NSArray<LCGitHubRepo *> *)gitHubRepos {
    NSArray *stored = LCSafeArray([[self defaults] arrayForKey:LCUpdaterGitHubReposDefaultsKey]);
    NSMutableArray<LCGitHubRepo *> *repos = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in stored ?: @[]) {
        LCGitHubRepo *repo = [LCGitHubRepo fromDictionary:item];
        if (!repo) {
            continue;
        }
        NSString *key = repo.fullName.lowercaseString;
        if ([seen containsObject:key]) {
            continue;
        }
        [seen addObject:key];
        [repos addObject:repo];
    }
    return repos;
}

- (void)persistGitHubRepos:(NSArray<LCGitHubRepo *> *)repos {
    @synchronized (_persistLock) {
        NSMutableArray *list = [NSMutableArray array];
        for (LCGitHubRepo *repo in repos) {
            if ([repo isKindOfClass:[LCGitHubRepo class]]) {
                [list addObject:[repo dictionaryValue]];
            }
        }
        [[self defaults] setObject:list forKey:LCUpdaterGitHubReposDefaultsKey];
        [[self defaults] synchronize];
    }
}

- (NSString *)gitHubToken {
    NSString *token = LCSafeString([[self defaults] stringForKey:LCUpdaterGitHubTokenDefaultsKey]);
    token = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return token.length ? token : nil;
}

- (void)setGitHubToken:(NSString *)token {
    NSString *trimmed = [LCSafeString(token) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        [[self defaults] removeObjectForKey:LCUpdaterGitHubTokenDefaultsKey];
    } else {
        [[self defaults] setObject:trimmed forKey:LCUpdaterGitHubTokenDefaultsKey];
    }
    [[self defaults] synchronize];
}

- (NSString *)gitHubAccount {
    NSString *account = LCSafeString([[self defaults] stringForKey:LCUpdaterGitHubAccountDefaultsKey]);
    account = [account stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return account.length ? account : nil;
}

- (void)setGitHubAccount:(NSString *)account {
    NSString *trimmed = [LCSafeString(account) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        [[self defaults] removeObjectForKey:LCUpdaterGitHubAccountDefaultsKey];
    } else {
        [[self defaults] setObject:trimmed forKey:LCUpdaterGitHubAccountDefaultsKey];
    }
    [[self defaults] synchronize];
}

+ (BOOL)inputLooksLikeGitHubRepo:(NSString *)input {
    NSString *owner = nil;
    NSString *repo = nil;
    return [LCGitHubRepo parseInput:input owner:&owner repo:&repo];
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:@"LCAppUpdater" code:code userInfo:@{NSLocalizedDescriptionKey: message ?: LCLocalized(@"未知错误")}];
}

- (NSError *)addJSONSourceURLString:(NSString *)raw {
    NSString *text = [LCSafeString(raw) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        return [self errorWithCode:1 message:LCLocalized(@"请输入源地址。")];
    }
    if ([text hasPrefix:@"/"]) {
        text = [NSURL fileURLWithPath:text].absoluteString;
    }
    NSURL *url = LCSafeURL(text, nil);
    if (!url && ![text containsString:@"://"]) {
        url = LCSafeURL([@"https://" stringByAppendingString:text], nil);
    }
    if (!url) {
        return [self errorWithCode:2 message:LCLocalized(@"不是有效的 URL。")];
    }
    NSArray<NSURL *> *existing = [self jsonSourceURLs];
    for (NSURL *item in existing) {
        if ([item.absoluteString isEqualToString:url.absoluteString]) {
            return [self errorWithCode:3 message:LCLocalized(@"这个 JSON 源已经添加过了。")];
        }
    }
    NSMutableArray<NSURL *> *next = [existing mutableCopy];
    [next addObject:url];
    [self persistJSONSourceURLs:next];
    return nil;
}

- (void)removeJSONSourceURL:(NSURL *)url {
    if (!url) {
        return;
    }
    NSMutableArray<NSURL *> *next = [NSMutableArray array];
    for (NSURL *item in [self jsonSourceURLs]) {
        if (![item.absoluteString isEqualToString:url.absoluteString]) {
            [next addObject:item];
        }
    }
    [self persistJSONSourceURLs:next];
    NSURL *cache = [self cacheFileURLForJSONSource:url];
    if (cache) {
        [[NSFileManager defaultManager] removeItemAtURL:cache error:nil];
    }
}

- (NSError *)addGitHubRepoFromInput:(NSString *)input {
    NSString *owner = nil;
    NSString *repoName = nil;
    if (![LCGitHubRepo parseInput:input owner:&owner repo:&repoName]) {
        return [self errorWithCode:4 message:LCLocalized(@"无法识别为 GitHub 仓库链接，请使用 https://github.com/owner/repo 或 owner/repo。")];
    }
    for (LCGitHubRepo *existing in [self gitHubRepos]) {
        if ([existing.owner.lowercaseString isEqualToString:owner.lowercaseString] &&
            [existing.repo.lowercaseString isEqualToString:repoName.lowercaseString]) {
            return [self errorWithCode:5 message:LCLocalized(@"这个 GitHub 仓库已经添加过了。")];
        }
    }
    LCGitHubRepo *repo = [[LCGitHubRepo alloc] init];
    repo.owner = owner;
    repo.repo = repoName;
    NSMutableArray<LCGitHubRepo *> *next = [[self gitHubRepos] mutableCopy];
    [next addObject:repo];
    [self persistGitHubRepos:next];
    return nil;
}

- (void)removeGitHubRepo:(LCGitHubRepo *)repo {
    if (!repo) {
        return;
    }
    NSMutableArray<LCGitHubRepo *> *next = [NSMutableArray array];
    for (LCGitHubRepo *item in [self gitHubRepos]) {
        if (![item.fullName.lowercaseString isEqualToString:repo.fullName.lowercaseString]) {
            [next addObject:item];
        }
    }
    [self persistGitHubRepos:next];
}

- (void)saveGitHubRepo:(LCGitHubRepo *)repo {
    if (!repo) {
        return;
    }
    NSMutableArray<LCGitHubRepo *> *next = [[self gitHubRepos] mutableCopy];
    BOOL found = NO;
    for (NSUInteger i = 0; i < next.count; i++) {
        if ([next[i].fullName.lowercaseString isEqualToString:repo.fullName.lowercaseString]) {
            next[i] = repo;
            found = YES;
            break;
        }
    }
    if (!found) {
        [next addObject:repo];
    }
    [self persistGitHubRepos:next];
}

#pragma mark - Manual app bindings (1.5.1)

- (nullable NSDictionary *)appBindingForBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *key = LCSafeString(bundleIdentifier).lowercaseString;
    if (key.length == 0) {
        return nil;
    }
    NSDictionary *all = LCSafeDictionary([[self defaults] dictionaryForKey:LCUpdaterAppBindingsDefaultsKey]);
    return LCSafeDictionary(all[key]);
}

- (void)saveAppBinding:(NSDictionary *)binding forBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *key = LCSafeString(bundleIdentifier).lowercaseString;
    if (key.length == 0 || ![binding isKindOfClass:[NSDictionary class]]) {
        return;
    }
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    NSDictionary *stored = LCSafeDictionary([[self defaults] dictionaryForKey:LCUpdaterAppBindingsDefaultsKey]);
    if (stored) {
        [all addEntriesFromDictionary:stored];
    }
    all[key] = binding;
    [[self defaults] setObject:all forKey:LCUpdaterAppBindingsDefaultsKey];
}

- (void)removeAppBindingForBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *key = LCSafeString(bundleIdentifier).lowercaseString;
    if (key.length == 0) {
        return;
    }
    NSDictionary *stored = LCSafeDictionary([[self defaults] dictionaryForKey:LCUpdaterAppBindingsDefaultsKey]);
    if (!stored[key]) {
        return;
    }
    NSMutableDictionary *all = [stored mutableCopy];
    [all removeObjectForKey:key];
    [[self defaults] setObject:all forKey:LCUpdaterAppBindingsDefaultsKey];
}

- (nullable LCSourceApp *)boundSourceAppForInstalledApp:(LCInstalledApp *)app
                                              inLibrary:(NSArray<LCSourceApp *> *)library {
    if (!app.bundleIdentifier.length) {
        return nil;
    }
    NSDictionary *binding = [self appBindingForBundleIdentifier:app.bundleIdentifier];
    if (!binding) {
        return nil;
    }
    NSString *kind = LCSafeString(binding[@"kind"]);
    if ([kind isEqualToString:@"github"]) {
        NSString *repo = LCSafeString(binding[@"repo"]);
        if (repo.length == 0) {
            return nil;
        }
        for (LCSourceApp *sourceApp in library) {
            if (sourceApp.isGitHub && sourceApp.gitHubFullName.length &&
                [sourceApp.gitHubFullName caseInsensitiveCompare:repo] == NSOrderedSame) {
                return sourceApp;
            }
        }
    } else if ([kind isEqualToString:@"json"]) {
        NSString *url = LCSafeString(binding[@"url"]);
        NSString *appName = LCSafeString(binding[@"appName"]);
        if (url.length == 0) {
            return nil;
        }
        for (LCSourceApp *sourceApp in library) {
            if (sourceApp.isGitHub) {
                continue;
            }
            if (![sourceApp.sourceURL.absoluteString isEqualToString:url]) {
                continue;
            }
            if (appName.length && [sourceApp.name caseInsensitiveCompare:appName] != NSOrderedSame) {
                continue;
            }
            return sourceApp;
        }
    }
    return nil;
}

- (NSError *)addSourceFromInput:(NSString *)input {
    if ([LCUpdaterService inputLooksLikeGitHubRepo:input]) {
        return [self addGitHubRepoFromInput:input];
    }
    return [self addJSONSourceURLString:input];
}

#pragma mark - Caches

- (NSURL *)jsonCacheDirectory {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    if (!caches) {
        return nil;
    }
    NSURL *dir = [caches URLByAppendingPathComponent:LCUpdaterJSONCacheDirectoryName isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSURL *)cacheFileURLForJSONSource:(NSURL *)url {
    if (!url.absoluteString.length) {
        return nil;
    }
    NSURL *dir = [self jsonCacheDirectory];
    if (!dir) {
        return nil;
    }
    NSString *name = [NSString stringWithFormat:@"%@.json", LCSHA256Hex(url.absoluteString)];
    return [dir URLByAppendingPathComponent:name];
}

- (NSURL *)gitHubCacheDirectory {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    if (!caches) {
        return nil;
    }
    NSURL *dir = [[caches URLByAppendingPathComponent:@"LCAppUpdater" isDirectory:YES] URLByAppendingPathComponent:@"github" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSURL *)cacheFileURLForGitHubRepo:(LCGitHubRepo *)repo {
    NSURL *dir = [self gitHubCacheDirectory];
    if (!dir) {
        return nil;
    }
    NSString *name = [NSString stringWithFormat:@"%@.json", LCSHA256Hex(repo.fullName.lowercaseString)];
    return [dir URLByAppendingPathComponent:name];
}

#pragma mark - Cached snapshot (1.5.17)

/// Modification date of a cache file: the time this source was last
/// successfully fetched by either LiveContainer or this plugin.
- (NSDate *)modificationDateOfFileAtURL:(NSURL *)url {
    if (!url.path.length) {
        return nil;
    }
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil];
    return LCSafeDate(attributes[NSFileModificationDate]);
}

/// Parses one source's cache file without the network. Returns nil when the
/// file is missing or unusable, so the caller falls back to fetching.
- (LCSourceStatus *)cachedStatusForJSONSource:(NSURL *)url {
    NSURL *cacheURL = [self cacheFileURLForJSONSource:url];
    if (!cacheURL) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:cacheURL];
    if (!data.length) {
        return nil;
    }
    LCSourceStatus *status = [[LCSourceStatus alloc] init];
    if (![self appsFromCachedJSONSourceData:data url:url status:status]) {
        return nil;
    }
    status.usedCache = NO;
    status.lastRefresh = [self modificationDateOfFileAtURL:cacheURL] ?: [NSDate date];
    return status;
}

- (LCSourceStatus *)cachedStatusForGitHubRepo:(LCGitHubRepo *)repo
                                    installed:(NSArray<LCInstalledApp *> *)installed {
    NSURL *cacheURL = [self cacheFileURLForGitHubRepo:repo];
    if (!cacheURL) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:cacheURL];
    if (!data.length) {
        return nil;
    }
    NSArray *releases = LCSafeArray([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]);
    if (!releases) {
        return nil;
    }
    LCSourceStatus *status = [[LCSourceStatus alloc] init];
    [self prepareStatus:status forGitHubRepo:repo];
    if ([self applyGitHubReleases:releases repo:repo installed:installed status:status].count == 0) {
        // The cached payload has no installable .ipa; let the network retry
        // instead of pinning an empty source for the whole TTL window.
        return nil;
    }
    status.usedCache = NO;
    status.lastRefresh = [self modificationDateOfFileAtURL:cacheURL] ?: [NSDate date];
    return status;
}

- (BOOL)cacheIsFresh:(NSURL *)cacheURL {
    NSDate *date = [self modificationDateOfFileAtURL:cacheURL];
    return date && [[NSDate date] timeIntervalSinceDate:date] < kSourceCacheTTL;
}

/// Builds a snapshot purely from the caches already on disk — no network.
/// Used for the first paint after a relaunch and when the persisted
/// snapshot is gone. Returns nil when nothing usable is cached yet.
- (LCUpdaterSnapshot *)snapshotFromDiskCaches {
    NSArray<LCInstalledApp *> *installed = [self scanInstalledApps];
    NSMutableArray<LCSourceStatus *> *jsonStatuses = [NSMutableArray array];
    NSMutableArray<LCSourceStatus *> *gitHubStatuses = [NSMutableArray array];
    NSMutableArray<LCSourceApp *> *library = [NSMutableArray array];
    NSDate *latest = nil;
    for (NSURL *url in [self jsonSourceURLs]) {
        LCSourceStatus *status = [self cachedStatusForJSONSource:url];
        if (!status) {
            continue;
        }
        [jsonStatuses addObject:status];
        [library addObjectsFromArray:status.apps];
        if (!latest || [status.lastRefresh compare:latest] == NSOrderedDescending) {
            latest = status.lastRefresh;
        }
    }
    for (LCGitHubRepo *repo in [self gitHubRepos]) {
        LCSourceStatus *status = [self cachedStatusForGitHubRepo:repo installed:installed];
        if (!status) {
            continue;
        }
        [gitHubStatuses addObject:status];
        [library addObjectsFromArray:status.apps];
        if (!latest || [status.lastRefresh compare:latest] == NSOrderedDescending) {
            latest = status.lastRefresh;
        }
    }
    if (jsonStatuses.count == 0 && gitHubStatuses.count == 0) {
        return nil;
    }
    [jsonStatuses sortUsingComparator:^NSComparisonResult(LCSourceStatus *a, LCSourceStatus *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    [gitHubStatuses sortUsingComparator:^NSComparisonResult(LCSourceStatus *a, LCSourceStatus *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    [library sortUsingComparator:^NSComparisonResult(LCSourceApp *a, LCSourceApp *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    LCUpdaterSnapshot *snapshot = [[LCUpdaterSnapshot alloc] init];
    snapshot.installedApps = installed;
    snapshot.library = library;
    snapshot.jsonStatuses = jsonStatuses;
    snapshot.gitHubStatuses = gitHubStatuses;
    snapshot.refreshedAt = latest ?: [NSDate date];
    [self fillMatchesForSnapshot:snapshot installed:installed library:library];
    return snapshot;
}

/// Installs the disk-cache snapshot if nothing has been loaded yet. Runs off
/// the main thread; a network refresh that lands first wins.
- (void)loadCachedSnapshotWithCompletion:(void (^)(LCUpdaterSnapshot * _Nullable snapshot))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        LCUpdaterSnapshot *snapshot = [self snapshotFromDiskCaches];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (snapshot && !self.latestSnapshot) {
                self.latestSnapshot = snapshot;
            }
            if (completion) {
                completion(self.latestSnapshot ?: snapshot);
            }
        });
    });
}

#pragma mark - Networking

- (NSData *)sendRequest:(NSURLRequest *)request returningResponse:(NSHTTPURLResponse **)outResponse error:(NSError **)outError {
    __block NSData *data = nil;
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d;
        response = r;
        error = e;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kRequestTimeout + 10) * NSEC_PER_SEC)));
    if (outResponse && [response isKindOfClass:[NSHTTPURLResponse class]]) {
        *outResponse = (NSHTTPURLResponse *)response;
    } else if (outResponse) {
        *outResponse = nil;
    }
    if (error && outError) {
        *outError = error;
    }
    return data;
}

- (NSData *)fetchURL:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers response:(NSHTTPURLResponse **)response error:(NSError **)error {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = kRequestTimeout;
    [request setValue:kUserAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        if (LCSafeString(key).length && LCSafeString(value).length) {
            [request setValue:value forHTTPHeaderField:key];
        }
    }];
    return [self sendRequest:request returningResponse:response error:error];
}

#pragma mark - JSON source parsing

- (NSArray<LCSourceVersion *> *)versionsFromAppResponse:(NSDictionary *)response baseURL:(NSURL *)baseURL sourceName:(NSString *)sourceName sourceURL:(NSURL *)sourceURL {
    NSMutableArray<LCSourceVersion *> *versions = [NSMutableArray array];
    NSArray *raw = LCSafeArray(response[@"versions"]);
    for (id item in raw ?: @[]) {
        NSDictionary *dict = LCSafeDictionary(item);
        if (!dict) {
            continue;
        }
        NSString *version = LCSafeString(dict[@"version"]);
        NSURL *download = LCSafeURL(dict[@"downloadURL"], baseURL);
        if (version.length == 0 || !download) {
            continue;
        }
        LCSourceVersion *entry = [[LCSourceVersion alloc] init];
        entry.version = version;
        entry.buildVersion = LCSafeString(dict[@"buildVersion"]);
        entry.releaseDate = LCSafeDate(dict[@"date"]);
        entry.localizedDescription = LCSafeString(dict[@"localizedDescription"]);
        entry.downloadURL = download;
        entry.size = LCSafeNumber(dict[@"size"]);
        entry.sourceName = sourceName;
        entry.sourceURL = sourceURL;
        [versions addObject:entry];
    }
    if (versions.count == 0) {
        NSString *version = LCSafeString(response[@"version"]);
        NSURL *download = LCSafeURL(response[@"downloadURL"], baseURL);
        if (version.length && download) {
            LCSourceVersion *entry = [[LCSourceVersion alloc] init];
            entry.version = version;
            entry.releaseDate = LCSafeDate(response[@"versionDate"]);
            NSString *desc = LCSafeString(response[@"versionDescription"]);
            if (desc.length == 0) {
                desc = LCSafeString(response[@"localizedDescription"]);
            }
            entry.localizedDescription = desc;
            entry.downloadURL = download;
            entry.sourceName = sourceName;
            entry.sourceURL = sourceURL;
            [versions addObject:entry];
        }
    }
    [versions sortUsingComparator:^NSComparisonResult(LCSourceVersion *a, LCSourceVersion *b) {
        if (a.releaseDate && b.releaseDate) {
            NSComparisonResult date = [b.releaseDate compare:a.releaseDate];
            if (date != NSOrderedSame) {
                return date;
            }
        }
        return LCCompareVersions(b.version, b.buildVersion, a.version, a.buildVersion);
    }];
    return versions;
}

- (NSArray<LCSourceApp *> *)appsFromSourceJSON:(NSDictionary *)json baseURL:(NSURL *)baseURL status:(LCSourceStatus *)status {
    NSString *name = LCSafeString(json[@"name"]);
    if (name.length == 0) {
        name = baseURL.host.length ? baseURL.host : (baseURL.absoluteString ?: LCLocalized(@"未命名源"));
    }
    status.name = name;
    NSMutableArray<LCSourceApp *> *apps = [NSMutableArray array];
    NSArray *rawApps = LCSafeArray(json[@"apps"]);
    for (id item in rawApps ?: @[]) {
        NSDictionary *dict = LCSafeDictionary(item);
        if (!dict) {
            continue;
        }
        NSString *appName = LCSafeString(dict[@"name"]);
        NSString *bundle = LCSafeString(dict[@"bundleIdentifier"]);
        if (appName.length == 0 || bundle.length == 0) {
            continue;
        }
        NSArray<LCSourceVersion *> *versions = [self versionsFromAppResponse:dict baseURL:baseURL sourceName:name sourceURL:baseURL];
        if (versions.count == 0) {
            continue;
        }
        LCSourceApp *app = [[LCSourceApp alloc] init];
        app.name = appName;
        app.bundleIdentifier = bundle;
        app.developerName = LCSafeString(dict[@"developerName"]);
        app.iconURL = LCSafeURL(dict[@"iconURL"], baseURL);
        app.versions = versions;
        app.latestVersion = versions.firstObject;
        app.sourceName = name;
        app.sourceURL = baseURL;
        app.isGitHub = NO;
        [apps addObject:app];
    }
    status.appCount = apps.count;
    status.apps = apps;
    return apps;
}

- (NSArray<LCSourceApp *> *)loadJSONSource:(NSURL *)url status:(LCSourceStatus *)status {
    status.url = url;
    status.name = url.host.length ? url.host : (url.absoluteString ?: LCLocalized(@"JSON 源"));
    status.isGitHub = NO;
    status.apps = @[];
    NSHTTPURLResponse *response = nil;
    NSError *error = nil;
    NSData *data = [self fetchURL:url headers:nil response:&response error:&error];
    BOOL fromCache = NO;
    NSURL *cacheURL = [self cacheFileURLForJSONSource:url];
    if (response && response.statusCode >= 400) {
        error = [self errorWithCode:response.statusCode message:[NSString stringWithFormat:@"HTTP %ld", (long)response.statusCode]];
        data = nil;
    }
    if (!data.length || error) {
        NSData *cached = cacheURL ? [NSData dataWithContentsOfURL:cacheURL] : nil;
        if (cached.length) {
            data = cached;
            fromCache = YES;
        } else {
            status.errorMessage = error.localizedDescription ?: LCLocalized(@"无法下载软件源。");
            return @[];
        }
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    NSDictionary *dict = LCSafeDictionary(json);
    if (!dict) {
        if (!fromCache) {
            // Don't clobber a good cache with a malformed download; try cache.
            NSData *cached = cacheURL ? [NSData dataWithContentsOfURL:cacheURL] : nil;
            if (cached.length) {
                json = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
                dict = LCSafeDictionary(json);
                fromCache = YES;
            }
        }
        if (!dict) {
            status.errorMessage = LCLocalized(@"源不是有效的 AltStore JSON。");
            return @[];
        }
    }
    if (!fromCache && cacheURL && data.length) {
        [data writeToURL:cacheURL atomically:YES];
    }
    status.usedCache = fromCache;
    status.lastRefresh = [NSDate date];
    if (fromCache && error) {
        status.errorMessage = LCLocalizedFormat(@"网络失败，已使用缓存。%@", error.localizedDescription ?: @"");
    }
    return [self appsFromSourceJSON:dict baseURL:url status:status];
}

/// Parses cached source bytes without touching the network (1.5.17).
/// Returns nil when the bytes are not a usable AltStore JSON source. The
/// caller decides `lastRefresh` from the cache file's modification date.
- (NSArray<LCSourceApp *> *)appsFromCachedJSONSourceData:(NSData *)data
                                                     url:(NSURL *)url
                                                  status:(LCSourceStatus *)status {
    if (!data.length) {
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSDictionary *dict = LCSafeDictionary(json);
    if (!dict) {
        return nil;
    }
    status.url = url;
    status.isGitHub = NO;
    if (!status.name.length) {
        status.name = url.host.length ? url.host : (url.absoluteString ?: LCLocalized(@"JSON 源"));
    }
    return [self appsFromSourceJSON:dict baseURL:url status:status];
}

#pragma mark - GitHub

- (void)prepareStatus:(LCSourceStatus *)status forGitHubRepo:(LCGitHubRepo *)repo {
    status.url = repo.pageURL;
    status.name = repo.displayName.length ? repo.displayName : repo.fullName;
    status.isGitHub = YES;
    status.gitHubFullName = repo.fullName;
    status.boundBundleIdentifier = repo.bundleIdentifier;
    status.apps = @[];
}

- (NSArray<LCSourceApp *> *)loadGitHubRepo:(LCGitHubRepo *)repo
                                  installed:(NSArray<LCInstalledApp *> *)installed
                                    status:(LCSourceStatus *)status {
    [self prepareStatus:status forGitHubRepo:repo];
    NSURL *api = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@/%@/releases?per_page=20",
                                       [repo.owner stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]],
                                       [repo.repo stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]]]];
    NSMutableDictionary *headers = [@{
        @"Accept": @"application/vnd.github+json",
        @"X-GitHub-Api-Version": @"2022-11-28"
    } mutableCopy];
    NSString *token = [self gitHubToken];
    if (token.length) {
        headers[@"Authorization"] = [NSString stringWithFormat:@"Bearer %@", token];
    }
    NSHTTPURLResponse *response = nil;
    NSError *error = nil;
    NSData *data = api ? [self fetchURL:api headers:headers response:&response error:&error] : nil;
    BOOL fromCache = NO;
    NSURL *cacheURL = [self cacheFileURLForGitHubRepo:repo];
    if (response.statusCode >= 400) {
        NSString *message = [NSString stringWithFormat:@"GitHub HTTP %ld", (long)response.statusCode];
        if (response.statusCode == 404) {
            message = LCLocalized(@"找不到这个仓库，或 Releases 未公开。");
        } else if (response.statusCode == 401) {
            message = LCLocalized(@"GitHub Token 无效，请在设置中重新填写。");
        } else if (response.statusCode == 403) {
            message = token.length ? LCLocalized(@"GitHub API 被拒绝，请检查 Token 权限。") : LCLocalized(@"GitHub API 频率受限（未登录每小时 60 次）。建议在源管理中添加 Token。");
        }
        error = [self errorWithCode:response.statusCode message:message];
        data = nil;
    }
    if (!data.length || error) {
        NSData *cached = cacheURL ? [NSData dataWithContentsOfURL:cacheURL] : nil;
        if (cached.length) {
            data = cached;
            fromCache = YES;
        } else {
            status.errorMessage = error.localizedDescription ?: LCLocalized(@"无法获取 GitHub Releases。");
            return @[];
        }
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *releases = LCSafeArray(json);
    if (!releases) {
        status.errorMessage = LCLocalized(@"无法解析 GitHub Releases。");
        return @[];
    }
    if (!fromCache && cacheURL && data.length) {
        [data writeToURL:cacheURL atomically:YES];
    }
    status.usedCache = fromCache;
    status.lastRefresh = [NSDate date];
    if (fromCache && error) {
        status.errorMessage = LCLocalizedFormat(@"网络失败，已使用缓存。%@", error.localizedDescription ?: @"");
    }
    return [self applyGitHubReleases:releases repo:repo installed:installed status:status];
}

/// Turns a raw `releases` array into the single source app for this repo.
/// Shared by the network path and the disk-cache fast path (1.5.17).
- (NSArray<LCSourceApp *> *)applyGitHubReleases:(NSArray *)releases
                                           repo:(LCGitHubRepo *)repo
                                      installed:(NSArray<LCInstalledApp *> *)installed
                                         status:(LCSourceStatus *)status {
    NSMutableArray<LCSourceVersion *> *versions = [NSMutableArray array];
    for (id item in releases) {
        NSDictionary *release = LCSafeDictionary(item);
        if (!release) {
            continue;
        }
        if ([release[@"draft"] respondsToSelector:@selector(boolValue)] && [release[@"draft"] boolValue]) {
            continue;
        }
        BOOL prerelease = [release[@"prerelease"] respondsToSelector:@selector(boolValue)] && [release[@"prerelease"] boolValue];
        NSString *tag = LCSafeString(release[@"tag_name"]);
        if (tag.length == 0) {
            tag = LCSafeString(release[@"name"]);
        }
        if (tag.length == 0) {
            continue;
        }
        NSString *body = LCSafeString(release[@"body"]);
        NSDate *date = LCSafeDate(release[@"published_at"]);
        NSMutableArray<NSDictionary *> *ipas = [NSMutableArray array];
        for (id assetObj in LCSafeArray(release[@"assets"]) ?: @[]) {
            NSDictionary *asset = LCSafeDictionary(assetObj);
            if (!asset) {
                continue;
            }
            NSString *assetName = LCSafeString(asset[@"name"]);
            NSString *lower = assetName.lowercaseString;
            if (![lower hasSuffix:@".ipa"] && ![lower hasSuffix:@".tipa"]) {
                continue;
            }
            NSURL *download = LCSafeURL(asset[@"browser_download_url"], nil);
            if (!download) {
                continue;
            }
            [ipas addObject:@{@"name": assetName, @"url": download, @"size": LCSafeNumber(asset[@"size"]) ?: [NSNull null]}];
        }
        if (ipas.count == 0) {
            continue;
        }
        BOOL multiple = ipas.count > 1;
        for (NSDictionary *ipa in ipas) {
            LCSourceVersion *entry = [[LCSourceVersion alloc] init];
            entry.version = tag;
            entry.releaseDate = date;
            entry.localizedDescription = body;
            entry.downloadURL = ipa[@"url"];
            entry.size = LCSafeNumber(ipa[@"size"]);
            entry.sourceName = status.name;
            entry.sourceURL = repo.pageURL;
            entry.prerelease = prerelease;
            if (multiple) {
                entry.assetName = LCSafeString(ipa[@"name"]);
            }
            [versions addObject:entry];
        }
    }
    if (versions.count == 0) {
        if (!status.errorMessage.length) {
            status.errorMessage = LCLocalized(@"这个仓库的 Releases 里没有 .ipa 文件。");
        }
        status.appCount = 0;
        return @[];
    }
    LCSourceApp *app = [[LCSourceApp alloc] init];
    app.name = repo.displayName.length ? repo.displayName : repo.repo;
    NSString *bound = LCSafeString(repo.bundleIdentifier);
    if (bound.length == 0) {
        bound = [self suggestedBundleIdentifierForRepo:repo installed:installed];
    }
    app.bundleIdentifier = bound;
    app.developerName = repo.owner;
    app.versions = versions;
    app.latestVersion = versions.firstObject;
    app.sourceName = [NSString stringWithFormat:@"GitHub · %@", repo.fullName];
    app.sourceURL = repo.pageURL;
    app.isGitHub = YES;
    app.gitHubFullName = repo.fullName;
    status.appCount = 1;
    status.apps = @[app];
    return status.apps;
}

- (NSString *)normalizedName:(NSString *)name {
    NSString *text = LCSafeString(name).lowercaseString;
    if (text.length == 0) {
        return @"";
    }
    NSCharacterSet *keep = [NSCharacterSet alphanumericCharacterSet];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ([keep characterIsMember:c]) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

- (NSString *)suggestedBundleIdentifierForRepo:(LCGitHubRepo *)repo installed:(NSArray<LCInstalledApp *> *)installed {
    NSString *target = [self normalizedName:repo.displayName.length ? repo.displayName : repo.repo];
    if (target.length == 0) {
        return nil;
    }
    LCInstalledApp *exact = nil;
    NSMutableArray<LCInstalledApp *> *fuzzy = [NSMutableArray array];
    for (LCInstalledApp *app in installed) {
        NSString *name = [self normalizedName:app.displayName];
        NSString *lastComponent = [[app.bundleIdentifier componentsSeparatedByString:@"."] lastObject];
        NSString *last = [self normalizedName:lastComponent];
        if ([name isEqualToString:target] || [last isEqualToString:target]) {
            if (exact && ![exact.bundleIdentifier.lowercaseString isEqualToString:app.bundleIdentifier.lowercaseString]) {
                // Ambiguous exact matches.
                return nil;
            }
            exact = app;
        } else if ((name.length && ([name containsString:target] || [target containsString:name])) ||
                   (last.length && ([last containsString:target] || [target containsString:last]))) {
            [fuzzy addObject:app];
        }
    }
    if (exact) {
        return exact.bundleIdentifier;
    }
    NSMutableSet *ids = [NSMutableSet set];
    for (LCInstalledApp *app in fuzzy) {
        [ids addObject:app.bundleIdentifier.lowercaseString];
    }
    if (ids.count == 1) {
        return fuzzy.firstObject.bundleIdentifier;
    }
    return nil;
}

#pragma mark - Matching

- (void)refreshAllWithCompletion:(void (^)(LCUpdaterSnapshot *snapshot))completion {
    [self refreshAllForced:YES completion:completion];
}

- (void)refreshAllIfNeededWithCompletion:(void (^)(LCUpdaterSnapshot *snapshot))completion {
    [self refreshAllForced:NO completion:completion];
}

/// Single entry point for both policies. A forced request that arrives while
/// a cache-respecting build is running schedules one more build instead of
/// handing the caller the possibly-cached result.
- (void)refreshAllForced:(BOOL)forced completion:(void (^)(LCUpdaterSnapshot *snapshot))completion {
    dispatch_async(_refreshStateQueue, ^{
        if (completion) {
            [self->_refreshWaiters addObject:[completion copy]];
        }
        if (self->_refreshing) {
            if (forced && !self->_refreshingForced) {
                self->_pendingForced = YES;
            }
            return;
        }
        self->_refreshing = YES;
        self->_refreshingForced = forced;
        self->_pendingForced = NO;
        [self runBuildForced:forced];
    });
}

- (void)runBuildForced:(BOOL)forced {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        LCUpdaterSnapshot *snapshot = [self buildSnapshotForced:forced];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.latestSnapshot = snapshot;
            dispatch_async(self->_refreshStateQueue, ^{
                self->_refreshing = NO;
                self->_refreshingForced = NO;
                if (self->_pendingForced) {
                    self->_pendingForced = NO;
                    self->_refreshing = YES;
                    self->_refreshingForced = YES;
                    [self runBuildForced:YES];
                    return;
                }
                NSArray *waiters = [self->_refreshWaiters copy];
                [self->_refreshWaiters removeAllObjects];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (void (^block)(LCUpdaterSnapshot *) in waiters) {
                        block(snapshot);
                    }
                });
            });
        });
    });
}


#pragma mark - Matching (shared by full + single-source refresh)

- (void)fillMatchesForSnapshot:(LCUpdaterSnapshot *)snapshot
                        installed:(NSArray<LCInstalledApp *> *)installed
                          library:(NSArray<LCSourceApp *> *)library {
    NSMutableArray<LCAppUpdateMatch *> *updates = [NSMutableArray array];
    NSMutableArray<LCAppUpdateMatch *> *upToDate = [NSMutableArray array];
    NSMutableArray<LCInstalledApp *> *unmatched = [NSMutableArray array];

    for (LCInstalledApp *app in installed) {
        NSMutableArray<LCSourceApp *> *matches = [NSMutableArray array];
        for (LCSourceApp *sourceApp in library) {
            if (sourceApp.bundleIdentifier.length == 0) {
                continue;
            }
            if ([sourceApp.bundleIdentifier caseInsensitiveCompare:app.bundleIdentifier] == NSOrderedSame) {
                [matches addObject:sourceApp];
            }
        }
        // 1.5.1: manual app binding — when no bundle-ID match exists, a
        // user-bound source overrides the bundle ID (e.g. the source
        // lists the app under a different/wrong bundle ID, or none at
        // all). A binding whose source is gone simply matches nothing.
        BOOL boundDerived = NO;
        if (matches.count == 0) {
            LCSourceApp *bound = [self boundSourceAppForInstalledApp:app inLibrary:library];
            if (bound) {
                [matches addObject:bound];
                boundDerived = YES;
            }
        }
        if (matches.count == 0) {
            [unmatched addObject:app];
            continue;
        }
        NSMutableArray<LCSourceVersion *> *allVersions = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (LCSourceApp *sourceApp in matches) {
            for (LCSourceVersion *version in sourceApp.versions) {
                NSString *key = [NSString stringWithFormat:@"%@|%@|%@",
                                 version.version ?: @"",
                                 version.buildVersion ?: @"",
                                 version.downloadURL.absoluteString ?: @""];
                if ([seen containsObject:key]) {
                    continue;
                }
                [seen addObject:key];
                [allVersions addObject:version];
            }
        }
        [allVersions sortUsingComparator:^NSComparisonResult(LCSourceVersion *a, LCSourceVersion *b) {
            if (a.releaseDate && b.releaseDate) {
                NSComparisonResult date = [b.releaseDate compare:a.releaseDate];
                if (date != NSOrderedSame) {
                    return date;
                }
            }
            if (LCVersionsAreComparable(a.version, b.version)) {
                return LCCompareVersions(b.version, b.buildVersion, a.version, a.buildVersion);
            }
            return NSOrderedSame;
        }];
        LCSourceApp *primary = matches.firstObject;
        LCSourceVersion *bestLatest = allVersions.firstObject;
        for (LCSourceApp *sourceApp in matches) {
            if (!sourceApp.latestVersion) {
                continue;
            }
            if (!bestLatest) {
                bestLatest = sourceApp.latestVersion;
                primary = sourceApp;
                continue;
            }
            if (sourceApp.latestVersion.releaseDate && bestLatest.releaseDate &&
                [sourceApp.latestVersion.releaseDate compare:bestLatest.releaseDate] == NSOrderedDescending) {
                bestLatest = sourceApp.latestVersion;
                primary = sourceApp;
            } else if (LCVersionsAreComparable(sourceApp.latestVersion.version, bestLatest.version) &&
                       LCCompareVersions(sourceApp.latestVersion.version, sourceApp.latestVersion.buildVersion,
                                         bestLatest.version, bestLatest.buildVersion) == NSOrderedDescending) {
                bestLatest = sourceApp.latestVersion;
                primary = sourceApp;
            }
        }
        LCSourceApp *display = [[LCSourceApp alloc] init];
        display.name = primary.name;
        display.bundleIdentifier = app.bundleIdentifier;
        display.developerName = primary.developerName;
        display.iconURL = primary.iconURL;
        display.versions = allVersions;
        display.latestVersion = bestLatest;
        display.sourceName = primary.sourceName;
        display.sourceURL = primary.sourceURL;
        display.isGitHub = primary.isGitHub;
        display.gitHubFullName = primary.gitHubFullName;

        LCAppUpdateMatch *match = [[LCAppUpdateMatch alloc] init];
        match.installed = app;
        match.sourceApp = display;
        match.allVersions = allVersions;
        match.bound = boundDerived;
        BOOL newer = bestLatest && LCVersionIsOlder(app.version, app.buildVersion, bestLatest.version, bestLatest.buildVersion);
        if (!newer && bestLatest && !LCVersionsAreComparable(app.version, bestLatest.version) &&
            bestLatest.releaseDate && ![bestLatest matchesInstalled:app]) {
            // Incomparable tags: treat a strictly newer release date as an update
            // only when the installed tag/version string is not already this release.
            newer = YES;
        }
        if (bestLatest && [bestLatest matchesInstalled:app]) {
            newer = NO;
        }
        match.hasUpdate = newer;
        if (newer) {
            [updates addObject:match];
        } else {
            [upToDate addObject:match];
        }
    }
    snapshot.updates = updates;
    snapshot.upToDate = upToDate;
    snapshot.unmatchedApps = unmatched;
    snapshot.updateCount = updates.count;
}

- (BOOL)statusIsFresh:(LCSourceStatus *)status {
    if (!status || status.errorMessage.length || !status.lastRefresh) {
        return NO;
    }
    return [[NSDate date] timeIntervalSinceDate:status.lastRefresh] < kSourceCacheTTL;
}

/// Previous statuses keyed by source identity, so an unchanged source can be
/// reused instead of re-fetched.
- (NSDictionary<NSString *, LCSourceStatus *> *)statusMapForSnapshot:(LCUpdaterSnapshot *)snapshot {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (LCSourceStatus *status in snapshot.jsonStatuses) {
        NSString *key = status.url.absoluteString;
        if (key.length) {
            map[key] = status;
        }
    }
    for (LCSourceStatus *status in snapshot.gitHubStatuses) {
        NSString *name = status.gitHubFullName.lowercaseString;
        if (name.length) {
            map[[@"gh:" stringByAppendingString:name]] = status;
        }
    }
    return map;
}

/// `forced` = the user asked for a refresh: every source is re-fetched.
/// Otherwise a source younger than kSourceCacheTTL is taken from the
/// previous snapshot, then from its (shared) cache file, and only then
/// fetched. 1.5.17.
- (LCUpdaterSnapshot *)buildSnapshotForced:(BOOL)forced {
    NSArray<LCInstalledApp *> *installed = [self scanInstalledApps];
    NSArray<NSURL *> *jsonURLs = [self jsonSourceURLs];
    NSArray<LCGitHubRepo *> *repos = [self gitHubRepos];
    NSDictionary<NSString *, LCSourceStatus *> *previous = [self statusMapForSnapshot:self.latestSnapshot];

    NSMutableArray<LCSourceApp *> *library = [NSMutableArray array];
    NSMutableArray<LCSourceStatus *> *jsonStatuses = [NSMutableArray array];
    NSMutableArray<LCSourceStatus *> *gitHubStatuses = [NSMutableArray array];

    dispatch_group_t group = dispatch_group_create();
    NSObject *lock = [[NSObject alloc] init];

    for (NSURL *url in jsonURLs) {
        if (!forced) {
            LCSourceStatus *cached = previous[url.absoluteString];
            if (![self statusIsFresh:cached]) {
                NSURL *cacheURL = [self cacheFileURLForJSONSource:url];
                cached = [self cacheIsFresh:cacheURL] ? [self cachedStatusForJSONSource:url] : nil;
            }
            if (cached) {
                @synchronized (lock) {
                    [jsonStatuses addObject:cached];
                    [library addObjectsFromArray:cached.apps];
                }
                continue;
            }
        }
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            LCSourceStatus *status = [[LCSourceStatus alloc] init];
            NSArray<LCSourceApp *> *apps = [self loadJSONSource:url status:status];
            @synchronized (lock) {
                [jsonStatuses addObject:status];
                [library addObjectsFromArray:apps];
            }
        });
    }
    for (LCGitHubRepo *repo in repos) {
        if (!forced) {
            NSString *key = [@"gh:" stringByAppendingString:repo.fullName.lowercaseString];
            LCSourceStatus *cached = previous[key];
            if (![self statusIsFresh:cached]) {
                NSURL *cacheURL = [self cacheFileURLForGitHubRepo:repo];
                cached = [self cacheIsFresh:cacheURL] ? [self cachedStatusForGitHubRepo:repo installed:installed] : nil;
            }
            if (cached) {
                @synchronized (lock) {
                    [gitHubStatuses addObject:cached];
                    [library addObjectsFromArray:cached.apps];
                }
                continue;
            }
        }
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            LCSourceStatus *status = [[LCSourceStatus alloc] init];
            NSArray<LCSourceApp *> *apps = [self loadGitHubRepo:repo installed:installed status:status];
            @synchronized (lock) {
                [gitHubStatuses addObject:status];
                [library addObjectsFromArray:apps];
            }
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

    [jsonStatuses sortUsingComparator:^NSComparisonResult(LCSourceStatus *a, LCSourceStatus *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    [gitHubStatuses sortUsingComparator:^NSComparisonResult(LCSourceStatus *a, LCSourceStatus *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    [library sortUsingComparator:^NSComparisonResult(LCSourceApp *a, LCSourceApp *b) {
        return [a.name localizedStandardCompare:b.name];
    }];

    // "Last refreshed" is the newest source actually fetched, not the time
    // this snapshot was assembled: with the TTL most sources are reused.
    NSDate *latest = nil;
    for (LCSourceStatus *status in jsonStatuses) {
        if (status.lastRefresh && (!latest || [status.lastRefresh compare:latest] == NSOrderedDescending)) {
            latest = status.lastRefresh;
        }
    }
    for (LCSourceStatus *status in gitHubStatuses) {
        if (status.lastRefresh && (!latest || [status.lastRefresh compare:latest] == NSOrderedDescending)) {
            latest = status.lastRefresh;
        }
    }
    LCUpdaterSnapshot *snapshot = [[LCUpdaterSnapshot alloc] init];
    snapshot.installedApps = installed;
    snapshot.library = library;
    snapshot.jsonStatuses = jsonStatuses;
    snapshot.gitHubStatuses = gitHubStatuses;
    snapshot.refreshedAt = latest ?: [NSDate date];
    [self fillMatchesForSnapshot:snapshot installed:installed library:library];
    return snapshot;
}


#pragma mark - Single-source refresh / preview / token check

- (BOOL)status:(LCSourceStatus *)a matchesStatus:(LCSourceStatus *)b {
    if (!a || !b) { return NO; }
    if (a.isGitHub || b.isGitHub) {
        return a.isGitHub == b.isGitHub &&
            [a.gitHubFullName caseInsensitiveCompare:b.gitHubFullName ?: @""] == NSOrderedSame;
    }
    return [a.url.absoluteString isEqualToString:b.url.absoluteString ?: @""];
}

- (void)refreshSingleSourceWithStatus:(LCSourceStatus *)status
                           completion:(void (^)(LCUpdaterSnapshot *snapshot))completion {
    if (!status) {
        [self refreshAllWithCompletion:completion];
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        LCUpdaterSnapshot *base = self.latestSnapshot;
        if (!base) {
            // Nothing to merge into yet: a full refresh is the honest fallback.
            [self refreshAllWithCompletion:completion];
            return;
        }
        NSArray<LCInstalledApp *> *installed = base.installedApps.count ? base.installedApps : [self scanInstalledApps];
        LCSourceStatus *fresh = [[LCSourceStatus alloc] init];
        NSArray<LCSourceApp *> *apps = @[];
        if (status.isGitHub) {
            LCGitHubRepo *repo = nil;
            for (LCGitHubRepo *item in [self gitHubRepos]) {
                if ([item.fullName caseInsensitiveCompare:status.gitHubFullName ?: @""] == NSOrderedSame) { repo = item; break; }
            }
            if (!repo) { [self refreshAllWithCompletion:completion]; return; }
            apps = [self loadGitHubRepo:repo installed:installed status:fresh];
        } else if (status.url) {
            apps = [self loadJSONSource:status.url status:fresh];
        } else {
            [self refreshAllWithCompletion:completion];
            return;
        }
        (void)apps;
        // Merge the freshly loaded status into a copy of the latest snapshot.
        NSMutableArray<LCSourceStatus *> *json = [base.jsonStatuses mutableCopy] ?: [NSMutableArray array];
        NSMutableArray<LCSourceStatus *> *github = [base.gitHubStatuses mutableCopy] ?: [NSMutableArray array];
        BOOL replaced = NO;
        for (NSUInteger i = 0; i < json.count; i++) {
            if ([self status:json[i] matchesStatus:status]) { json[i] = fresh; replaced = YES; break; }
        }
        if (!replaced) {
            for (NSUInteger i = 0; i < github.count; i++) {
                if ([self status:github[i] matchesStatus:status]) { github[i] = fresh; replaced = YES; break; }
            }
        }
        if (!replaced) { [self refreshAllWithCompletion:completion]; return; }
        NSMutableArray<LCSourceApp *> *library = [NSMutableArray array];
        for (LCSourceStatus *s in json) { [library addObjectsFromArray:s.apps ?: @[]]; }
        for (LCSourceStatus *s in github) { [library addObjectsFromArray:s.apps ?: @[]]; }
        [library sortUsingComparator:^NSComparisonResult(LCSourceApp *a, LCSourceApp *b) {
            return [a.name localizedStandardCompare:b.name];
        }];
        LCUpdaterSnapshot *snapshot = [[LCUpdaterSnapshot alloc] init];
        snapshot.installedApps = installed;
        snapshot.library = library;
        snapshot.jsonStatuses = json;
        snapshot.gitHubStatuses = github;
        // refreshedAt = when this single source was reloaded; the other
        // statuses keep their own lastRefresh, shown per source.
        snapshot.refreshedAt = [NSDate date];
        [self fillMatchesForSnapshot:snapshot installed:installed library:library];
        self.latestSnapshot = snapshot;
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(snapshot); });
        }
    });
}

- (void)previewSourceFromInput:(NSString *)input
                    completion:(void (^)(NSString * _Nullable title, NSString * _Nullable detail, NSError * _Nullable error))completion {
    void (^done)(NSString *, NSString *, NSError *) = ^(NSString *title, NSString *detail, NSError *error) {
        if (completion) { dispatch_async(dispatch_get_main_queue(), ^{ completion(title, detail, error); }); }
    };
    NSString *text = [LCSafeString(input) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        done(nil, nil, [self errorWithCode:1 message:LCLocalized(@"请输入源地址。")]);
        return;
    }
    // Duplicate check first: no network call for a source that is already added.
    if ([LCUpdaterService inputLooksLikeGitHubRepo:text]) {
        NSString *owner = nil, *repoName = nil;
        [LCGitHubRepo parseInput:text owner:&owner repo:&repoName];
        for (LCGitHubRepo *existing in [self gitHubRepos]) {
            if ([existing.owner.lowercaseString isEqualToString:owner.lowercaseString] &&
                [existing.repo.lowercaseString isEqualToString:repoName.lowercaseString]) {
                done(nil, nil, [self errorWithCode:5 message:LCLocalized(@"这个 GitHub 仓库已经添加过了。")]);
                return;
            }
        }
    } else {
        NSURL *probe = LCSafeURL(text, nil) ?: LCSafeURL([@"https://" stringByAppendingString:text], nil);
        if (probe) {
            for (NSURL *existing in [self jsonSourceURLs]) {
                if ([existing.absoluteString isEqualToString:probe.absoluteString]) {
                    done(nil, nil, [self errorWithCode:3 message:LCLocalized(@"这个 JSON 源已经添加过了。")]);
                    return;
                }
            }
        }
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if ([LCUpdaterService inputLooksLikeGitHubRepo:text]) {
            LCGitHubRepo *repo = [[LCGitHubRepo alloc] init];
            NSString *owner = nil, *repoName = nil;
            [LCGitHubRepo parseInput:text owner:&owner repo:&repoName];
            repo.owner = owner; repo.repo = repoName;
            LCSourceStatus *status = [[LCSourceStatus alloc] init];
            NSArray<LCSourceApp *> *apps = [self loadGitHubRepo:repo installed:[self scanInstalledApps] status:status];
            if (status.errorMessage.length && apps.count == 0) {
                done(nil, nil, [self errorWithCode:6 message:status.errorMessage]);
                return;
            }
            NSUInteger versions = 0;
            for (LCSourceApp *app in apps) { versions += app.versions.count; }
            done(status.name.length ? status.name : repo.fullName,
                 LCLocalizedFormat(@"GitHub 仓库 · %lu 个可安装版本", (unsigned long)versions), nil);
        } else {
            NSURL *url = LCSafeURL(text, nil);
            if (!url && ![text containsString:@"://"]) {
                url = LCSafeURL([@"https://" stringByAppendingString:text], nil);
            }
            if (!url) {
                done(nil, nil, [self errorWithCode:2 message:LCLocalized(@"不是有效的 URL。")]);
                return;
            }
            LCSourceStatus *status = [[LCSourceStatus alloc] init];
            NSArray<LCSourceApp *> *apps = [self loadJSONSource:url status:status];
            if (status.errorMessage.length && apps.count == 0) {
                done(nil, nil, [self errorWithCode:6 message:status.errorMessage]);
                return;
            }
            done(status.name.length ? status.name : url.host,
                 LCLocalizedFormat(@"JSON 源 · %lu 个应用", (unsigned long)apps.count), nil);
        }
    });
}

- (void)checkGitHubTokenWithCompletion:(void (^)(BOOL valid, NSString * _Nullable login, NSInteger remaining, NSInteger limit, NSDate * _Nullable resetDate, NSError * _Nullable error))completion {
    void (^done)(BOOL, NSString *, NSInteger, NSInteger, NSDate *, NSError *) = ^(BOOL valid, NSString *login, NSInteger remaining, NSInteger limit, NSDate *reset, NSError *error) {
        if (completion) { dispatch_async(dispatch_get_main_queue(), ^{ completion(valid, login, remaining, limit, reset, error); }); }
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *token = [self gitHubToken];
        NSMutableDictionary *headers = [@{@"Accept": @"application/vnd.github+json", @"X-GitHub-Api-Version": @"2022-11-28"} mutableCopy];
        if (token.length) { headers[@"Authorization"] = [NSString stringWithFormat:@"Bearer %@", token]; }
        // /rate_limit works with and without a token and reports the real quota.
        NSHTTPURLResponse *rateResponse = nil; NSError *rateError = nil;
        NSData *rateData = [self fetchURL:[NSURL URLWithString:@"https://api.github.com/rate_limit"]
                                   headers:headers response:&rateResponse error:&rateError];
        NSInteger remaining = -1, limit = -1; NSDate *reset = nil;
        if (rateData.length) {
            NSDictionary *rate = LCSafeDictionary(LCSafeDictionary([NSJSONSerialization JSONObjectWithData:rateData options:0 error:nil])[@"rate"]);
            remaining = [LCSafeNumber(rate[@"remaining"]) integerValue];
            limit = [LCSafeNumber(rate[@"limit"]) integerValue];
            NSTimeInterval resetEpoch = [LCSafeNumber(rate[@"reset"]) doubleValue];
            if (resetEpoch > 0) { reset = [NSDate dateWithTimeIntervalSince1970:resetEpoch]; }
        }
        if (rateResponse.statusCode == 401) {
            done(NO, nil, remaining, limit, reset,
                 [self errorWithCode:401 message:LCLocalized(@"GitHub Token 无效，请在设置中重新填写。")]);
            return;
        }
        if (rateError || !rateData.length) {
            done(NO, nil, remaining, limit, reset, rateError ?: [self errorWithCode:0 message:LCLocalized(@"无法获取 GitHub Releases。")]);
            return;
        }
        if (!token.length) {
            // No token: the quota itself is the answer; there is no login to show.
            done(YES, nil, remaining, limit, reset, nil);
            return;
        }
        NSHTTPURLResponse *userResponse = nil; NSError *userError = nil;
        NSData *userData = [self fetchURL:[NSURL URLWithString:@"https://api.github.com/user"]
                                  headers:headers response:&userResponse error:&userError];
        if (userResponse.statusCode == 401) {
            done(NO, nil, remaining, limit, reset,
                 [self errorWithCode:401 message:LCLocalized(@"GitHub Token 无效，请在设置中重新填写。")]);
            return;
        }
        NSString *login = LCSafeString(LCSafeDictionary([NSJSONSerialization JSONObjectWithData:userData ?: [NSData data] options:0 error:nil])[@"login"]);
        done(userResponse.statusCode == 200, login, remaining, limit, reset, userError);
    });
}

- (void)triggerInstallOfURL:(NSURL *)downloadURL preferURLScheme:(BOOL)preferURLScheme {
    if (![downloadURL isKindOfClass:[NSURL class]]) {
        return;
    }
    void (^postNotification)(void) = ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:LCUpdaterInstallNotificationName
                                                            object:@{@"url": downloadURL}
                                                          userInfo:nil];
    };
    void (^openScheme)(void) = ^{
        NSURLComponents *components = [[NSURLComponents alloc] init];
        components.scheme = LCUpdaterHostURLScheme();
        components.host = @"install";
        components.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"url" value:downloadURL.absoluteString]
        ];
        NSURL *openURL = components.URL;
        if (!openURL) {
            postNotification();
            return;
        }
        [[UIApplication sharedApplication] openURL:openURL options:@{} completionHandler:^(BOOL success) {
            if (!success) {
                postNotification();
            }
        }];
    };
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self triggerInstallOfURL:downloadURL preferURLScheme:preferURLScheme];
        });
        return;
    }
    if (preferURLScheme) {
        openScheme();
    } else {
        postNotification();
    }
}

@end

#pragma mark - 图标角标查询（供网格模块使用）

/// 该 bundle 是否有可用更新。数据来自当前快照（缓存优先，不会触发联网）。
BOOL LCUpdaterAppHasUpdate(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }
    LCUpdaterSnapshot *snapshot = [LCUpdaterService sharedService].latestSnapshot;
    for (LCAppUpdateMatch *match in snapshot.updates) {
        if (!match.hasUpdate) {
            continue;
        }
        if ([match.installed.bundleIdentifier isEqualToString:bundleIdentifier]) {
            return YES;
        }
    }
    return NO;
}

/// 当前快照里可更新应用的数量（0 表示没有或还没加载）。
NSUInteger LCUpdaterAvailableUpdateCount(void) {
    LCUpdaterSnapshot *snapshot = [LCUpdaterService sharedService].latestSnapshot;
    return snapshot.updateCount;
}
