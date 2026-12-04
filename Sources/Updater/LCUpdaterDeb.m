// LCAppUpdater — minimal .deb extraction (ar + tar / tar.gz), Foundation + zlib.
// Copyright (c) 2026 LCAppUpdater contributors. MIT License.

#import "LCUpdaterDeb.h"
#import <zlib.h>
#import <string.h>
#import <stdlib.h>
#import <sys/stat.h>

NSString * const LCUpdaterDebErrorDomain = @"LCAppUpdater.Deb";

static NSError *LCDebError(LCUpdaterDebError code, NSString *message) {
    return [NSError errorWithDomain:LCUpdaterDebErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

// ---------------------------------------------------------------------------
// ar
// ---------------------------------------------------------------------------
// ar member header: 60 bytes.
//   name[16] mtime[12] uid[6] gid[6] mode[8] size[10] magic[2] ("`\n")
// Member data follows the header and is padded to an even offset.

static NSString *LCDebTrimField(const uint8_t *bytes, NSUInteger length) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < length; i++) {
        char c = (char)bytes[i];
        if (c == ' ' || c == '\0' || c == '\n') {
            break;
        }
        [out appendFormat:@"%c", c];
    }
    return out;
}

static NSData * _Nullable LCDebDataMember(NSData *debData, NSError **error) {
    const uint8_t *bytes = debData.bytes;
    NSUInteger length = debData.length;
    static const char kArMagic[] = "!<arch>\n";
    if (length < 8 || memcmp(bytes, kArMagic, 8) != 0) {
        if (error) {
            *error = LCDebError(LCUpdaterDebErrorNotAnArchive,
                                @"Not a .deb file (missing ar header).");
        }
        return nil;
    }
    NSUInteger offset = 8;
    NSData *gnuNameTable = nil;
    while (offset + 60 <= length) {
        const uint8_t *header = bytes + offset;
        if (header[58] != '`' || header[59] != '\n') {
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Corrupt .deb file (bad ar member header).");
            }
            return nil;
        }
        NSString *rawName = LCDebTrimField(header, 16);
        // ar member names end with "/": "data.tar.gz/". Strip it (but keep
        // the "//" GNU string-table member intact).
        if (![rawName isEqualToString:@"//"] && [rawName hasSuffix:@"/"]) {
            rawName = [rawName substringToIndex:rawName.length - 1];
        }
        long long size = strtoll([LCDebTrimField(header + 48, 10) UTF8String], NULL, 10);
        if (size < 0 || offset + 60 + (NSUInteger)size > length) {
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Corrupt .deb file (ar member overruns the file).");
            }
            return nil;
        }
        NSUInteger dataOffset = offset + 60;
        // BSD long name: "#1/<len>" — the name is the first <len> data bytes.
        NSString *name = rawName;
        NSUInteger nameLength = 0;
        if ([rawName hasPrefix:@"#1/"]) {
            nameLength = (NSUInteger)strtoll([[rawName substringFromIndex:3] UTF8String], NULL, 10);
            if (nameLength > 0 && nameLength <= (NSUInteger)size) {
                name = [[NSString alloc] initWithBytes:bytes + dataOffset
                                                  length:nameLength
                                                encoding:NSUTF8StringEncoding] ?: rawName;
                dataOffset += nameLength;
            }
        } else if ([rawName hasPrefix:@"/"] && rawName.length > 1 && gnuNameTable) {
            // GNU long name: "/<offset>" into the "//" string table.
            NSUInteger tableOffset = (NSUInteger)strtoll([[rawName substringFromIndex:1] UTF8String], NULL, 10);
            if (tableOffset < gnuNameTable.length) {
                const uint8_t *table = gnuNameTable.bytes;
                NSUInteger end = tableOffset;
                while (end < gnuNameTable.length && table[end] != '\n' && table[end] != '/') {
                    end++;
                }
                name = [[NSString alloc] initWithBytes:table + tableOffset
                                                  length:end - tableOffset
                                                encoding:NSUTF8StringEncoding] ?: rawName;
            }
        }
        NSData *memberData = [NSData dataWithBytes:bytes + dataOffset
                                            length:(NSUInteger)size - (dataOffset - (offset + 60))];
        if ([name isEqualToString:@"//"]) {
            gnuNameTable = memberData;
        } else if ([name isEqualToString:@"data.tar.gz"] || [name isEqualToString:@"data.tar"]) {
            return memberData;
        } else if ([name hasPrefix:@"data.tar."]) {
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorUnsupportedCompression,
                                    @"This .deb uses an unsupported data compression (only data.tar.gz and data.tar are supported).");
            }
            return nil;
        }
        offset = offset + 60 + (NSUInteger)size;
        if (offset % 2 != 0) {
            offset += 1;
        }
    }
    if (error) {
        *error = LCDebError(LCUpdaterDebErrorNoDataMember,
                            @"The .deb file has no data.tar member.");
    }
    return nil;
}

// ---------------------------------------------------------------------------
// gzip
// ---------------------------------------------------------------------------

static NSData * _Nullable LCDebGunzip(NSData *data, NSError **error) {
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    // 15 + 16: gzip wrapper.
    if (inflateInit2(&stream, 15 + 16) != Z_OK) {
        if (error) {
            *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                @"Could not decompress the .deb data (zlib init failed).");
        }
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithCapacity:data.length * 3];
    uint8_t buffer[32768];
    int result;
    do {
        stream.next_out = buffer;
        stream.avail_out = sizeof(buffer);
        result = inflate(&stream, Z_NO_FLUSH);
        if (result == Z_BUF_ERROR) {
            // No progress is possible (truncated stream with no more
            // input): accepting this status would loop forever.
            inflateEnd(&stream);
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Could not decompress the .deb data (truncated or corrupt gzip stream).");
            }
            return nil;
        }
        if (result != Z_OK && result != Z_STREAM_END) {
            inflateEnd(&stream);
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Could not decompress the .deb data (corrupt gzip stream).");
            }
            return nil;
        }
        NSUInteger produced = sizeof(buffer) - stream.avail_out;
        if (produced > 0) {
            [out appendBytes:buffer length:produced];
        }
    } while (result != Z_STREAM_END);
    inflateEnd(&stream);
    return out;
}

// ---------------------------------------------------------------------------
// tar
// ---------------------------------------------------------------------------
// 512-byte headers. name[0..99], size octal at [124..135], typeflag at [156],
// ustar prefix at [345..499]. GNU longname entries (type 'L') carry the next
// entry's full name in their data.

static long long LCDebOctal(const uint8_t *bytes, NSUInteger length) {
    long long value = 0;
    for (NSUInteger i = 0; i < length; i++) {
        uint8_t c = bytes[i];
        if (c == '\0' || c == ' ') {
            continue;
        }
        if (c < '0' || c > '7') {
            return -1;
        }
        value = value * 8 + (c - '0');
    }
    return value;
}

static NSArray<NSString *> * _Nullable LCDebExtractTar(NSData *tarData,
                                                         NSString *directory,
                                                         NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    const uint8_t *bytes = tarData.bytes;
    NSUInteger length = tarData.length;
    NSMutableArray<NSString *> *extracted = [NSMutableArray array];
    NSMutableSet<NSString *> *usedNames = [NSMutableSet set];
    NSUInteger offset = 0;
    NSString *pendingLongName = nil;
    while (offset + 512 <= length) {
        const uint8_t *header = bytes + offset;
        BOOL allZero = YES;
        for (NSUInteger i = 0; i < 512; i++) {
            if (header[i] != 0) {
                allZero = NO;
                break;
            }
        }
        if (allZero) {
            break; // End of archive (two zero blocks).
        }
        long long size = LCDebOctal(header + 124, 12);
        if (size < 0) {
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Corrupt .deb file (bad tar size field).");
            }
            return nil;
        }
        NSUInteger dataOffset = offset + 512;
        if (dataOffset + (NSUInteger)size > length) {
            if (error) {
                *error = LCDebError(LCUpdaterDebErrorCorruptArchive,
                                    @"Corrupt .deb file (tar entry overruns the file).");
            }
            return nil;
        }
        char typeflag = (char)header[156];
        NSString *name = nil;
        if (pendingLongName.length) {
            name = pendingLongName;
            pendingLongName = nil;
        } else {
            NSString *shortName = [[NSString alloc] initWithBytes:header
                                                            length:100
                                                          encoding:NSUTF8StringEncoding];
            shortName = [shortName stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@"\0"]];
            BOOL isUstar = (memcmp(header + 257, "ustar", 5) == 0);
            if (isUstar && header[345] != 0) {
                NSString *prefix = [[NSString alloc] initWithBytes:header + 345
                                                            length:155
                                                          encoding:NSUTF8StringEncoding];
                prefix = [prefix stringByTrimmingCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@"\0"]];
                if (prefix.length) {
                    name = [prefix stringByAppendingFormat:@"/%@", shortName];
                } else {
                    name = shortName;
                }
            } else {
                name = shortName;
            }
        }
        if (typeflag == 'L') {
            // GNU longname: the data is the next entry's full name.
            pendingLongName = [[NSString alloc] initWithBytes:bytes + dataOffset
                                                       length:(NSUInteger)size
                                                     encoding:NSUTF8StringEncoding];
            pendingLongName = [pendingLongName stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@"\0"]];
        } else if (typeflag == '0' || typeflag == '\0') {
            if ([name.lowercaseString hasSuffix:@".dylib"]) {
                NSString *base = [name lastPathComponent];
                NSString *candidate = base;
                NSUInteger suffix = 2;
                while ([usedNames containsObject:candidate.lowercaseString]) {
                    candidate = [[base stringByDeletingPathExtension]
                        stringByAppendingFormat:@"-%lu.%@", (unsigned long)suffix,
                        [base pathExtension]];
                    suffix++;
                }
                [usedNames addObject:candidate.lowercaseString];
                NSString *destination = [directory stringByAppendingPathComponent:candidate];
                NSData *content = [NSData dataWithBytes:bytes + dataOffset
                                                  length:(NSUInteger)size];
                NSError *writeError = nil;
                if (![content writeToFile:destination options:NSDataWritingAtomic error:&writeError]) {
                    if (error) {
                        *error = writeError ?: LCDebError(LCUpdaterDebErrorCorruptArchive,
                                                          @"Could not extract a .dylib from the .deb file.");
                    }
                    return nil;
                }
                chmod(destination.fileSystemRepresentation, 0755);
                [extracted addObject:destination];
            }
        }
        // 'x'/'g' extended headers and everything else: skip the data.
        offset = dataOffset + (NSUInteger)size;
        if (offset % 512 != 0) {
            offset += 512 - (offset % 512);
        }
    }
    [extracted sortUsingSelector:@selector(compare:)];
    return extracted;
}

NSArray<NSString *> * _Nullable LCUpdaterDebExtractDylibs(NSData *debData,
                                                            NSError **error) {
    NSError *dataError = nil;
    NSData *tarData = LCDebDataMember(debData, &dataError);
    if (!tarData) {
        if (error) {
            *error = dataError ?: LCDebError(LCUpdaterDebErrorNoDataMember,
                                             @"The .deb file has no data.tar member.");
        }
        return nil;
    }
    // The member name check in LCDebDataMember already rejected .xz/.zst, but
    // a gzip member is only recognizable by its magic bytes.
    NSData *tar = tarData;
    if (tarData.length >= 2 && ((const uint8_t *)tarData.bytes)[0] == 0x1f &&
        ((const uint8_t *)tarData.bytes)[1] == 0x8b) {
        NSError *gunzipError = nil;
        tar = LCDebGunzip(tarData, &gunzipError);
        if (!tar) {
            if (error) {
                *error = gunzipError;
            }
            return nil;
        }
    }
    NSString *directory = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"LCAppUpdaterDeb-%@", NSUUID.UUID.UUIDString]];
    NSError *dirError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&dirError]) {
        if (error) {
            *error = dirError ?: LCDebError(LCUpdaterDebErrorCorruptArchive,
                                            @"Could not create a temporary extraction folder.");
        }
        return nil;
    }
    NSError *tarError = nil;
    NSArray<NSString *> *extracted = LCDebExtractTar(tar, directory, &tarError);
    if (!extracted) {
        [[NSFileManager defaultManager] removeItemAtPath:directory error:nil];
        if (error) {
            *error = tarError;
        }
        return nil;
    }
    if (extracted.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:directory error:nil];
        if (error) {
            *error = LCDebError(LCUpdaterDebErrorNoDylib,
                                @"The .deb file contains no .dylib to install.");
        }
        return nil;
    }
    return extracted;
}
