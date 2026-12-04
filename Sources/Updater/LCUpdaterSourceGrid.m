//
//  LCSourceGrid.m
//  LCSourceGrid - LiveContainer Sources UI Enhancer (iOS 15+, arm64)
//
//  Features:
//  - Removes LiveContainer's "too many apps in repo" truncation limit via UIKit UICollectionView
//  - Mode A (Flat): Top source pills ("All" + each repo) -> full IPA grid/cards
//  - Mode B (Two-Level): Styled Source cards/grid -> tap into repo -> full IPA grid/cards
//  - Switchable IPA layout: 3-col Grid / 4-col Grid / App Store-style List Cards
//  - Search, Sort (Default / Latest / A-Z), App Detail + Version Picker Sheet
//  - Native LiveContainer installation via livecontainer://install?url=...
//  - Floating toggle button on Sources tab (coexists cleanly with LCGridLayout on Apps tab)
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "LCUpdaterCore.h"
#import "LCUpdaterService.h"
#import "LCUpdaterUI.h"

#pragma mark - Constants & Keys

// 合并进 LCStrengthen 后换新键：独立版留下的 LCSourceGrid.enabled=YES 不再生效，
// 默认仍是关闭（源页用 LC 原生列表，走它自己的缓存）。
static NSString *const kLCSGEnabledKey       = @"LCStrengthen.sourceGrid.enabled";
static NSString *const kLCSGNavModeKey       = @"LCSourceGrid.navMode";      // 0 = Mode A (Flat), 1 = Mode B (Two-Level)
static NSString *const kLCSGLayoutModeKey    = @"LCSourceGrid.layoutMode";   // 0 = 3-col Grid, 1 = 4-col Grid, 2 = Card List
static NSString *const kLCSGSortModeKey      = @"LCSourceGrid.sortMode";     // 0 = Default, 1 = Date Desc, 2 = Name A-Z
static NSString *const kLCSGCustomSourcesKey = @"LCSourceGrid.customSources";
static NSString *const kLCSGLogFileName      = @"LCSourceGrid.log";

typedef NS_ENUM(NSInteger, LCSGNavMode) {
    LCSGNavModeFlat = 0,      // 方案 A：顶部胶囊切换源，直接看全部 IPA
    LCSGNavModeTwoLevel = 1   // 方案 B：两级结构（源卡片列表 -> 点进看全部 IPA）
};

typedef NS_ENUM(NSInteger, LCSGLayoutMode) {
    LCSGLayoutModeGrid3 = 0,  // 3 列网格
    LCSGLayoutModeGrid4 = 1,  // 4 列网格
    LCSGLayoutModeCards = 2   // 精致横排卡片
};

typedef NS_ENUM(NSInteger, LCSGSortMode) {
    LCSGSortModeDefault = 0,
    LCSGSortModeDateDesc = 1,
    LCSGSortModeNameAsc = 2
};

#pragma mark - Safe JSON & Color Helpers

static NSString *LCSGString(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return nil;
}

static NSArray *LCSGArray(id obj) {
    return [obj isKindOfClass:[NSArray class]] ? (NSArray *)obj : nil;
}

static NSDictionary *LCSGDict(id obj) {
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static long long LCSGInt64(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj longLongValue];
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj longLongValue];
    return 0;
}

static UIColor *LCSGColorFromHex(NSString *hexString) {
    if (!hexString || hexString.length == 0) return nil;
    NSString *clean = [[hexString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                       stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (clean.length == 6) {
        unsigned int rgb = 0;
        if ([[NSScanner scannerWithString:clean] scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0
                                   alpha:1.0];
        }
    }
    return nil;
}

static NSString *LCSGFormatByteSize(long long bytes) {
    if (bytes <= 0) return @"";
    double mb = (double)bytes / (1024.0 * 1024.0);
    if (mb >= 1024.0) {
        return [NSString stringWithFormat:@"%.2f GB", mb / 1024.0];
    } else if (mb >= 1.0) {
        return [NSString stringWithFormat:@"%.1f MB", mb];
    } else {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
}

static NSString *LCSGNormalizeURL(NSString *urlStr) {
    if (!urlStr) return nil;
    NSString *trimmed = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length < 8) return nil;
    if (![trimmed hasPrefix:@"http://"] && ![trimmed hasPrefix:@"https://"]) return nil;
    return trimmed;
}

static NSString *LCSGHashString(NSString *str) {
    NSUInteger h = 5381;
    const char *cstr = [str UTF8String];
    if (!cstr) return @"0";
    while (*cstr) {
        h = ((h << 5) + h) + (unsigned char)(*cstr++);
    }
    return [NSString stringWithFormat:@"%016lx", (unsigned long)h];
}

#pragma mark - Logger

static void LCSGLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[LCSourceGrid] %@", msg);

    static dispatch_queue_t logQueue;
    static NSString *logPath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.lcsourcegrid.log", DISPATCH_QUEUE_SERIAL);
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *logsDir = [paths.firstObject stringByAppendingPathComponent:@"Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logsDir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [logsDir stringByAppendingPathComponent:kLCSGLogFileName];
    });

    dispatch_async(logQueue, ^{
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [data writeToFile:logPath atomically:YES];
        }
    });
}

#pragma mark - Data Models

@interface LCSGAppVersion : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *date;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, assign) long long size;
@end

@implementation LCSGAppVersion
@end

@interface LCSGAppItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *developerName;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *versionDate;
@property (nonatomic, copy) NSString *versionDescription;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, assign) long long size;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, strong) NSArray<LCSGAppVersion *> *versions;
@end

@implementation LCSGAppItem
@end

@interface LCSGSourceRepo : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, strong) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) NSString *errorMessage;
@end

@implementation LCSGSourceRepo
@end

#pragma mark - Image Loader & Cache

@interface LCSGImageLoader : NSObject
+ (instancetype)shared;
- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage * _Nullable image, NSString *urlString))completion;
@end

@implementation LCSGImageLoader {
    NSCache<NSString *, UIImage *> *_memCache;
    NSString *_diskDir;
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray *> *_inflight;
    dispatch_queue_t _syncQueue;
}

+ (instancetype)shared {
    static LCSGImageLoader *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGImageLoader alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memCache = [[NSCache alloc] init];
        _memCache.countLimit = 400;
        _inflight = [NSMutableDictionary dictionary];
        _syncQueue = dispatch_queue_create("com.lcsourcegrid.imgcache", DISPATCH_QUEUE_SERIAL);

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _diskDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridIcons"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_diskDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage *, NSString *))completion {
    if (!urlString || urlString.length == 0) {
        if (completion) completion(nil, urlString);
        return;
    }

    UIImage *cached = [_memCache objectForKey:urlString];
    if (cached) {
        if (completion) completion(cached, urlString);
        return;
    }

    NSString *diskPath = [_diskDir stringByAppendingPathComponent:[LCSGHashString(urlString) stringByAppendingPathExtension:@"img"]];

    dispatch_async(_syncQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:diskPath]) {
            NSData *data = [NSData dataWithContentsOfFile:diskPath];
            UIImage *img = data ? [UIImage imageWithData:data] : nil;
            if (img) {
                [self->_memCache setObject:img forKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(img, urlString);
                });
                return;
            }
        }

        NSMutableArray *callbacks = self->_inflight[urlString];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            return;
        }
        callbacks = [NSMutableArray array];
        if (completion) [callbacks addObject:[completion copy]];
        self->_inflight[urlString] = callbacks;

        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) {
            NSArray *cbs = [self->_inflight[urlString] copy];
            [self->_inflight removeObjectForKey:urlString];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(UIImage *, NSString *) in cbs) cb(nil, urlString);
            });
            return;
        }

        NSURLSessionDataTask *task = [self->_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *img = nil;
            if (data.length > 0 && !error) {
                img = [UIImage imageWithData:data];
                if (img) {
                    [self->_memCache setObject:img forKey:urlString];
                    [data writeToFile:diskPath atomically:YES];
                }
            }
            dispatch_async(self->_syncQueue, ^{
                NSArray *cbs = [self->_inflight[urlString] copy];
                [self->_inflight removeObjectForKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (void (^cb)(UIImage *, NSString *) in cbs) cb(img, urlString);
                });
            });
        }];
        [task resume];
    });
}

@end

#pragma mark - Source data (bridged to LCAppUpdater's service)

// 1.5.18: LCSourceGrid's original data layer (UserDefaults scraping plus its
// own download/cache under Caches/LCSourceGridRepos) is replaced by
// LCUpdaterService. The grid now shares the same on-disk source cache as
// LiveContainer and the plugin's own pages, gets the TTL, and uses the same
// AltStore parser — one fetch, three views.

@interface LCSGSourceManager : NSObject
@property (nonatomic, strong) NSMutableArray<LCSGSourceRepo *> *repos;
@property (nonatomic, strong) NSMutableArray<NSString *> *diagnosticNotes;
+ (instancetype)shared;
- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate;
- (void)rebuildFromSnapshot:(LCUpdaterSnapshot *)snapshot;
- (void)addCustomSourceURL:(NSString *)urlString;
- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc;
@end

static NSString *LCSGISO8601(NSDate *date) {
    if (!date) {
        return @"";
    }
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [formatter stringFromDate:date] ?: @"";
}

/// GitHub tags are usually "v1.2.3"; the grid prefixes versions with "v"
/// itself, so strip the tag prefix once here.
static NSString *LCSGVersionText(NSString *raw) {
    if (raw.length > 1 && ([raw hasPrefix:@"v"] || [raw hasPrefix:@"V"])) {
        unichar second = [raw characterAtIndex:1];
        if (second >= '0' && second <= '9') {
            return [raw substringFromIndex:1];
        }
    }
    return raw ?: @"";
}

static LCSGAppVersion *LCSGVersionFromSourceVersion(LCSourceVersion *version) {
    if (!version.downloadURL) {
        return nil;
    }
    LCSGAppVersion *item = [[LCSGAppVersion alloc] init];
    item.version = LCSGVersionText(version.version);
    item.date = LCSGISO8601(version.releaseDate);
    item.downloadURL = version.downloadURL.absoluteString;
    item.localizedDescription = version.localizedDescription ?: @"";
    item.size = version.size.longLongValue;
    return item;
}

static LCSGAppItem *LCSGAppFromSourceApp(LCSourceApp *app) {
    LCSourceVersion *latest = app.latestVersion ?: app.versions.firstObject;
    if (!latest || !latest.downloadURL) {
        return nil;
    }
    LCSGAppItem *item = [[LCSGAppItem alloc] init];
    item.name = app.name ?: @"";
    item.bundleIdentifier = app.bundleIdentifier ?: @"";
    item.developerName = app.developerName ?: @"";
    item.subtitle = app.developerName.length ? app.developerName : (app.sourceName ?: @"");
    item.localizedDescription = latest.localizedDescription ?: @"";
    item.iconURL = app.iconURL.absoluteString ?: @"";
    item.version = LCSGVersionText(latest.version);
    item.versionDate = LCSGISO8601(latest.releaseDate);
    item.versionDescription = latest.localizedDescription ?: @"";
    item.downloadURL = latest.downloadURL.absoluteString;
    item.size = latest.size.longLongValue;
    item.sourceName = app.sourceName ?: @"";
    item.sourceURL = app.sourceURL.absoluteString ?: @"";
    NSMutableArray<LCSGAppVersion *> *versions = [NSMutableArray array];
    for (LCSourceVersion *version in app.versions) {
        LCSGAppVersion *mapped = LCSGVersionFromSourceVersion(version);
        if (mapped) {
            [versions addObject:mapped];
        }
    }
    item.versions = versions;
    return item;
}

static LCSGSourceRepo *LCSGRepoFromStatus(LCSourceStatus *status) {
    LCSGSourceRepo *repo = [[LCSGSourceRepo alloc] init];
    repo.url = status.url.absoluteString.length ? status.url.absoluteString : (status.gitHubFullName ?: @"");
    repo.name = status.name.length ? status.name : repo.url;
    repo.iconURL = status.apps.firstObject.iconURL.absoluteString ?: @"";
    repo.errorMessage = status.errorMessage;
    repo.isLoading = NO;
    NSMutableArray<LCSGAppItem *> *apps = [NSMutableArray array];
    for (LCSourceApp *app in status.apps) {
        LCSGAppItem *mapped = LCSGAppFromSourceApp(app);
        if (mapped) {
            [apps addObject:mapped];
        }
    }
    repo.apps = apps;
    NSString *when = status.lastRefresh ? LCSGISO8601(status.lastRefresh) : @"";
    if (when.length >= 10) {
        repo.subtitle = [NSString stringWithFormat:@"%lu 个应用 · %@", (unsigned long)apps.count, [when substringToIndex:10]];
    } else {
        repo.subtitle = [NSString stringWithFormat:@"%lu 个应用", (unsigned long)apps.count];
    }
    if (status.usedCache && status.errorMessage.length) {
        repo.subtitle = [repo.subtitle stringByAppendingString:@" · 缓存"];
    }
    return repo;
}

@implementation LCSGSourceManager

+ (instancetype)shared {
    static LCSGSourceManager *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGSourceManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _repos = [NSMutableArray array];
        _diagnosticNotes = [NSMutableArray array];
    }
    return self;
}

- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate {
    __weak typeof(self) weakSelf = self;
    void (^finish)(LCUpdaterSnapshot *) = ^(LCUpdaterSnapshot *snapshot) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf rebuildFromSnapshot:snapshot];
            if (onUpdate) {
                onUpdate();
            }
        });
    };
    if (forceNetwork) {
        [[LCUpdaterService sharedService] refreshAllWithCompletion:finish];
    } else {
        [[LCUpdaterService sharedService] refreshAllIfNeededWithCompletion:finish];
    }
}

- (void)rebuildFromSnapshot:(LCUpdaterSnapshot *)snapshot {
    [self.repos removeAllObjects];
    [self.diagnosticNotes removeAllObjects];
    for (LCSourceStatus *status in snapshot.jsonStatuses) {
        [self.repos addObject:LCSGRepoFromStatus(status)];
    }
    for (LCSourceStatus *status in snapshot.gitHubStatuses) {
        [self.repos addObject:LCSGRepoFromStatus(status)];
    }
    NSUInteger appCount = 0;
    for (LCSGSourceRepo *repo in self.repos) {
        appCount += repo.apps.count;
        if (repo.errorMessage.length) {
            [self.diagnosticNotes addObject:[NSString stringWithFormat:@"%@：%@", repo.name, repo.errorMessage]];
        }
    }
    [self.diagnosticNotes insertObject:[NSString stringWithFormat:@"%lu 个源 · %lu 个应用 · 数据时间 %@",
                                       (unsigned long)self.repos.count,
                                       (unsigned long)appCount,
                                       LCSGISO8601(snapshot.refreshedAt)]
                               atIndex:0];
}

- (void)addCustomSourceURL:(NSString *)urlString {
    NSError *error = [[LCUpdaterService sharedService] addJSONSourceURLString:urlString];
    if (error.localizedDescription.length) {
        [self.diagnosticNotes insertObject:error.localizedDescription atIndex:0];
    }
}

- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc {
    NSURL *url = LCSGNormalizeURL(downloadURL) ? [NSURL URLWithString:downloadURL] : nil;
    if (!url) {
        return;
    }
    [[LCUpdaterService sharedService] triggerInstallOfURL:url preferURLScheme:YES];
}

@end

#pragma mark - UI Cells

// 1. Top Source Filter Pill Cell (Mode A)
@interface LCSGPillCell : UICollectionViewCell
@property (nonatomic, strong) UILabel *titleLabel;
- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected;
@end

@implementation LCSGPillCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-6]
        ]];
    }
    return self;
}

- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected {
    _titleLabel.text = title;
    if (selected) {
        self.contentView.backgroundColor = [UIColor systemBlueColor];
        _titleLabel.textColor = [UIColor whiteColor];
    } else {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _titleLabel.textColor = [UIColor labelColor];
    }
}
@end

// 2. Source Repo Card Cell (Mode B Level 1)
@interface LCSGSourceCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *countBadge;
@property (nonatomic, copy) NSString *currentIconURL;
- (void)configureWithRepo:(LCSGSourceRepo *)repo;
@end

@implementation LCSGSourceCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 12;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 2;
        _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _countBadge = [[UILabel alloc] init];
        _countBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _countBadge.textColor = [UIColor systemBlueColor];
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
        _countBadge.textAlignment = NSTextAlignmentCenter;
        _countBadge.layer.cornerRadius = 11;
        _countBadge.layer.masksToBounds = YES;
        _countBadge.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_subtitleLabel];
        [self.contentView addSubview:_countBadge];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:48],
            [_iconView.heightAnchor constraintEqualToConstant:48],

            [_countBadge.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_countBadge.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_countBadge.heightAnchor constraintEqualToConstant:24],
            [_countBadge.widthAnchor constraintGreaterThanOrEqualToConstant:58],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],

            [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_subtitleLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3],
            [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-10]
        ]];
    }
    return self;
}

- (void)configureWithRepo:(LCSGSourceRepo *)repo {
    _nameLabel.text = repo.name ?: repo.url;
    if (repo.errorMessage.length > 0) {
        _subtitleLabel.text = [NSString stringWithFormat:@"加载失败: %@", repo.errorMessage];
    } else {
        _subtitleLabel.text = repo.subtitle.length > 0 ? repo.subtitle : repo.url;
    }

    if (repo.isLoading) {
        _countBadge.text = @" 加载中 ";
    } else {
        _countBadge.text = [NSString stringWithFormat:@" %lu 个 ", (unsigned long)repo.apps.count];
    }

    self.currentIconURL = repo.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"books.vertical.fill"];
    _iconView.tintColor = [UIColor systemBlueColor];

    if (repo.iconURL.length > 0) {
        NSString *targetURL = repo.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

// 3. App Grid Cell (3-col / 4-col)
@interface LCSGAppGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, copy) NSString *currentIconURL;
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppGridCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 16;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _iconView.layer.borderWidth = 0.5;
        _iconView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.3].CGColor;
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.numberOfLines = 1;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _versionLabel = [[UILabel alloc] init];
        _versionLabel.font = [UIFont systemFontOfSize:10];
        _versionLabel.textColor = [UIColor secondaryLabelColor];
        _versionLabel.textAlignment = NSTextAlignmentCenter;
        _versionLabel.numberOfLines = 1;
        _versionLabel.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_versionLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
            [_iconView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_iconView.widthAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.78],
            [_iconView.heightAnchor constraintEqualToAnchor:_iconView.widthAnchor],

            [_nameLabel.topAnchor constraintEqualToAnchor:_iconView.bottomAnchor constant:5],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2],

            [_versionLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:1],
            [_versionLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_versionLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2]
        ]];
    }
    return self;
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    _versionLabel.text = app.version.length > 0 ? [NSString stringWithFormat:@"v%@", app.version] : app.sourceName;

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = LCSGColorFromHex(app.tintColorHex) ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

// 4. App Horizontal Card Cell
@interface LCSGAppCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onInstallTap)(void);
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _metaLabel = [[UILabel alloc] init];
        _metaLabel.font = [UIFont systemFontOfSize:11];
        _metaLabel.textColor = [UIColor secondaryLabelColor];
        _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _descLabel = [[UILabel alloc] init];
        _descLabel.font = [UIFont systemFontOfSize:12];
        _descLabel.textColor = [UIColor secondaryLabelColor];
        _descLabel.numberOfLines = 1;
        _descLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _installButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_installButton setTitle:@"安装" forState:UIControlStateNormal];
        _installButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        [_installButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _installButton.backgroundColor = [UIColor systemBlueColor];
        _installButton.layer.cornerRadius = 15;
        _installButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_installButton addTarget:self action:@selector(handleInstallTap) forControlEvents:UIControlEventTouchUpInside];

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_metaLabel];
        [self.contentView addSubview:_descLabel];
        [self.contentView addSubview:_installButton];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:52],
            [_iconView.heightAnchor constraintEqualToConstant:52],

            [_installButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_installButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_installButton.widthAnchor constraintEqualToConstant:62],
            [_installButton.heightAnchor constraintEqualToConstant:30],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:10],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_installButton.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12],

            [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_metaLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],

            [_descLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_descLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_descLabel.topAnchor constraintEqualToAnchor:_metaLabel.bottomAnchor constant:2]
        ]];
    }
    return self;
}

- (void)handleInstallTap {
    if (self.onInstallTap) self.onInstallTap();
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    NSMutableArray *parts = [NSMutableArray array];
    if (app.version.length > 0) [parts addObject:app.version];
    if (app.size > 0) [parts addObject:LCSGFormatByteSize(app.size)];
    if (app.bundleIdentifier.length > 0) [parts addObject:app.bundleIdentifier];
    _metaLabel.text = [parts componentsJoinedByString:@" · "];
    _descLabel.text = app.subtitle.length > 0 ? app.subtitle : (app.localizedDescription.length > 0 ? app.localizedDescription : app.sourceName);

    UIColor *accent = LCSGColorFromHex(app.tintColorHex);
    _installButton.backgroundColor = accent ?: [UIColor systemBlueColor];
    self.contentView.backgroundColor = accent ? [accent colorWithAlphaComponent:0.12] : [UIColor secondarySystemBackgroundColor];

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = accent ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

#pragma mark - App Detail & Version Picker Sheet

@interface LCSGAppDetailViewController : UIViewController
@property (nonatomic, strong) LCSGAppItem *app;
@end

@implementation LCSGAppDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-30]
    ]];

    // Header Row
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentCenter;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 16;
    iconView.layer.masksToBounds = YES;
    iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    iconView.image = [UIImage systemImageNamed:@"app.fill"];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:68].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:68].active = YES;
    if (self.app.iconURL.length > 0) {
        [[LCSGImageLoader shared] loadImageURL:self.app.iconURL completion:^(UIImage *image, NSString *u) {
            if (image) iconView.image = image;
        }];
    }

    UIStackView *titleCol = [[UIStackView alloc] init];
    titleCol.axis = UILayoutConstraintAxisVertical;
    titleCol.spacing = 4;

    UILabel *nameLbl = [[UILabel alloc] init];
    nameLbl.text = self.app.name;
    nameLbl.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    nameLbl.numberOfLines = 2;

    UILabel *subLbl = [[UILabel alloc] init];
    subLbl.text = [NSString stringWithFormat:@"%@ · %@", self.app.developerName.length > 0 ? self.app.developerName : self.app.sourceName, self.app.bundleIdentifier];
    subLbl.font = [UIFont systemFontOfSize:12];
    subLbl.textColor = [UIColor secondaryLabelColor];
    subLbl.numberOfLines = 2;

    [titleCol addArrangedSubview:nameLbl];
    [titleCol addArrangedSubview:subLbl];

    [header addArrangedSubview:iconView];
    [header addArrangedSubview:titleCol];
    [stack addArrangedSubview:header];

    // Primary Install Button + Copy Link Button
    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *installBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *btnTitle = self.app.version.length > 0 ? [NSString stringWithFormat:@"安装 v%@", self.app.version] : @"立即安装";
    [installBtn setTitle:btnTitle forState:UIControlStateNormal];
    [installBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    installBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    installBtn.backgroundColor = LCSGColorFromHex(self.app.tintColorHex) ?: [UIColor systemBlueColor];
    installBtn.layer.cornerRadius = 12;
    [installBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [installBtn addTarget:self action:@selector(tapInstallLatest) forControlEvents:UIControlEventTouchUpInside];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyBtn setTitle:@"复制 IPA 直链" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    copyBtn.backgroundColor = [UIColor secondarySystemBackgroundColor];
    copyBtn.layer.cornerRadius = 12;
    [copyBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [copyBtn addTarget:self action:@selector(tapCopyURL) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:installBtn];
    [btnRow addArrangedSubview:copyBtn];
    [stack addArrangedSubview:btnRow];

    // Description
    NSString *descText = self.app.localizedDescription.length > 0 ? self.app.localizedDescription : self.app.subtitle;
    if (descText.length > 0) {
        UILabel *descTitle = [[UILabel alloc] init];
        descTitle.text = @"应用简介";
        descTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:descTitle];

        UILabel *descLbl = [[UILabel alloc] init];
        descLbl.text = descText;
        descLbl.font = [UIFont systemFontOfSize:14];
        descLbl.textColor = [UIColor secondaryLabelColor];
        descLbl.numberOfLines = 0;
        [stack addArrangedSubview:descLbl];
    }

    // Version History
    if (self.app.versions.count > 0) {
        UILabel *verTitle = [[UILabel alloc] init];
        verTitle.text = [NSString stringWithFormat:@"可用版本 (%lu)", (unsigned long)self.app.versions.count];
        verTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:verTitle];

        NSUInteger maxShow = MIN(self.app.versions.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < maxShow; i++) {
            LCSGAppVersion *v = self.app.versions[i];
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = [UIColor secondarySystemBackgroundColor];
            row.layer.cornerRadius = 12;
            row.translatesAutoresizingMaskIntoConstraints = NO;

            UILabel *vLbl = [[UILabel alloc] init];
            NSString *sizeStr = LCSGFormatByteSize(v.size);
            NSString *dateShort = v.date.length >= 10 ? [v.date substringToIndex:10] : (v.date ?: @"");
            vLbl.text = [NSString stringWithFormat:@"v%@  %@  %@", v.version ?: @"?", dateShort, sizeStr];
            vLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            vLbl.translatesAutoresizingMaskIntoConstraints = NO;

            UIButton *vBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [vBtn setTitle:@"安装" forState:UIControlStateNormal];
            vBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
            vBtn.tag = (NSInteger)i;
            [vBtn addTarget:self action:@selector(tapInstallVersion:) forControlEvents:UIControlEventTouchUpInside];
            vBtn.translatesAutoresizingMaskIntoConstraints = NO;

            [row addSubview:vLbl];
            [row addSubview:vBtn];
            [NSLayoutConstraint activateConstraints:@[
                [row.heightAnchor constraintEqualToConstant:44],
                [vLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
                [vLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
                [vBtn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLbl.trailingAnchor constraintLessThanOrEqualToAnchor:vBtn.leadingAnchor constant:-8]
            ]];
            [stack addArrangedSubview:row];
        }
    }
}

- (void)tapInstallLatest {
    [self dismissViewControllerAnimated:YES completion:^{
        [[LCSGSourceManager shared] installAppWithDownloadURL:self.app.downloadURL fromVC:nil];
    }];
}

- (void)tapInstallVersion:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && (NSUInteger)idx < self.app.versions.count) {
        NSString *dl = self.app.versions[(NSUInteger)idx].downloadURL;
        [self dismissViewControllerAnimated:YES completion:^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:dl fromVC:nil];
        }];
    }
}

- (void)tapCopyURL {
    [UIPasteboard generalPasteboard].string = self.app.downloadURL ?: @"";
    UIAlertController *ok = [UIAlertController alertControllerWithTitle:@"已复制" message:self.app.downloadURL preferredStyle:UIAlertControllerStyleAlert];
    [ok addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ok animated:YES completion:nil];
}

@end

#pragma mark - Main Overlay Controller

@interface LCSGOverlayViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate>
@property (nonatomic, assign) LCSGNavMode navMode;
@property (nonatomic, assign) LCSGLayoutMode layoutMode;
@property (nonatomic, assign) LCSGSortMode sortMode;
@property (nonatomic, assign) NSInteger selectedPillIndex;     // Mode A: 0 = All, 1..N = Repo[i-1]
@property (nonatomic, strong, nullable) LCSGSourceRepo *activeRepo; // Mode B Level 2
@property (nonatomic, copy) NSString *searchQuery;

@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UIButton *pluginSourcesButton;
@property (nonatomic, strong) UIButton *modeButton;
@property (nonatomic, strong) UIButton *settingsButton;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UICollectionView *pillCollectionView;
@property (nonatomic, strong) NSLayoutConstraint *pillHeightConstraint;
@property (nonatomic, strong) UICollectionView *mainCollectionView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIRefreshControl *refreshControl;

@property (nonatomic, strong) NSArray<LCSGAppItem *> *displayedApps;
@end

@implementation LCSGOverlayViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _navMode = [ud integerForKey:kLCSGNavModeKey];
        _layoutMode = [ud integerForKey:kLCSGLayoutModeKey];
        _sortMode = [ud integerForKey:kLCSGSortModeKey];
        _selectedPillIndex = 0;
        _searchQuery = @"";
        _displayedApps = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    [self setupUI];
    // 缓存优先：先用磁盘里的快照把界面画出来（离线也有内容、秒开），
    // 再按 TTL 去补拉过期的源。以前只在网络回来后才有内容，所以每次进来都是转圈。
    __weak typeof(self) weakSelf = self;
    [[LCUpdaterService sharedService] loadCachedSnapshotWithCompletion:^(LCUpdaterSnapshot *snapshot) {
        if (!snapshot) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            LCSGOverlayViewController *self_ = weakSelf;
            if (!self_) return;
            [[LCSGSourceManager shared] rebuildFromSnapshot:snapshot];
            [self_ rebuildDisplayedApps];
        });
    }];
    [self reloadSourcesForce:NO];
}

- (void)setupUI {
    // Top Header Bar
    _topBar = [[UIView alloc] init];
    _topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_topBar];

    _backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_backButton setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    [_backButton setTitle:@" 源" forState:UIControlStateNormal];
    _backButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_backButton addTarget:self action:@selector(tapBack) forControlEvents:UIControlEventTouchUpInside];
    _backButton.hidden = YES;
    _backButton.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"源 · 全部 IPA";
    _titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_refreshButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
    [_refreshButton addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventTouchUpInside];
    _refreshButton.translatesAutoresizingMaskIntoConstraints = NO;

    // 1.5.20: opens the plugin's main interface (Updates tab) — updates,
    // installed apps, sources, tweaks and settings — instead of relying on
    // the long-press tab-bar gesture.
    _pluginSourcesButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pluginSourcesButton setImage:[UIImage systemImageNamed:@"arrow.down.circle"] forState:UIControlStateNormal];
    _pluginSourcesButton.accessibilityLabel = @"管理与更新";
    [_pluginSourcesButton addTarget:self action:@selector(tapPluginSources) forControlEvents:UIControlEventTouchUpInside];
    _pluginSourcesButton.translatesAutoresizingMaskIntoConstraints = NO;

    _modeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_modeButton setImage:[UIImage systemImageNamed:@"square.grid.2x2"] forState:UIControlStateNormal];
    [_modeButton addTarget:self action:@selector(tapCycleLayout) forControlEvents:UIControlEventTouchUpInside];
    _modeButton.translatesAutoresizingMaskIntoConstraints = NO;

    _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_settingsButton setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    [_settingsButton addTarget:self action:@selector(tapSettings) forControlEvents:UIControlEventTouchUpInside];
    _settingsButton.translatesAutoresizingMaskIntoConstraints = NO;

    [_topBar addSubview:_backButton];
    [_topBar addSubview:_titleLabel];
    [_topBar addSubview:_refreshButton];
    [_topBar addSubview:_pluginSourcesButton];
    [_topBar addSubview:_modeButton];
    [_topBar addSubview:_settingsButton];

    // Search Bar
    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"搜索全部源中的 IPA 名称 / Bundle ID";
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.delegate = self;
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_searchBar];

    // Top Source Pills (Mode A)
    UICollectionViewFlowLayout *pillLayout = [[UICollectionViewFlowLayout alloc] init];
    pillLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    pillLayout.minimumInteritemSpacing = 8;
    pillLayout.sectionInset = UIEdgeInsetsMake(0, 14, 0, 14);

    _pillCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:pillLayout];
    _pillCollectionView.backgroundColor = [UIColor clearColor];
    _pillCollectionView.showsHorizontalScrollIndicator = NO;
    _pillCollectionView.dataSource = self;
    _pillCollectionView.delegate = self;
    [_pillCollectionView registerClass:[LCSGPillCell class] forCellWithReuseIdentifier:@"PillCell"];
    _pillCollectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pillCollectionView];

    // Main Collection View
    UICollectionViewFlowLayout *mainLayout = [[UICollectionViewFlowLayout alloc] init];
    mainLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
    mainLayout.minimumInteritemSpacing = 10;
    mainLayout.minimumLineSpacing = 12;
    mainLayout.sectionInset = UIEdgeInsetsMake(10, 14, 110, 14);

    _mainCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:mainLayout];
    _mainCollectionView.backgroundColor = [UIColor clearColor];
    _mainCollectionView.alwaysBounceVertical = YES;
    _mainCollectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _mainCollectionView.dataSource = self;
    _mainCollectionView.delegate = self;
    [_mainCollectionView registerClass:[LCSGSourceCardCell class] forCellWithReuseIdentifier:@"SourceCardCell"];
    [_mainCollectionView registerClass:[LCSGAppGridCell class] forCellWithReuseIdentifier:@"AppGridCell"];
    [_mainCollectionView registerClass:[LCSGAppCardCell class] forCellWithReuseIdentifier:@"AppCardCell"];
    _mainCollectionView.translatesAutoresizingMaskIntoConstraints = NO;

    _refreshControl = [[UIRefreshControl alloc] init];
    [_refreshControl addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventValueChanged];
    _mainCollectionView.refreshControl = _refreshControl;

    [self.view addSubview:_mainCollectionView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.font = [UIFont systemFontOfSize:14];
    _emptyLabel.textColor = [UIColor secondaryLabelColor];
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyLabel];

    _pillHeightConstraint = [_pillCollectionView.heightAnchor constraintEqualToConstant:40];

    [NSLayoutConstraint activateConstraints:@[
        [_topBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4],
        [_topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [_topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [_topBar.heightAnchor constraintEqualToConstant:40],

        [_backButton.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor],
        [_backButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor constant:2],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_pluginSourcesButton.leadingAnchor constant:-8],

        [_settingsButton.trailingAnchor constraintEqualToAnchor:_topBar.trailingAnchor],
        [_settingsButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_settingsButton.widthAnchor constraintEqualToConstant:34],

        [_modeButton.trailingAnchor constraintEqualToAnchor:_settingsButton.leadingAnchor constant:-6],
        [_modeButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_modeButton.widthAnchor constraintEqualToConstant:34],

        [_refreshButton.trailingAnchor constraintEqualToAnchor:_modeButton.leadingAnchor constant:-6],
        [_refreshButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_refreshButton.widthAnchor constraintEqualToConstant:34],

        [_pluginSourcesButton.trailingAnchor constraintEqualToAnchor:_refreshButton.leadingAnchor constant:-6],
        [_pluginSourcesButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_pluginSourcesButton.widthAnchor constraintEqualToConstant:34],

        [_searchBar.topAnchor constraintEqualToAnchor:_topBar.bottomAnchor constant:2],
        [_searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:6],
        [_searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-6],
        [_searchBar.heightAnchor constraintEqualToConstant:44],

        [_pillCollectionView.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor constant:2],
        [_pillCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_pillCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        _pillHeightConstraint,

        [_mainCollectionView.topAnchor constraintEqualToAnchor:_pillCollectionView.bottomAnchor constant:4],
        [_mainCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_mainCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_mainCollectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:_mainCollectionView.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:_mainCollectionView.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32]
    ]];

    [self updateChromeState];
}

- (BOOL)isShowingSourceList {
    return (self.navMode == LCSGNavModeTwoLevel && self.activeRepo == nil && self.searchQuery.length == 0);
}

- (void)updateChromeState {
    BOOL showPills = (self.navMode == LCSGNavModeFlat);
    _pillHeightConstraint.constant = showPills ? 40 : 0;
    _pillCollectionView.hidden = !showPills;

    BOOL showBack = (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil);
    _backButton.hidden = !showBack;
    _titleLabel.hidden = showBack;

    NSString *layoutIcon = @"square.grid.2x2";
    if (self.layoutMode == LCSGLayoutModeGrid4) layoutIcon = @"square.grid.3x3";
    else if (self.layoutMode == LCSGLayoutModeCards) layoutIcon = @"list.bullet.rectangle";
    [_modeButton setImage:[UIImage systemImageNamed:layoutIcon] forState:UIControlStateNormal];

    if (showBack) {
        [_backButton setTitle:[NSString stringWithFormat:@" %@ (%lu)", self.activeRepo.name, (unsigned long)self.displayedApps.count] forState:UIControlStateNormal];
    } else if ([self isShowingSourceList]) {
        _titleLabel.text = [NSString stringWithFormat:@"订阅源 (%lu)", (unsigned long)[LCSGSourceManager shared].repos.count];
    } else {
        _titleLabel.text = [NSString stringWithFormat:@"源 · 共 %lu 个 IPA", (unsigned long)self.displayedApps.count];
    }
}

- (void)rebuildDisplayedApps {
    NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray array];

    if (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil) {
        [result addObjectsFromArray:self.activeRepo.apps ?: @[]];
    } else if (self.navMode == LCSGNavModeFlat) {
        if (self.selectedPillIndex <= 0 || (NSUInteger)(self.selectedPillIndex - 1) >= repos.count) {
            for (LCSGSourceRepo *r in repos) {
                [result addObjectsFromArray:r.apps ?: @[]];
            }
        } else {
            LCSGSourceRepo *r = repos[(NSUInteger)(self.selectedPillIndex - 1)];
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    } else if (self.searchQuery.length > 0) {
        // Two-level mode with active search searches across ALL repos
        for (LCSGSourceRepo *r in repos) {
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    }

    // Search Filter
    if (self.searchQuery.length > 0) {
        NSString *q = self.searchQuery.lowercaseString;
        NSMutableArray<LCSGAppItem *> *filtered = [NSMutableArray array];
        for (LCSGAppItem *app in result) {
            if ([app.name.lowercaseString containsString:q] ||
                [app.bundleIdentifier.lowercaseString containsString:q] ||
                [app.subtitle.lowercaseString containsString:q] ||
                [app.sourceName.lowercaseString containsString:q]) {
                [filtered addObject:app];
            }
        }
        result = filtered;
    }

    // Sort
    if (self.sortMode == LCSGSortModeNameAsc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            return [a.name localizedCaseInsensitiveCompare:b.name];
        }];
    } else if (self.sortMode == LCSGSortModeDateDesc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            NSString *da = a.versionDate ?: @"";
            NSString *db = b.versionDate ?: @"";
            return [db compare:da];
        }];
    }

    self.displayedApps = result;
    [self updateChromeState];

    if (repos.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = @"未自动检测到订阅源\n\n点击右上角设置按钮可「手动导入源链接」\n或查看「诊断信息」";
    } else if (![self isShowingSourceList] && self.displayedApps.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = self.searchQuery.length > 0 ? @"没有匹配的 IPA" : @"正在拉取订阅源或该源为空";
    } else {
        _emptyLabel.hidden = YES;
    }

    [_pillCollectionView reloadData];
    [_mainCollectionView reloadData];
}

- (void)reloadSourcesForce:(BOOL)force {
    __weak typeof(self) weakSelf = self;
    [[LCSGSourceManager shared] reloadAllSourcesForceNetwork:force onUpdate:^{
        [weakSelf.refreshControl endRefreshing];
        [weakSelf rebuildDisplayedApps];
    }];
}

#pragma mark - Actions

- (void)tapBack {
    self.activeRepo = nil;
    [self rebuildDisplayedApps];
}

- (void)tapRefresh {
    [self reloadSourcesForce:YES];
}

- (void)tapPluginSources {
    [[LCUpdaterUI sharedUI] presentManager];
}

- (void)tapCycleLayout {
    self.layoutMode = (self.layoutMode + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:self.layoutMode forKey:kLCSGLayoutModeKey];
    [self updateChromeState];
    [_mainCollectionView reloadData];
}

- (void)tapSettings {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"源视图设置 (LCSourceGrid)"
                                                                   message:@"支持一级平铺与两级进入自由切换，全量展示无截断"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    NSString *navA = (self.navMode == LCSGNavModeFlat) ? @"✓ 方案 A：顶部胶囊平铺（全部源 + 单源）" : @"方案 A：顶部胶囊平铺（全部源 + 单源）";
    NSString *navB = (self.navMode == LCSGNavModeTwoLevel) ? @"✓ 方案 B：两级进入（源卡片 -> 全部 IPA）" : @"方案 B：两级进入（源卡片 -> 全部 IPA）";

    [sheet addAction:[UIAlertAction actionWithTitle:navA style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeFlat;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:navB style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeTwoLevel;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];

    NSString *sortTitle = @"排序：默认顺序";
    if (self.sortMode == LCSGSortModeDateDesc) sortTitle = @"排序：最近更新优先";
    else if (self.sortMode == LCSGSortModeNameAsc) sortTitle = @"排序：按名称 A-Z";
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"切换%@", sortTitle] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.sortMode = (self.sortMode + 1) % 3;
        [[NSUserDefaults standardUserDefaults] setInteger:self.sortMode forKey:kLCSGSortModeKey];
        [self rebuildDisplayedApps];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"手动添加 / 导入源链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentAddSourceAlert];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"查看源发现诊断信息" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *diag = [[LCSGSourceManager shared].diagnosticNotes componentsJoinedByString:@"\n"];
        if (diag.length == 0) diag = @"未发现匹配的 UserDefaults 键或本地 JSON 文件。";
        UIAlertController *dAlert = [UIAlertController alertControllerWithTitle:@"诊断信息" message:diag preferredStyle:UIAlertControllerStyleAlert];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            [UIPasteboard generalPasteboard].string = diag;
        }]];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:dAlert animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentAddSourceAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加订阅源 URL"
                                                                   message:@"输入 AltStore / SideStore 源 JSON 链接（支持粘贴）"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        NSString *clip = [UIPasteboard generalPasteboard].string;
        if (LCSGNormalizeURL(clip)) tf.text = clip;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加并刷新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url = alert.textFields.firstObject.text;
        if (LCSGNormalizeURL(url)) {
            [[LCSGSourceManager shared] addCustomSourceURL:url];
            [self reloadSourcesForce:YES];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchQuery = searchText ?: @"";
    [self rebuildDisplayedApps];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UICollectionViewDataSource & Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    if (collectionView == _pillCollectionView) {
        return (NSInteger)[LCSGSourceManager shared].repos.count + 1;
    }
    if ([self isShowingSourceList]) {
        return (NSInteger)[LCSGSourceManager shared].repos.count;
    }
    return (NSInteger)self.displayedApps.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        LCSGPillCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"PillCell" forIndexPath:indexPath];
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            [cell configureWithTitle:[NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total] selected:(self.selectedPillIndex == 0)];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            NSString *t = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
            [cell configureWithTitle:t selected:(self.selectedPillIndex == indexPath.item)];
        }
        return cell;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"SourceCardCell" forIndexPath:indexPath];
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        [cell configureWithRepo:repo];
        return cell;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    if (self.layoutMode == LCSGLayoutModeCards) {
        LCSGAppCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppCardCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        __weak typeof(self) weakSelf = self;
        cell.onInstallTap = ^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:app.downloadURL fromVC:weakSelf];
        };
        return cell;
    } else {
        LCSGAppGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppGridCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        return cell;
    }
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        NSString *title = @"";
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            title = [NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            title = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
        }
        CGSize textSize = [title sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]}];
        return CGSizeMake(ceil(textSize.width) + 28.0, 32.0);
    }

    CGFloat width = collectionView.bounds.size.width - 28.0;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width - 28.0;

    if ([self isShowingSourceList]) {
        return CGSizeMake(width, 76);
    }
    if (self.layoutMode == LCSGLayoutModeCards) {
        return CGSizeMake(width, 78);
    }
    NSInteger cols = (self.layoutMode == LCSGLayoutModeGrid4) ? 4 : 3;
    CGFloat spacing = 10.0 * (cols - 1);
    CGFloat itemW = floor((width - spacing) / cols);
    CGFloat itemH = itemW * 0.78 + 42.0;
    return CGSizeMake(itemW, itemH);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        self.selectedPillIndex = indexPath.item;
        [self rebuildDisplayedApps];
        [collectionView scrollToItemAtIndexPath:indexPath atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally animated:YES];
        return;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        self.activeRepo = repo;
        [self rebuildDisplayedApps];
        return;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    LCSGAppDetailViewController *detail = [[LCSGAppDetailViewController alloc] init];
    detail.app = app;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = detail.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:detail animated:YES completion:nil];
}

@end

#pragma mark - Host Tab Observer & Floating Switcher

@interface LCSGHostCoordinator : NSObject
@property (nonatomic, weak) UITabBarController *tabBarController;
@property (nonatomic, strong) LCSGOverlayViewController *overlayVC;
@property (nonatomic, strong) UIButton *floatingToggleButton;
@property (nonatomic, assign) BOOL overlayActive;
+ (instancetype)shared;
- (void)start;
@end

@implementation LCSGHostCoordinator {
    NSTimer *_pollTimer;
}

+ (instancetype)shared {
    static LCSGHostCoordinator *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGHostCoordinator alloc] init];
    });
    return inst;
}

- (void)start {
    // 1.5.18: the grid is the sources page by default; the floating button
    // switches back to LiveContainer's own list. An explicit "off" (from a
    // previous toggle) is still respected.
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // LCStrengthen 合并：源页网格默认关闭，可在设置里打开。
    self.overlayActive = [defaults objectForKey:kLCSGEnabledKey] ? [defaults boolForKey:kLCSGEnabledKey] : NO;
    LCSGLog(@"Coordinator starting (initial overlayActive=%d)", self.overlayActive);

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                            target:self
                                                          selector:@selector(tick)
                                                          userInfo:nil
                                                           repeats:YES];
    });
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (UITabBarController *)findTabBarControllerFrom:(UIViewController *)vc {
    if (!vc) return nil;
    // Never treat one of our own sheets (the five-tab manager) as the host.
    if ([vc.restorationIdentifier isEqualToString:@"LCUpdaterRoot"]) return nil;
    if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
    for (UIViewController *child in vc.childViewControllers) {
        UITabBarController *found = [self findTabBarControllerFrom:child];
        if (found) return found;
    }
    return nil;
}

- (BOOL)isOnSourcesTab:(UITabBarController *)tbc {
    if (!tbc) return NO;
    NSString *title = (tbc.tabBar.selectedItem.title ?: tbc.selectedViewController.tabBarItem.title ?: @"").lowercaseString;
    if ([title isEqualToString:@"源"] || [title isEqualToString:@"sources"] || [title isEqualToString:@"repos"]) {
        return YES;
    }
    // LiveContainer 3.8.x has 4 tabs: 0=源, 1=App, 2=模块, 3=设置
    if (tbc.viewControllers.count >= 4 && tbc.selectedIndex == 0) {
        return YES;
    }
    return NO;
}

- (void)ensureFloatingButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.floatingToggleButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor systemBlueColor];
        btn.tintColor = [UIColor whiteColor];
        btn.layer.cornerRadius = 24;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.25;
        btn.layer.shadowOffset = CGSizeMake(0, 3);
        btn.layer.shadowRadius = 6;
        [btn addTarget:self action:@selector(toggleOverlay) forControlEvents:UIControlEventTouchUpInside];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        self.floatingToggleButton = btn;
    }
    if (self.floatingToggleButton.superview != window) {
        [self.floatingToggleButton removeFromSuperview];
        [window addSubview:self.floatingToggleButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.floatingToggleButton.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-18],
            [self.floatingToggleButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-68],
            [self.floatingToggleButton.widthAnchor constraintEqualToConstant:48],
            [self.floatingToggleButton.heightAnchor constraintEqualToConstant:48]
        ]];
    }
    NSString *iconName = self.overlayActive ? @"list.bullet" : @"square.grid.2x2.fill";
    [self.floatingToggleButton setImage:[UIImage systemImageNamed:iconName] forState:UIControlStateNormal];
    [window bringSubviewToFront:self.floatingToggleButton];
}

- (void)mountOverlayOnTabBarController:(UITabBarController *)tbc {
    UIViewController *targetVC = tbc.selectedViewController;
    if (!targetVC) return;

    if (!self.overlayVC) {
        self.overlayVC = [[LCSGOverlayViewController alloc] init];
    }

    if (self.overlayVC.parentViewController != targetVC) {
        [self.overlayVC willMoveToParentViewController:nil];
        [self.overlayVC.view removeFromSuperview];
        [self.overlayVC removeFromParentViewController];

        [targetVC addChildViewController:self.overlayVC];
        self.overlayVC.view.frame = targetVC.view.bounds;
        self.overlayVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [targetVC.view addSubview:self.overlayVC.view];
        [self.overlayVC didMoveToParentViewController:targetVC];
    }
    self.overlayVC.view.hidden = NO;
    [targetVC.view bringSubviewToFront:self.overlayVC.view];
}

- (void)hideOverlay {
    if (self.overlayVC) {
        self.overlayVC.view.hidden = YES;
    }
}

- (void)toggleOverlay {
    self.overlayActive = !self.overlayActive;
    [[NSUserDefaults standardUserDefaults] setBool:self.overlayActive forKey:kLCSGEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    [self tick];
}

- (void)tick {
    // Inside a guest app the host UI is gone; keep our overlay and button off.
    if (!LCUpdaterIsHostUI()) {
        [self hideOverlay];
        self.floatingToggleButton.hidden = YES;
        return;
    }
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    UITabBarController *tbc = self.tabBarController;
    if (!tbc || tbc.view.window != window) {
        tbc = [self findTabBarControllerFrom:window.rootViewController];
        self.tabBarController = tbc;
    }
    if (!tbc) return;

    BOOL onSources = [self isOnSourcesTab:tbc];
    BOOL hasModal = (tbc.presentedViewController != nil || self.overlayVC.presentedViewController != nil);

    [self ensureFloatingButtonInWindow:window];
    self.floatingToggleButton.hidden = (!onSources || hasModal);

    if (onSources && self.overlayActive) {
        [self mountOverlayOnTabBarController:tbc];
    } else {
        [self hideOverlay];
    }
}

@end

#pragma mark - Entry Point

__attribute__((constructor))
static void LCSGInit(void) {
    @autoreleasepool {
        // Same host gate as the rest of the plugin (guest app / LiveProcess
        // / SideStore are all excluded).
        if (!LCUpdaterIsHostUI()) {
            return;
        }
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        LCSGLog(@"Loaded inside LiveContainer %@ (%@)",
                info[@"CFBundleShortVersionString"] ?: @"?",
                info[@"CFBundleVersion"] ?: @"?");
        [[LCSGHostCoordinator shared] start];
    }
}
