#import "KozoReplica.h"
#import "KozoReplicaArchive.h"
#import "KozoJson.h"
#import "KozoServerUrl.h"

#import <CommonCrypto/CommonDigest.h>
#import <stdatomic.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

static int full_sync_fd(int fd) {
  if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
  return fsync(fd);
}

static void reject(NSString *why) {
  @throw [NSException exceptionWithName:@"kozo.replica" reason:why userInfo:nil];
}

static BOOL matches(NSString *text, NSString *pattern) {
  return [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static NSDictionary *reply(id q, BOOL ok, NSDictionary *fields) {
  NSMutableDictionary *r = [@{@"store" : @(KozoNum(q, @"id", 0)), @"ok" : @(ok),
      @"owner" : KozoStr(q, @"owner"), @"ws" : KozoStr(q, @"ws"), @"generation" : KozoStr(q, @"generation")} mutableCopy];
  [r addEntriesFromDictionary:fields];
  return r;
}

static NSString *sha_hex(const uint8_t *bytes) {
  NSMutableString *hash = [NSMutableString stringWithCapacity:64];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hash appendFormat:@"%02x", bytes[i]];
  return hash;
}

static NSString *hash_field(id q, NSString *field) {
  NSString *value = KozoStr(q, field);
  if (!matches(value, @"^[0-9a-f]{64}$")) reject(@"invalid_hash");
  return value;
}

static NSString *asset_ext(id q) {
  NSString *ext = KozoStr(q, @"ext");
  if (!matches(ext, @"^[a-z0-9]{1,10}$")) reject(@"invalid_extension");
  return ext;
}

static NSString *server_root(id q) {
  NSString *ws = KozoStr(q, @"server_ws");
  if (!matches(ws, @"^[A-Za-z0-9_-]+$")) reject(@"invalid_server_workspace");
  return [KozoPaths workspace:ws];
}

static void make_directory(NSString *path) {
  NSFileManager *fm = NSFileManager.defaultManager;
  BOOL directory = NO;
  if ([fm fileExistsAtPath:path isDirectory:&directory] && directory) return;
  NSString *parent = path.stringByDeletingLastPathComponent;
  if (!parent.length || [path isEqualToString:parent]) reject(@"storage");
  make_directory(parent);
  if (![fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:NULL]) {
    if (![fm fileExistsAtPath:path isDirectory:&directory] || !directory) reject(@"storage");
  }
  int fd = open(parent.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (fd < 0) reject(@"storage");
  int result = full_sync_fd(fd);
  close(fd);
  if (result != 0) reject(@"storage");
}

const NSUInteger KozoMaxTextBytes = 64u << 20;

NSString *KozoMediaType(NSString *name) {
  NSDictionary *types = @{@"jpg" : @"image/jpeg", @"jpeg" : @"image/jpeg", @"png" : @"image/png", @"gif" : @"image/gif",
      @"webp" : @"image/webp", @"avif" : @"image/avif", @"svg" : @"image/svg+xml", @"mp4" : @"video/mp4",
      @"m4v" : @"video/mp4", @"mov" : @"video/quicktime", @"webm" : @"video/webm", @"mp3" : @"audio/mpeg",
      @"m4a" : @"audio/mp4"};
  return types[name.pathExtension.lowercaseString];
}

@implementation KozoReplica {
  NSString *_root, *_person, *_owner, *_generation, *_mediaSalt;
  KozoClient *_client;
  NSObject *_originalsLock;
  NSMutableSet<NSString *> *_blocked;
  NSMutableDictionary<NSString *, NSDictionary *> *_picks, *_media;
  BOOL _restore, _wholeLocked;
  _Atomic(unsigned long long) _epoch;
}

- (instancetype)initWithRoot:(NSString *)root client:(KozoClient *)client {
  if ((self = [super init])) {
    _root = [root copy];
    _client = client;
    _originalsLock = [NSObject new];
    _person = _owner = _generation = _mediaRoot = @"";
    _mediaSalt = NSUUID.UUID.UUIDString;
    _blocked = [NSMutableSet new];
    _picks = [NSMutableDictionary new];
    _media = [NSMutableDictionary new];
    _restore = YES;
  }
  return self;
}

- (NSObject *)originalsLock {
  return _originalsLock;
}

- (unsigned long long)epoch {
  return atomic_load(&_epoch);
}

- (void)changed {
  NSArray<NSDictionary *> *discarded;
  @synchronized(self) {
    atomic_fetch_add(&_epoch, 1);
    _person = _owner = _generation = @"";
    _restore = NO;
    _wholeLocked = YES;
    [_blocked removeAllObjects];
    discarded = _picks.allValues;
    [_picks removeAllObjects];
    [_media removeAllObjects];
  }
  for (NSDictionary *pick in discarded) {
    id<KozoSource> source = pick[@"source"];
    if ([source respondsToSelector:@selector(finished)]) [source finished];
  }
}

- (NSString *)originKey {
  return [KozoPaths encode:_client.origin];
}

- (void)verified:(id)profile {
  NSString *user = [profile isKindOfClass:NSDictionary.class] ? KozoStr(profile[@"user"], @"id") : @"";
  if (!user.length) return;
  @synchronized(self) {
    NSString *owner = [NSString stringWithFormat:@"%@/%@", self.originKey, [KozoPaths encode:user]];
    if (_person.length && ![_person isEqualToString:owner]) [self changed];
    _person = owner;
    _restore = NO;
    _wholeLocked = NO;
  }
}

- (BOOL)allows:(id)scope {
  @synchronized(self) {
    return _generation.length && [_owner isEqualToString:KozoStr(scope, @"owner")] &&
        [_generation isEqualToString:KozoStr(scope, @"generation")] && ![_blocked containsObject:KozoStr(scope, @"ws")];
  }
}

- (NSDictionary *)headers:(id)scope {
  NSString *owner = KozoStr(scope, @"owner");
  NSString *user = owner.pathComponents.lastObject.stringByRemovingPercentEncoding ?: @"";
  if (!matches(user, @"^[A-Za-z0-9_-]+$")) reject(@"invalid_owner");
  return @{@"X-Kozo-Expected-User" : user};
}

- (BOOL)allowsRecord:(NSString *)key request:(NSDictionary *)q {
  NSString *owner = [KozoLocalStore ownerOf:key];
  NSArray<NSString *> *pieces = [key componentsSeparatedByString:@"/"];
  if (pieces.count != 4) return NO;
  NSString *ws = KozoStr(q, @"ws");
  NSString *want = KozoStr(q, @"owner");
  if (want.length && (![want isEqualToString:owner] || (ws.length && ![[KozoPaths encode:ws] isEqualToString:pieces[2]]))) return NO;
  @synchronized(self) {
    NSString *local = pieces[2].stringByRemovingPercentEncoding ?: @"";
    NSString *generation = KozoStr(q, @"generation");
    if (generation.length || [pieces[3] hasPrefix:@"%00sync%2F"]) {
      return [self allows:@{@"owner" : owner, @"ws" : local, @"generation" : generation.length ? generation : _generation}];
    }
    return !_wholeLocked && [_person isEqualToString:owner] && ![_blocked containsObject:local];
  }
}

- (NSString *)store:(KozoLocalStore *)store answer:(id)q {
  if ([KozoStr(q, @"op") isEqualToString:@"open"]) {
    NSMutableDictionary *request = [q mutableCopy];
    @synchronized(self) {
      NSMutableArray *omitted = [NSMutableArray new];
      for (NSString *ws in _blocked) [omitted addObject:[KozoPaths encode:ws]];
      request[@"omit"] = omitted;
    }
    q = request;
  }
  NSString *response = [store answer:KozoJsonString(q)];
  if (!KozoStr(q, @"generation").length) return response;
  NSMutableDictionary *fields = [KozoJsonParse(response) mutableCopy];
  for (NSString *key in @[@"owner", @"ws", @"generation"]) fields[key] = KozoStr(q, key);
  return KozoJsonString(fields);
}

- (NSString *)answer:(id)q store:(KozoLocalStore *)store {
  @try {
    NSString *op = KozoStr(q, @"op"), *ws = KozoStr(q, @"ws"), *want = KozoStr(q, @"owner");
    if ([op isEqualToString:@"uuid"]) {
      long long count = KozoNum(q, @"count", 1);
      if (count < 0 || count > 1024) reject(@"invalid_count");
      NSMutableArray *ids = [NSMutableArray new];
      for (long long i = 0; i < count; i++) [ids addObject:NSUUID.UUID.UUIDString.lowercaseString];
      return KozoJsonString(reply(q, YES, @{@"ids" : ids}));
    }
    if ([op isEqualToString:@"sha256"]) {
      id items = [q isKindOfClass:NSDictionary.class] ? q[@"items"] : nil;
      if (!items) return KozoJsonString(reply(q, YES, @{@"sha256" : [KozoLocalStore name:KozoStr(q, @"text")]}));
      if (![items isKindOfClass:NSArray.class]) reject(@"invalid_digest_page");
      [self require:q];
      for (id item in items) {
        @autoreleasepool {
          if (![item isKindOfClass:NSDictionary.class] || ![item[@"text"] isKindOfClass:NSString.class]) reject(@"invalid_digest_page");
          NSString *text = item[@"text"];
          if ([text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] != (unsigned long long)KozoNum(item, @"size", -1) ||
              ![[KozoLocalStore name:text] isEqualToString:KozoStr(item, @"sha256")]) reject(@"hash_mismatch");
        }
      }
      [self require:q];
      return KozoJsonString(reply(q, YES, @{}));
    }
    if ([op isEqualToString:@"storage"]) {
      if (ws.length || ![self allows:q]) reject(@"locked");
      NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:_root error:NULL];
      NSNumber *available = fs[NSFileSystemFreeSize];
      NSMutableDictionary *fields = [@{@"usage" : @0, @"quota" : available ?: @0,
          @"persisted" : @YES, @"shell_ready" : @YES} mutableCopy];
      if (available && available.longLongValue >= 0) fields[@"available_bytes"] = available;
      return KozoJsonString(reply(q, YES, fields));
    }
    if ([op isEqualToString:@"unlock"] || [op isEqualToString:@"lock"]) {
      NSArray<NSDictionary *> *discardedPicks = nil;
      @synchronized(self) {
        if ([op isEqualToString:@"lock"]) {
          if ([want isEqualToString:_owner]) {
            if (ws.length) {
              [_blocked addObject:ws];
              NSMutableArray *keys = [NSMutableArray new];
              NSMutableArray *removed = [NSMutableArray new];
              for (NSString *k in _picks) {
                NSDictionary *p = _picks[k];
                if ([KozoStr(p[@"scope"], @"owner") isEqualToString:want] && [KozoStr(p[@"scope"], @"ws") isEqualToString:ws]) {
                  [keys addObject:k];
                  [removed addObject:p];
                }
              }
              [_picks removeObjectsForKeys:keys];
              discardedPicks = removed;
            } else {
              _owner = _generation = @"";
              _wholeLocked = YES;
              [_blocked removeAllObjects];
              [_media removeAllObjects];
              discardedPicks = _picks.allValues;
              [_picks removeAllObjects];
            }
          }
        } else {
          if (!want.length || !([want isEqualToString:_person] || [want isEqualToString:[self.originKey stringByAppendingString:@"/local"]])) {
            reject(@"locked");
          }
          if (ws.length) {
            if (![want isEqualToString:_owner] || !_generation.length) reject(@"locked");
            [_blocked removeObject:ws];
          } else if (![want isEqualToString:_owner] || !_generation.length) {
            _owner = want;
            _generation = NSUUID.UUID.UUIDString.lowercaseString;
            [_blocked removeAllObjects];
            [_media removeAllObjects];
          }
          _wholeLocked = NO;
          return KozoJsonString(reply(q, YES, @{@"generation" : _generation}));
        }
      }
      for (NSDictionary *pick in discardedPicks) {
        id<KozoSource> source = pick[@"source"];
        if ([source respondsToSelector:@selector(finished)]) [source finished];
      }
      return KozoJsonString(reply(q, YES, @{}));
    }
    if ([op isEqualToString:@"session"] || [op isEqualToString:@"keep_session"]) {
      if (![KozoStr(q, @"key") isEqualToString:self.originKey]) reject(@"locked");
      NSString *r = [store answer:KozoJsonString(q)];
      if ([op isEqualToString:@"session"]) {
        id profile = KozoJsonParse(KozoStr(KozoJsonParse(r), @"value"));
        @synchronized(self) {
          if (_restore && !KozoBool(profile, @"ended")) [self verified:profile];
        }
      }
      return r;
    }
    if ([op isEqualToString:@"guest_list"] || [op isEqualToString:@"guest_claim"]) {
      if (![self allows:q]) reject(@"locked");
      if ([op isEqualToString:@"guest_list"]) return [self store:store answer:q];
      return [self claim:q store:store];
    }
    if ([op isEqualToString:@"open"]) {
      @synchronized(self) {
        BOOL allowed = KozoStr(q, @"generation").length ? [self allows:q] : want.length && !_wholeLocked && ([_person isEqualToString:want] || [_owner isEqualToString:want]);
        if (!allowed || (ws.length && ![self allows:q])) reject(@"locked");
      }
      return [self store:store answer:q];
    }
    if ([op isEqualToString:@"get"]) {
      if (![self allowsRecord:KozoStr(q, @"key") request:q]) reject(@"locked");
      return [self store:store answer:q];
    }
    if ([op isEqualToString:@"commit"]) {
      @synchronized(self) {
        if (![self allows:q] || (q[@"import"] && !ws.length)) reject(@"locked");
        for (NSString *field in @[@"put", @"del"]) {
          for (id row in KozoList(q, field)) if (![self allowsRecord:KozoStr(row, @"key") request:q]) reject(@"locked");
        }
      }
      return [self store:store answer:q];
    }
    [self require:q];
    if ([op isEqualToString:@"zip_discard"]) {
      id receipt = KozoJsonParse([store answer:KozoJsonString(@{@"op" : @"workspace_version", @"owner" : want,
                @"ws" : ws, @"manifest" : KozoStr(q, @"manifest")})]);
      if (!KozoBool(receipt, @"ok")) reject(KozoStr(receipt, @"error"));
      if (KozoBool(receipt, @"archive_committed")) return KozoJsonString(reply(q, YES, @{}));
    }
    long long version = -1;
    if ([op isEqualToString:@"zip_stage"] || ([op isEqualToString:@"zip_begin"] && KozoBool(q, @"records"))) {
      id response = KozoJsonParse([store answer:KozoJsonString(@{@"op" : @"workspace_version", @"owner" : want, @"ws" : ws})]);
      if (!KozoBool(response, @"ok")) reject(KozoStr(response, @"error"));
      version = KozoNum(response, @"workspace_version", -1);
    }
    return KozoJsonString(reply(q, YES, [self fileOperation:op request:q workspaceVersion:version]));
  } @catch (NSException *e) {
    return KozoJsonString(reply(q, NO, @{@"error" : e.reason ?: @"storage"}));
  }
}

- (NSString *)claim:(NSDictionary *)q store:(KozoLocalStore *)store {
  [self require:q];
  NSMutableDictionary *request = [q mutableCopy];
  request[@"op"] = @"guest_prepare";
  NSString *preflight = [self store:store answer:request];
  id prepared = KozoJsonParse(preflight);
  if (!KozoBool(prepared, @"ok") || KozoBool(prepared, @"claimed")) return preflight;
  NSString *owner = KozoStr(q, @"owner");
  NSRange slash = [owner rangeOfString:@"/"];
  if (slash.location == NSNotFound || slash.location == 0) reject(@"invalid_claimant");
  NSString *guest = [[owner substringToIndex:slash.location] stringByAppendingString:@"/local"];
  NSDictionary *source = @{@"owner" : guest, @"ws" : KozoStr(q, @"ws")};
  NSString *dir = [self original:source hash:@"" ext:@""].stringByDeletingLastPathComponent;
  NSError *error = nil;
  NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:&error];
  if (!files && error.code != NSFileReadNoSuchFileError && error.code != NSFileNoSuchFileError) reject(@"unreadable_originals");
  for (NSString *name in files) {
    @autoreleasepool {
      if (!matches(name, @"^[0-9a-f]{64}\\.[a-z0-9]{1,10}$")) continue;
      NSString *file = [dir stringByAppendingPathComponent:name];
      NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:file error:NULL];
      if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) reject(@"unreadable_original");
      if ([NSFileManager.defaultManager fileExistsAtPath:KozoPrivateZipMarker(file)]) {
        KozoMarkPrivateZip([self original:q hash:[name substringToIndex:64] ext:name.pathExtension]);
      }
      NSInputStream *in = [NSInputStream inputStreamWithFileAtPath:file];
      if (!in) reject(@"unreadable_original");
      [in open];
      @try {
        [self asset:q ext:name.pathExtension size:(long long)attributes.fileSize expected:[name substringToIndex:64]
                pull:^NSData * {
          uint8_t bytes[64 * 1024];
          NSInteger n = [in read:bytes maxLength:sizeof bytes];
          if (n < 0) reject(@"unreadable_original");
          return n ? [NSData dataWithBytes:bytes length:(NSUInteger)n] : nil;
        } type:@"" staging:nil];
      } @finally {
        [in close];
      }
    }
  }
  [self require:q];
  request[@"op"] = @"guest_publish";
  request[@"proof"] = @(KozoNum(prepared, @"proof", -1));
  return [self store:store answer:request];
}

- (void)require:(id)scope {
  if (!KozoStr(scope, @"ws").length || ![self allows:scope]) reject(@"locked");
}

- (NSString *)original:(id)scope hash:(NSString *)hash ext:(NSString *)ext {
  NSString *scopePath = [[@"originals" stringByAppendingPathComponent:[KozoLocalStore name:KozoStr(scope, @"owner")]]
                        stringByAppendingPathComponent:[KozoLocalStore name:KozoStr(scope, @"ws")]];
  NSString *dir = [_root stringByAppendingPathComponent:scopePath];
  return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", hash, ext]];
}

- (NSString *)picked:(id)scope kind:(NSString *)kind name:(NSString *)name type:(NSString *)type source:(id<KozoSource>)source {
  @synchronized(self) {
    if (![self allows:scope] || !KozoStr(scope, @"ws").length) return nil;
    NSString *key = [@"picker:" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    _picks[key] = @{@"scope" : scope, @"kind" : kind, @"name" : name, @"type" : type, @"source" : source};
    NSString *value = KozoJsonString(@{@"owner" : KozoStr(scope, @"owner"), @"ws" : KozoStr(scope, @"ws"),
      @"generation" : KozoStr(scope, @"generation"), @"uid" : @(KozoNum(scope, @"uid", 0)), @"object_id" : KozoStr(scope, @"object_id"),
      @"object_generation" : @(KozoNum(scope, @"object_generation", 0)), @"target_path" : KozoStr(scope, @"target_path"), @"restore" : @(KozoBool(scope, @"restore")), @"kind" : kind, @"source" : key, @"name" : name,
      @"mime" : type, @"size" : @([source length])});
    return KozoJsonString(@{@"host" : @"picked", @"value" : value});
  }
}

- (void)consumed:(id)q pick:(NSDictionary *)pick {
  NSString *idKey = KozoStr(q, @"source");
  @synchronized(self) {
    if (_picks[idKey] != pick) return;
    [_picks removeObjectForKey:idKey];
  }
  id<KozoSource> src = pick[@"source"];
  if ([src respondsToSelector:@selector(finished)]) [src finished];
}

- (NSDictionary *)pick:(id)q kind:(NSString *)kind {
  @synchronized(self) {
    NSDictionary *p = _picks[KozoStr(q, @"source")];
    for (NSString *key in @[@"owner", @"ws", @"generation"]) {
      if (![KozoStr(p[@"scope"], key) isEqualToString:KozoStr(q, key)]) reject(@"invalid_picker_source");
    }
    if (![p[@"kind"] isEqualToString:kind]) reject(@"invalid_picker_source");
    return p;
  }
}

- (NSDictionary *)media:(NSString *)token {
  @synchronized(self) {
    NSDictionary *item = _media[token];
    if (!item || ![self allows:item[@"scope"]]) {
      [_media removeObjectForKey:token];
      return nil;
    }
    return item;
  }
}

/// Both streams yield at most one frame. Hash verification is over the original bytes, ahead of decoding.
- (NSString *)transfer:(id)q pull:(NSData *(^)(void))pull length:(long long)size hash:(NSString *)expected
                  write:(void (^)(NSData *))write {
  CC_SHA256_CTX digest;
  CC_SHA256_Init(&digest);
  long long count = 0;
  for (;;) {
    @autoreleasepool {
      [self require:q];
      NSData *frame = pull();
      if (!frame.length) break;
      if (frame.length > (unsigned long long)((size >= 0 ? size : LLONG_MAX) - count)) reject(@"size_mismatch");
      count += (long long)frame.length;
      CC_SHA256_Update(&digest, frame.bytes, (CC_LONG)frame.length);
      write(frame);
    }
  }
  [self require:q];
  if (size >= 0 && count != size) reject(@"size_mismatch");
  uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(bytes, &digest);
  NSString *result = sha_hex(bytes);
  if (expected.length && ![expected isEqualToString:result]) reject(@"hash_mismatch");
  return result;
}

- (NSDictionary *)asset:(id)q ext:(NSString *)ext size:(long long)size expected:(NSString *)expected
                    pull:(NSData *(^)(void))pull type:(NSString *)type staging:(NSString *)staging {
  NSString *dir = staging ?: [self original:q hash:@"" ext:@""].stringByDeletingLastPathComponent;
  make_directory(dir);
  NSString *tmp = [dir stringByAppendingPathComponent:[@".stage-" stringByAppendingString:NSUUID.UUID.UUIDString]];
  int fd = open(tmp.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
  if (fd < 0) reject(errno == ENOSPC ? @"quota" : @"storage");
  @try {
    __block long long length = 0;
    NSString *hash = [self transfer:q pull:pull length:size hash:expected write:^(NSData *frame) {
      const uint8_t *tail = frame.bytes;
      NSUInteger left = frame.length;
      while (left) {
        ssize_t n = write(fd, tail, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) reject(errno == ENOSPC ? @"quota" : @"storage");
        tail += n;
        left -= (NSUInteger)n;
        length += n;
      }
    }];
    if (full_sync_fd(fd) != 0) reject(errno == ENOSPC ? @"quota" : @"storage");
    NSString *to = [self original:q hash:hash ext:ext];
    if (staging) {
      to = [staging stringByAppendingPathComponent:to.lastPathComponent];
      if (rename(tmp.fileSystemRepresentation, to.fileSystemRepresentation) != 0) {
        reject(errno == ENOSPC ? @"quota" : @"storage");
      }
    } else {
      @synchronized(_originalsLock) {
        if (rename(tmp.fileSystemRepresentation, to.fileSystemRepresentation) != 0) {
          reject(errno == ENOSPC ? @"quota" : @"storage");
        }
        int directory = open(dir.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (directory < 0) reject(@"storage");
        int synced = full_sync_fd(directory);
        int syncError = errno;
        close(directory);
        if (synced != 0) reject(syncError == ENOSPC ? @"quota" : @"storage");
      }
    }
    return @{@"asset" : @{@"hash" : hash, @"ext" : ext, @"size" : @(length), @"mime" : type.length ? type : (KozoMediaType(to) ?: @"application/octet-stream"),
        @"width" : @0, @"height" : @0}};
  } @finally {
    close(fd);
    unlink(tmp.fileSystemRepresentation);
  }
}

static NSData *read_source(NSInputStream *s) {
  uint8_t bytes[64 * 1024];
  NSInteger n = [s read:bytes maxLength:sizeof bytes];
  if (n < 0) reject(@"unreadable");
  return n ? [NSData dataWithBytes:bytes length:(NSUInteger)n] : nil;
}

- (NSDictionary *)fileOperation:(NSString *)op request:(id)q workspaceVersion:(long long)version {
  if ([op isEqualToString:@"asset_open"]) {
    NSString *file = [self original:q hash:hash_field(q, @"hash") ext:asset_ext(q)];
    if (![NSFileManager.defaultManager fileExistsAtPath:file]) reject(@"missing_original");
    if (!self.mediaRoot.length) reject(@"media_unavailable");
    NSString *token = [KozoLocalStore name:[NSString stringWithFormat:@"%@:%@:%@", _mediaSalt, KozoStr(q, @"generation"), file]];
    @synchronized(self) {
      if (!_media[token]) _media[token] = @{@"scope" : q, @"path" : file, @"mime" : (KozoMediaType(file) ?: @"application/octet-stream")};
    }
    return @{@"url" : [NSString stringWithFormat:@"%@/_kozo_local_media/%@", self.mediaRoot, token]};
  }
  if ([op isEqualToString:@"asset_send"]) {
    NSString *upload = KozoStr(q, @"upload_id");
    NSString *file = [self original:q hash:hash_field(q, @"sha256") ext:asset_ext(q)];
    long long offset = KozoNum(q, @"offset", -1), part = KozoNum(q, @"length", -1);
    NSFileHandle *in;
    @synchronized(_originalsLock) {
      if ([NSFileManager.defaultManager fileExistsAtPath:KozoPrivateZipMarker(file)]) reject(@"private_archive");
      unsigned long long length = [NSFileManager.defaultManager attributesOfItemAtPath:file error:NULL].fileSize;
      if (offset < 0 || part <= 0 || part > 1024 * 1024 || (unsigned long long)offset > length ||
          (unsigned long long)part > length - (unsigned long long)offset || !matches(upload, @"^[0-9a-f]{32}$")) reject(@"invalid_part");
      in = [NSFileHandle fileHandleForReadingAtPath:file];
      if (!in) reject(@"missing_original");
    }
    NSData *bytes;
    @try {
      [in seekToFileOffset:(unsigned long long)offset];
      bytes = [in readDataOfLength:(NSUInteger)part];
    } @finally {
      [in closeFile];
    }
    if (bytes.length != (NSUInteger)part) reject(@"short_part");
    [self require:q];
    NSString *url = [NSString stringWithFormat:@"%@/stages/%@/parts/%lld", server_root(q), upload, offset];
    KozoResponse *r = [_client sendOnce:@"PUT" path:url body:[KozoClient bytes:bytes] contentType:@"application/octet-stream" headers:[self headers:q]];
    [self require:q];
    if (!r.status) reject(@"offline");
    return @{@"status" : @(r.status), @"body" : r.text};
  }
  BOOL body = [op isEqualToString:@"body_fetch"], asset = [op isEqualToString:@"asset_stage"];
  id remote = [q isKindOfClass:NSDictionary.class] ? q[@"remote"] : nil;
  if (body || (asset && [remote isKindOfClass:NSDictionary.class])) {
    id spec = body ? q : remote;
    NSString *hash = hash_field(spec, @"sha256"), *ext = body ? @"" : asset_ext(spec);
    NSString *url = KozoStr(spec, @"url"), *root = server_root(q);
    NSString *relative = body ? [NSString stringWithFormat:@"/sync/content/[A-Za-z0-9_-]+/%@", hash] :
        [NSString stringWithFormat:@"/assets/%@\\.%@", hash, ext];
    NSString *pattern = [NSString stringWithFormat:@"^%@%@(\\?epoch=[A-Za-z0-9_-]+&seq=[0-9]{1,19}&commit_id=[A-Za-z0-9_-]+)?$", root, relative];
    if (!matches(url, pattern)) reject(@"invalid_remote_url");
    KozoStream *r = [_client open:url headers:[self headers:q] readTimeoutMs:KozoClient.readTimeoutMs error:NULL];
    @try {
      if (!r) reject(@"offline");
      if (r.status != 200) reject([NSString stringWithFormat:@"http_%d", r.status]);
      NSData *(^pull)(void) = ^NSData * {
        NSData *frame = [r read:64 * 1024];
        if (r.failed) reject(@"offline");
        return frame;
      };
      long long size = KozoNum(spec, @"size", -1);
      if (size < 0) reject(@"missing_size");
      if (asset) return [self asset:q ext:ext size:size expected:hash pull:pull type:@"" staging:nil];
      return [self readText:q pull:pull size:size hash:hash];
    } @finally {
      [r close];
    }
  }
  if ([op hasPrefix:@"zip_"]) return [self archive:op request:q workspaceVersion:version];
  if (!asset && ![op isEqualToString:@"text_read"]) reject(@"unknown_file_operation");
  NSDictionary *pick = [self pick:q kind:asset ? @"asset" : @"markdown"];
  id<KozoSource> s = pick[@"source"];
  NSInputStream *in = [s open:NULL];
  if (!in) reject(@"unreadable");
  [in open];
  @try {
    NSData *(^pull)(void) = ^NSData * { return read_source(in); };
    NSDictionary *result;
    if (asset) {
      NSString *ext = [pick[@"name"] pathExtension].lowercaseString;
      if (!matches(ext, @"^[a-z0-9]{1,10}$")) reject(@"invalid_extension");
      result = [self asset:q ext:ext size:[s length] expected:@"" pull:pull type:pick[@"type"] staging:nil];
    } else {
      result = [self readText:q pull:pull size:[s length] hash:@""];
    }
    [self consumed:q pick:pick];
    return result;
  } @finally {
    [in close];
  }
}

- (NSDictionary *)readText:(id)q pull:(NSData *(^)(void))pull size:(long long)size hash:(NSString *)hash {
  if (size > (long long)KozoMaxTextBytes) reject(@"text_too_large");
  NSMutableData *data = [NSMutableData new];
  [self transfer:q pull:pull length:size hash:hash write:^(NSData *frame) {
    if (frame.length > KozoMaxTextBytes - data.length) reject(@"text_too_large");
    [data appendData:frame];
  }];
  NSString *text = KozoUTF8(data);
  if (!text) reject(@"invalid_utf8");
  return @{@"text" : text};
}
@end
