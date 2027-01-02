#import "KozoReplicaArchive.h"
#import "KozoJson.h"
#import "KozoLocalStore.h"
#import "../vendor/minizip/unzip.h"
#import "../vendor/minizip/zip.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

@interface KozoReplica (ArchiveFiles)
- (void)require:(id)scope;
- (NSObject *)originalsLock;
- (NSString *)original:(id)scope hash:(NSString *)hash ext:(NSString *)ext;
- (NSDictionary *)pick:(id)q kind:(NSString *)kind;
- (void)consumed:(id)q pick:(NSDictionary *)pick;
- (NSDictionary *)asset:(id)q ext:(NSString *)ext size:(long long)size expected:(NSString *)expected
                    pull:(NSData *_Nullable (^)(void))pull type:(NSString *)type staging:(nullable NSString *)staging;
- (NSDictionary *)readText:(id)q pull:(NSData *_Nullable (^)(void))pull size:(long long)size hash:(NSString *)hash;
- (NSString *)transfer:(id)q pull:(NSData *_Nullable (^)(void))pull length:(long long)size hash:(NSString *)expected
                  write:(void (^)(NSData *))write;
@end

static const unsigned long long kMaxArchiveEntries = 10000;
static const unsigned long long kMaxRestoreEntries = 100000;
static const unsigned long long kMaxArchiveBytes = 2ULL << 30;
static const unsigned long long kMaxRestoreBytes = 64ULL << 30;
static const unsigned long long kMaxBackupManifestBytes = 4096;

static void fail(NSString *reason) {
  @throw [NSException exceptionWithName:@"kozo.archive" reason:reason userInfo:nil];
}

static void require_zip(int code) {
  if (code != ZIP_OK) fail(code == ZIP_ERRNO && errno == ENOSPC ? @"quota" : @"invalid_archive");
}

static int full_sync_fd(int fd) {
  if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
  return fsync(fd);
}

static void write_archive_value(id value, NSString *path, BOOL durable) {
  NSData *data = [KozoJsonString(value) dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) fail(@"storage");
  NSString *parent = path.stringByDeletingLastPathComponent;
  NSString *tmp = [parent stringByAppendingPathComponent:[NSString stringWithFormat:@".archive-%@.tmp", NSUUID.UUID.UUIDString]];
  int fd = open(tmp.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
  if (fd < 0) fail(errno == ENOSPC ? @"quota" : @"storage");
  @try {
    const uint8_t *p = data.bytes;
    NSUInteger left = data.length;
    while (left > 0) {
      ssize_t n = write(fd, p, left);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) fail(errno == ENOSPC ? @"quota" : @"storage");
      p += n;
      left -= (NSUInteger)n;
    }
    int fileSync = durable ? full_sync_fd(fd) : fsync(fd);
    if (fileSync != 0) fail(errno == ENOSPC ? @"quota" : @"storage");
    int closed = close(fd);
    fd = -1;
    if (closed != 0) fail(errno == ENOSPC ? @"quota" : @"storage");
    if (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) fail(@"storage");
    if (durable) {
      int dir = open(parent.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
      if (dir < 0) fail(@"storage");
      int synced = full_sync_fd(dir);
      close(dir);
      if (synced != 0) fail(@"storage");
    }
  } @finally {
    if (fd >= 0) close(fd);
    unlink(tmp.fileSystemRepresentation);
  }
}

/// Validates a file is well-formed UTF-8 in bounded 64 KiB chunks without loading the whole file into memory.
static BOOL validate_utf8_file(NSString *path) {
  int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return NO;
  uint8_t buf[64 * 1024];
  int needed = 0;
  uint32_t codepoint = 0;
  uint32_t min_cp = 0;
  BOOL ok = YES;
  for (;;) {
    ssize_t n = read(fd, buf, sizeof buf);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) { ok = NO; break; }
    if (n == 0) break;
    for (ssize_t i = 0; i < n; i++) {
      uint8_t b = buf[i];
      if (needed == 0) {
        if (b < 0x80) continue;
        if ((b & 0xE0) == 0xC0) { needed = 1; codepoint = b & 0x1F; min_cp = 0x80; }
        else if ((b & 0xF0) == 0xE0) { needed = 2; codepoint = b & 0x0F; min_cp = 0x800; }
        else if ((b & 0xF8) == 0xF0) { needed = 3; codepoint = b & 0x07; min_cp = 0x10000; }
        else { ok = NO; break; }
      } else {
        if ((b & 0xC0) != 0x80) { ok = NO; break; }
        codepoint = (codepoint << 6) | (b & 0x3F);
        needed--;
        if (needed == 0) {
          if (codepoint < min_cp || codepoint > 0x10FFFF || (codepoint >= 0xD800 && codepoint <= 0xDFFF)) {
            ok = NO;
            break;
          }
        }
      }
    }
    if (!ok) break;
  }
  close(fd);
  return ok && needed == 0;
}

static void write_value(id value, NSString *path) {
  write_archive_value(value, path, YES);
}

static void reap_previous_exports(NSString *parent) {
  static NSMutableSet<NSString *> *cleaned;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ cleaned = [NSMutableSet new]; });
  @synchronized(cleaned) {
    if ([cleaned containsObject:parent]) return;
    [cleaned addObject:parent];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:parent error:NULL]) {
      if ([name rangeOfString:@"^export-[0-9a-f-]{36}$" options:NSRegularExpressionSearch].location != NSNotFound) {
        [fm removeItemAtPath:[parent stringByAppendingPathComponent:name] error:NULL];
      }
    }
  }
}

static id read_value(NSString *path) {
  NSData *data = [NSData dataWithContentsOfFile:path];
  id value = KozoJsonParse(KozoUTF8(data));
  if (!value) fail(@"missing_archive");
  return value;
}

static void path_entry(NSString *path, BOOL directory, NSMutableSet *entries, NSMutableSet *files, NSMutableDictionary *dirs) {
  if (!path.length || [path containsString:@"\\"] || [path containsString:@":"] ||
      [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) fail(@"invalid_archive_path");
  NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
  NSMutableString *parent = [NSMutableString new];
  for (NSUInteger i = 0; i < parts.count; i++) {
    NSString *part = parts[i];
    if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) fail(@"invalid_archive_path");
    if (i) [parent appendString:@"/"];
    [parent appendString:part];
    NSString *key = parent.precomposedStringWithCanonicalMapping.lowercaseString;
    BOOL leaf = i + 1 == parts.count;
    if (leaf) {
      if ([entries containsObject:key]) fail(@"duplicate_archive_path");
      [entries addObject:key];
    }
    if (leaf && !directory) {
      if (dirs[key]) fail(@"duplicate_archive_path");
      [files addObject:key];
    } else {
      if ([files containsObject:key] || (dirs[key] && ![dirs[key] isEqualToString:parent])) fail(@"duplicate_archive_path");
      dirs[key] = [parent copy];
    }
  }
}

static NSString *part_path(NSString *folder, NSString *prefix, unsigned long long number) {
  return [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%llu", prefix, number]];
}

static NSString *entry_name(unzFile archive, unz_file_info64 *info) {
  if (!info->size_filename || info->size_filename > UINT16_MAX) fail(@"unsupported_archive_entry");
  NSMutableData *bytes = [NSMutableData dataWithLength:info->size_filename + 1];
  require_zip(unzGetCurrentFileInfo64(archive, info, bytes.mutableBytes, (uLong)bytes.length, NULL, 0, NULL, 0));
  NSString *path = [[NSString alloc] initWithBytes:bytes.bytes length:info->size_filename encoding:NSUTF8StringEncoding];
  if (!path) fail(@"unsupported_archive_entry");
  return path;
}

static BOOL media_directory(NSString *path) {
  NSString *lower = path.lowercaseString;
  return [lower isEqualToString:@"assets"] || [lower hasPrefix:@"assets/"];
}

static BOOL trash_path(NSString *path) {
  NSString *lower = path.lowercaseString;
  return [lower isEqualToString:@".trash"] || [lower hasPrefix:@".trash/"];
}

static NSString *const backup_header = @"kozo-backup/manifest.json";
static NSString *const backup_originals = @"kozo-backup/originals/";

static BOOL protected_path(NSString *path) {
  NSString *lower = path.lowercaseString;
  return [lower isEqualToString:@"kozo-backup"] || [lower hasPrefix:@"kozo-backup/"];
}

static NSString *original_hash(NSString *path) {
  if ([path rangeOfString:@"^kozo-backup/originals/[0-9a-f]{64}[.]zip$" options:NSRegularExpressionSearch].location == NSNotFound) return @"";
  return [path substringWithRange:NSMakeRange(backup_originals.length, 64)];
}

static BOOL backup_path(NSString *path) {
  if (!protected_path(path)) return NO;
  if ([path isEqualToString:backup_header] || original_hash(path).length ||
      [path rangeOfString:@"^kozo-backup/records/[0-9]+[.]json$" options:NSRegularExpressionSearch].location != NSNotFound) {
    return YES;
  }
  fail(@"reserved_archive_path");
  return NO;
}

NSString *KozoPrivateZipMarker(NSString *original) {
  return [original.stringByDeletingLastPathComponent
      stringByAppendingPathComponent:[@".backup-" stringByAppendingString:original.lastPathComponent]];
}

void KozoMarkPrivateZip(NSString *original) {
  if (![NSFileManager.defaultManager createDirectoryAtPath:original.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:NULL]) fail(@"storage");
  NSString *marker = KozoPrivateZipMarker(original);
  if (![NSFileManager.defaultManager fileExistsAtPath:marker]) write_value(@YES, marker);
}

static NSString *ext_of(NSString *path) {
  NSString *ext = path.pathExtension.lowercaseString;
  if ([ext rangeOfString:@"^[a-z0-9]{1,10}$" options:NSRegularExpressionSearch].location == NSNotFound) fail(@"unsupported_archive_entry");
  return ext;
}

static NSData *stream_frame(NSInputStream *s) {
  uint8_t bytes[64 * 1024];
  NSInteger n = [s read:bytes maxLength:sizeof bytes];
  if (n < 0) fail(@"unreadable");
  return n ? [NSData dataWithBytes:bytes length:(NSUInteger)n] : nil;
}

static NSData *unzip_frame(unzFile archive) {
  uint8_t bytes[64 * 1024];
  int count = unzReadCurrentFile(archive, bytes, sizeof bytes);
  if (count < 0) fail(@"invalid_archive");
  return count ? [NSData dataWithBytes:bytes length:(NSUInteger)count] : nil;
}

static NSString *source_name(id entry) {
  NSString *hash = KozoStr(entry, @"hash");
  if ([hash rangeOfString:@"^[0-9a-f]{64}$" options:NSRegularExpressionSearch].location == NSNotFound) fail(@"invalid_hash");
  return hash;
}

NSString *KozoImportDirectory(NSString *root, NSString *owner, NSString *ws, NSString *manifest) {
  if ([manifest rangeOfString:@"^zip:[0-9a-f-]{36}$" options:NSRegularExpressionSearch].location == NSNotFound) {
    fail(@"invalid_manifest");
  }
  return [NSString pathWithComponents:@[root, @"originals", [KozoLocalStore name:owner], [KozoLocalStore name:ws],
      @"archives", [manifest stringByReplacingOccurrencesOfString:@":" withString:@"-"]]];
}

id KozoFrozenImport(NSString *directory) {
  NSData *data = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"import"]];
  return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
}

BOOL KozoImportGeneration(id metadata, NSString *generation) {
  return !KozoBool(metadata, @"records") || (generation.length && [generation isEqualToString:KozoStr(metadata, @"generation")]);
}

void KozoDiscardRecords(NSString *directory) {
  if (KozoBool(KozoFrozenImport(directory), @"records")) {
    [NSFileManager.defaultManager removeItemAtPath:directory error:NULL];
  }
}

static NSString *object_id(NSString *op, NSString *kind, NSString *path) {
  unichar zero = 0;
  NSString *separator = [NSString stringWithCharacters:&zero length:1];
  return [@"obj_" stringByAppendingString:[KozoLocalStore name:[@[op, kind, path] componentsJoinedByString:separator]]];
}

@implementation KozoReplica (Archive)
- (NSString *)folder:(NSDictionary *)q manifest:(NSString *)manifest type:(NSString *)type create:(BOOL)create {
  if ([manifest rangeOfString:[NSString stringWithFormat:@"^%@:[0-9a-f-]{36}$", type] options:NSRegularExpressionSearch].location ==
      NSNotFound) fail(@"invalid_manifest");
  NSString *name = [manifest stringByReplacingOccurrencesOfString:@":" withString:@"-"];
  NSString *parent = [[self original:q hash:@"" ext:@""].stringByDeletingLastPathComponent stringByAppendingPathComponent:@"archives"];
  NSString *folder = [parent stringByAppendingPathComponent:name];
  if (create) {
    if ([type isEqualToString:@"export"]) reap_previous_exports(parent);
    if (![NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL]) {
      fail(@"storage");
    }
  }
  return folder;
}

- (NSDictionary *)archive:(NSString *)op request:(NSDictionary *)q workspaceVersion:(long long)version {
  if ([op isEqualToString:@"zip_stage"]) return [self archiveStage:q workspaceVersion:version];
  if ([op isEqualToString:@"zip_page"]) return [self archivePage:q];
  if ([op isEqualToString:@"zip_begin"] && KozoBool(q, @"records")) {
    if (version < 0) fail(@"view_changed");
    NSString *manifest = [@"zip:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    NSString *dir = [self folder:q manifest:manifest type:@"zip" create:YES];
    NSString *parent = dir.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *generation = KozoStr(q, @"generation");
    @try {
      for (NSString *name in [fm contentsOfDirectoryAtPath:parent error:NULL]) {
        if ([name rangeOfString:@"^zip-[0-9a-f-]{36}$" options:NSRegularExpressionSearch].location == NSNotFound) continue;
        NSString *old = [parent stringByAppendingPathComponent:name];
        if (!KozoImportGeneration(KozoFrozenImport(old), generation)) [fm removeItemAtPath:old error:NULL];
      }
      write_value(@{@"workspace_version" : @(version), @"records" : @YES, @"generation" : generation}, [dir stringByAppendingPathComponent:@"import"]);
      write_value(@0, [dir stringByAppendingPathComponent:@"ready"]);
      [self require:q];
      return @{@"manifest" : manifest, @"workspace_version" : @(version)};
    } @catch (NSException *e) {
      [fm removeItemAtPath:dir error:NULL];
      @throw e;
    }
  }
  if ([op isEqualToString:@"zip_discard"]) {
    NSString *dir = [self folder:q manifest:KozoStr(q, @"manifest") type:@"zip" create:NO];
    if (![NSFileManager.defaultManager fileExistsAtPath:dir]) return @{};
    id metadata = KozoFrozenImport(dir);
    if (!KozoBool(metadata, @"records") || !KozoImportGeneration(metadata, KozoStr(q, @"generation"))) fail(@"invalid_archive");
    [self require:q];
    if (![NSFileManager.defaultManager removeItemAtPath:dir error:NULL]) fail(@"storage");
    return @{};
  }
  if ([op isEqualToString:@"zip_begin"]) {
    NSString *manifest = [@"export:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    NSString *dir = [self folder:q manifest:manifest type:@"export" create:YES];
    NSString *name = KozoStr(q, @"name");
    write_value(name.length ? name : @"Kozo.zip", [dir stringByAppendingPathComponent:@"name"]);
    if (KozoBool(q, @"backup")) write_value(@YES, [dir stringByAppendingPathComponent:@"backup"]);
    return @{@"manifest" : manifest};
  }
  if ([op isEqualToString:@"zip_add"]) {
    NSString *manifest = KozoStr(q, @"manifest");
    BOOL importing = [manifest hasPrefix:@"zip:"];
    NSString *dir = [self folder:q manifest:manifest type:importing ? @"zip" : @"export" create:NO];
    if (importing && !KozoImportGeneration(KozoFrozenImport(dir), KozoStr(q, @"generation"))) fail(@"locked");
    NSArray *page = q[importing ? @"records" : @"entries"];
    long long part = KozoNum(q, @"part", -1);
    NSFileManager *fm = NSFileManager.defaultManager;
    if (part < 0 || part >= INT_MAX || ![page isKindOfClass:NSArray.class] ||
        ![fm fileExistsAtPath:[dir stringByAppendingPathComponent:importing ? @"ready" : @"name"]] ||
        (part > 0 && ![fm fileExistsAtPath:part_path(dir, @"part", part - 1)])) fail(@"invalid_archive_part");
    if (!importing && ![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"backup"]]) {
      for (id item in page) if (protected_path(KozoStr(item, @"path"))) fail(@"reserved_archive_path");
    }
    NSString *path = part_path(dir, @"part", part);
    if ([fm fileExistsAtPath:path]) {
      if (![read_value(path) isEqual:page]) fail(@"archive_part_conflict");
    } else {
      [self require:q];
      write_archive_value(page, path, importing);
    }
    [self require:q];
    return @{@"next_part" : @(part + 1)};
  }
  fail(@"unknown_file_operation");
  return @{};
}

- (void)publishArchive:(NSDictionary *)q from:(NSString *)staging directory:(NSString *)dir
         workspaceVersion:(long long)version restore:(BOOL)restore count:(unsigned long long)count {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:staging error:NULL];
  if (!files) fail(@"storage");
  // A private ZIP's marker precedes its data even if the app stops during publication.
  files = [files sortedArrayUsingSelector:@selector(compare:)];
  NSString *originals = [self original:q hash:@"" ext:@""].stringByDeletingLastPathComponent;
  NSMutableArray<NSString *> *published = [NSMutableArray new];
  @synchronized(self.originalsLock) {
    @try {
      for (NSString *name in files) {
        [self require:q];
        NSString *to = [originals stringByAppendingPathComponent:name];
        NSDictionary *existing = [fm attributesOfItemAtPath:to error:NULL];
        if (existing) {
          if (![existing[NSFileType] isEqualToString:NSFileTypeRegular]) fail(@"storage");
          continue;
        }
        NSString *from = [staging stringByAppendingPathComponent:name];
        if (rename(from.fileSystemRepresentation, to.fileSystemRepresentation) != 0) {
          fail(errno == ENOSPC ? @"quota" : @"storage");
        }
        [published addObject:to];
      }
      int fd = open(originals.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
      if (fd < 0) fail(@"storage");
      int synced = full_sync_fd(fd);
      int syncError = errno;
      close(fd);
      if (synced != 0) fail(syncError == ENOSPC ? @"quota" : @"storage");
      [self require:q];
      write_value(@{@"workspace_version" : @(version), @"restore" : @(restore)}, [dir stringByAppendingPathComponent:@"import"]);
      write_value(@(count), [dir stringByAppendingPathComponent:@"ready"]);
    } @catch (NSException *e) {
      for (NSString *path in published.reverseObjectEnumerator) [fm removeItemAtPath:path error:NULL];
      @throw e;
    }
  }
}

- (NSDictionary *)archiveStage:(NSDictionary *)q workspaceVersion:(long long)version {
  return [self archiveStage:q workspaceVersion:version byteLimit:kMaxRestoreBytes];
}

- (NSDictionary *)archiveStage:(NSDictionary *)q workspaceVersion:(long long)version byteLimit:(unsigned long long)byteLimit {
  NSDictionary *pick = [self pick:q kind:@"zip"];
  BOOL restore = KozoBool(pick[@"scope"], @"restore");
  if (version < 0 || (restore && version != 0)) fail(@"view_changed");
  id<KozoSource> source = pick[@"source"];
  NSString *manifest = [@"zip:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
  NSString *dir = [self folder:q manifest:manifest type:@"zip" create:NO];
  NSString *staging = [dir stringByAppendingPathComponent:@"originals"];
  NSDictionary *original;
  unsigned long long count = 0;
  @try {
    [self folder:q manifest:manifest type:@"zip" create:YES];
    NSInputStream *input = [source open:NULL];
    if (!input) fail(@"unreadable");
    [input open];
    @try {
      original = [self asset:q ext:@"zip" size:source.length expected:@"" pull:^NSData * { return stream_frame(input); }
                      type:@"application/zip" staging:staging][@"asset"];
    } @finally {
      [input close];
    }
    NSString *inputPath = [staging stringByAppendingPathComponent:[original[@"hash"] stringByAppendingPathExtension:@"zip"]];
    NSMutableSet *entries = [NSMutableSet new], *files = [NSMutableSet new];
    NSMutableDictionary *dirs = [NSMutableDictionary new], *targetDirs = [NSMutableDictionary new];
    NSMutableSet *targetEntries = [NSMutableSet new], *targetFiles = [NSMutableSet new];
    unzFile archive = unzOpen64(inputPath.fileSystemRepresentation);
    if (!archive) fail(@"invalid_archive");
    @try {
      unz_global_info64 global = {0};
      require_zip(unzGetGlobalInfo64(archive, &global));
      unsigned long long entryLimit = restore ? kMaxRestoreEntries : kMaxArchiveEntries;
      if (global.number_entry > entryLimit) fail(@"too_many_archive_entries");
      unsigned long long maxBytes = MIN(byteLimit, restore ? kMaxRestoreBytes : kMaxArchiveBytes);
      unsigned long long declared = 0, visited = 0;
      BOOL requiresRestore = NO;
      int code = unzGoToFirstFile(archive);
      while (code == UNZ_OK) {
        [self require:q];
        if (++visited > entryLimit) fail(@"too_many_archive_entries");
        unz_file_info64 info = {0};
        require_zip(unzGetCurrentFileInfo64(archive, &info, NULL, 0, NULL, 0, NULL, 0));
        if (!restore) {
          @autoreleasepool {
            NSString *path = entry_name(archive, &info);
            if ([path hasSuffix:@"/"] && info.uncompressed_size) fail(@"invalid_archive_size");
            NSRange slash = [path rangeOfString:@"/"];
            NSString *root = slash.location == NSNotFound ? path : [path substringToIndex:slash.location];
            root = root.precomposedStringWithCompatibilityMapping.lowercaseString;
            if ([root isEqualToString:@"kozo-backup"] || [root isEqualToString:@".trash"]) requiresRestore = YES;
          }
        }
        if (info.uncompressed_size > maxBytes - declared) fail(@"archive_too_large");
        declared += info.uncompressed_size;
        code = unzGoToNextFile(archive);
      }
      if (code != UNZ_END_OF_LIST_OF_FILE) fail(@"invalid_archive");
      if (requiresRestore) fail(@"backup_restore_required");
      BOOL identified = restore && unzLocateFile(archive, backup_header.UTF8String, 1) == UNZ_OK;
      if (identified) {
        unz_file_info64 header = {0};
        require_zip(unzGetCurrentFileInfo64(archive, &header, NULL, 0, NULL, 0, NULL, 0));
        if (header.uncompressed_size > kMaxBackupManifestBytes) fail(@"invalid_backup");
        require_zip(unzOpenCurrentFile(archive));
        NSDictionary *text;
        @try {
          text = [self readText:q pull:^NSData * { return unzip_frame(archive); }
                           size:(long long)header.uncompressed_size hash:@""];
        } @catch (NSException *e) {
          unzCloseCurrentFile(archive);
          @throw e;
        }
        require_zip(unzCloseCurrentFile(archive));
        id marker = KozoJsonParse(text[@"text"]);
        if (![KozoStr(marker, @"format") isEqualToString:@"kozo-local-backup"] ||
            KozoNum(marker, @"version", -1) != 1) fail(@"invalid_backup");
      }
      if (restore) write_archive_value(@YES, KozoPrivateZipMarker(inputPath), NO);
      __block unsigned long long remaining = maxBytes;
      code = unzGoToFirstFile(archive);
      while (code == UNZ_OK) {
        @autoreleasepool {
          [self require:q];
          unz_file_info64 info = {0};
          require_zip(unzGetCurrentFileInfo64(archive, &info, NULL, 0, NULL, 0, NULL, 0));
          if ((info.flag & 1) || info.disk_num_start || info.uncompressed_size > LLONG_MAX) fail(@"unsupported_archive_entry");
          NSString *path = entry_name(archive, &info);
          BOOL directory = [path hasSuffix:@"/"];
          if (directory) path = [path substringToIndex:path.length - 1];
          unsigned mode = (unsigned)((info.external_fa >> 16) & S_IFMT);
          if (mode && mode != (directory ? S_IFDIR : S_IFREG)) fail(@"unsupported_archive_entry");
          path_entry(path, directory, entries, files, dirs);
          NSDictionary *row = nil;
          if (directory) {
            if (info.uncompressed_size != 0) fail(@"invalid_archive_size");
            path_entry(path, YES, targetEntries, targetFiles, targetDirs);
          } else {
            NSString *ext = ext_of(path);
            BOOL markdown = [ext isEqualToString:@"md"] || [ext isEqualToString:@"markdown"];
            BOOL trash = trash_path(path);
            if (trash && !markdown) fail(@"unsupported_archive_entry");
            NSString *privateHash = original_hash(path);
            if (privateHash.length && !identified) fail(@"invalid_backup");
            BOOL backup = !privateHash.length && (backup_path(path) || trash);
            BOOL doc = !backup && !media_directory(path) && markdown;
            if ((doc || backup) && info.uncompressed_size > KozoMaxTextBytes) fail(@"archive_text_too_large");
            if (!identified && !doc && !backup && !KozoMediaType(path)) fail(@"unsupported_archive_entry");
            NSString *target = doc && [ext isEqualToString:@"markdown"]
                ? [path.stringByDeletingPathExtension stringByAppendingPathExtension:@"md"] : path;
            path_entry(target, NO, targetEntries, targetFiles, targetDirs);
            require_zip(unzOpenCurrentFile(archive));
            NSDictionary *asset;
            @try {
              asset = [self asset:q ext:ext size:(long long)info.uncompressed_size expected:privateHash
                             pull:^NSData * {
                NSData *frame = unzip_frame(archive);
                if (frame.length > remaining) fail(@"archive_too_large");
                remaining -= frame.length;
                return frame;
              } type:@"" staging:staging][@"asset"];
            } @catch (NSException *e) {
              unzCloseCurrentFile(archive);
              @throw e;
            }
            require_zip(unzCloseCurrentFile(archive));
            NSString *originalName = [asset[@"hash"] stringByAppendingPathExtension:ext];
            NSString *stagedFile = [staging stringByAppendingPathComponent:originalName];
            if (privateHash.length) {
              NSString *existing = [self original:q hash:privateHash ext:@"zip"];
              if ([NSFileManager.defaultManager fileExistsAtPath:existing]) {
                NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:existing];
                if (!stream) fail(@"missing_original");
                [stream open];
                @try {
                  [self transfer:q pull:^NSData * { return stream_frame(stream); } length:(long long)info.uncompressed_size
                             hash:privateHash write:^(NSData *frame) {}];
                } @finally {
                  [stream close];
                }
              }
              write_archive_value(@YES, KozoPrivateZipMarker(stagedFile), NO);
              row = @{@"path" : path, @"kind" : @"original", @"asset" :
                  @{@"hash" : privateHash, @"ext" : @"zip", @"size" : asset[@"size"]}};
            } else if (doc || backup) {
              if (!validate_utf8_file(stagedFile)) fail(@"invalid_utf8");
              row = @{@"path" : path, @"target_path" : target, @"kind" : backup ? @"backup" : @"doc", @"raw" : asset};
            } else {
              row = @{@"path" : path, @"kind" : @"asset", @"asset" : asset};
            }
          }
          if (row) write_archive_value(row, part_path(dir, @"row", count++), NO);
          code = unzGoToNextFile(archive);
        }
      }
      if (code != UNZ_END_OF_LIST_OF_FILE) fail(@"invalid_archive");
    } @finally {
      unzClose(archive);
    }
    for (NSString *path in [dirs.allValues sortedArrayUsingSelector:@selector(compare:)]) {
      if (!protected_path(path) && !media_directory(path) && !trash_path(path)) {
        [self require:q];
        write_archive_value(@{@"path" : path, @"kind" : @"folder"}, part_path(dir, @"row", count++), NO);
      }
    }
    [self publishArchive:q from:staging directory:dir workspaceVersion:version restore:restore count:count];
  } @catch (NSException *e) {
    [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
    @throw e;
  }
  [NSFileManager.defaultManager removeItemAtPath:staging error:NULL];
  [self consumed:q pick:pick];
  return @{@"manifest" : manifest, @"remaining" : @(count), @"workspace_version" : @(version), @"restore" : @(restore),
           @"source" : @{@"sha256" : original[@"hash"], @"size" : original[@"size"], @"ext" : @"zip"}};
}

static void add_archive_ids(NSMutableDictionary *row, NSString *opID) {
  NSString *kind = KozoStr(row, @"kind"), *path = KozoStr(row, @"target_path");
  if (!path.length) path = KozoStr(row, @"path");
  if (opID.length && ![kind isEqualToString:@"original"]) {
    NSMutableArray *parents = [NSMutableArray new];
    for (NSUInteger end = 0; !media_directory(path) && end < path.length; end++) {
      if ([path characterAtIndex:end] == '/') {
        NSString *parent = [path substringToIndex:end];
        [parents addObject:@{@"path" : parent, @"object_id" : object_id(opID, @"folder", parent)}];
      }
    }
    row[@"parents"] = parents;
    if ([kind isEqualToString:@"doc"] || [kind isEqualToString:@"folder"]) {
      row[@"object_id"] = object_id(opID, [kind isEqualToString:@"doc"] ? @"document" : kind, path);
    }
  }
}

static long long page_bound(NSDictionary *q, NSString *key) {
  NSNumber *number = q[key];
  if (!number) return 0;
  long long bound = KozoNum(q, key, 0);
  if (bound <= 0 || [number compare:@(bound)] != NSOrderedSame) fail(@"invalid_archive_page");
  return bound;
}

- (NSDictionary *)archivePage:(NSDictionary *)q {
  NSString *dir = [self folder:q manifest:KozoStr(q, @"manifest") type:@"zip" create:NO];
  unsigned long long count = [read_value([dir stringByAppendingPathComponent:@"ready"]) unsignedLongLongValue];
  NSString *after = KozoStr(q, @"after");
  if (after.length && [after rangeOfString:@"^[0-9]+$" options:NSRegularExpressionSearch].location == NSNotFound) {
    fail(@"invalid_archive_page");
  }
  unsigned long long index = after.longLongValue;
  if (index > count) fail(@"invalid_archive_page");
  NSNumber *version = read_value([dir stringByAppendingPathComponent:@"import"])[@"workspace_version"];
  long long limit = page_bound(q, @"limit"), maxBytes = page_bound(q, @"max_bytes");
  if (!limit || !maxBytes) {
    limit = 1;
    maxBytes = LLONG_MAX;
  }

  NSMutableArray *items = [NSMutableArray new];
  BOOL metadata = KozoBool(q, @"metadata");
  NSString *opID = KozoStr(q, @"op_id");
  while (index < count && items.count < (unsigned long long)limit) {
    @autoreleasepool {
      [self require:q];
      NSMutableDictionary *row = [read_value(part_path(dir, @"row", index)) mutableCopy];
      NSDictionary *raw = row[@"raw"];
      [row removeObjectForKey:@"raw"];
      NSString *path = KozoStr(row, @"path");
      BOOL includeContent = raw && (!metadata || [path isEqualToString:backup_header]);
      long long size = includeContent ? KozoNum(raw, @"size", -1) : 0;
      if (size < 0) fail(@"invalid_archive_size");
      if (items.count && size > maxBytes) break;
      if (includeContent) {
        NSString *hash = source_name(raw);
        NSString *file = [self original:q hash:hash ext:ext_of(path)];
        NSInputStream *input = [NSInputStream inputStreamWithFileAtPath:file];
        [input open];
        @try {
          if (!input || input.streamStatus == NSStreamStatusError) fail(@"missing_archive");
          row[@"content"] = [self readText:q pull:^NSData * { return stream_frame(input); } size:size hash:hash][@"text"];
        } @finally {
          [input close];
        }
      }
      add_archive_ids(row, opID);
      [items addObject:row];
      index++;
      if (size > maxBytes) break;
      maxBytes -= size;
    }
  }
  [self require:q];
  return @{@"items" : items, @"next" : index < count ? [NSString stringWithFormat:@"%llu", index] : @"",
      @"workspace_version" : version};
}

- (NSDictionary *)prepareExport:(NSDictionary *)q {
  [self require:q];
  NSString *op = KozoStr(q, @"op");
  if ([op isEqualToString:@"text_save"]) {
    NSString *temp = [@"export:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    NSString *dir = [self folder:q manifest:temp type:@"export" create:YES];
    NSString *path = [dir stringByAppendingPathComponent:@"document.md"];
    if (![KozoStr(q, @"text") writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]) fail(@"storage");
    NSString *name = KozoStr(q, @"name");
    return @{@"path" : path, @"name" : name.length ? name : @"Kozo.md", @"type" : @"text/markdown"};
  }
  if ([op isEqualToString:@"asset_save"] || [op isEqualToString:@"asset_copy"]) {
    NSString *hash = KozoStr(q, @"hash");
    NSString *ext = KozoStr(q, @"ext");
    if ([hash rangeOfString:@"^[0-9a-f]{64}$" options:NSRegularExpressionSearch].location == NSNotFound ||
        [ext rangeOfString:@"^[a-z0-9]{1,10}$" options:NSRegularExpressionSearch].location == NSNotFound) fail(@"invalid_source");
    NSString *src = [self original:q hash:hash ext:ext];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:src]) fail(@"missing_original");
    if ([fm fileExistsAtPath:KozoPrivateZipMarker(src)] || [ext isEqualToString:@"zip"]) fail(@"reserved_archive_path");
    NSString *temp = [@"export:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    NSString *dir = [self folder:q manifest:temp type:@"export" create:YES];
    NSString *rawName = KozoStr(q, @"name");
    NSString *name = rawName.length ? [KozoCore fileName:rawName] : [NSString stringWithFormat:@"image-%@.%@", [hash substringToIndex:8], ext];
    NSString *dst = [dir stringByAppendingPathComponent:name];
    if (![fm copyItemAtPath:src toPath:dst error:NULL]) fail(@"storage");
    return @{@"path" : dst, @"name" : name, @"type" : (KozoMediaType(src) ?: @"application/octet-stream")};
  }
  NSString *dir = [self folder:q manifest:KozoStr(q, @"manifest") type:@"export" create:NO];
  NSString *name = read_value([dir stringByAppendingPathComponent:@"name"]);
  long long parts = KozoNum(q, @"parts", -1);
  NSFileManager *fm = NSFileManager.defaultManager;
  BOOL backup = KozoBool(q, @"backup") && [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"backup"]];
  if (parts < 0 || [fm fileExistsAtPath:part_path(dir, @"part", parts)]) fail(@"invalid_archive_parts");
  NSMutableSet *entries = [NSMutableSet new], *files = [NSMutableSet new];
  NSMutableDictionary *dirs = [NSMutableDictionary new];
  NSMutableArray *missing = [NSMutableArray new];
  for (long long p = 0; p < parts; p++) {
    @autoreleasepool {
      for (id entry in read_value(part_path(dir, @"part", p))) {
        NSString *path = KozoStr(entry, @"path");
        BOOL directory = [KozoStr(entry, @"kind") isEqualToString:@"folder"];
        path_entry(path, directory, entries, files, dirs);
        if (protected_path(path) && !backup) fail(@"reserved_archive_path");
        if (!directory) backup_path(path);
        id asset = [entry isKindOfClass:NSDictionary.class] ? entry[@"asset"] : nil;
        NSString *privateHash = directory ? @"" : original_hash(path);
        long long size = KozoNum(asset, @"size", -1);
        if (privateHash.length && (![privateHash isEqualToString:KozoStr(asset, @"hash")] ||
            ![KozoStr(asset, @"ext") isEqualToString:@"zip"] || size < 0)) fail(@"invalid_archive_entry");
        if (asset) {
          NSString *file = [self original:q hash:source_name(asset)
                     ext:ext_of([@"original." stringByAppendingString:KozoStr(asset, @"ext")])];
          NSDictionary *attributes = [fm attributesOfItemAtPath:file error:NULL];
          if (!attributes) [missing addObject:path];
          else if (privateHash.length && attributes.fileSize != (unsigned long long)size) fail(@"size_mismatch");
          if (!privateHash.length && [fm fileExistsAtPath:KozoPrivateZipMarker(file)]) fail(@"reserved_archive_path");
        }
      }
    }
  }
  if (missing.count) return @{@"missing" : missing};
  NSString *output = [dir stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"zip"]];
  zipFile z = zipOpen64(output.fileSystemRepresentation, APPEND_STATUS_CREATE);
  if (!z) fail(@"storage");
  @try {
    for (long long p = 0; p < parts; p++) {
      @autoreleasepool {
        for (id entry in read_value(part_path(dir, @"part", p))) {
          [self require:q];
          NSString *path = KozoStr(entry, @"path");
          BOOL directory = [KozoStr(entry, @"kind") isEqualToString:@"folder"];
          if (directory) path = [path stringByAppendingString:@"/"];
          id asset = !directory && [entry isKindOfClass:NSDictionary.class] ? entry[@"asset"] : nil;
          NSString *file = asset ? [self original:q hash:source_name(asset)
              ext:ext_of([@"original." stringByAppendingString:KozoStr(asset, @"ext")])] : nil;
          NSData *text = file || directory ? nil : [KozoStr(entry, @"text") dataUsingEncoding:NSUTF8StringEncoding];
          unsigned long long length = file ? [fm attributesOfItemAtPath:file error:NULL].fileSize : text.length;
          zip_fileinfo properties = {0};
          properties.external_fa = ((uLong)(directory ? S_IFDIR | 0700 : S_IFREG | 0600)) << 16;
          require_zip(zipOpenNewFileInZip4_64(z, path.UTF8String, &properties, NULL, 0, NULL, 0, NULL,
                          directory ? 0 : Z_DEFLATED, Z_DEFAULT_COMPRESSION, 0, -MAX_WBITS, DEF_MEM_LEVEL, Z_DEFAULT_STRATEGY,
                          NULL, 0, (3u << 8) | 20u, 1u << 11, length >= UINT32_MAX));
          if (file) {
            NSInputStream *in = [NSInputStream inputStreamWithFileAtPath:file];
            if (!in) fail(@"missing_original");
            [in open];
            @try {
              long long expected = original_hash(path).length ? KozoNum(asset, @"size", -1) : (long long)length;
              [self transfer:q pull:^NSData * { return stream_frame(in); } length:expected hash:source_name(asset)
                       write:^(NSData *frame) { require_zip(zipWriteInFileInZip(z, frame.bytes, (uInt)frame.length)); }];
            } @finally {
              [in close];
            }
          } else {
            NSUInteger offset = 0;
            while (offset < text.length) {
              NSUInteger n = MIN(text.length - offset, 64 * 1024);
              require_zip(zipWriteInFileInZip(z, (const uint8_t *)text.bytes + offset, (uInt)n));
              offset += n;
            }
          }
          require_zip(zipCloseFileInZip(z));
        }
      }
    }
    int code = zipClose(z, NULL);
    z = NULL;
    require_zip(code);
    [self require:q];
  } @catch (NSException *e) {
    if (z) zipClose(z, NULL);
    [fm removeItemAtPath:output error:NULL];
    @throw e;
  }
  return @{@"path" : output, @"name" : name, @"type" : @"application/zip"};
}
@end
