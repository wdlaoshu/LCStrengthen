// LCAppUpdater — self-update of the host dylib from GitHub Releases.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterSelfUpdate.h"
#import "LCUpdaterCore.h"
#import "LCUpdaterLocalization.h"
#import "LCUpdaterModel.h"
#import "LCUpdaterReleaseSelection.h"
#import "LCUpdaterService.h"
#import "LCUpdaterTweaks.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

NSString * const LCUpdaterSelfUpdateRepoDefaultsKey = @"LCAppUpdaterSelfUpdateRepo";
NSString * const LCUpdaterSelfUpdateDefaultRepo = @"wdlaoshu/LCAppUpdater";
NSString * const LCUpdaterSelfUpdateDidChangeNotification = @"LCUpdaterSelfUpdateDidChange";

typedef id (*LCIdImp)(id, SEL);
typedef id (*LCSignFilesImp)(id, SEL, NSArray *, void (^)(BOOL, NSError *));
typedef BOOL (*LCLaunchClassicImp)(id, SEL, BOOL);

static const NSUInteger LCUpdaterReleasePageSize = 100;
static const NSUInteger LCUpdaterReleaseMaxPages = 5;
static const NSTimeInterval LCUpdaterReleasePageCacheTTL = 60;
static const NSUInteger LCUpdaterReleasePageCacheLimit = 200;

typedef void (^LCUpdaterReleasePageCompletion)(NSArray<NSDictionary *> * _Nullable releases,
                                               NSError * _Nullable error);

@implementation LCUpdaterSelfUpdateInfo
@end

@interface LCUpdaterAuthRedirector : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, copy) NSString *token;
@end

@implementation LCUpdaterAuthRedirector
- (void)URLSession:(__unused NSURLSession *)session
              task:(__unused NSURLSessionTask *)task
willPerformHTTPRedirection:(__unused NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSMutableURLRequest *next = [request mutableCopy];
    // Same rule as the initial request (1.5.0): the token only ever goes
    // to https://api.github.com. Checking the host alone would attach it
    // to a cleartext http://api.github.com redirect.
    BOOL api = [next.URL.scheme.lowercaseString isEqualToString:@"https"] &&
               [next.URL.host.lowercaseString isEqualToString:@"api.github.com"];
    if (api && self.token.length) {
        [next setValue:[NSString stringWithFormat:@"Bearer %@", self.token] forHTTPHeaderField:@"Authorization"];
        [next setValue:@"application/octet-stream" forHTTPHeaderField:@"Accept"];
    } else {
        [next setValue:nil forHTTPHeaderField:@"Authorization"];
    }
    completionHandler(next);
}
@end

// Download delegate for the self-update install (1.5.7): the install
// used to be a data task with a completion handler, which reports no
// progress until the whole file arrives — the "Updating Tweak" alert
// sat on one static line. A download task reports incremental progress;
// this delegate forwards it (main queue) and hands the finished data
// back. Redirects go through the same auth redirector as _session, so
// the token rule (only to https://api.github.com) is identical.
@interface LCUpdaterInstallDownloadDelegate : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, weak) LCUpdaterAuthRedirector *redirector;
@property (nonatomic, copy) void (^progress)(int64_t received, int64_t expected);
@property (nonatomic, copy) void (^completion)(NSData *data, NSHTTPURLResponse *response, NSError *error);
@property (nonatomic, strong) NSData *downloadedData;
@end
@implementation LCUpdaterInstallDownloadDelegate
- (void)URLSession:(__unused NSURLSession *)session
      downloadTask:(__unused NSURLSessionDownloadTask *)downloadTask
      didWriteData:(__unused int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (self.progress) {
        void (^block)(int64_t, int64_t) = self.progress;
        dispatch_async(dispatch_get_main_queue(), ^{
            block(totalBytesWritten, totalBytesExpectedToWrite);
        });
    }
}
- (void)URLSession:(__unused NSURLSession *)session
      downloadTask:(__unused NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    self.downloadedData = [NSData dataWithContentsOfURL:location];
}
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    if (self.redirector) {
        [self.redirector URLSession:session task:task willPerformHTTPRedirection:response newRequest:request completionHandler:completionHandler];
    } else {
        completionHandler(request);
    }
}
- (void)URLSession:(__unused NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    NSHTTPURLResponse *http = [task.response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)task.response : nil;
    if (self.completion) {
        self.completion(self.downloadedData, http, error);
    }
}
@end

static NSError *LCUpdateError(NSString *message) {
    return [NSError errorWithDomain:@"LCAppUpdater.SelfUpdate" code:1 userInfo:@{NSLocalizedDescriptionKey: message ?: LCLocalized(@"更新失败")}];
}

// Best-effort rpath patch for a staged replacement, mirroring the import
// path in LCUpdaterTweaks.m (same LCParseMachO/LCPatchAddRPath symbols,
// same NULL guards). Applied to the staged file BEFORE the Mach-O
// re-validation and the atomic rename, so a broken patch is caught and
// the old file is never touched.
typedef void (^LCUpdaterParseMachOCallback)(const char *, struct mach_header_64 *, int, void *);
typedef NSString * (*LCUpdaterParseMachOImp)(const char *, bool, LCUpdaterParseMachOCallback);
typedef void (*LCUpdaterPatchAddRPathImp)(const char *, struct mach_header_64 *);

static void LCUpdaterTryPatchRPath(NSString *path) {
    LCUpdaterParseMachOImp parse = (LCUpdaterParseMachOImp)dlsym(RTLD_DEFAULT, "LCParseMachO");
    LCUpdaterPatchAddRPathImp patch = (LCUpdaterPatchAddRPathImp)dlsym(RTLD_DEFAULT, "LCPatchAddRPath");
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
        // Patching is best-effort; never fail an update over it.
    }
}

static NSString *LCNormalizeRepo(NSString *input) {
    NSString *text = [LCSafeString(input) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        return LCUpdaterSelfUpdateDefaultRepo;
    }
    NSString *candidate = text;
    NSURL *url = [NSURL URLWithString:text];
    if (url.host.length && [url.host.lowercaseString containsString:@"github.com"]) {
        NSArray *parts = [url.path componentsSeparatedByString:@"/"];
        NSMutableArray *clean = [NSMutableArray array];
        for (NSString *part in parts) {
            if (part.length) {
                [clean addObject:part];
            }
        }
        if (clean.count >= 2) {
            candidate = [NSString stringWithFormat:@"%@/%@", clean[0], [clean[1] stringByDeletingPathExtension]];
        }
    }
    NSArray *parts = [candidate componentsSeparatedByString:@"/"];
    NSRegularExpression *ok = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9._-]+$" options:0 error:nil];
    if (parts.count == 2 &&
        [ok numberOfMatchesInString:parts[0] options:0 range:NSMakeRange(0, [parts[0] length])] > 0 &&
        [ok numberOfMatchesInString:parts[1] options:0 range:NSMakeRange(0, [parts[1] length])] > 0) {
        return [NSString stringWithFormat:@"%@/%@", parts[0], parts[1]];
    }
    return LCUpdaterSelfUpdateDefaultRepo;
}

static NSString *LCStripTag(NSString *tag) {
    NSString *text = LCSafeString(tag);
    if ([text hasPrefix:@"v"] || [text hasPrefix:@"V"]) {
        return [text substringFromIndex:1];
    }
    return text ?: @"";
}

@interface LCUpdaterSelfUpdate ()
- (void)fetchReleasesForRepo:(NSString *)repo
                    decision:(BOOL (^ _Nullable)(NSArray<NSDictionary *> *releases))decision
                  completion:(void (^)(NSArray<NSDictionary *> * _Nullable releases, NSError * _Nullable error))completion;
- (void)fetchReleasePageForRepo:(NSString *)repo
                           page:(NSUInteger)page
                    accumulated:(NSMutableArray<NSDictionary *> *)accumulated
                       decision:(BOOL (^ _Nullable)(NSArray<NSDictionary *> *releases))decision
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable releases, NSError * _Nullable error))completion;
- (void)loadReleasePageForRepo:(NSString *)repo
                          page:(NSUInteger)page
                    completion:(LCUpdaterReleasePageCompletion)completion;
- (LCUpdaterSelfUpdateInfo *)infoFromSelection:(LCUpdaterReleaseSelection *)selection
                              installedVersion:(NSString *)installedVersion;
@end

@implementation LCUpdaterSelfUpdate {
    NSURLSession *_session;
    LCUpdaterAuthRedirector *_redirector;
    dispatch_queue_t _queue;
    NSMutableArray *_pending;
    NSDate *_lastAttempt;
    BOOL _checking;
    // 1.5.7: the download session for an in-flight self-update install,
    // kept until the download finishes (the delegate reports progress).
    NSURLSession *_installSession;
    // Release pagination is shared by every tweak in a bulk check. Cache
    // raw pages (not the selected asset) so callers with different asset
    // names or pagination stop rules still make their own decisions.
    NSMutableDictionary<NSString *, NSDictionary *> *_releasePageCache;
    NSMutableDictionary<NSString *, NSMutableArray<LCUpdaterReleasePageCompletion> *> *_releasePageWaiters;
}

+ (instancetype)sharedUpdater {
    static LCUpdaterSelfUpdate *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCUpdaterSelfUpdate alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _redirector = [[LCUpdaterAuthRedirector alloc] init];
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 30;
        config.HTTPAdditionalHeaders = @{@"User-Agent": [NSString stringWithFormat:@"LCAppUpdater/%@ (LiveContainer; iOS)", LCUpdaterVersion]};
        _session = [NSURLSession sessionWithConfiguration:config delegate:_redirector delegateQueue:nil];
        _queue = dispatch_queue_create("com.lcappupdater.selfupdate", DISPATCH_QUEUE_SERIAL);
        _pending = [NSMutableArray array];
        _releasePageCache = [NSMutableDictionary dictionary];
        _releasePageWaiters = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)installedVersion {
    return LCUpdaterVersion;
}

/// 1.5.1 product decision: the self-update repo is FIXED to the default
/// wdlaoshu/LCAppUpdater and is not changeable in the UI. The getter
/// always returns the default, so a stale custom value saved by an
/// earlier build can never switch the repo. The setter is a no-op kept
/// for source compatibility. (LCNormalizeRepo is still used by
/// fetchLatestReleaseForRepo: for per-tweak update sources.)
- (NSString *)repositoryFullName {
    return LCUpdaterSelfUpdateDefaultRepo;
}

- (void)setRepositoryFullName:(NSString *)name {
    (void)name;
}

- (NSString *)installedDylibPath {
    NSString *loaded = nil;
    Dl_info info;
    if (dladdr((const void *)LCUpdaterDataIsMachODylib, &info) && info.dli_fname) {
        loaded = [NSString stringWithUTF8String:info.dli_fname];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (loaded.length) {
        [candidates addObject:loaded];
    }
    [candidates addObject:[LCUpdaterHomePath() stringByAppendingPathComponent:@"Documents/Tweaks/LCAppUpdater.dylib"]];
    NSString *group = LCUpdaterAppGroupPath();
    if (group.length) {
        [candidates addObject:[[group stringByAppendingPathComponent:@"LiveContainer/Tweaks"] stringByAppendingPathComponent:@"LCAppUpdater.dylib"]];
    }
    for (NSString *path in candidates) {
        if ([[path lastPathComponent] isEqualToString:@"LCAppUpdater.dylib"] &&
            [path.lowercaseString containsString:@"/tweaks/"] &&
            [fm fileExistsAtPath:path]) {
            return path;
        }
    }
    return nil;
}

- (NSMutableURLRequest *)requestForURL:(NSURL *)url accept:(NSString *)accept {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    [request setValue:accept.length ? accept : @"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    NSString *token = [[LCUpdaterService sharedService] gitHubToken];
    _redirector.token = token;
    // The saved GitHub token is only ever sent to api.github.com. Direct
    // and .deb downloads go to arbitrary hosts; attaching the token there
    // would leak it to whoever controls the URL. (The redirect delegate
    // already strips it when leaving api.github.com; this covers the
    // initial request itself.)
    BOOL isGitHubAPI = [url.scheme.lowercaseString isEqualToString:@"https"] &&
                       [url.host.lowercaseString isEqualToString:@"api.github.com"];
    if (isGitHubAPI && token.length) {
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    }
    return request;
}

- (NSString *)messageForStatus:(NSInteger)status tokenPresent:(BOOL)tokenPresent {
    if (status == 401 || status == 403) {
        return tokenPresent ? LCLocalized(@"GitHub Token 无效或权限不足。请在设置中更换一个具备 Contents: Read 权限的 Token。") : LCLocalized(@"该仓库可能是私有的，请在设置中填写 GitHub Token。");
    }
    if (status == 404) {
        return tokenPresent ? LCLocalized(@"没有找到该仓库的 Release，或 Token 无权访问。请先推送 v* 标签以发布 LCAppUpdater.dylib，或检查仓库名。") : LCLocalized(@"未找到插件更新（私有仓库未登录时会返回 404）。请到设置中填写 GitHub Token，或将仓库设为公开并发布 Release。");
    }
    if (status == 429) {
        return LCLocalized(@"GitHub API 请求过于频繁，请稍后再试或填写 Token。");
    }
    return LCLocalizedFormat(@"检查更新失败（HTTP %ld）。", (long)status);
}

// .dylib assets of one Release JSON, in API order. Shared by the asset
// picker, the asset resolver and the ambiguity error (1.5.11).
static NSArray<NSDictionary *> *LCUpdaterDylibAssetsInReleaseJSON(NSDictionary *json) {
    NSMutableArray<NSDictionary *> *dylibs = [NSMutableArray array];
    for (NSDictionary *asset in LCSafeArray(json[@"assets"])) {
        if (!LCSafeDictionary(asset)) {
            continue;
        }
        if ([LCSafeString(asset[@"name"]).lowercaseString hasSuffix:@".dylib"]) {
            [dylibs addObject:asset];
        }
    }
    return dylibs;
}

- (LCUpdaterSelfUpdateInfo *)infoFromReleaseJSON:(NSDictionary *)json
                                       assetName:(NSString *)assetName
                              preferredAssetName:(NSString *)preferredAssetName
                                installedVersion:(NSString *)installedVersion {
    if (!LCSafeDictionary(json)) {
        return nil;
    }
    NSString *tag = LCSafeString(json[@"tag_name"]);
    if (tag.length == 0) {
        return nil;
    }
    NSArray<NSDictionary *> *dylibs = LCUpdaterDylibAssetsInReleaseJSON(json);
    // 1.5.11: one repo can hold several tweaks in one Release, so the
    // asset must be resolved in a fixed order — never silently take the
    // first .dylib, which could install the wrong tweak over this one.
    NSDictionary *chosen = nil;
    // 1. Explicit asset name from the update source.
    if (assetName.length) {
        for (NSDictionary *asset in dylibs) {
            if ([LCSafeString(asset[@"name"]) isEqualToString:assetName]) {
                chosen = asset;
                break;
            }
        }
    }
    // 2. The asset named after this tweak's own file (e.g. a repo holding
    // Foo.dylib and Bar.dylib, bound to the installed Foo.dylib).
    if (!chosen && preferredAssetName.length) {
        for (NSDictionary *asset in dylibs) {
            if ([LCSafeString(asset[@"name"]).lowercaseString isEqualToString:preferredAssetName.lowercaseString]) {
                chosen = asset;
                break;
            }
        }
    }
    // 3. The Release holds a single .dylib.
    if (!chosen && dylibs.count == 1) {
        chosen = dylibs.firstObject;
    }
    // 4. Self-update only (preferredAssetName is nil there): the plugin's
    // own dylib, preserving the old behaviour for multi-asset repos.
    if (!chosen && !preferredAssetName.length) {
        for (NSDictionary *asset in dylibs) {
            if ([LCSafeString(asset[@"name"]) isEqualToString:@"LCAppUpdater.dylib"]) {
                chosen = asset;
                break;
            }
        }
    }
    if (!chosen) {
        // No .dylib at all, or several with nothing to disambiguate them.
        return nil;
    }
    LCUpdaterSelfUpdateInfo *info = [[LCUpdaterSelfUpdateInfo alloc] init];
    info.tagName = tag;
    info.version = LCStripTag(tag);
    info.notes = LCSafeString(json[@"body"]);
    info.browserDownloadURL = LCSafeURL(chosen[@"browser_download_url"], nil);
    info.apiAssetURL = LCSafeURL(chosen[@"url"], nil);
    info.size = LCSafeNumber(chosen[@"size"]);
    // GitHub serves a sha256 digest per release asset. The Tweaks check
    // compares it with the recorded payload SHA, so a re-tagged identical
    // asset (common when one repo holds several tweaks) is not reported
    // as an update. Absent on older uploads — then nil, version-only.
    NSString *digest = LCSafeString(chosen[@"digest"]);
    if ([digest hasPrefix:@"sha256:"]) {
        info.assetSHA256 = [digest substringFromIndex:@"sha256:".length];
    }
    // An empty installed version means "unknown": the latest Release counts
    // as available and the UI says so instead of claiming an upgrade.
    info.isNewer = installedVersion.length == 0
        ? YES
        : LCVersionIsOlder(installedVersion, nil, info.version, nil);
    return info;
}

- (void)checkForUpdateWithCompletion:(void (^)(LCUpdaterSelfUpdateInfo *, NSError *))completion {
    [self checkForUpdateForced:YES completion:completion];
}

- (void)checkForUpdateForced:(BOOL)force
                  completion:(void (^)(LCUpdaterSelfUpdateInfo *, NSError *))completion {
#if LCUPDATER_SELF_UPDATE_DISABLED
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil); });
    }
    return;
#endif
    dispatch_async(_queue, ^{
        if (completion) {
            [self->_pending addObject:[completion copy]];
        }
        if (self->_checking) {
            return;
        }
        if (!force && self->_lastAttempt && [[NSDate date] timeIntervalSinceDate:self->_lastAttempt] < 30 * 60) {
            LCUpdaterSelfUpdateInfo *cached = self->_latestInfo;
            NSArray *blocks = [self->_pending copy];
            [self->_pending removeAllObjects];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (cached.isNewer) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:LCUpdaterSelfUpdateDidChangeNotification object:cached];
                }
                for (void (^block)(LCUpdaterSelfUpdateInfo *, NSError *) in blocks) {
                    block(cached, nil);
                }
            });
            return;
        }
        self->_checking = YES;
        self->_lastAttempt = [NSDate date];
        NSString *repo = self.repositoryFullName;
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", repo]];
        [self fetchJSON:url completion:^(id json, NSInteger status, NSError *error) {
            void (^finish)(LCUpdaterSelfUpdateInfo *, NSError *) = ^(LCUpdaterSelfUpdateInfo *info, NSError *err) {
                dispatch_async(self->_queue, ^{
                    self->_checking = NO;
                    if (info) {
                        self->_latestInfo = info;
                    }
                    NSArray *blocks = [self->_pending copy];
                    [self->_pending removeAllObjects];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (info) {
                            [[NSNotificationCenter defaultCenter] postNotificationName:LCUpdaterSelfUpdateDidChangeNotification object:info];
                        }
                        for (void (^block)(LCUpdaterSelfUpdateInfo *, NSError *) in blocks) {
                            block(info, err);
                        }
                    });
                });
            };
            BOOL token = [[LCUpdaterService sharedService] gitHubToken].length > 0;
            if (error && !json) {
                finish(nil, error);
                return;
            }
            if (status == 404) {
                NSURL *listURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@/releases?per_page=8", repo]];
                [self fetchJSON:listURL completion:^(id list, NSInteger listStatus, NSError *listError) {
                    if (listStatus >= 400 || ![list isKindOfClass:[NSArray class]]) {
                        finish(nil, listError ?: LCUpdateError([self messageForStatus:listStatus ?: status tokenPresent:token]));
                        return;
                    }
                    LCUpdaterSelfUpdateInfo *found = nil;
                    for (NSDictionary *item in (NSArray *)list) {
                        if ([item[@"draft"] respondsToSelector:@selector(boolValue)] && [item[@"draft"] boolValue]) {
                            continue;
                        }
                        found = [self infoFromReleaseJSON:item assetName:nil preferredAssetName:nil installedVersion:self.installedVersion];
                        if (found) {
                            break;
                        }
                    }
                    if (!found) {
                        finish(nil, LCUpdateError([self messageForStatus:listStatus ?: status tokenPresent:token]));
                        return;
                    }
                    finish(found, nil);
                }];
                return;
            }
            if (status >= 400 || !LCSafeDictionary(json)) {
                finish(nil, LCUpdateError([self messageForStatus:status tokenPresent:token]));
                return;
            }
            LCUpdaterSelfUpdateInfo *info = [self infoFromReleaseJSON:json assetName:nil preferredAssetName:nil installedVersion:self.installedVersion];
            if (!info) {
                finish(nil, LCUpdateError(LCLocalized(@"最新 Release 中没有 LCAppUpdater.dylib。请确认 GitHub Actions 已把产物挂到 Release 上。")));
                return;
            }
            finish(info, nil);
        }];
    });
}

- (void)fetchJSON:(NSURL *)url completion:(void (^)(id json, NSInteger status, NSError *error))completion {
    NSURLRequest *request = [self requestForURL:url accept:@"application/vnd.github+json"];
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSInteger status = http.statusCode;
        if (error) {
            completion(nil, status, error);
            return;
        }
        id json = nil;
        if (data.length) {
            json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        }
        completion(json, status, nil);
    }];
    [task resume];
}

- (void)downloadDataFromURL:(NSURL *)url
                     accept:(NSString *)accept
                 completion:(void (^)(NSData *, NSInteger, NSError *))completion {
    NSURLRequest *request = [self requestForURL:url accept:accept];
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        if (completion) {
            completion(data, http.statusCode, error);
        }
    }];
    [task resume];
}

- (LCUpdaterSelfUpdateInfo *)infoFromSelection:(LCUpdaterReleaseSelection *)selection
                              installedVersion:(NSString *)installedVersion {
    NSDictionary *release = selection.releaseJSON;
    NSDictionary *asset = selection.asset;
    NSString *tag = LCSafeString(release[@"tag_name"]);
    if (tag.length == 0) {
        return nil;
    }
    LCUpdaterSelfUpdateInfo *info = [[LCUpdaterSelfUpdateInfo alloc] init];
    info.tagName = tag;
    info.version = LCStripTag(tag);
    info.notes = LCSafeString(release[@"body"]);
    info.browserDownloadURL = LCSafeURL(asset[@"browser_download_url"], nil);
    info.apiAssetURL = LCSafeURL(asset[@"url"], nil);
    info.size = LCSafeNumber(asset[@"size"]);
    NSString *digest = LCSafeString(asset[@"digest"]);
    if ([digest hasPrefix:@"sha256:"]) {
        info.assetSHA256 = [digest substringFromIndex:@"sha256:".length];
    }
    info.isNewer = installedVersion.length == 0
        ? YES
        : LCVersionIsOlder(installedVersion, nil, info.version, nil);
    return info;
}

- (void)fetchReleasesForRepo:(NSString *)repo
                    decision:(BOOL (^)(NSArray<NSDictionary *> *))decision
                  completion:(void (^)(NSArray<NSDictionary *> *, NSError *))completion {
    NSMutableArray<NSDictionary *> *accumulated = [NSMutableArray array];
    [self fetchReleasePageForRepo:repo
                             page:1
                      accumulated:accumulated
                         decision:decision
                       completion:completion];
}

- (void)fetchReleasePageForRepo:(NSString *)repo
                           page:(NSUInteger)page
                    accumulated:(NSMutableArray<NSDictionary *> *)accumulated
                       decision:(BOOL (^)(NSArray<NSDictionary *> *))decision
                     completion:(void (^)(NSArray<NSDictionary *> *, NSError *))completion {
    if (page > LCUpdaterReleaseMaxPages) {
        completion([accumulated copy], nil);
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self loadReleasePageForRepo:repo page:page completion:^(NSArray<NSDictionary *> *items, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            completion(nil, LCUpdateError(LCLocalized(@"更新失败")));
            return;
        }
        if (error) {
            completion(nil, error);
            return;
        }
        [accumulated addObjectsFromArray:items ?: @[]];
        NSArray<NSDictionary *> *snapshot = [accumulated copy];
        BOOL finished = snapshot.count < LCUpdaterReleasePageSize ||
                        page >= LCUpdaterReleaseMaxPages ||
                        (decision && decision(snapshot));
        if (finished) {
            completion(snapshot, nil);
            return;
        }
        [strongSelf fetchReleasePageForRepo:repo
                                       page:page + 1
                                accumulated:accumulated
                                   decision:decision
                                 completion:completion];
    }];
}

- (NSString *)releasePageCacheKeyForRepo:(NSString *)repo page:(NSUInteger)page {
    NSString *token = [[LCUpdaterService sharedService] gitHubToken] ?: @"";
    NSString *auth = token.length ? LCSHA256Hex(token) : @"anonymous";
    return [NSString stringWithFormat:@"%@|%lu|%@",
            repo.lowercaseString, (unsigned long)page, auth];
}

- (void)pruneReleasePageCacheLocked {
    if (_releasePageCache.count <= LCUpdaterReleasePageCacheLimit) {
        return;
    }
    NSDate *now = [NSDate date];
    NSMutableArray<NSString *> *remove = [NSMutableArray array];
    for (NSString *key in _releasePageCache) {
        NSDate *stored = _releasePageCache[key][@"date"];
        if (![stored isKindOfClass:[NSDate class]] ||
            [now timeIntervalSinceDate:stored] > LCUpdaterReleasePageCacheTTL) {
            [remove addObject:key];
        }
    }
    [_releasePageCache removeObjectsForKeys:remove];
    if (_releasePageCache.count <= LCUpdaterReleasePageCacheLimit) {
        return;
    }
    for (NSString *key in _releasePageCache.allKeys) {
        [_releasePageCache removeObjectForKey:key];
        if (_releasePageCache.count <= LCUpdaterReleasePageCacheLimit) {
            break;
        }
    }
}

- (void)loadReleasePageForRepo:(NSString *)repo
                          page:(NSUInteger)page
                    completion:(LCUpdaterReleasePageCompletion)completion {
    NSString *key = [self releasePageCacheKeyForRepo:repo page:page];
    NSArray<NSDictionary *> *cached = nil;
    BOOL isLeader = NO;
    @synchronized (self) {
        NSDictionary *entry = _releasePageCache[key];
        NSDate *stored = entry[@"date"];
        NSArray<NSDictionary *> *items = entry[@"items"];
        if ([stored isKindOfClass:[NSDate class]] &&
            [items isKindOfClass:[NSArray class]] &&
            [[NSDate date] timeIntervalSinceDate:stored] <= LCUpdaterReleasePageCacheTTL) {
            cached = items;
        } else if (entry) {
            [_releasePageCache removeObjectForKey:key];
        }
        if (!cached) {
            NSMutableArray<LCUpdaterReleasePageCompletion> *waiters = _releasePageWaiters[key];
            if (!waiters) {
                waiters = [NSMutableArray array];
                _releasePageWaiters[key] = waiters;
                isLeader = YES;
            }
            if (completion) {
                [waiters addObject:[completion copy]];
            }
        }
    }
    if (cached) {
        if (completion) {
            completion(cached, nil);
        }
        return;
    }
    if (!isLeader) {
        return;
    }

    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://api.github.com/repos/%@/releases?per_page=%lu&page=%lu",
        repo, (unsigned long)LCUpdaterReleasePageSize, (unsigned long)page]];
    __weak typeof(self) weakSelf = self;
    [self fetchJSON:url completion:^(id json, NSInteger status, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        NSMutableArray<NSDictionary *> *items = nil;
        NSError *pageError = nil;
        BOOL token = [[LCUpdaterService sharedService] gitHubToken].length > 0;
        if (error && !json) {
            pageError = error;
        } else if (status >= 400 || ![json isKindOfClass:[NSArray class]]) {
            pageError = LCUpdateError([strongSelf messageForStatus:status tokenPresent:token]);
        } else {
            items = [NSMutableArray array];
            for (id item in (NSArray *)json) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    [items addObject:(NSDictionary *)item];
                }
            }
        }
        NSArray<LCUpdaterReleasePageCompletion> *waiters = nil;
        @synchronized (strongSelf) {
            waiters = [strongSelf->_releasePageWaiters[key] copy];
            [strongSelf->_releasePageWaiters removeObjectForKey:key];
            if (items) {
                strongSelf->_releasePageCache[key] = @{
                    @"date": [NSDate date],
                    @"items": [items copy],
                };
                [strongSelf pruneReleasePageCacheLocked];
            }
        }
        NSArray<NSDictionary *> *result = items ? [items copy] : nil;
        for (LCUpdaterReleasePageCompletion waiter in waiters) {
            waiter(result, pageError);
        }
    }];
}

- (void)fetchLatestReleaseForRepo:(NSString *)repo
                        assetName:(NSString *)assetName
               preferredAssetName:(NSString *)preferredAssetName
                 installedVersion:(NSString *)installedVersion
                       completion:(void (^)(LCUpdaterSelfUpdateInfo *, NSError *))completion {
    NSString *normalized = LCNormalizeRepo(repo);
    void (^finishOnMain)(LCUpdaterSelfUpdateInfo *, NSError *) = ^(LCUpdaterSelfUpdateInfo *info, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(info, err);
            }
        });
    };
    __weak typeof(self) weakSelf = self;
    BOOL (^stopWhenStableMatch)(NSArray<NSDictionary *> *) = ^BOOL(NSArray<NSDictionary *> *releases) {
        // Do not let the single-asset fallback stop pagination: a page may
        // contain only one distinct .dylib while the tweak's preferred name
        // appears in an older Release on a later page.
        LCUpdaterReleaseSelection *selection = LCUpdaterSelectReleaseForDylib(
            releases, assetName, preferredAssetName, NO);
        return selection != nil && !selection.isPrerelease;
    };
    [self fetchReleasesForRepo:normalized decision:stopWhenStableMatch completion:^(NSArray<NSDictionary *> *releases, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            finishOnMain(nil, LCUpdateError(LCLocalized(@"更新失败")));
            return;
        }
        if (error) {
            finishOnMain(nil, error);
            return;
        }
        LCUpdaterReleaseSelection *selection = LCUpdaterSelectReleaseForDylib(
            releases ?: @[], assetName, preferredAssetName, YES);
        if (!selection) {
            NSArray<NSString *> *names = LCUpdaterDylibAssetNamesInReleases(releases ?: @[]);
            NSString *message = nil;
            if (names.count == 0) {
                message = LCLocalized(@"Release 历史中没有 .dylib 产物。");
            } else if (assetName.length) {
                message = LCLocalizedFormat(
                    @"最近 %lu 个 Release 中没有找到资源名 %@。请检查资源名或仓库。",
                    (unsigned long)(LCUpdaterReleasePageSize * LCUpdaterReleaseMaxPages),
                    assetName);
            } else if (preferredAssetName.length) {
                message = LCLocalizedFormat(
                    @"Release 历史里有多个 .dylib，且没有找到与“%@”同名的资源；请在更新源中指定资源名。",
                    preferredAssetName);
            } else {
                message = LCLocalized(@"Release 历史里有多个 .dylib，请在更新源中指定资源名。");
            }
            finishOnMain(nil, LCUpdateError(message));
            return;
        }
        LCUpdaterSelfUpdateInfo *info = [strongSelf infoFromSelection:selection
                                                    installedVersion:installedVersion];
        if (!info) {
            finishOnMain(nil, LCUpdateError(LCLocalized(@"没有找到可用的 .dylib Release。")));
            return;
        }
        finishOnMain(info, nil);
    }];
}

- (void)fetchDylibAssetNamesForRepo:(NSString *)repo
                         completion:(void (^)(NSArray<NSString *> *, NSError *))completion {
    NSString *normalized = LCNormalizeRepo(repo);
    void (^finishOnMain)(NSArray<NSString *> *, NSError *) = ^(NSArray<NSString *> *names, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(names, err);
            }
        });
    };
    [self fetchReleasesForRepo:normalized decision:nil completion:^(NSArray<NSDictionary *> *releases, NSError *error) {
        if (error) {
            finishOnMain(nil, error);
            return;
        }
        finishOnMain(LCUpdaterDylibAssetNamesInReleases(releases ?: @[]), nil);
    }];
}

- (void)installLatestWithProgress:(void (^)(int64_t, int64_t))progress
                       completion:(void (^)(BOOL, NSString *, BOOL))completion {
#if LCUPDATER_SELF_UPDATE_DISABLED
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(NO, LCLocalized(@"更新已统一由 LCStrengthen 的更新通道负责。"), NO);
        });
    }
    return;
#endif
    void (^done)(BOOL, NSString *, BOOL) = ^(BOOL ok, NSString *message, BOOL restart) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(ok, message, restart);
            }
        });
    };
    if (!LCUpdaterIsHostUI()) {
        done(NO, LCLocalized(@"请在 LiveContainer 主界面中更新插件。"), NO);
        return;
    }
    LCUpdaterSelfUpdateInfo *info = self.latestInfo;
    if (!info.isNewer || (!info.apiAssetURL && !info.browserDownloadURL)) {
        done(NO, LCLocalized(@"没有可安装的新版本。请先检查更新。"), NO);
        return;
    }
    NSString *destination = [self installedDylibPath];
    if (destination.length == 0) {
        done(NO, LCLocalized(@"未在 Documents/Tweaks 中找到 LCAppUpdater.dylib。请先通过 Tweaks 页面导入一次。"), NO);
        return;
    }
    Class utils = NSClassFromString(@"LCUtils");
    Class shared = NSClassFromString(@"LCSharedUtils");
    SEL signSel = NSSelectorFromString(@"signFilesWithZSignWithURLs:completionHandler:");
    SEL certSel = NSSelectorFromString(@"certificateData");
    SEL passSel = NSSelectorFromString(@"certificatePassword");
    BOOL canSign = utils && shared && [utils respondsToSelector:signSel] && [utils respondsToSelector:certSel] && [shared respondsToSelector:passSel];
    NSData *cert = canSign ? ((LCIdImp)objc_msgSend)(utils, certSel) : nil;
    NSString *pass = canSign ? LCSafeString(((LCIdImp)objc_msgSend)(shared, passSel)) : nil;
    BOOL readyToSign = canSign && [cert isKindOfClass:[NSData class]] && cert.length > 0 && pass.length > 0;
    if (!readyToSign) {
        done(NO, LCLocalized(@"当前 LiveContainer 没有可用的签名证书或 ZSign 接口。请先在 LC 中配置证书，再到 Tweaks 页签名。旧插件未被替换。"), NO);
        return;
    }

    NSURL *assetURL = info.apiAssetURL ?: info.browserDownloadURL;
    NSString *accept = info.apiAssetURL ? @"application/octet-stream" : @"*/*";
    NSURLRequest *request = [self requestForURL:assetURL accept:accept];
    // 1.5.7: download task (not a data task) so the UI gets real progress.
    // Same ephemeral config as _session, same redirector, so the token
    // rule is identical. The session is kept in _installSession until the
    // download finishes, then invalidated (which breaks the
    // session -> delegate -> completion-block -> session retain cycle).
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    config.HTTPAdditionalHeaders = @{@"User-Agent": [NSString stringWithFormat:@"LCAppUpdater/%@ (LiveContainer; iOS)", LCUpdaterVersion]};
    LCUpdaterInstallDownloadDelegate *delegate = [[LCUpdaterInstallDownloadDelegate alloc] init];
    delegate.redirector = _redirector;
    delegate.progress = progress;
    NSURLSession *downloadSession = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
    _installSession = downloadSession;
    __weak typeof(self) weakSelf = self;
    delegate.completion = ^(NSData *data, NSHTTPURLResponse *http, NSError *error) {
        [downloadSession finishTasksAndInvalidate];
        LCUpdaterSelfUpdate *strongSelf = weakSelf;
        if (!strongSelf) {
            done(NO, LCLocalized(@"更新失败"), NO);
            return;
        }
        strongSelf->_installSession = nil;
        if (error || http.statusCode >= 400 || data.length == 0) {
            BOOL token = [[LCUpdaterService sharedService] gitHubToken].length > 0;
            NSString *message = error.localizedDescription ?: [strongSelf messageForStatus:http.statusCode tokenPresent:token];
            done(NO, message, NO);
            return;
        }
        if (!LCUpdaterDataIsMachODylib(data)) {
            done(NO, LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。"), NO);
            return;
        }
        if (info.size && info.size.longLongValue > 0 && (int64_t)data.length != info.size.longLongValue) {
            done(NO, LCLocalized(@"下载大小与 GitHub Release 声明的不一致，已取消替换。"), NO);
            return;
        }
        NSString *payloadSHA = LCSHA256HexOfData(data);
        if (info.assetSHA256.length &&
            [payloadSHA caseInsensitiveCompare:info.assetSHA256] != NSOrderedSame) {
            done(NO, LCLocalized(@"下载内容与 GitHub Release 声明的 SHA-256 不一致，已取消替换。"), NO);
            return;
        }
        if (progress) {
            int64_t size = (int64_t)data.length;
            dispatch_async(dispatch_get_main_queue(), ^{
                progress(size, size);
            });
        }
        NSString *installedVersion = info.version;
        NSString *successMessage = LCLocalizedFormat(@"已更新到 %@ 并完成签名。请重启 LiveContainer 后生效。", installedVersion.length ? installedVersion : LCLocalized(@"新版本"));
        [strongSelf replaceAndSign:data destination:destination signer:utils signSelector:signSel successMessage:successMessage needsRestart:YES completion:^(BOOL ok, NSString *message, BOOL restart) {
            if (ok) {
                // 1.5.10: tell the Tweaks tab the plugin is now the new
                // version. The self-update replaces the dylib directly,
                // bypassing the Tweaks tab's installs, so without this the
                // tweak registry keeps the old installedVersion and the
                // Tweaks tab keeps showing the old version and prompting
                // an update for a plugin that was just updated. The SHA is
                // the downloaded payload's, not the re-signed on-disk
                // file's (see recordInstalledSource).
                [[LCUpdaterTweakManager sharedManager] recordPluginSelfUpdateToVersion:installedVersion
                                                                                 sha256:payloadSHA
                                                                            destination:destination];
            }
            done(ok, message, restart);
        }];
    };
    NSURLSessionDownloadTask *task = [downloadSession downloadTaskWithRequest:request];
    [task resume];
}

- (void)installDylibData:(NSData *)data
           toDestination:(NSString *)destination
            versionLabel:(NSString *)version
            needsRestart:(BOOL)needsRestart
              completion:(void (^)(BOOL, NSString *, BOOL))completion {
    void (^done)(BOOL, NSString *, BOOL) = ^(BOOL ok, NSString *message, BOOL restart) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(ok, message, restart);
            }
        });
    };
    if (!LCUpdaterIsHostUI()) {
        done(NO, LCLocalized(@"请在 LiveContainer 主界面中更新插件。"), NO);
        return;
    }
    if (!data.length || !LCUpdaterDataIsMachODylib(data)) {
        done(NO, LCLocalized(@"下载内容不是有效的 arm64 Mach-O 插件（可能是登录页或错误 JSON）。为避免损坏 LiveContainer，已取消替换。"), NO);
        return;
    }
    if (!destination.length || ![[NSFileManager defaultManager] fileExistsAtPath:destination]) {
        done(NO, LCLocalized(@"找不到要替换的插件文件。"), NO);
        return;
    }
    Class utils = NSClassFromString(@"LCUtils");
    Class shared = NSClassFromString(@"LCSharedUtils");
    SEL signSel = NSSelectorFromString(@"signFilesWithZSignWithURLs:completionHandler:");
    SEL certSel = NSSelectorFromString(@"certificateData");
    SEL passSel = NSSelectorFromString(@"certificatePassword");
    BOOL canSign = utils && shared && [utils respondsToSelector:signSel] && [utils respondsToSelector:certSel] && [shared respondsToSelector:passSel];
    NSData *cert = canSign ? ((LCIdImp)objc_msgSend)(utils, certSel) : nil;
    NSString *pass = canSign ? LCSafeString(((LCIdImp)objc_msgSend)(shared, passSel)) : nil;
    BOOL readyToSign = canSign && [cert isKindOfClass:[NSData class]] && cert.length > 0 && pass.length > 0;
    if (!readyToSign) {
        done(NO, LCLocalized(@"当前 LiveContainer 没有可用的签名证书或 ZSign 接口。请先在 LC 中配置证书，再到 Tweaks 页签名。旧插件未被替换。"), NO);
        return;
    }
    NSString *label = version.length ? version : LCLocalized(@"新版本");
    NSString *successMessage = needsRestart
        ? LCLocalizedFormat(@"已更新到 %@ 并完成签名。请重启 LiveContainer 后生效。", label)
        : LCLocalizedFormat(@"已更新到 %@ 并完成签名。下次启动对应 App 时生效。", label);
    [self replaceAndSign:data destination:destination signer:utils signSelector:signSel successMessage:successMessage needsRestart:needsRestart completion:done];
}

- (void)replaceAndSign:(NSData *)binary
           destination:(NSString *)destination
                signer:(Class)utils
          signSelector:(SEL)signSel
        successMessage:(NSString *)successMessage
          needsRestart:(BOOL)needsRestart
            completion:(void (^)(BOOL, NSString *, BOOL))completion {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *backup = [destination stringByAppendingFormat:@".%@.rollback", NSUUID.UUID.UUIDString];
    NSString *temporary = [destination stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
    NSError *ioError = nil;
    if (![fm copyItemAtPath:destination toPath:backup error:&ioError]) {
        completion(NO, ioError.localizedDescription ?: LCLocalized(@"无法备份当前插件，已取消更新。"), NO);
        return;
    }
    if (![binary writeToFile:temporary options:NSDataWritingAtomic error:&ioError]) {
        [fm removeItemAtPath:backup error:nil];
        [fm removeItemAtPath:temporary error:nil];
        completion(NO, ioError.localizedDescription ?: LCLocalized(@"无法写入临时文件。"), NO);
        return;
    }
    struct stat info;
    if (lstat(destination.fileSystemRepresentation, &info) == 0) {
        chmod(temporary.fileSystemRepresentation, info.st_mode & 0777);
    }
    // Same rpath patch the import path applies, before validation + rename.
    LCUpdaterTryPatchRPath(temporary);
    if (!LCUpdaterDataIsMachODylib([NSData dataWithContentsOfFile:temporary]) ||
        rename(temporary.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:temporary error:nil];
        [fm removeItemAtPath:backup error:nil];
        completion(NO, LCLocalized(@"替换插件失败，旧插件未被覆盖。"), NO);
        return;
    }

    __block BOOL finished = NO;
    void (^signedResult)(BOOL, NSError *) = ^(BOOL success, NSError *signError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) {
                return;
            }
            finished = YES;
            NSData *onDisk = [NSData dataWithContentsOfFile:destination];
            BOOL valid = success && LCUpdaterDataIsMachODylib(onDisk);
            if (valid) {
                [fm removeItemAtPath:backup error:nil];
                completion(YES, successMessage, needsRestart);
                return;
            }
            BOOL restored = rename(backup.fileSystemRepresentation, destination.fileSystemRepresentation) == 0;
            if (!restored) {
                completion(NO, LCLocalizedFormat(@"自动签名失败，且回滚未成功。备份仍在：%@", backup), NO);
                return;
            }
            [fm removeItemAtPath:backup error:nil];
            completion(NO, LCLocalizedFormat(@"自动签名失败，已恢复旧插件。%@", signError.localizedDescription ?: LCLocalized(@"请检查 LiveContainer 的签名证书。")), NO);
        });
    };
    @try {
        ((LCSignFilesImp)objc_msgSend)(utils, signSel, @[[NSURL fileURLWithPath:destination]], signedResult);
    } @catch (NSException *exception) {
        signedResult(NO, LCUpdateError(LCLocalized(@"LC 签名接口执行异常。")));
    }
}

- (BOOL)restartLiveContainer:(NSError **)error {
    if (!LCUpdaterIsHostUI()) {
        if (error) {
            *error = LCUpdateError(LCLocalized(@"仅能在 LiveContainer 主界面重启。"));
        }
        return NO;
    }
    Class shared = NSClassFromString(@"LCSharedUtils");
    SEL launcher = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (!shared || ![shared respondsToSelector:launcher]) {
        if (error) {
            *error = LCUpdateError(LCLocalized(@"当前 LiveContainer 不提供自动重启接口，请手动从多任务中划掉后再打开。"));
        }
        return NO;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:@"ui" forKey:@"selected"];
    [defaults removeObjectForKey:@"selectedContainer"];
    [defaults removeObjectForKey:@"launchAppUrlScheme"];
    [defaults setBool:NO forKey:@"LCOpenSideStore"];
    [defaults synchronize];
    BOOL accepted = NO;
    @try {
        accepted = ((LCLaunchClassicImp)objc_msgSend)(shared, launcher, NO);
    } @catch (NSException *exception) {
        accepted = NO;
    }
    if (!accepted && error) {
        *error = LCUpdateError(LCLocalized(@"未能发起自动重启，请手动关闭并重新打开 LiveContainer。"));
    }
    return accepted;
}

@end
