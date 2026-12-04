// LCAppUpdater — pure GitHub Release/.dylib selection.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterReleaseSelection.h"

@interface LCUpdaterReleaseSelection ()
@property (nonatomic, strong) NSDictionary<NSString *, id> *releaseJSON;
@property (nonatomic, strong) NSDictionary<NSString *, id> *asset;
@property (nonatomic, copy) NSString *assetName;
@property (nonatomic, assign) BOOL prerelease;
@end

@implementation LCUpdaterReleaseSelection
@end

static NSString *LCRSString(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        return (NSString *)value;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return nil;
}

static BOOL LCRSBool(id value) {
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO;
}

static BOOL LCRSIsRelease(NSDictionary *release) {
    return [release isKindOfClass:[NSDictionary class]] && !LCRSBool(release[@"draft"]);
}

static NSArray<NSDictionary *> *LCRSDylibAssetsInRelease(NSDictionary *release) {
    if (![release isKindOfClass:[NSDictionary class]]) {
        return @[];
    }
    NSArray *assets = [release[@"assets"] isKindOfClass:[NSArray class]] ? release[@"assets"] : @[];
    NSMutableArray<NSDictionary *> *dylibs = [NSMutableArray array];
    for (id item in assets) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSDictionary *asset = (NSDictionary *)item;
        NSString *name = LCRSString(asset[@"name"]);
        if ([name.lowercaseString hasSuffix:@".dylib"]) {
            [dylibs addObject:asset];
        }
    }
    return dylibs;
}

static NSDictionary * _Nullable LCRSAssetNamed(NSDictionary *release,
                                                NSString *name,
                                                BOOL caseInsensitive) {
    for (NSDictionary *asset in LCRSDylibAssetsInRelease(release)) {
        NSString *candidate = LCRSString(asset[@"name"]);
        if (candidate.length == 0) {
            continue;
        }
        NSComparisonResult result = caseInsensitive
            ? [candidate caseInsensitiveCompare:name]
            : [candidate compare:name];
        if (result == NSOrderedSame) {
            return asset;
        }
    }
    return nil;
}

NSArray<NSString *> *LCUpdaterDylibAssetNamesInReleases(NSArray<NSDictionary *> *releases) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in releases) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSDictionary *release = (NSDictionary *)item;
        if (!LCRSIsRelease(release)) {
            continue;
        }
        for (NSDictionary *asset in LCRSDylibAssetsInRelease(release)) {
            NSString *name = LCRSString(asset[@"name"]);
            NSString *key = name.lowercaseString;
            if (name.length && ![seen containsObject:key]) {
                [seen addObject:key];
                [names addObject:name];
            }
        }
    }
    return names;
}

LCUpdaterReleaseSelection * _Nullable LCUpdaterSelectReleaseForDylib(
    NSArray<NSDictionary *> *releases,
    NSString *explicitAssetName,
    NSString *preferredAssetName,
    BOOL allowSingleAssetFallback) {
    NSArray<NSString *> *allNames = LCUpdaterDylibAssetNamesInReleases(releases);
    BOOL exact = NO;
    NSString *wanted = nil;

    if (explicitAssetName.length) {
        wanted = explicitAssetName;
        exact = YES;
    } else if (preferredAssetName.length) {
        for (NSString *name in allNames) {
            if ([name caseInsensitiveCompare:preferredAssetName] == NSOrderedSame) {
                wanted = name;
                break;
            }
        }
    }
    if (!wanted && !explicitAssetName.length && allowSingleAssetFallback && allNames.count == 1) {
        wanted = allNames.firstObject;
    }
    if (!wanted.length) {
        return nil;
    }

    LCUpdaterReleaseSelection *newestPrerelease = nil;
    for (id item in releases) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSDictionary *release = (NSDictionary *)item;
        if (!LCRSIsRelease(release)) {
            continue;
        }
        NSDictionary *asset = LCRSAssetNamed(release, wanted, !exact);
        if (!asset) {
            continue;
        }
        LCUpdaterReleaseSelection *selection = [[LCUpdaterReleaseSelection alloc] init];
        selection.releaseJSON = release;
        selection.asset = asset;
        selection.assetName = LCRSString(asset[@"name"]) ?: wanted;
        selection.prerelease = LCRSBool(release[@"prerelease"]);
        if (!selection.prerelease) {
            return selection;
        }
        if (!newestPrerelease) {
            newestPrerelease = selection;
        }
    }
    return newestPrerelease;
}
