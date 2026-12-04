// LCAppUpdater — strict Mach-O dylib validation, Foundation only.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterMachO.h"
#import <string.h>

static const uint32_t kMHMagic64 = 0xfeedfacf;
static const uint32_t kMHCigam64 = 0xcffaedfe;
static const uint32_t kFatMagic = 0xcafebabe;
static const uint32_t kFatCigam = 0xbebafeca;
static const uint32_t kFatMagic64 = 0xcafebabf;
static const uint32_t kFatCigam64 = 0xbfbafeca;
static const uint32_t kMHDylib = 6;
static const uint32_t kCPUTypeARM64 = 0x0100000c;

static BOOL LCReadU32(const unsigned char *bytes, NSUInteger length, NSUInteger offset, BOOL swap, uint32_t *out) {
    if (!bytes || !out || offset > length || length - offset < 4) {
        return NO;
    }
    uint32_t value = 0;
    memcpy(&value, bytes + offset, sizeof(value));
    if (swap) {
        value = ((value & 0xff000000) >> 24) |
                ((value & 0x00ff0000) >> 8) |
                ((value & 0x0000ff00) << 8) |
                ((value & 0x000000ff) << 24);
    }
    *out = value;
    return YES;
}

static BOOL LCReadU64(const unsigned char *bytes, NSUInteger length, NSUInteger offset, BOOL swap, uint64_t *out) {
    uint32_t hi = 0;
    uint32_t lo = 0;
    if (!LCReadU32(bytes, length, offset, swap, &hi) ||
        !LCReadU32(bytes, length, offset + 4, swap, &lo)) {
        return NO;
    }
    *out = ((uint64_t)hi << 32) | lo;
    return YES;
}

static BOOL LCDataLooksLikeArm64DylibSlice(const unsigned char *bytes, NSUInteger length) {
    if (!bytes || length < 32) {
        return NO;
    }
    uint32_t magic = 0;
    memcpy(&magic, bytes, sizeof(magic));
    BOOL swap = NO;
    if (magic == kMHMagic64) {
        swap = NO;
    } else if (magic == kMHCigam64) {
        swap = YES;
    } else {
        return NO;
    }
    uint32_t cputype = 0;
    uint32_t filetype = 0;
    if (!LCReadU32(bytes, length, 4, swap, &cputype) ||
        !LCReadU32(bytes, length, 12, swap, &filetype)) {
        return NO;
    }
    return cputype == kCPUTypeARM64 && filetype == kMHDylib;
}

static BOOL LCDataLooksLikeThinArm64Dylib(NSData *data) {
    return LCDataLooksLikeArm64DylibSlice((const unsigned char *)data.bytes, data.length);
}

static BOOL LCDataLooksLikeFatArm64Dylib(NSData *data, uint32_t magic) {
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    NSUInteger length = data.length;
    BOOL swap = (magic == kFatCigam || magic == kFatCigam64);
    BOOL isFat64 = (magic == kFatMagic64 || magic == kFatCigam64);
    uint32_t count = 0;
    if (!LCReadU32(bytes, length, 4, swap, &count) || count == 0 || count > 16) {
        return NO;
    }
    NSUInteger archSize = isFat64 ? 32 : 20;
    for (uint32_t i = 0; i < count; i++) {
        NSUInteger offset = 8 + (NSUInteger)i * archSize;
        uint32_t cputype = 0;
        uint64_t sliceOffset = 0;
        uint64_t sliceSize = 0;
        if (!LCReadU32(bytes, length, offset, swap, &cputype)) {
            return NO;
        }
        if (isFat64) {
            if (!LCReadU64(bytes, length, offset + 8, swap, &sliceOffset) ||
                !LCReadU64(bytes, length, offset + 16, swap, &sliceSize)) {
                return NO;
            }
        } else {
            uint32_t offset32 = 0;
            uint32_t size32 = 0;
            if (!LCReadU32(bytes, length, offset + 8, swap, &offset32) ||
                !LCReadU32(bytes, length, offset + 12, swap, &size32)) {
                return NO;
            }
            sliceOffset = offset32;
            sliceSize = size32;
        }
        if (cputype != kCPUTypeARM64 || sliceSize < 32 ||
            sliceOffset > length || sliceSize > (uint64_t)(length - (NSUInteger)sliceOffset)) {
            continue;
        }
        if (LCDataLooksLikeArm64DylibSlice(bytes + (NSUInteger)sliceOffset, (NSUInteger)sliceSize)) {
            return YES;
        }
    }
    return NO;
}

BOOL LCUpdaterDataIsMachODylib(NSData *data) {
    if (![data isKindOfClass:[NSData class]] || data.length < 32 || data.length > 32 * 1024 * 1024) {
        return NO;
    }
    const unsigned char *bytes = data.bytes;
    if (bytes[0] == '<' || bytes[0] == '{' || bytes[0] == '[') {
        return NO;
    }
    uint32_t magic = 0;
    memcpy(&magic, bytes, sizeof(magic));
    if (magic == kFatMagic || magic == kFatCigam || magic == kFatMagic64 || magic == kFatCigam64) {
        return LCDataLooksLikeFatArm64Dylib(data, magic);
    }
    if (magic == kMHMagic64 || magic == kMHCigam64) {
        return LCDataLooksLikeThinArm64Dylib(data);
    }
    return NO;
}
