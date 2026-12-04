// LCAppUpdater — minimal .deb extraction (ar + tar / tar.gz), Foundation + zlib.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.
//
// Only data.tar.gz and plain data.tar are supported. data.tar.xz and
// data.tar.zst are rejected with LCUpdaterDebErrorUnsupportedCompression —
// the iOS SDK ships no xz/zstd decoder, and pulling one in is out of scope
// for a tweak manager. A .deb with no .dylib inside is also an error: there
// is nothing for LiveContainer to load.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const LCUpdaterDebErrorDomain;

typedef NS_ENUM(NSInteger, LCUpdaterDebError) {
    LCUpdaterDebErrorNotAnArchive = 1,
    LCUpdaterDebErrorNoDataMember,
    LCUpdaterDebErrorUnsupportedCompression,
    LCUpdaterDebErrorCorruptArchive,
    LCUpdaterDebErrorNoDylib,
};

/// Extracts every *.dylib from the .deb's data.tar[.gz] member into a fresh
/// temporary directory. Returns the extracted dylib file paths (sorted by
/// file name), or nil with *error set. The caller owns the directory and
/// should remove it after installing the files.
NSArray<NSString *> * _Nullable LCUpdaterDebExtractDylibs(NSData *debData,
                                                            NSError **error);

NS_ASSUME_NONNULL_END
