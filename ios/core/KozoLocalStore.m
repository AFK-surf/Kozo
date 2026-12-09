#import "KozoLocalStore.h"

#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

#import "KozoJson.h"

static const NSUInteger kCleanMost = 500;

/// A document's file: what it is on the first line, its texts on the second.
@interface KozoRec : NSObject
@property(nonatomic, copy) NSString *key, *head, *body;
@property(nonatomic) long long seq, updated;
@property(nonatomic) BOOL dirty;
@end

@implementation KozoRec
- (instancetype)init {
  if ((self = [super init])) {
    _key = @"";
    _head = @"";
    _body = @"";
  }
  return self;
}
+ (instancetype)of:(id)v {
  KozoRec *r = [KozoRec new];
  r.key = KozoStr(v, @"key");
  r.seq = KozoNum(v, @"seq", 0);
  r.dirty = KozoBool(v, @"dirty");
  r.updated = KozoNum(v, @"updated", 0);
  r.head = KozoStr(v, @"head");
  r.body = KozoStr(v, @"body");
  return r;
}
- (NSDictionary *)headFields {
  return @{@"key" : self.key, @"seq" : @(self.seq), @"dirty" : @(self.dirty), @"updated" : @(self.updated), @"head" : self.head};
}
- (NSDictionary *)json:(BOOL)whole {
  NSMutableDictionary *d = [self.headFields mutableCopy];
  d[@"body"] = whole ? self.body : @"";
  return d;
}
- (NSData *)bytes {
  NSString *s = [NSString stringWithFormat:@"%@\n%@\n", KozoJsonString(self.headFields), KozoJsonString(self.body)];
  return [s dataUsingEncoding:NSUTF8StringEncoding];
}
@end

static NSError *store_error(NSString *why) {
  return [NSError errorWithDomain:@"kozo.store" code:1 userInfo:@{NSLocalizedDescriptionKey : why}];
}

static NSError *posix_error(NSString *what) {
  return store_error([NSString stringWithFormat:@"%@: %s", what, strerror(errno)]);
}

@implementation KozoLocalStore {
  NSString *_root;
  /// The last seq given, by person.
  NSMutableDictionary<NSString *, NSNumber *> *_seqs;
  /// The documents written since the app started: no one else writes here.
  NSMutableSet<NSString *> *_mine;
}

+ (NSUInteger)cleanMost {
  return kCleanMost;
}

- (instancetype)initWithRoot:(NSString *)root {
  if ((self = [super init])) {
    _root = [root copy];
    _seqs = [NSMutableDictionary new];
    _mine = [NSMutableSet new];
  }
  return self;
}

- (NSString *)answer:(NSString *)arg {
  long long ident = 0;
  @try {
    id c = KozoJsonParse(arg);
    if (![c isKindOfClass:NSDictionary.class]) return KozoJsonString(@{@"store" : @0, @"ok" : @NO, @"error" : @"not a question"});
    ident = KozoNum(c, @"id", 0);
    if (!_root) return KozoJsonString(@{@"store" : @(ident), @"ok" : @NO, @"error" : @"no store"});
    NSError *e = nil;
    NSDictionary *r = [self run:ident question:c error:&e];
    if (r) return KozoJsonString(r);
    return KozoJsonString(@{@"store" : @(ident), @"ok" : @NO, @"error" : e.localizedDescription ?: @"failed"});
  } @catch (NSException *x) {
    return KozoJsonString(@{@"store" : @(ident), @"ok" : @NO, @"error" : x.reason ?: x.name});
  }
}

- (NSDictionary *)run:(long long)ident question:(id)c error:(NSError **)error {
  NSString *key = KozoStr(c, @"key"), *owner = KozoStr(c, @"owner"), *op = KozoStr(c, @"op");
  NSString *sessions = [_root stringByAppendingPathComponent:@"session"];
  if ([op isEqualToString:@"session"]) {
    NSString *f = [sessions stringByAppendingPathComponent:[KozoLocalStore name:key]];
    NSString *v = [self isFile:f] ? [self read:f] : @"";
    return @{@"store" : @(ident), @"ok" : @YES, @"value" : v ?: @""};
  }
  if ([op isEqualToString:@"keep_session"]) {
    NSString *f = [sessions stringByAppendingPathComponent:[KozoLocalStore name:key]];
    NSString *value = KozoStr(c, @"value");
    if (!value.length) unlink(f.fileSystemRepresentation);
    else if (![self write:f data:[value dataUsingEncoding:NSUTF8StringEncoding] error:error]) return nil;
    return @{@"store" : @(ident), @"ok" : @YES};
  }
  if ([op isEqualToString:@"keep_folder"]) {
    NSString *value = KozoJsonString(@{@"key" : key, @"value" : KozoStr(c, @"value")});
    NSString *f = [[self folders:[KozoLocalStore ownerOf:key]] stringByAppendingPathComponent:[KozoLocalStore name:key]];
    if (![self write:f data:[value dataUsingEncoding:NSUTF8StringEncoding] error:error]) return nil;
    return @{@"store" : @(ident), @"ok" : @YES};
  }
  if ([op isEqualToString:@"open"]) return [self open:ident owner:owner];
  if ([op isEqualToString:@"get"]) {
    KozoRec *r = [self record:key whole:YES];
    return @{@"store" : @(ident), @"ok" : @YES, @"doc" : r ? [r json:YES] : NSNull.null};
  }
  if ([op isEqualToString:@"commit"]) {
    NSMutableArray<KozoRec *> *puts = [NSMutableArray new];
    for (id p in KozoList(c, @"put")) [puts addObject:[KozoRec of:p]];
    return [self commit:ident puts:puts dels:KozoList(c, @"del") error:error];
  }
  if ([op isEqualToString:@"forget"]) {
    for (NSString *f in [self files:[self docs:owner]]) {
      KozoRec *r = [self head:f];
      if (r && !r.dirty) unlink(f.fileSystemRepresentation);
    }
    for (NSString *f in [self files:[self folders:owner]]) unlink(f.fileSystemRepresentation);
    return @{@"store" : @(ident), @"ok" : @YES};
  }
  if (error) *error = store_error(@"no such operation");
  return nil;
}

- (NSDictionary *)open:(long long)ident owner:(NSString *)owner {
  [self recover:[self docs:owner]];
  NSMutableArray *found = [NSMutableArray new];
  NSMutableArray<KozoRec *> *clean = [NSMutableArray new];
  for (NSString *f in [self files:[self docs:owner]]) {
    KozoRec *r = [self head:f];
    if (!r || ![[KozoLocalStore ownerOf:r.key] isEqualToString:owner] ||
        ![f.lastPathComponent isEqualToString:[KozoLocalStore name:r.key]]) {
      continue;
    }
    if (r.dirty) {
      r = [self whole:f];
      if (!r) continue;
    } else {
      [clean addObject:r];
    }
    [found addObject:[r json:r.dirty]];
  }
  [self trim:clean most:kCleanMost];
  NSMutableArray *folders = [NSMutableArray new];
  for (NSString *f in [self files:[self folders:owner]]) {
    id v = KozoJsonParse([self read:f]);
    if (v) [folders addObject:v];  // (else one listing less)
  }
  return @{@"store" : @(ident), @"ok" : @YES, @"docs" : found, @"folders" : folders};
}

- (NSDictionary *)commit:(long long)ident puts:(NSArray<KozoRec *> *)puts dels:(NSArray *)dels error:(NSError **)error {
  NSMutableArray *clash = [NSMutableArray new];
  for (KozoRec *p in puts) {
    KozoRec *r = [_mine containsObject:p.key] ? nil : [self record:p.key whole:YES];
    if (r && r.dirty && r.seq != p.seq) [clash addObject:[r json:YES]];
  }
  if (clash.count) return @{@"store" : @(ident), @"ok" : @NO, @"clash" : clash};
  // Each file is whole or as it was. They are written in the order given and only then let go of: the app ended in
  // between leaves words twice, never nowhere.
  NSMutableArray *given = [NSMutableArray new];
  for (KozoRec *p in puts) {
    NSString *owner = [KozoLocalStore ownerOf:p.key];
    p.seq = [self next:owner];
    NSString *f = [[self docs:owner] stringByAppendingPathComponent:[KozoLocalStore name:p.key]];
    NSError *e = nil;
    if (![self write:f data:p.bytes error:&e]) {
      // No room: what the server has anyway makes some.
      if (![self makeRoom] || ![self write:f data:p.bytes error:&e]) {
        if (error) *error = e;
        return nil;
      }
    }
    [_mine addObject:p.key];
    [given addObject:@(p.seq)];
  }
  for (id d in dels) {
    NSString *key = KozoStr(d, @"key");
    KozoRec *r = [self record:key whole:NO];
    if (r && (!r.dirty || [_mine containsObject:key] || r.seq == KozoNum(d, @"seq", 0))) {
      unlink([[self docs:[KozoLocalStore ownerOf:key]] stringByAppendingPathComponent:[KozoLocalStore name:key]].fileSystemRepresentation);
    }
  }
  return @{@"store" : @(ident), @"ok" : @YES, @"seqs" : given};
}

/// Lets go of every document the server has anyway: NO when there was none.
- (BOOL)makeRoom {
  BOOL any = NO;
  NSArray *people = [NSFileManager.defaultManager contentsOfDirectoryAtPath:_root error:NULL];
  for (NSString *p in people) {
    NSString *dir = [_root stringByAppendingPathComponent:p];
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&isDir] || !isDir) continue;
    NSMutableArray<KozoRec *> *clean = [NSMutableArray new];
    for (NSString *f in [self files:[dir stringByAppendingPathComponent:@"docs"]]) {
      KozoRec *r = [self head:f];
      if (r && !r.dirty) [clean addObject:r];
    }
    any |= clean.count > 0;
    [self trim:clean most:0];
  }
  return any;
}

- (void)trim:(NSMutableArray<KozoRec *> *)clean most:(NSUInteger)most {
  if (clean.count <= most) return;
  [clean sortWithOptions:NSSortStable
         usingComparator:^NSComparisonResult(KozoRec *a, KozoRec *b) {
           if (a.updated == b.updated) return NSOrderedSame;
           return a.updated > b.updated ? NSOrderedAscending : NSOrderedDescending;
         }];
  for (NSUInteger i = most; i < clean.count; i++) {
    KozoRec *r = clean[i];
    unlink([[self docs:[KozoLocalStore ownerOf:r.key]] stringByAppendingPathComponent:[KozoLocalStore name:r.key]].fileSystemRepresentation);
  }
}

- (long long)next:(NSString *)owner {
  NSNumber *last = _seqs[owner];
  if (!last) {
    long long most = 0;
    for (NSString *f in [self files:[self docs:owner]]) {
      KozoRec *r = [self head:f];
      if (r) most = MAX(most, r.seq);
    }
    last = @(most);
  }
  long long n = last.longLongValue + 1;
  _seqs[owner] = @(n);
  return n;
}

// --- files -----------------------------------------------------------------------------------------------------------

+ (NSString *)ownerOf:(NSString *)key {
  NSRange a = [key rangeOfString:@"/"];
  if (a.location == NSNotFound) return key;
  NSRange b = [key rangeOfString:@"/" options:0 range:NSMakeRange(a.location + 1, key.length - a.location - 1)];
  return b.location == NSNotFound ? key : [key substringToIndex:b.location];
}

+ (NSString *)name:(NSString *)key {
  NSData *d = [key dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
  uint8_t h[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(d.bytes, (CC_LONG)d.length, h);
  NSMutableString *s = [NSMutableString stringWithCapacity:64];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", h[i]];
  return s;
}

- (NSString *)docs:(NSString *)owner {
  return [[_root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"docs"];
}

- (NSString *)folders:(NSString *)owner {
  return [[_root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"folders"];
}

/// The files of `dir` that are records (no name with a dot: not a .tmp left beside one).
- (NSArray<NSString *> *)files:(NSString *)dir {
  NSMutableArray *out = [NSMutableArray new];
  for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
    if (![n containsString:@"."]) [out addObject:[dir stringByAppendingPathComponent:n]];
  }
  return out;
}

- (BOOL)isFile:(NSString *)f {
  BOOL isDir = NO;
  return [NSFileManager.defaultManager fileExistsAtPath:f isDirectory:&isDir] && !isDir;
}

- (NSString *)read:(NSString *)f {
  NSData *d = [NSData dataWithContentsOfFile:f];
  return d ? KozoText(d) : nil;
}

- (KozoRec *)record:(NSString *)key whole:(BOOL)whole {
  NSString *f = [[self docs:[KozoLocalStore ownerOf:key]] stringByAppendingPathComponent:[KozoLocalStore name:key]];
  if (![self isFile:f]) return nil;
  return whole ? [self whole:f] : [self head:f];
}

- (KozoRec *)head:(NSString *)f {
  NSString *s = [self read:f];
  if (!s) return nil;
  NSRange nl = [s rangeOfString:@"\n"];
  NSString *line = nl.location == NSNotFound ? s : [s substringToIndex:nl.location];
  if ([line hasSuffix:@"\r"]) line = [line substringToIndex:line.length - 1];
  id v = KozoJsonParse(line);
  return [v isKindOfClass:NSDictionary.class] ? [KozoRec of:v] : nil;
}

/// The record, or nil where the file is not a whole one.
- (KozoRec *)whole:(NSString *)f {
  NSString *s = [self read:f];
  if (!s) return nil;
  NSRange nl = [s rangeOfString:@"\n"];
  if (nl.location == NSNotFound || ![s hasSuffix:@"\n"] || s.length == nl.location + 1) return nil;
  id head = KozoJsonParse([s substringToIndex:nl.location]);
  id body = KozoJsonParse([s substringFromIndex:nl.location + 1]);
  if (![head isKindOfClass:NSDictionary.class] || ![body isKindOfClass:NSString.class]) return nil;
  KozoRec *r = [KozoRec of:head];
  if (!r.key.length) return nil;
  r.body = body;
  return r;
}

/// What a write that did not end left beside its place.
- (void)recover:(NSString *)dir {
  for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
    if (![n hasSuffix:@".tmp"]) continue;
    NSString *t = [dir stringByAppendingPathComponent:n];
    NSString *f = [dir stringByAppendingPathComponent:[n substringToIndex:n.length - 4]];
    KozoRec *r = [self whole:t];
    KozoRec *there = [self isFile:f] ? [self head:f] : nil;
    if (r && [[KozoLocalStore name:r.key] isEqualToString:f.lastPathComponent] && (!there || there.seq < r.seq)) {
      rename(t.fileSystemRepresentation, f.fileSystemRepresentation);  // (else left for the next start)
      continue;
    }
    unlink(t.fileSystemRepresentation);
  }
}

- (BOOL)write:(NSString *)f data:(NSData *)data error:(NSError **)error {
  NSString *dir = f.stringByDeletingLastPathComponent;
  NSError *e = nil;
  if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&e]) {
    if (error) *error = store_error([NSString stringWithFormat:@"no folder %@: %@", dir, e.localizedDescription]);
    return NO;
  }
  NSString *tmp = [f stringByAppendingString:@".tmp"];
  int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0) {
    if (error) *error = posix_error(@"open");
    return NO;
  }
  const uint8_t *p = data.bytes;
  size_t left = data.length;
  while (left > 0) {
    ssize_t n = write(fd, p, left);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) {
      if (error) *error = posix_error(@"write");
      close(fd);
      unlink(tmp.fileSystemRepresentation);
      return NO;
    }
    p += n;
    left -= (size_t)n;
  }
  if (fsync(fd) != 0) {
    if (error) *error = posix_error(@"fsync");
    close(fd);
    unlink(tmp.fileSystemRepresentation);
    return NO;
  }
  close(fd);
  if (rename(tmp.fileSystemRepresentation, f.fileSystemRepresentation) != 0) {
    if (error) *error = posix_error(@"rename");
    unlink(tmp.fileSystemRepresentation);
    return NO;
  }
  // The move too: the folder forced (it is there as soon as the system writes it where it cannot be).
  int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (dfd >= 0) {
    fsync(dfd);
    close(dfd);
  }
  return YES;
}

@end
