// LCAppUpdater — data models and defensive parsing helpers.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterModel.h"
#import "LCUpdaterLocalization.h"
#import <CommonCrypto/CommonDigest.h>

NSString * const LCUpdaterVersion = @"1.5.20";
NSString * const LCUpdaterJSONSourceDefaultsKey = @"LCAltStoreSourceURLs";
NSString * const LCUpdaterGitHubReposDefaultsKey = @"LCAppUpdaterGitHubRepos";
NSString * const LCUpdaterAppBindingsDefaultsKey = @"LCAppUpdaterAppBindings";
NSString * const LCUpdaterGitHubTokenDefaultsKey = @"LCAppUpdaterGitHubToken";
NSString * const LCUpdaterGitHubAccountDefaultsKey = @"LCAppUpdaterGitHubAccount";
NSString * const LCUpdaterInstallNotificationName = @"InstallAppNotification";
NSString * const LCUpdaterJSONCacheDirectoryName = @"AltStoreSourceCache";

NSString *LCSafeString(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        return (NSString *)value;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return nil;
}

NSArray *LCSafeArray(id value) {
    return [value isKindOfClass:[NSArray class]] ? (NSArray *)value : nil;
}

NSDictionary *LCSafeDictionary(id value) {
    return [value isKindOfClass:[NSDictionary class]] ? (NSDictionary *)value : nil;
}

NSNumber *LCSafeNumber(id value) {
    if ([value isKindOfClass:[NSNumber class]]) {
        return (NSNumber *)value;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSScanner *scanner = [NSScanner scannerWithString:(NSString *)value];
        double d = 0;
        if ([scanner scanDouble:&d] && scanner.atEnd) {
            return @(d);
        }
    }
    return nil;
}

NSDate *LCSafeDate(id value) {
    if ([value isKindOfClass:[NSDate class]]) {
        return (NSDate *)value;
    }
    NSString *text = LCSafeString(value);
    if (text.length == 0) {
        return nil;
    }
    static NSISO8601DateFormatter *iso;
    static NSDateFormatter *shortFmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        shortFmt = [[NSDateFormatter alloc] init];
        shortFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        shortFmt.dateFormat = @"yyyy-MM-dd";
    });
    NSDate *date = [iso dateFromString:text];
    if (date) {
        return date;
    }
    // GitHub uses fractional seconds sometimes; try with fractional seconds.
    static NSISO8601DateFormatter *isoFrac;
    static dispatch_once_t onceFrac;
    dispatch_once(&onceFrac, ^{
        isoFrac = [[NSISO8601DateFormatter alloc] init];
        isoFrac.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    date = [isoFrac dateFromString:text];
    if (date) {
        return date;
    }
    return [shortFmt dateFromString:text];
}

NSURL *LCSafeURL(id value, NSURL *baseURL) {
    NSString *text = LCSafeString(value);
    if (text.length == 0) {
        return nil;
    }
    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        return nil;
    }
    NSURL *url = [NSURL URLWithString:text];
    if (url.scheme.length > 0) {
        return url;
    }
    if (baseURL) {
        return [NSURL URLWithString:text relativeToURL:baseURL].absoluteURL;
    }
    return nil;
}

NSString *LCSHA256HexOfData(NSData *data) {
    if (!data) {
        data = [NSData data];
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

NSString *LCSHA256Hex(NSString *string) {
    if (!string) {
        string = @"";
    }
    return LCSHA256HexOfData([string dataUsingEncoding:NSUTF8StringEncoding]);
}

static void LCParseVersion(NSString *raw, NSMutableArray<NSNumber *> **outNums, NSString **outSuffix) {
    *outNums = [NSMutableArray array];
    *outSuffix = @"";
    NSString *text = [LCSafeString(raw) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        return;
    }
    if ([text.lowercaseString hasPrefix:@"v"] && text.length > 1) {
        unichar c = [text characterAtIndex:1];
        if (c >= '0' && c <= '9') {
            text = [text substringFromIndex:1];
        }
    }
    NSMutableString *suffix = [NSMutableString string];
    NSUInteger i = 0;
    NSUInteger len = text.length;
    while (i < len) {
        unichar ch = [text characterAtIndex:i];
        if (ch >= '0' && ch <= '9') {
            NSUInteger start = i;
            while (i < len) {
                unichar d = [text characterAtIndex:i];
                if (d < '0' || d > '9') {
                    break;
                }
                i++;
            }
            long long value = [[text substringWithRange:NSMakeRange(start, i - start)] longLongValue];
            [*outNums addObject:@(value)];
            if (i < len && [text characterAtIndex:i] == '.') {
                i++;
                continue;
            }
            break;
        } else {
            break;
        }
    }
    if (i < len) {
        NSString *rest = [[text substringFromIndex:i] stringByTrimmingCharactersInSet:
                          [NSCharacterSet characterSetWithCharactersInString:@".-+_ "]];
        if (rest.length) {
            [suffix appendString:rest.lowercaseString];
        }
    }
    *outSuffix = [suffix copy];
}

NSComparisonResult LCCompareVersions(NSString *a, NSString *aBuild, NSString *b, NSString *bBuild) {
    NSMutableArray<NSNumber *> *an = nil;
    NSMutableArray<NSNumber *> *bn = nil;
    NSString *as = nil;
    NSString *bs = nil;
    LCParseVersion(a, &an, &as);
    LCParseVersion(b, &bn, &bs);
    NSUInteger count = MAX(an.count, bn.count);
    for (NSUInteger i = 0; i < count; i++) {
        long long av = i < an.count ? an[i].longLongValue : 0;
        long long bv = i < bn.count ? bn[i].longLongValue : 0;
        if (av < bv) {
            return NSOrderedAscending;
        }
        if (av > bv) {
            return NSOrderedDescending;
        }
    }
    // Equal numeric core: a pre-release suffix is older than a clean release.
    BOOL aPre = as.length > 0;
    BOOL bPre = bs.length > 0;
    if (aPre != bPre) {
        return aPre ? NSOrderedAscending : NSOrderedDescending;
    }
    if (aPre && bPre) {
        NSComparisonResult suffix = [as compare:bs];
        if (suffix != NSOrderedSame) {
            return suffix;
        }
    }
    if (LCSafeString(aBuild).length || LCSafeString(bBuild).length) {
        NSMutableArray<NSNumber *> *abn = nil;
        NSMutableArray<NSNumber *> *bbn = nil;
        NSString *absuf = nil;
        NSString *bbsuf = nil;
        LCParseVersion(aBuild, &abn, &absuf);
        LCParseVersion(bBuild, &bbn, &bbsuf);
        if (abn.count || bbn.count) {
            NSUInteger bcount = MAX(abn.count, bbn.count);
            for (NSUInteger i = 0; i < bcount; i++) {
                long long av = i < abn.count ? abn[i].longLongValue : 0;
                long long bv = i < bbn.count ? bbn[i].longLongValue : 0;
                if (av < bv) {
                    return NSOrderedAscending;
                }
                if (av > bv) {
                    return NSOrderedDescending;
                }
            }
        } else {
            NSString *ab = LCSafeString(aBuild) ?: @"";
            NSString *bb = LCSafeString(bBuild) ?: @"";
            NSComparisonResult build = [ab compare:bb options:NSNumericSearch];
            if (build != NSOrderedSame) {
                return build;
            }
        }
    }
    return NSOrderedSame;
}

BOOL LCVersionsAreComparable(NSString *a, NSString *b) {
    NSMutableArray<NSNumber *> *an = nil;
    NSMutableArray<NSNumber *> *bn = nil;
    NSString *as = nil;
    NSString *bs = nil;
    LCParseVersion(a, &an, &as);
    LCParseVersion(b, &bn, &bs);
    return an.count > 0 && bn.count > 0;
}

BOOL LCVersionIsOlder(NSString *installed, NSString *installedBuild, NSString *latest, NSString *latestBuild) {
    if (LCSafeString(latest).length == 0) {
        return NO;
    }
    if (LCSafeString(installed).length == 0) {
        return YES;
    }
    if (!LCVersionsAreComparable(installed, latest)) {
        // Fall through to a conservative string compare so "nightly" vs "nightly" is not an update.
        NSString *ia = [LCSafeString(installed) lowercaseString] ?: @"";
        NSString *lb = [LCSafeString(latest) lowercaseString] ?: @"";
        if ([ia isEqualToString:lb]) {
            NSString *ib = LCSafeString(installedBuild) ?: @"";
            NSString *lbb = LCSafeString(latestBuild) ?: @"";
            return ib.length && lbb.length ? ![ib isEqualToString:lbb] && [ib compare:lbb options:NSNumericSearch] == NSOrderedAscending : NO;
        }
        return NO;
    }
    return LCCompareVersions(installed, installedBuild, latest, latestBuild) == NSOrderedAscending;
}

@implementation LCInstalledApp
- (NSString *)secondaryLabel {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (self.bundleIdentifier.length) {
        [parts addObject:self.bundleIdentifier];
    }
    if (self.folderName.length) {
        [parts addObject:self.folderName];
    }
    if (self.remark.length) {
        [parts addObject:self.remark];
    }
    if (self.isShared) {
        [parts addObject:LCLocalized(@"共享")];
    }
    if (self.isHidden) {
        [parts addObject:LCLocalized(@"已隐藏")];
    }
    if (self.isLocked) {
        [parts addObject:LCLocalized(@"已锁定")];
    }
    return [parts componentsJoinedByString:@" · "];
}
@end

@implementation LCSourceVersion
- (NSString *)displayVersion {
    NSMutableString *text = [NSMutableString stringWithString:self.version.length ? self.version : @"?"];
    if (self.buildVersion.length) {
        [text appendFormat:@" (%@)", self.buildVersion];
    }
    if (self.assetName.length) {
        [text appendFormat:@" · %@", self.assetName];
    }
    if (self.prerelease) {
        [text appendString:LCLocalized(@" · 预发布")];
    }
    return text;
}
- (BOOL)matchesInstalled:(LCInstalledApp *)app {
    if (!app) {
        return NO;
    }
    NSString *iv = LCSafeString(app.version) ?: @"";
    NSString *sv = LCSafeString(self.version) ?: @"";
    if (iv.length == 0 || sv.length == 0) {
        return NO;
    }
    if (LCCompareVersions(iv, app.buildVersion, sv, self.buildVersion) == NSOrderedSame) {
        return YES;
    }
    // Tag-style equality: "v3.8.0" vs "3.8.0"
    NSString *ia = iv.lowercaseString;
    NSString *sb = sv.lowercaseString;
    if ([ia hasPrefix:@"v"]) {
        ia = [ia substringFromIndex:1];
    }
    if ([sb hasPrefix:@"v"]) {
        sb = [sb substringFromIndex:1];
    }
    return [ia isEqualToString:sb] &&
        ((LCSafeString(app.buildVersion).length == 0 && LCSafeString(self.buildVersion).length == 0) ||
         [LCSafeString(app.buildVersion) isEqualToString:LCSafeString(self.buildVersion)]);
}
@end

@implementation LCSourceApp
- (instancetype)init {
    self = [super init];
    if (self) {
        _versions = @[];
    }
    return self;
}
@end

@implementation LCAppUpdateMatch
@end

@implementation LCSourceStatus
- (instancetype)init {
    self = [super init];
    if (self) {
        _apps = @[];
    }
    return self;
}
@end

@implementation LCGitHubRepo
- (NSString *)fullName {
    return [NSString stringWithFormat:@"%@/%@", self.owner ?: @"", self.repo ?: @""];
}
- (NSURL *)pageURL {
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://github.com/%@/%@", self.owner, self.repo]];
}
- (NSDictionary *)dictionaryValue {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    if (self.owner.length) {
        dict[@"owner"] = self.owner;
    }
    if (self.repo.length) {
        dict[@"repo"] = self.repo;
    }
    if (self.bundleIdentifier.length) {
        dict[@"bundleIdentifier"] = self.bundleIdentifier;
    }
    if (self.displayName.length) {
        dict[@"displayName"] = self.displayName;
    }
    return dict;
}
+ (instancetype)fromDictionary:(id)dict {
    NSDictionary *d = LCSafeDictionary(dict);
    if (!d) {
        return nil;
    }
    NSString *owner = LCSafeString(d[@"owner"]);
    NSString *repo = LCSafeString(d[@"repo"]);
    if (owner.length == 0 || repo.length == 0) {
        return nil;
    }
    LCGitHubRepo *item = [[LCGitHubRepo alloc] init];
    item.owner = owner;
    item.repo = repo;
    item.bundleIdentifier = LCSafeString(d[@"bundleIdentifier"]);
    item.displayName = LCSafeString(d[@"displayName"]);
    return item;
}
+ (BOOL)parseInput:(NSString *)input owner:(NSString **)owner repo:(NSString **)repo {
    if (owner) {
        *owner = nil;
    }
    if (repo) {
        *repo = nil;
    }
    NSString *text = [LCSafeString(input) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        return NO;
    }
    if ([text hasSuffix:@".git"]) {
        text = [text substringToIndex:text.length - 4];
    }
    while ([text hasSuffix:@"/"]) {
        text = [text substringToIndex:text.length - 1];
    }
    NSString *ownerValue = nil;
    NSString *repoValue = nil;
    NSURL *url = [NSURL URLWithString:text];
    NSString *host = url.host.lowercaseString;
    if (host.length && ([host isEqualToString:@"github.com"] || [host isEqualToString:@"www.github.com"])) {
        NSArray<NSString *> *parts = [url.path componentsSeparatedByString:@"/"];
        NSMutableArray<NSString *> *clean = [NSMutableArray array];
        for (NSString *part in parts) {
            if (part.length) {
                [clean addObject:part];
            }
        }
        if (clean.count >= 2) {
            NSString *last = clean.lastObject.lowercaseString;
            if ([last hasSuffix:@".json"] || [last hasSuffix:@".ipa"] || [last hasSuffix:@".tipa"]) {
                return NO;
            }
            ownerValue = clean[0];
            repoValue = clean[1];
        }
    } else if (!url.scheme.length) {
        NSString *path = text;
        if ([path hasPrefix:@"github.com/"]) {
            path = [path substringFromIndex:11];
        } else if ([path hasPrefix:@"www.github.com/"]) {
            path = [path substringFromIndex:15];
        }
        NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
        NSMutableArray<NSString *> *clean = [NSMutableArray array];
        for (NSString *part in parts) {
            if (part.length) {
                [clean addObject:part];
            }
        }
        if (clean.count >= 2 && [clean[0].lowercaseString isEqualToString:@"github.com"]) {
            [clean removeObjectAtIndex:0];
        }
        if (clean.count == 2 || (clean.count > 2 && (![clean[0] containsString:@"."]))) {
            // owner/repo or owner/repo/releases
            ownerValue = clean[0];
            repoValue = clean[1];
        }
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_"];
    NSCharacterSet *invalid = [allowed invertedSet];
    if (ownerValue.length == 0 || repoValue.length == 0) {
        return NO;
    }
    if ([ownerValue rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        [repoValue rangeOfCharacterFromSet:invalid].location != NSNotFound) {
        return NO;
    }
    if ([repoValue.lowercaseString hasSuffix:@".json"]) {
        return NO;
    }
    if (owner) {
        *owner = ownerValue;
    }
    if (repo) {
        *repo = repoValue;
    }
    return YES;
}
@end

@implementation LCUpdaterSnapshot
- (instancetype)init {
    self = [super init];
    if (self) {
        _installedApps = @[];
        _unmatchedApps = @[];
        _updates = @[];
        _upToDate = @[];
        _library = @[];
        _jsonStatuses = @[];
        _gitHubStatuses = @[];
    }
    return self;
}
@end
