// The iOS bridge's Foundation half (ios/core) against a real HTTP server on the loopback (a stub of Kozo's auth,
// documents, uploads, events and media): sign-in cookies, one shared refresh for a burst of 401s, the API token,
// conflicts passed through, streamed uploads, imports, exports, the event stream, the device's store, the media reader
// and a video's reads. No device, no simulator: clang + Foundation on the Mac (ios/bridge-test.sh), a few seconds.
// The same cases as android/app/src/test/java/surf/afk/kozo/net/BridgeTest.java, and the iOS bridge's own.
#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#import "KozoClient.h"
#import "KozoCookieJar.h"
#import "KozoCore.h"
#import "KozoEvents.h"
#import "KozoJson.h"
#import "KozoLocalStore.h"
#import "KozoReplica.h"
#import "KozoReplicaArchive.h"
#include <sqlite3.h>
#import "KozoMediaProxy.h"
#import "KozoServerUrl.h"
#include "../vendor/minizip/zip.h"

@interface KozoReplica (ArchiveBudgetTest)
- (NSDictionary *)archiveStage:(NSDictionary *)q workspaceVersion:(long long)version byteLimit:(unsigned long long)byteLimit;
@end

static int passed, failed;

#define CHECK(ok, ...)                                                                                       \
  do {                                                                                                       \
    if (!(ok)) [NSException raise:@"check" format:@"%s:%d %@", __FILE__, __LINE__, [NSString stringWithFormat:__VA_ARGS__]]; \
  } while (0)

static void test(NSString *name, void (^c)(void)) {
  NSDate *t0 = NSDate.date;
  @try {
    @autoreleasepool {
      c();
    }
    passed++;
    printf("ok   %-84s %5.0f ms\n", name.UTF8String, -t0.timeIntervalSinceNow * 1000);
  } @catch (NSException *e) {
    failed++;
    printf("FAIL %s: %s\n", name.UTF8String, e.reason.UTF8String);
  }
  fflush(stdout);
}

// --- a stub Kozo server ------------------------------------------------------------------------------------------

@interface KZReq : NSObject
@property(nonatomic, copy) NSString *method, *path, *query;
@property(nonatomic, strong) NSDictionary<NSString *, NSString *> *heads;  // lower-case names
@property(nonatomic) int fd;
@end
@implementation KZReq
- (NSString *)cookie:(NSString *)name {
  for (NSString *kv in [self.heads[@"cookie"] componentsSeparatedByString:@";"]) {
    NSString *t = [kv stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSRange eq = [t rangeOfString:@"="];
    if (eq.location != NSNotFound && [[t substringToIndex:eq.location] isEqualToString:name]) return [t substringFromIndex:eq.location + 1];
  }
  return nil;
}
@end

static BOOL write_all(int fd, NSData *d) {
  const uint8_t *p = d.bytes;
  size_t n = d.length;
  while (n) {
    ssize_t k = send(fd, p, n, 0);
    if (k <= 0) return NO;
    p += k;
    n -= (size_t)k;
  }
  return YES;
}

static NSString *line_of(int fd) {
  NSMutableData *b = [NSMutableData new];
  for (;;) {
    uint8_t c;
    if (recv(fd, &c, 1, 0) != 1) return nil;
    if (c == '\n') break;
    if (c != '\r') [b appendBytes:&c length:1];
  }
  return [[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding];
}

/// The request's body, read whole (`count` only: counted, not kept).
static NSData *body_of(KZReq *r, BOOL countOnly, long long *count) {
  NSMutableData *out = countOnly ? nil : [NSMutableData new];
  long long n = 0;
  uint8_t buf[65536];
  NSString *cl = r.heads[@"content-length"];
  if (cl) {
    long long left = cl.longLongValue;
    while (left > 0) {
      ssize_t k = recv(r.fd, buf, (size_t)MIN((long long)sizeof buf, left), 0);
      if (k <= 0) break;
      [out appendBytes:buf length:(NSUInteger)k];
      n += k;
      left -= k;
    }
  } else if ([r.heads[@"transfer-encoding"] isEqualToString:@"chunked"]) {
    for (;;) {
      NSString *size = line_of(r.fd);
      unsigned long long left = strtoull(size.UTF8String ?: "0", NULL, 16);
      if (!left) {
        line_of(r.fd);
        break;
      }
      while (left > 0) {
        ssize_t k = recv(r.fd, buf, (size_t)MIN((unsigned long long)sizeof buf, left), 0);
        if (k <= 0) break;
        [out appendBytes:buf length:(NSUInteger)k];
        n += k;
        left -= (unsigned long long)k;
      }
      line_of(r.fd);
    }
  }
  if (count) *count = n;
  return out;
}

static void respond(KZReq *r, int status, NSArray<NSString *> *headers, NSData *body) {
  NSMutableString *h = [NSMutableString stringWithFormat:@"HTTP/1.1 %d X\r\n", status];
  BOOL typed = NO;
  for (NSString *x in headers) {
    [h appendFormat:@"%@\r\n", x];
    if ([x.lowercaseString hasPrefix:@"content-type:"]) typed = YES;
  }
  if (!typed) [h appendString:@"Content-Type: application/json\r\n"];
  [h appendFormat:@"Content-Length: %lu\r\nConnection: close\r\n\r\n", (unsigned long)body.length];
  write_all(r.fd, [h dataUsingEncoding:NSUTF8StringEncoding]);
  if (![r.method isEqualToString:@"HEAD"]) write_all(r.fd, body);
}

static void send_json(KZReq *r, int status, NSString *json, NSArray *headers) {
  respond(r, status, headers ?: @[], [json dataUsingEncoding:NSUTF8StringEncoding]);
}

@interface KZStub : NSObject
@property(nonatomic, copy) NSString *origin;
@property(atomic, strong) NSMutableSet<NSString *> *access;
@property(atomic) int refreshes, counter, refreshStatus;
@property(atomic) BOOL refreshWorks;
@property(atomic, copy) NSString *refreshToken, *uploadLength, *imported, *importedWs, *lastRange;
@property(atomic) long long uploaded;
@property(atomic, strong) NSMutableArray<NSString *> *seen;
@property(atomic, strong) NSCondition *eventsGate;
@property(atomic) BOOL eventsOpen;
@property(atomic) int eventStreams;
@end

@implementation KZStub {
  int _fd;
}

- (instancetype)init {
  self = [super init];
  _access = [NSMutableSet new];
  _seen = [NSMutableArray new];
  _refreshWorks = YES;
  _refreshToken = @"r1";
  _uploadLength = _imported = _importedWs = _lastRange = @"";
  _eventsGate = [NSCondition new];
  _fd = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_t len = sizeof a;
  bind(_fd, (struct sockaddr *)&a, sizeof a);
  listen(_fd, 64);
  getsockname(_fd, (struct sockaddr *)&a, &len);
  _origin = [NSString stringWithFormat:@"http://127.0.0.1:%d", ntohs(a.sin_port)];
  [NSThread detachNewThreadWithBlock:^{
    for (;;) {
      int c = accept(self->_fd, NULL, NULL);
      if (c < 0) return;
      int on = 1;
      setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
      [NSThread detachNewThreadWithBlock:^{
        @autoreleasepool {
          [self serve:c];
        }
        close(c);
      }];
    }
  }];
  return self;
}

- (void)stop {
  [self openEvents];
  close(_fd);
}

- (void)openEvents {
  [_eventsGate lock];
  self.eventsOpen = YES;
  [_eventsGate broadcast];
  [_eventsGate unlock];
}

- (void)holdEvents {
  [_eventsGate lock];
  self.eventsOpen = NO;
  [_eventsGate unlock];
}

- (BOOL)authed:(KZReq *)r {
  NSString *auth = r.heads[@"authorization"];
  if (auth) return [auth isEqualToString:@"Bearer kozo_pat_good"];
  NSString *a = [r cookie:@"kozo_access"];
  @synchronized(self) {
    return a && [self.access containsObject:a];
  }
}

- (NSArray *)issue {
  @synchronized(self) {
    NSString *a = [NSString stringWithFormat:@"a%d", ++self.counter];
    [self.access removeAllObjects];
    [self.access addObject:a];
    self.refreshToken = [NSString stringWithFormat:@"r%d", ++self.counter];
    return @[
      [NSString stringWithFormat:@"Set-Cookie: kozo_access=%@; Path=/; HttpOnly; Max-Age=900; SameSite=Lax", a],
      [NSString stringWithFormat:@"Set-Cookie: kozo_refresh=%@; Path=/auth; HttpOnly; Max-Age=2592000", self.refreshToken]
    ];
  }
}

- (void)serve:(int)fd {
  NSString *first = line_of(fd);
  if (!first) return;
  NSArray *parts = [first componentsSeparatedByString:@" "];
  if (parts.count < 2) return;
  KZReq *r = [KZReq new];
  r.fd = fd;
  r.method = parts[0];
  NSString *target = parts[1];
  NSRange q = [target rangeOfString:@"?"];
  r.path = q.location == NSNotFound ? target : [target substringToIndex:q.location];
  r.query = q.location == NSNotFound ? @"" : [target substringFromIndex:q.location + 1];
  NSMutableDictionary *heads = [NSMutableDictionary new];
  for (NSString *h; (h = line_of(fd)) && h.length;) {
    NSRange c = [h rangeOfString:@":"];
    if (c.location != NSNotFound) {
      heads[[h substringToIndex:c.location].lowercaseString] =
          [[h substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
  }
  r.heads = heads;
  NSString *m = r.method, *p = r.path;
  @synchronized(self.seen) {
    [self.seen addObject:[NSString stringWithFormat:@"%@ %@ cookie=%@", m, p, heads[@"cookie"]]];
  }
  if ([m isEqualToString:@"POST"] && [p isEqualToString:@"/auth/password"]) {
    NSString *body = KozoText(body_of(r, NO, NULL));
    if (![body containsString:@"\"paper and ink\""]) return send_json(r, 401, @"{\"code\":\"unauthenticated\"}", nil);
    return send_json(r, 200, @"{\"ok\":true}", [self issue]);
  }
  if ([m isEqualToString:@"POST"] && [p isEqualToString:@"/auth/refresh"]) {
    @synchronized(self) {
      self.refreshes++;
    }
    if (self.refreshStatus) return send_json(r, self.refreshStatus, @"{}", nil);
    usleep(150000);
    if (!self.refreshWorks || ![self.refreshToken isEqualToString:[r cookie:@"kozo_refresh"] ?: @""]) {
      return send_json(r, 401, @"{\"code\":\"unauthenticated\"}", nil);
    }
    return send_json(r, 200, @"{\"ok\":true}", [self issue]);
  }
  if ([m isEqualToString:@"POST"] && [p isEqualToString:@"/auth/logout"]) {
    @synchronized(self) {
      [self.access removeAllObjects];
    }
    return send_json(r, 200, @"{\"ok\":true}",
                     @[ @"Set-Cookie: kozo_access=; Path=/; Max-Age=0", @"Set-Cookie: kozo_refresh=; Path=/auth; Max-Age=0" ]);
  }
  if ([p isEqualToString:@"/go"]) return send_json(r, 302, @"{}", @[ @"Location: /api/v1/auth/me" ]);
  if (![self authed:r]) return send_json(r, 401, @"{\"code\":\"unauthenticated\",\"message\":\"sign in or send a bearer token\"}", nil);
  if ([p isEqualToString:@"/api/v1/auth/me"]) {
    return send_json(r, 200, @"{\"user\":{\"id\":\"usr_1\",\"name\":\"Lin\",\"email\":\"lin@example.com\"},\"scopes\":[\"read\"]}", nil);
  }
  if ([m isEqualToString:@"PUT"] && [p isEqualToString:@"/api/v1/workspaces/ws_1/doc"]) {
    body_of(r, NO, NULL);
    return send_json(r, 409, @"{\"code\":\"conflict\",\"message\":\"changed\",\"details\":{\"current_rev\":\"r9\",\"current_content\":\"# B\"}}", nil);
  }
  if ([m isEqualToString:@"PUT"] && [p isEqualToString:@"/api/v1/workspaces/ws_1/assets"]) {
    self.uploadLength = heads[@"content-length"] ?: @"(none)";
    long long n = 0;
    body_of(r, YES, &n);
    self.uploaded = n;
    return send_json(r, 201, [NSString stringWithFormat:@"{\"asset\":{\"hash\":\"7a3f\",\"path\":\"assets/7a/7a3f.mp4\",\"q\":%@}}", KozoJsonString(r.query)], nil);
  }
  if ([m isEqualToString:@"POST"] && [p hasPrefix:@"/api/v1/workspaces/"] && [p containsString:@"/import/"]) {
    NSString *rest = [p substringFromIndex:@"/api/v1/workspaces/".length];
    self.importedWs = [rest substringToIndex:[rest rangeOfString:@"/"].location];
    self.imported = [NSString stringWithFormat:@"%@ %@", p.lastPathComponent, KozoText(body_of(r, NO, NULL))];
    return send_json(r, 200, @"{\"imported\":[\"notes/a.md\"]}", nil);
  }
  if ([p isEqualToString:@"/api/v1/workspaces/ws_1/export/doc"]) {
    NSString *data = [[@"# A\n" dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    return send_json(r, 200, [NSString stringWithFormat:@"{\"name\":\"a.md\",\"content_type\":\"text/markdown\",\"data_base64\":\"%@\"}", data], nil);
  }
  if ([p isEqualToString:@"/api/v1/workspaces/ws_1/events"]) {
    @synchronized(self) {
      self.eventStreams++;
    }
    write_all(fd, [@"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]);
    write_all(fd, [@": hello\n\nevent: doc.changed\ndata: {\"path\":\"notes/a.md\",\r\ndata: \"rev\":\"r2\"}\n\nevent: something.else\ndata: {}\n\n"
                   @"event: folder.moved\ndata: {\"from\":\"a\"}\n\nevent: workspace.changed\ndata: {}\n\n"
                      dataUsingEncoding:NSUTF8StringEncoding]);
    [self.eventsGate lock];
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!self.eventsOpen && [self.eventsGate waitUntilDate:until]) {
    }
    [self.eventsGate unlock];
    return;
  }
  if ([p isEqualToString:@"/api/v1/workspaces/ws_1/assets/7a3f.png"] || [p isEqualToString:@"/api/v1/workspaces/ws_1/assets/film.mp4"]) {
    BOOL film = [p hasSuffix:@".mp4"];
    NSUInteger size = film ? 600000 : 1000;
    NSMutableData *all = [NSMutableData dataWithLength:size];
    uint8_t *b = all.mutableBytes;
    for (NSUInteger i = 0; i < size; i++) b[i] = (uint8_t)(i * 7 + i / 256);
    NSString *range = heads[@"range"];
    self.lastRange = range ?: @"(none)";
    NSString *type = film ? @"Content-Type: video/mp4" : @"Content-Type: image/png";
    long long from = -1, to = -1;
    if ([range hasPrefix:@"bytes="]) {
      NSArray *ft = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
      from = [ft[0] longLongValue];
      to = [ft[1] length] ? [ft[1] longLongValue] : (long long)size - 1;
    }
    if (from >= 0 && !(film && [self.lastRange isEqualToString:@"ignore"])) {
      to = MIN(to, (long long)size - 1);
      return respond(r, 206,
                     @[ type, @"Accept-Ranges: bytes", [NSString stringWithFormat:@"Content-Range: bytes %lld-%lld/%lu", from, to, (unsigned long)size] ],
                     [all subdataWithRange:NSMakeRange((NSUInteger)from, (NSUInteger)(to - from + 1))]);
    }
    return respond(r, 200, @[ type, @"Accept-Ranges: bytes" ], all);
  }
  send_json(r, 404, @"{\"code\":\"not_found\"}", nil);
}
@end

// --- the app's side, faked ---------------------------------------------------------------------------------------------

@interface KZCreds : NSObject <KozoCredentials>
@property(atomic, copy) NSString *tok;
@property(atomic) int refused, ended;
@end
@implementation KZCreds
- (instancetype)init {
  self = [super init];
  _tok = @"";
  return self;
}
- (NSString *)token {
  return self.tok;
}
- (void)tokenRefused {
  self.refused++;
  self.tok = @"";
}
- (void)sessionEnded {
  self.ended++;
}
@end

@interface KZPlatform : NSObject <KozoPlatform>
@property(atomic) int wakes, picks, pickImports;
@property(atomic, copy) NSString *lastPickWs, *lastPickImportWs, *origin, *token, *cookies, *loginUrl, *savedName, *copiedType;
@property(atomic, strong) NSData *saved, *copied;
@property(atomic, strong) NSMutableArray *media;  // [rid, data, total, more]
@end
@implementation KZPlatform
- (instancetype)init {
  self = [super init];
  _lastPickWs = _lastPickImportWs = _origin = _token = _cookies = _loginUrl = _savedName = @"";
  _media = [NSMutableArray new];
  return self;
}
- (void)wake {
  self.wakes++;
}
- (void)keepOrigin:(NSString *)o {
  self.origin = o;
}
- (void)keepToken:(NSString *)t {
  self.token = t;
}
- (void)keepCookies:(NSString *)c {
  self.cookies = c;
}
- (void)pick:(NSString *)ws {
  self.picks++;
  self.lastPickWs = ws;
}
- (void)pickImport:(NSString *)ws {
  self.pickImports++;
  self.lastPickImportWs = ws;
}
- (void)save:(NSString *)name type:(NSString *)type data:(NSData *)data done:(void (^)(BOOL))done {
  self.savedName = name;
  self.saved = data;
  done(YES);
}
- (void)saveFile:(NSString *)path name:(NSString *)name type:(NSString *)type done:(void (^)(BOOL))done {
  self.savedName = name;
  self.saved = [NSData dataWithContentsOfFile:path];
  done(self.saved != nil);
}
- (void)copyImage:(NSString *)path type:(NSString *)type done:(void (^)(BOOL))done {
  self.copiedType = type;
  self.copied = [NSData dataWithContentsOfFile:path];
  done(self.copied != nil);
}
- (void)openLogin:(NSString *)url {
  self.loginUrl = url;
}
- (void)mediaRead:(long long)rid data:(NSData *)data total:(double)total more:(BOOL)more {
  @synchronized(self.media) {
    [self.media addObject:@[ @(rid), data, @(total), @(more) ]];
  }
}
@end

@interface KZSource : NSObject <KozoSource>
@property(nonatomic, strong) NSData *data;  // or generated
@property(nonatomic) long long n;
@property(atomic) BOOL done;
@end
@implementation KZSource
+ (instancetype)bytes:(NSString *)s {
  KZSource *x = [KZSource new];
  x.data = [s dataUsingEncoding:NSUTF8StringEncoding];
  x.n = (long long)x.data.length;
  return x;
}
+ (instancetype)generated:(long long)n {
  KZSource *x = [KZSource new];
  x.n = n;
  return x;
}
- (NSInputStream *)open:(NSError **)error {
  if (self.data) return [NSInputStream inputStreamWithData:self.data];
  // n bytes of 'k', made as they are read: never whole in memory (a bound pair, filled on a thread)
  CFReadStreamRef rs;
  CFWriteStreamRef ws;
  CFStreamCreateBoundPair(NULL, &rs, &ws, 1 << 20);
  NSOutputStream *out = CFBridgingRelease(ws);
  long long n = self.n;
  [NSThread detachNewThreadWithBlock:^{
    [out open];
    uint8_t buf[65536];
    memset(buf, 'k', sizeof buf);
    long long left = n;
    while (left > 0) {
      NSInteger k = [out write:buf maxLength:(NSUInteger)MIN((long long)sizeof buf, left)];
      if (k <= 0) break;
      left -= k;
    }
    [out close];
  }];
  return CFBridgingRelease(rs);
}
- (long long)length {
  return self.n;
}
- (void)finished {
  self.done = YES;
}
@end

@interface KZPausedSource : KZSource
@property(nonatomic, strong) dispatch_semaphore_t opening, proceed;
@end
@implementation KZPausedSource
- (NSInputStream *)open:(NSError **)error {
  dispatch_semaphore_signal(self.opening);
  if (dispatch_semaphore_wait(self.proceed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) return nil;
  return [super open:error];
}
@end

/// Answers taken from the core until one holds `needle` (as the program's frames take them).
static NSString *await_answer(KozoCore *core, NSString *needle) {
  NSMutableString *all = [NSMutableString new];
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow:10];
  while (until.timeIntervalSinceNow > 0) {
    [all appendString:[core said:@"kozo.answers"]];
    if ([all containsString:needle]) return all;
    usleep(10000);
  }
  [NSException raise:@"check" format:@"no answer with %@ in %@", needle, all];
  return nil;
}

static NSString *const LIN = @"https%3A%2F%2Fkozo.example/usr_1", *const MIRA = @"https%3A%2F%2Fkozo.example/usr_10";

static NSString *doc(NSString *key, long long seq, BOOL dirty, NSString *body) {
  return KozoJsonString(@{@"key" : key, @"seq" : @(seq), @"dirty" : @(dirty), @"updated" : @1, @"head" : @"{\"title\":\"纸\"}", @"body" : body});
}

static id ask(KozoLocalStore *s, NSString *op, NSDictionary *kv) {
  NSMutableDictionary *all = [NSMutableDictionary dictionaryWithDictionary:@{@"id" : @7, @"op" : op}];
  [all addEntriesFromDictionary:kv];
  return KozoJsonParse([s answer:KozoJsonString(all)]);
}

static id commit(KozoLocalStore *s, NSString *puts, NSString *dels) {
  NSString *q = [NSString stringWithFormat:@"{\"id\":7,\"op\":\"commit\",\"put\":[%@],\"del\":[%@]}", puts, dels];
  return KozoJsonParse([s answer:q]);
}

static NSArray *docs_of(KozoLocalStore *s, NSString *owner) {
  return ask(s, @"open", @{@"owner" : owner})[@"docs"];
}

static NSString *body_of_doc(KozoLocalStore *s, NSString *key) {
  id d = ask(s, @"get", @{@"key" : key})[@"doc"];
  return [d isKindOfClass:NSDictionary.class] ? KozoStr(d, @"body") : nil;
}

static NSString *file_of(NSString *root, NSString *owner, NSString *key) {
  return [[[root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"docs"]
      stringByAppendingPathComponent:[KozoLocalStore name:key]];
}

static NSData *fetch(NSString *url, NSDictionary *headers, NSString *method, NSHTTPURLResponse **res) {
  NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
  r.HTTPMethod = method ?: @"GET";
  for (NSString *k in headers) [r setValue:headers[k] forHTTPHeaderField:k];
  __block NSData *out;
  __block NSURLResponse *got;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [[NSURLSession.sharedSession dataTaskWithRequest:r
                                 completionHandler:^(NSData *d, NSURLResponse *u, NSError *e) {
                                   out = d;
                                   got = u;
                                   dispatch_semaphore_signal(done);
                                 }] resume];
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
  if (res) *res = (NSHTTPURLResponse *)got;
  return out;
}

static long max_rss_mb(void) {
  struct rusage u;
  getrusage(RUSAGE_SELF, &u);
  return u.ru_maxrss / (1024 * 1024);  // bytes on macOS
}

static void stores(void) {
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"kozo-store-%@", NSUUID.UUID.UUIDString]];
  [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
  NSString *key = [LIN stringByAppendingString:@"/ws_1/notes%2F..%2F..%2F%E7%BA%B8.md"];
  NSString *words = @"# 纸与字\r\n\"引\"\\\t\x01\n";

  test(@"store: written and read again by the next start, unsent whole, the rest by their heads", ^{
    KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:root];
    id r = commit(s, [NSString stringWithFormat:@"%@,%@", doc(key, 0, YES, words), doc([LIN stringByAppendingString:@"/ws_1/clean.md"], 0, NO, @"c")], @"");
    CHECK(KozoBool(r, @"ok") && [r[@"seqs"] isEqual:(@[ @1, @2 ])], @"%@", r);
    CHECK(KozoBool(ask(s, @"keep_session", @{@"key" : @"o", @"value" : @"{\"u\":1}"}), @"ok"), @"session");
    KozoLocalStore *t = [[KozoLocalStore alloc] initWithRoot:root];
    NSArray *docs = docs_of(t, LIN);
    CHECK(docs.count == 2, @"%@", docs);
    for (id d in docs) CHECK([KozoStr(d, @"body") isEqualToString:KozoBool(d, @"dirty") ? words : @""], @"%@", d);
    CHECK([words isEqualToString:body_of_doc(t, key)] && [@"c" isEqualToString:body_of_doc(t, [LIN stringByAppendingString:@"/ws_1/clean.md"])] &&
              !body_of_doc(t, [LIN stringByAppendingString:@"/x"]),
          @"each whole");
    CHECK([KozoStr(ask(t, @"session", @{@"key" : @"o"}), @"value") isEqualToString:@"{\"u\":1}"], @"session read");
    CHECK([commit(t, doc(key, 1, YES, [words stringByAppendingString:@"2"]), @"")[@"seqs"] isEqual:@[ @3 ]], @"counted on");
  });

  test(@"store: old sources are scoped to their owner", ^{
    KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:root];
    CHECK(docs_of(s, MIRA).count == 0 && docs_of(s, @"https%3A%2F%2Fother.example/usr_1").count == 0, @"nothing");
    commit(s, doc([MIRA stringByAppendingString:@"/ws_1/a.md"], 0, NO, @"mira"), @"");
    NSArray *left = docs_of(s, LIN);
    CHECK(left.count == 2 && [body_of_doc(s, key) isEqualToString:[words stringByAppendingString:@"2"]], @"%@", left);
    CHECK(docs_of(s, MIRA).count == 1, @"hers untouched");
  });

  test(@"store: v1 migration takes complete newer drafts and retains every source byte", ^{
    NSString *r2 = [root stringByAppendingPathComponent:@"migrate"];
    NSString *f = file_of(r2, LIN, key), *tmp = [f stringByAppendingString:@".tmp"];
    [NSFileManager.defaultManager createDirectoryAtPath:f.stringByDeletingLastPathComponent
                           withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *head = @"{\"pending_create\":true,\"base_rev\":\"before\"}";
    NSString *body = KozoJsonString(@{@"local_body" : @"周末😀\r\n", @"base_body" : words, @"sent" : @[words, @"newest"]});
    NSDictionary *metadata = @{@"key" : key, @"seq" : @20, @"updated" : @5, @"dirty" : @YES, @"head" : head};
    NSString *old = [NSString stringWithFormat:@"%@\n%@\n", KozoJsonString(metadata), KozoJsonString(words)];
    NSMutableDictionary *newer = [metadata mutableCopy];
    newer[@"seq"] = @21;
    NSString *latest = [NSString stringWithFormat:@"%@\n%@\n", KozoJsonString(newer), KozoJsonString(body)];
    [old writeToFile:f atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    [latest writeToFile:tmp atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    NSString *partial = [file_of(r2, LIN, [LIN stringByAppendingString:@"/ws_1/partial.md"]) stringByAppendingString:@".tmp"];
    [@"partial" writeToFile:partial atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    NSString *folderKey = [LIN stringByAppendingString:@"/ws_1/"];
    NSString *folderDir = [[f.stringByDeletingLastPathComponent stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"folders"];
    [NSFileManager.defaultManager createDirectoryAtPath:folderDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *folderFile = [folderDir stringByAppendingPathComponent:[KozoLocalStore name:folderKey]];
    [KozoJsonString(@{@"key" : folderKey, @"value" : @"{}"}) writeToFile:folderFile atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    @autoreleasepool {
      KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:r2];
      id saved = docs_of(s, LIN).firstObject;
      CHECK([KozoStr(saved, @"body") isEqualToString:body] && [KozoStr(saved, @"head") isEqualToString:head] &&
            KozoNum(saved, @"seq", 0) == 21, @"v1 metadata and texts");
      NSArray *folders = ask(s, @"open", @{@"owner" : LIN})[@"folders"];
      CHECK(folders.count == 1 && [KozoStr(folders[0], @"value") isEqual:@"{}"], @"legacy folder listing imported");
      NSString *recovery = [LIN stringByAppendingString:@"/ws_1/%00sync%2Fobject%2Frecovery"];
      NSString *stale = KozoJsonString(@{@"key" : key, @"to" : recovery, @"seq" : @20});
      id refused = commit(s, doc(recovery, 0, YES, body), stale);
      CHECK(!KozoBool(refused, @"ok") && KozoNum(KozoList(refused, @"clash").firstObject, @"seq", 0) == 21 &&
            [body_of_doc(s, key) isEqual:body] && !body_of_doc(s, recovery), @"stale source aborts the entire adoption");
      CHECK(KozoBool(commit(s, doc(key, 21, YES, @"changed in SQLite"), @""), @"ok"), @"post-migration edit");
    }
    KozoLocalStore *reopened = [[KozoLocalStore alloc] initWithRoot:r2];
    CHECK([body_of_doc(reopened, key) isEqualToString:@"changed in SQLite"], @"migration ran once");
    CHECK([[NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:NULL] isEqualToString:old] &&
          [[NSString stringWithContentsOfFile:tmp encoding:NSUTF8StringEncoding error:NULL] isEqualToString:latest] &&
          [[NSString stringWithContentsOfFile:partial encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"partial"],
          @"legacy sources remained unchanged");
  });

  test(@"store: real SQLite rollback and tombstones prevent partial rename and stale resurrection", ^{
    KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:root];
    NSString *b = [LIN stringByAppendingString:@"/ws_1/b.md"];
    long long seq = KozoNum(ask(s, @"get", @{@"key" : key})[@"doc"], @"seq", 0);
    NSString *del = KozoJsonString(@{@"key" : key, @"to" : b, @"seq" : @(seq)});
    NSString *path = [root stringByAppendingPathComponent:@"copy.sqlite3"];
    sqlite3 *db = NULL;
    CHECK(sqlite3_open(path.fileSystemRepresentation, &db) == SQLITE_OK, @"open test connection");
    CHECK(sqlite3_exec(db, "CREATE TRIGGER stop_rename BEFORE INSERT ON docs WHEN NEW.deleted=1 BEGIN SELECT RAISE(ABORT,'stop rename'); END", NULL, NULL, NULL) == SQLITE_OK,
          @"install SQLite failure");
    id failed = commit(s, doc(b, 0, YES, @"newest"), del);
    CHECK(!KozoBool(failed, @"ok") && [KozoStr(failed, @"detail") containsString:@"stop rename"] &&
          body_of_doc(s, key) && !body_of_doc(s, b), @"transaction rolled back");
    CHECK(sqlite3_exec(db, "DROP TRIGGER stop_rename", NULL, NULL, NULL) == SQLITE_OK, @"remove failure");
    sqlite3_close(db);
    CHECK(KozoBool(commit(s, doc(b, 0, YES, @"newest"), del), @"ok") &&
          !body_of_doc(s, key) && [body_of_doc(s, b) isEqualToString:@"newest"], @"rename committed");
    id stale = commit(s, doc(key, 0, YES, @"stale"), @"");
    id tomb = KozoList(stale, @"clash").firstObject;
    CHECK(!KozoBool(stale, @"ok") && KozoNum(tomb, @"seq", 0) > seq && !body_of_doc(s, key), @"tombstone stops stale write");
  });

  test(@"store: no folder to write in, a question that is none: answered, never thrown", ^{
    NSString *file = [root stringByAppendingPathComponent:@"a-file"];
    [[NSData dataWithBytes:"\1" length:1] writeToFile:file atomically:NO];
    KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:file];
    CHECK(!KozoBool(commit(s, doc(key, 0, YES, @"x"), @""), @"ok") && docs_of(s, LIN).count == 0, @"not kept");
    CHECK([[s answer:@"{"] containsString:@"\"ok\":false"], @"answered");
    KozoLocalStore *none = [[KozoLocalStore alloc] initWithRoot:nil];
    for (NSString *op in @[ @"session", @"keep_session", @"open", @"get" ]) {
      id r = ask(none, op, @{@"key" : key, @"owner" : LIN, @"value" : @"v"});
      CHECK(!KozoBool(r, @"ok") && KozoNum(r, @"store", 0) == 7, @"%@: %@", op, r);
    }
    CHECK(!KozoBool(commit(none, doc(key, 0, YES, @"x"), @""), @"ok"), @"commit");
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:[KozoLocalStore name:LIN]] &&
              ![NSFileManager.defaultManager fileExistsAtPath:@"session"],
          @"nothing written where the app runs");
  });

  test(@"store: restart preserves 10,000 clean bodies and a large Unicode draft", ^{
    NSString *r2 = [root stringByAppendingPathComponent:@"replica"];
    NSString *draftKey = [LIN stringByAppendingString:@"/ws_1/draft.md"];
    NSString *large = [@"" stringByPaddingToLength:1000000 withString:@"原文😀\r\n" startingAtIndex:0];
    @autoreleasepool {
      KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:r2];
      for (int base = 0; base < 10000; base += 500) {
        NSMutableArray *puts = [NSMutableArray new];
        for (int i = base; i < base + 500; i++) {
          [puts addObject:doc([NSString stringWithFormat:@"%@/ws_1/n%05d.md", LIN, i], 0, NO, words)];
        }
        CHECK(KozoBool(commit(s, [puts componentsJoinedByString:@","], @""), @"ok"), @"kept page %d", base);
      }
      CHECK(KozoBool(commit(s, doc(draftKey, 0, YES, large), @""), @"ok"), @"saved multi-MB draft");
    }
    KozoLocalStore *reopened = [[KozoLocalStore alloc] initWithRoot:r2];
    NSArray *all = docs_of(reopened, LIN);
    CHECK(all.count == 10001, @"%lu", (unsigned long)all.count);
    for (id row in all) {
      if (KozoBool(row, @"dirty")) continue;
      NSString *k = KozoStr(row, @"key");
      CHECK(!KozoStr(row, @"body").length && [body_of_doc(reopened, k) isEqualToString:words], @"original bytes %@", k);
    }
    CHECK([body_of_doc(reopened, draftKey) isEqualToString:large], @"draft bytes after restart");
  });

  test(@"core: the store on its own thread, in order, with no server at all; the network said", ^{
    KZPlatform *p = [KZPlatform new];
    KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:@"http://127.0.0.1:1" token:@"" cookies:@""];
    [core setStore:[[KozoLocalStore alloc] initWithRoot:root]];
    for (int i = 1; i <= 20; i++) {
      [core tell:@"kozo.store"
             arg:[NSString stringWithFormat:@"{\"id\":%d,\"op\":\"commit\",\"put\":[%@],\"del\":[]}", i,
                                            doc([NSString stringWithFormat:@"%@/ws_1/fast%d.md", LIN, i], 0, YES, [NSString stringWithFormat:@"v%d", i])]];
    }
    [core tell:@"kozo.store" arg:KozoJsonString(@{@"id" : @21, @"op" : @"get", @"key" : [LIN stringByAppendingString:@"/ws_1/fast20.md"]})];
    CHECK([await_answer(core, @"\"store\":21") containsString:@"\"body\":\"v20\""], @"the last one");
    [core host:@"offline"];
    CHECK([await_answer(core, @"offline") containsString:@"\"host\":\"offline\""], @"said");
    KozoCore *bare = [[KozoCore alloc] initWithPlatform:p origin:@"" token:@"" cookies:@""];
    [bare tell:@"kozo.store" arg:KozoJsonString(@{@"id" : @1, @"op" : @"open", @"owner" : LIN})];
    CHECK([await_answer(bare, @"\"store\":1") containsString:@"\"ok\":false"], @"answered without one");
    [core close];
    [bare close];
  });

  [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
}

static void store_recovery(void) {
  test(@"store: quarantines a corrupt SQLite database and all sidecars, then reopens", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    CHECK([fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL], @"store directory");
    @try {
      NSString *base = @"copy.sqlite3";
      NSArray *suffixes = @[@"", @"-journal", @"-wal", @"-shm"];
      for (NSString *suffix in suffixes) {
        NSString *path = [root stringByAppendingPathComponent:[base stringByAppendingString:suffix]];
        CHECK([[@"unreadable database file" stringByAppendingString:suffix] writeToFile:path atomically:YES
                       encoding:NSUTF8StringEncoding error:NULL], @"corrupt fixture %@", suffix);
      }
      NSString *orphan = [root stringByAppendingPathComponent:[@"copy.sqlite3-journal.opening-" stringByAppendingString:NSUUID.UUID.UUIDString]];
      CHECK([fm linkItemAtPath:[root stringByAppendingPathComponent:@"copy.sqlite3-journal"] toPath:orphan error:NULL], @"orphan journal link");
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      NSString *key = [LIN stringByAppendingString:@"/ws_1/recovered.md"];
      id response = ask(store, @"get", @{@"key" : key});
      CHECK(!KozoBool(response, @"ok") && [KozoStr(response, @"error") isEqualToString:@"storage"], @"first read reports damage: %@", response);
      NSArray *files = [fm contentsOfDirectoryAtPath:root error:NULL];
      NSString *quarantine = nil;
      for (NSString *file in files) {
        if ([file hasPrefix:@"copy.sqlite3.corrupt-"] && [file componentsSeparatedByString:@"-"].count == 2) quarantine = file;
      }
      CHECK(files.count == 4 && quarantine.length, @"one quarantine group: %@", files);
      for (NSString *suffix in suffixes) {
        NSString *path = [root stringByAppendingPathComponent:[quarantine stringByAppendingString:suffix]];
        CHECK([fm fileExistsAtPath:path], @"quarantined sidecar: %@", suffix);
        // SQLite can rebuild its transient WAL index while attempting recovery.
        if (![suffix isEqualToString:@"-shm"]) {
          NSString *bytes = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
          CHECK([bytes isEqualToString:[@"unreadable database file" stringByAppendingString:suffix]], @"preserved bytes: %@", suffix);
        }
      }
      CHECK(KozoBool(commit(store, doc(key, 0, YES, @"new draft"), @""), @"ok"), @"reopened for writes");
      CHECK([body_of_doc(store, key) isEqualToString:@"new draft"], @"reopened for reads");
    } @finally {
      [fm removeItemAtPath:root error:NULL];
    }
  });

  test(@"store: an open handle survives SQLite BUSY and recovers after runtime corruption", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    sqlite3 *other = NULL;
    @try {
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      NSString *key = [LIN stringByAppendingString:@"/ws_1/draft.md"];
      CHECK(KozoBool(commit(store, doc(key, 0, YES, @"initial"), @""), @"ok"), @"keep a draft through the live connection");
      NSString *path = [root stringByAppendingPathComponent:@"copy.sqlite3"];
      CHECK(sqlite3_open(path.fileSystemRepresentation, &other) == SQLITE_OK, @"open auxiliary fixture connection");
      CHECK(sqlite3_exec(other, "BEGIN IMMEDIATE", NULL, NULL, NULL) == SQLITE_OK, @"hold the writer lock");
      id busy = ask(store, @"get", @{@"key" : key});
      CHECK(!KozoBool(busy, @"ok") && [KozoStr(busy, @"detail") containsString:@"locked"], @"SQLite BUSY: %@", busy);
      CHECK(sqlite3_exec(other, "ROLLBACK", NULL, NULL, NULL) == SQLITE_OK, @"release the writer lock");
      CHECK([body_of_doc(store, key) isEqualToString:@"initial"], @"non-corrupt failure preserves the draft");
      CHECK([[fm contentsOfDirectoryAtPath:root error:NULL] isEqualToArray:@[@"copy.sqlite3"]], @"busy never quarantines");

      CHECK(sqlite3_db_config(other, SQLITE_DBCONFIG_DEFENSIVE, 0, NULL) == SQLITE_OK, @"enable writing the fixture schema");
      const char *damage = "PRAGMA writable_schema=ON; "
          "UPDATE sqlite_master SET sql='invalid fixture schema' WHERE name='docs'; PRAGMA schema_version=900;";
      CHECK(sqlite3_exec(other, damage, NULL, NULL, NULL) == SQLITE_OK, @"invalidate one schema entry after the store has opened: %s", sqlite3_errmsg(other));
      sqlite3_close(other);
      other = NULL;
      id corrupt = ask(store, @"get", @{@"key" : key});
      CHECK(!KozoBool(corrupt, @"ok") && [KozoStr(corrupt, @"detail") containsString:@"malformed database schema"],
            @"live connection observes corrupt schema: %@", corrupt);
      NSArray *files = [fm contentsOfDirectoryAtPath:root error:NULL];
      CHECK(files.count == 1 && [files.firstObject hasPrefix:@"copy.sqlite3.corrupt-"], @"live database quarantined: %@", files);
      CHECK(KozoBool(commit(store, doc(key, 0, YES, @"recovered"), @""), @"ok") && [body_of_doc(store, key) isEqualToString:@"recovered"],
            @"same store reopens with a usable handle");
    } @finally {
      if (other) sqlite3_close(other);
      [fm removeItemAtPath:root error:NULL];
    }
  });

  test(@"core: store routing uses parsed op and drains consecutive CAS commits in order", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    KozoCore *core = [[KozoCore alloc] initWithPlatform:[KZPlatform new] origin:@"https://kozo.example" token:@"" cookies:@""];
    KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
    KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
    [core setStore:store];
    [core setReplica:replica];
    [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
    NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
    NSOperationQueue *pool = [core valueForKey:@"pool"];
    CHECK(generation.length && pool, @"verified account and network pool");
    // No network operation can run while the pool is suspended.
    pool.suspended = YES;
    @try {
      NSString *key = [LIN stringByAppendingString:@"/ws_1/fifo.md"];
      NSArray *bodies = @[@"zip_save", @"asset_stage", @"final draft"];
      for (NSUInteger index = 0; index < bodies.count; index++) {
        [core tell:@"kozo.store" arg:KozoJsonString(@{@"id" : @(index + 1), @"op" : @"commit",
            @"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation,
            @"put" : @[KozoJsonParse(doc(key, (long long)index, YES, bodies[index]))], @"del" : @[]})];
      }
      [core drainStore];
      NSArray *answers = KozoJsonParse([core said:@"kozo.answers"]);
      CHECK(answers.count == bodies.count, @"all commits answered through the store queue: %@", answers);
      for (NSUInteger index = 0; index < answers.count; index++) {
        CHECK(KozoBool(answers[index], @"ok") && KozoNum(answers[index], @"store", 0) == (long long)index + 1,
              @"CAS commit %lu acknowledged in order: %@", (unsigned long)index, answers[index]);
      }
      CHECK([body_of_doc(store, key) isEqualToString:bodies.lastObject], @"last draft is durable after draining");
    } @finally {
      pool.suspended = NO;
      [core close];
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    }
  });
}

static void full_disk(void) {
  NSString *volume = NSProcessInfo.processInfo.environment[@"KOZO_TEST_FULL_DISK"];
  if (!volume.length) return;
  test(@"store: SQLite FULL on an isolated small filesystem rolls back and preserves the current draft", ^{
    NSString *root = [volume stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *first = [LIN stringByAppendingString:@"/ws_1/existing.md"];
    KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
    CHECK(KozoBool(commit(store, doc(first, 0, YES, @"原稿😀"), @""), @"ok"), @"initial commit");
    NSString *fill = [root stringByAppendingPathComponent:@"fill"];
    CHECK([NSFileManager.defaultManager createFileAtPath:fill contents:nil attributes:nil], @"fill file");
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:fill];
    @try {
      NSData *blank = [NSMutableData dataWithLength:64 * 1024];
      NSError *e = nil;
      while ([fh writeData:blank error:&e]) {}
      CHECK(e != nil, @"filesystem exhausted");
      NSString *newKey = [LIN stringByAppendingString:@"/ws_1/new.md"];
      NSString *large = [@"" stringByPaddingToLength:120000 withString:@"新稿😀" startingAtIndex:0];
      id failed = commit(store, [NSString stringWithFormat:@"%@,%@", doc(first, 1, YES, @"change"), doc(newKey, 0, YES, large)], @"");
      CHECK(!KozoBool(failed, @"ok") && [KozoStr(failed, @"error") isEqualToString:@"quota"], @"real quota %@", failed);
      [fh closeFile];
      fh = nil;
      [NSFileManager.defaultManager removeItemAtPath:fill error:NULL];
      CHECK([body_of_doc(store, first) isEqualToString:@"原稿😀"] && !body_of_doc(store, newKey), @"all rolled back");
    } @finally {
      [fh closeFile];
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    }
  });
}

static KZSource *archive_fixture(NSString *root, NSArray<NSArray *> *entries) {
  NSString *path = [root stringByAppendingPathComponent:@"fixture.zip"];
  zipFile zip = zipOpen64(path.fileSystemRepresentation, APPEND_STATUS_CREATE);
  CHECK(zip, @"create ZIP fixture");
  @try {
    for (NSArray *row in entries) {
      NSString *name = row[0];
      BOOL generated = [row[1] isKindOfClass:NSNumber.class];
      CHECK(zipOpenNewFileInZip64(zip, name.UTF8String, NULL, NULL, 0, NULL, 0, NULL, generated ? Z_DEFLATED : 0,
                                 Z_DEFAULT_COMPRESSION, 0) == ZIP_OK, @"add fixture entry");
      if (generated) {
        NSData *frame = [NSMutableData dataWithLength:64 * 1024];
        for (NSUInteger left = [row[1] unsignedIntegerValue]; left;) {
          NSUInteger count = MIN(left, frame.length);
          CHECK(zipWriteInFileInZip(zip, frame.bytes, (uInt)count) == ZIP_OK, @"generate text frame");
          left -= count;
        }
      } else {
        NSData *bytes = [row[1] dataUsingEncoding:NSUTF8StringEncoding];
        if (bytes.length) CHECK(zipWriteInFileInZip(zip, bytes.bytes, (uInt)bytes.length) == ZIP_OK, @"write fixture entry");
      }
      CHECK(zipCloseFileInZip(zip) == ZIP_OK, @"close fixture entry");
    }
  } @finally {
    zipClose(zip, NULL);
  }
  KZSource *source = [KZSource new];
  source.data = [NSData dataWithContentsOfFile:path];
  source.n = (long long)source.data.length;
  CHECK(source.n > 0, @"read ZIP fixture");
  return source;
}

static id replica_pick_operation(KozoReplica *replica, KozoLocalStore *store, NSDictionary *scope,
                                 NSString *op, NSString *kind, NSString *name, KZSource *source) {
  id picked = KozoJsonParse([replica picked:scope kind:kind name:name type:@"" source:source]);
  NSMutableDictionary *request = [scope mutableCopy];
  request[@"source"] = KozoStr(KozoJsonParse(KozoStr(picked, @"value")), @"source");
  request[@"op"] = op;
  return KozoJsonParse([replica answer:request store:store]);
}

static NSSet *original_files(NSString *dir) {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSMutableSet *files = [NSMutableSet new];
  for (NSString *relative in [fm enumeratorAtPath:dir]) {
    BOOL directory = NO;
    if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:relative] isDirectory:&directory] && !directory) {
      [files addObject:relative];
    }
  }
  return files;
}

static void archive_expanded_limit(void) {
  test(@"replica: cumulative expanded ZIP limit rolls back the entire stage", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    CHECK([fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL], @"test root");
    @try {
      KozoCore *core = [[KozoCore alloc] initWithPlatform:[KZPlatform new] origin:@"https://kozo.example" token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
      NSMutableDictionary *q = [@{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation} mutableCopy];
      KZSource *source = archive_fixture(root, @[@[@"notes/first.md", @"ok"], @[@"assets/second.png", @"go"]]);
      id picked = KozoJsonParse([replica picked:q kind:@"zip" name:@"fixture.zip" type:@"application/zip" source:source]);
      q[@"source"] = KozoStr(KozoJsonParse(KozoStr(picked, @"value")), @"source");
      NSString *reason = nil;
      @try {
        [replica archiveStage:q workspaceVersion:0 byteLimit:3];
      } @catch (NSException *error) {
        reason = error.reason;
      }
      CHECK([reason isEqualToString:@"archive_too_large"], @"four bytes exceed a three-byte archive budget: %@", reason);
      NSString *originals = [root stringByAppendingPathComponent:@"originals"];
      CHECK(original_files(originals).count == 0, @"remove staged source and entries");
      CHECK([replica archiveStage:q workspaceVersion:0 byteLimit:4][@"manifest"] != nil, @"exactly four bytes fit the same archive");
      [core close];
    } @finally {
      [fm removeItemAtPath:root error:NULL];
    }
  });
}

static void archive_limits(void) {
  test(@"replica: ZIP manifest and entry limits, media extensions, and rollback of new originals", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    CHECK([fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL], @"test root");
    @try {
      KozoCore *core = [[KozoCore alloc] initWithPlatform:[KZPlatform new] origin:@"https://kozo.example" token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
      NSDictionary *scope = @{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation};
      KZSource *html = archive_fixture(root, @[@[@"existing.png", @"same original"], @[@"draft.md", @"new draft"], @[@"extra.html", @"text"]]);
      CHECK(KozoBool(replica_pick_operation(replica, store, scope, @"asset_stage", @"asset", @"existing.png",
                                           [KZSource bytes:@"same original"]), @"ok"), @"seed deduplicated media");
      CHECK(KozoBool(replica_pick_operation(replica, store, scope, @"asset_stage", @"asset", @"prior.zip", html), @"ok"),
            @"seed deduplicated ZIP");
      NSString *originals = [root stringByAppendingPathComponent:@"originals"];
      NSSet *before = original_files(originals);
      CHECK(before.count == 2, @"two existing objects: %@", before);
      // A later private root must win before the first entry is processed.
      for (NSString *path in @[@".trash/gone.md", @"kozo-backup/records/1.json", @".TRASH/",
                               @"Ｋozo-backup/", @"kozo-backup/other", @"kozo-backup/manifest.json"]) {
        KZSource *mixed = archive_fixture(root, @[@[@"first.bin", @"data"], @[path, @""]]);
        id refused = replica_pick_operation(replica, store, scope, @"zip_stage", @"zip", @"mixed.zip", mixed);
        CHECK([KozoStr(refused, @"error") isEqualToString:@"backup_restore_required"], @"preflight %@: %@", path, refused);
        CHECK([original_files(originals) isEqualToSet:before], @"no staged data remains");
      }
      for (KZSource *source in @[html, archive_fixture(root, @[@[@"draft.md", @"fresh bytes"], @[@"extra.exe", @"text"]])]) {
        id refused = replica_pick_operation(replica, store, scope, @"zip_stage", @"zip", @"unsupported.zip", source);
        CHECK([KozoStr(refused, @"error") isEqualToString:@"unsupported_archive_entry"], @"media whitelist: %@", refused);
        CHECK([original_files(originals) isEqualToSet:before], @"only the pre-existing ZIP and media remain");
      }

      NSString *oversized = [@"{\"format\":\"kozo-local-backup\",\"version\":1}" stringByPaddingToLength:4097
                                                withString:@" " startingAtIndex:0];
      KZSource *backup = archive_fixture(root, @[@[@"kozo-backup/manifest.json", oversized]]);
      NSMutableDictionary *restore = [scope mutableCopy];
      restore[@"restore"] = @YES;
      id invalid = replica_pick_operation(replica, store, restore, @"zip_stage", @"zip", @"backup.zip", backup);
      CHECK([KozoStr(invalid, @"error") isEqualToString:@"invalid_backup"], @"manifest rejected before buffering: %@", invalid);
      CHECK([original_files(originals) isEqualToSet:before], @"new backup ZIP and privacy marker removed");

      NSString *header = @"{\"format\":\"kozo-local-backup\",\"version\":1}";
      KZSource *tooBigText = archive_fixture(root, @[@[@"kozo-backup/manifest.json", header],
          @[@"assets/fresh.png", @"new bytes"], @[@"draft.md", @(KozoMaxTextBytes + 1)]]);
      // A backup may already exist in the content store. A failed restore must leave even its metadata untouched.
      CHECK(KozoBool(replica_pick_operation(replica, store, scope, @"asset_stage", @"asset", @"prior-backup.zip", tooBigText),
                     @"ok"), @"seed the backup as a deduplicated source");
      before = original_files(originals);
      id text = replica_pick_operation(replica, store, restore, @"zip_stage", @"zip", @"backup.zip", tooBigText);
      CHECK([KozoStr(text, @"error") isEqualToString:@"archive_text_too_large"], @"rejects oversized text: %@", text);
      CHECK([original_files(originals) isEqualToSet:before], @"failed restore leaves no files or new private marker");
      KZSource *oversizedPick = [KZSource generated:(long long)KozoMaxTextBytes + 1];
      id read = replica_pick_operation(replica, store, scope, @"text_read", @"markdown", @"draft.md", oversizedPick);
      CHECK([KozoStr(read, @"error") isEqualToString:@"text_too_large"], @"direct text read enforces the same bound: %@", read);

      NSMutableArray *entries = [NSMutableArray new];
      for (int i = 0; i <= 10000; i++) [entries addObject:@[[NSString stringWithFormat:@"folder-%d/", i], @""]];
      id tooMany = replica_pick_operation(replica, store, scope, @"zip_stage", @"zip", @"many.zip", archive_fixture(root, entries));
      CHECK([KozoStr(tooMany, @"error") isEqualToString:@"too_many_archive_entries"], @"directories count toward the limit: %@", tooMany);
      CHECK([original_files(originals) isEqualToSet:before], @"entry limit leaves no staged files");
      [core close];
    } @finally {
      [fm removeItemAtPath:root error:NULL];
    }
  });
}

static void archive_concurrency(void) {
  test(@"replica: waiting for a ZIP source does not block an independent original", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *fm = NSFileManager.defaultManager;
    CHECK([fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL], @"test root");
    @try {
      KozoCore *core = [[KozoCore alloc] initWithPlatform:[KZPlatform new] origin:@"https://kozo.example" token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
      NSDictionary *scope = @{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation};
      KZPausedSource *zip = [KZPausedSource new];
      zip.opening = dispatch_semaphore_create(0);
      zip.proceed = dispatch_semaphore_create(0);
      zip.data = archive_fixture(root, @[@[@"a.png", @"same bytes"], @[@"b.html", @"ordinary text"]]).data;
      zip.n = (long long)zip.data.length;
      dispatch_group_t running = dispatch_group_create();
      dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
      dispatch_semaphore_t staged = dispatch_semaphore_create(0);
      __block id imported, asset;
      dispatch_group_async(running, workers, ^{
        imported = replica_pick_operation(replica, store, scope, @"zip_stage", @"zip", @"import.zip", zip);
      });
      @try {
        CHECK(dispatch_semaphore_wait(zip.opening, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, @"ZIP is waiting for its source");
        dispatch_group_async(running, workers, ^{
          asset = replica_pick_operation(replica, store, scope, @"asset_stage", @"asset", @"a.png", [KZSource bytes:@"same bytes"]);
          dispatch_semaphore_signal(staged);
        });
        CHECK(dispatch_semaphore_wait(staged, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0 && KozoBool(asset, @"ok"),
              @"original can be published without waiting for the ZIP: %@", asset);
      } @finally {
        dispatch_semaphore_signal(zip.proceed);
        CHECK(dispatch_group_wait(running, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, @"both operations finished");
      }
      CHECK([KozoStr(imported, @"error") isEqualToString:@"unsupported_archive_entry"], @"ordinary ZIP refused: %@", imported);
      NSString *originals = [root stringByAppendingPathComponent:@"originals"];
      NSSet *files = original_files(originals);
      CHECK(files.count == 1 && [[files.anyObject lastPathComponent] isEqualToString:[asset[@"asset"][@"hash"] stringByAppendingPathExtension:@"png"]],
            @"independently published, deduplicated original survives rejection: %@", files);
      [core close];
    } @finally {
      [fm removeItemAtPath:root error:NULL];
    }
  });
}

static void backup_originals(void) {
  test(@"replica: local backup exports and restores a HEIC original in an empty workspace", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    @try {
      KozoCore *core = [[KozoCore alloc] initWithPlatform:[KZPlatform new] origin:@"https://kozo.example" token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
      NSDictionary *sourceScope = @{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation};
      KZSource *photo = [KZSource bytes:@"original photo bytes"];
      id staged = replica_pick_operation(replica, store, sourceScope, @"asset_stage", @"asset", @"photo.heic", photo);
      CHECK(KozoBool(staged, @"ok"), @"stage a HEIC original: %@", staged);
      NSDictionary *asset = staged[@"asset"];
      NSMutableDictionary *request = [sourceScope mutableCopy];
      request[@"op"] = @"zip_begin";
      request[@"backup"] = @YES;
      request[@"name"] = @"Kozo.zip";
      request[@"manifest"] = KozoStr(KozoJsonParse([replica answer:request store:store]), @"manifest");
      CHECK([request[@"manifest"] length] > 0, @"begin a local backup");
      request[@"op"] = @"zip_add";
      request[@"part"] = @0;
      request[@"entries"] = @[@{@"path" : @"kozo-backup/manifest.json", @"text" : @"{\"format\":\"kozo-local-backup\",\"version\":1}"},
                               @{@"path" : @"assets/photo.heic", @"asset" : asset}];
      CHECK(KozoBool(KozoJsonParse([replica answer:request store:store]), @"ok"), @"stage export entries");
      request[@"op"] = @"zip_save";
      request[@"parts"] = @1;
      id exported = [replica prepareExport:request];
      KZSource *file = [KZSource new];
      file.data = [NSData dataWithContentsOfFile:exported[@"path"]];
      file.n = (long long)file.data.length;
      CHECK(file.n > 0, @"export archive");

      NSDictionary *restore = @{@"owner" : LIN, @"ws" : @"ws_restored", @"generation" : generation, @"restore" : @YES};
      id imported = replica_pick_operation(replica, store, restore, @"zip_stage", @"zip", @"Kozo.zip", file);
      CHECK(KozoBool(imported, @"ok") && KozoNum(imported, @"remaining", -1) == 2, @"restore a local backup with HEIC: %@", imported);
      NSMutableDictionary *page = [restore mutableCopy];
      page[@"op"] = @"zip_page";
      page[@"manifest"] = imported[@"manifest"];
      page[@"after"] = @"1";
      id row = [KozoList(KozoJsonParse([replica answer:page store:store]), @"items") firstObject];
      CHECK([row[@"asset"][@"hash"] isEqual:asset[@"hash"]] && [row[@"asset"][@"ext"] isEqual:@"heic"], @"restore the same asset metadata");
      NSString *name = [asset[@"hash"] stringByAppendingPathExtension:@"heic"];
      NSString *path = [NSString pathWithComponents:@[root, @"originals", [KozoLocalStore name:LIN],
          [KozoLocalStore name:@"ws_restored"], name]];
      CHECK([[NSData dataWithContentsOfFile:path] isEqualToData:photo.data], @"restored original is byte-for-byte identical");
      [core close];
    } @finally {
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    }
  });
}

static void replica_files(void) {
  test(@"replica: streamed original, offline Range, ZIP round trip, and owner generations", ^{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    @try {
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:@"https://kozo.example" token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSDictionary *unlocked = KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]);
      NSString *generation = KozoStr(unlocked, @"generation");
      CHECK(generation.length > 0, @"verified account unlocked");
      NSString *sourceKey = [LIN stringByAppendingString:@"/ws_adoption/old.md"];
      NSString *recoveryKey = [LIN stringByAppendingString:@"/ws_adoption/%00sync%2Fobject%2Frecovery"];
      CHECK(KozoBool(commit(store, doc(sourceKey, 0, YES, @"device draft"), @""), @"ok"), @"legacy draft");
      NSDictionary *adoption = @{@"op" : @"commit", @"owner" : LIN, @"generation" : generation,
          @"put" : @[KozoJsonParse(doc(recoveryKey, 0, YES, @"device draft"))],
          @"del" : @[@{@"key" : sourceKey, @"to" : recoveryKey, @"seq" : @1}]};
      id adopted = KozoJsonParse([replica answer:adoption store:store]);
      CHECK(KozoBool(adopted, @"ok") && !body_of_doc(store, sourceKey) &&
            [body_of_doc(store, recoveryKey) isEqual:@"device draft"], @"guarded account-level adoption: %@", adopted);
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithReplica:replica error:NULL];
      replica.mediaRoot = proxy.root;
      NSMutableDictionary *request = [@{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation} mutableCopy];
      KZSource *clip = [KZSource generated:48 << 20];
      long before = max_rss_mb();
      id event = KozoJsonParse([replica picked:request kind:@"asset" name:@"test.mp4" type:@"video/mp4" source:clip]);
      request[@"op"] = @"asset_stage";
      request[@"source"] = KozoStr(KozoJsonParse(KozoStr(event, @"value")), @"source");
      NSDictionary *asset = KozoJsonParse([replica answer:request store:store])[@"asset"];
      CHECK(KozoNum(asset, @"size", -1) == (48 << 20) && clip.done, @"original copied and picker source released");
      CHECK(max_rss_mb() - before < 32, @"original streamed");
      request[@"op"] = @"asset_open";
      request[@"hash"] = asset[@"hash"];
      request[@"ext"] = @"mp4";
      NSString *url = KozoStr(KozoJsonParse([replica answer:request store:store]), @"url");
      NSHTTPURLResponse *response = nil;
      NSData *range = fetch(url, @{@"Range" : @"bytes=2-5"}, @"GET", &response);
      CHECK(response.statusCode == 206 && [KozoText(range) isEqualToString:@"kkkk"], @"offline 206");
      fetch(url, @{@"Range" : @"bytes=99999999-"}, @"GET", &response);
      CHECK(response.statusCode == 416, @"offline 416");

      const uint8_t nestedBytes[] = {0x50, 0x4b, 0, 0x80, 0xff, 0x0a};
      KZSource *nested = [KZSource new];
      nested.data = [NSData dataWithBytes:nestedBytes length:sizeof nestedBytes];
      nested.n = (long long)nested.data.length;
      id nestedPick = KozoJsonParse([replica picked:request kind:@"asset" name:@"original.zip" type:@"application/zip" source:nested]);
      request[@"op"] = @"asset_stage";
      request[@"source"] = KozoStr(KozoJsonParse(KozoStr(nestedPick, @"value")), @"source");
      NSDictionary *nestedAsset = KozoJsonParse([replica answer:request store:store])[@"asset"];
      CHECK(KozoNum(nestedAsset, @"size", -1) == sizeof nestedBytes, @"original ZIP bytes staged through the file stream");

      request[@"op"] = @"zip_begin";
      request[@"name"] = @"Kozo.zip";
      request[@"backup"] = @YES;
      request[@"manifest"] = KozoStr(KozoJsonParse([replica answer:request store:store]), @"manifest");
      request[@"op"] = @"zip_add";
      request[@"part"] = @0;
      NSString *largeBody = [@"" stringByPaddingToLength:480000 withString:@"原😀" startingAtIndex:0];
      request[@"entries"] = @[@{@"path" : @"notes/A.markdown", @"text" : @"\uFEFF# 原稿😀\r\n"},
                               @{@"path" : @"notes/B.md", @"text" : @"中文"},
                               @{@"path" : @"assets/test.mp4", @"asset" : asset},
                               @{@"path" : @"notes/Large.md", @"text" : largeBody},
                               @{@"path" : @"empty", @"kind" : @"folder"},
                               @{@"path" : @"kozo-backup/manifest.json", @"text" : @"{\"format\":\"kozo-local-backup\",\"version\":1}"},
                               @{@"path" : [NSString stringWithFormat:@"kozo-backup/originals/%@.zip", nestedAsset[@"hash"]],
                                 @"asset" : nestedAsset}];
      id added = KozoJsonParse([replica answer:request store:store]);
      id replayed = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoBool(added, @"ok") && KozoBool(replayed, @"ok"), @"part retry %@, %@", added, replayed);
      request[@"op"] = @"zip_save";
      request[@"parts"] = @1;
      NSDictionary *output = [replica prepareExport:request];
      KZSource *source = [KZSource new];
      source.data = [NSData dataWithContentsOfFile:output[@"path"] options:NSDataReadingMappedIfSafe error:NULL];
      source.n = (long long)source.data.length;
      id zipEvent = KozoJsonParse([replica picked:request kind:@"zip" name:@"Kozo.zip" type:@"application/zip" source:source]);
      request[@"op"] = @"zip_stage";
      request[@"source"] = KozoStr(KozoJsonParse(KozoStr(zipEvent, @"value")), @"source");
      CHECK([KozoStr(KozoJsonParse([replica answer:request store:store]), @"error") isEqual:@"backup_restore_required"],
            @"ordinary import refuses the private backup");
      request[@"restore"] = @YES;
      zipEvent = KozoJsonParse([replica picked:request kind:@"zip" name:@"Kozo.zip" type:@"application/zip" source:source]);
      request[@"source"] = KozoStr(KozoJsonParse(KozoStr(zipEvent, @"value")), @"source");
      id imported = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoNum(imported, @"remaining", -1) == 8, @"manifest %@", imported);
      request[@"manifest"] = KozoStr(imported, @"manifest");
      request[@"op"] = @"zip_page";
      request[@"op_id"] = @"op_archive_01";
      request[@"metadata"] = @YES;
      id page = KozoJsonParse([replica answer:request store:store]);
      id item = KozoList(page, @"items").firstObject;
      CHECK(!item[@"content"] && [item[@"target_path"] isEqual:@"notes/A.md"] &&
            [item[@"object_id"] isEqual:@"obj_27f7ccf942f6b4c49cb16c073030c41c9453f81e4292dac883daa6deb2c22b07"] &&
            KozoList(item, @"parents").count == 1, @"archive identity and cold metadata %@", item);
      request[@"metadata"] = @NO;
      page = KozoJsonParse([replica answer:request store:store]);
      NSString *body = KozoStr(KozoList(page, @"items").firstObject, @"content");
      CHECK([body isEqualToString:@"\uFEFF# 原稿😀\r\n"], @"original BOM and CRLF");
      CHECK([KozoStr(page, @"next") isEqual:@"1"], @"legacy singleton");
      request[@"limit"] = @3;
      request[@"max_bytes"] = @1;
      request[@"metadata"] = @YES;
      page = KozoJsonParse([replica answer:request store:store]);
      NSArray *rows = KozoList(page, @"items");
      NSArray *parents = KozoList(rows.firstObject, @"parents");
      CHECK(rows.count == 3 && [KozoStr(page, @"next") isEqual:@"3"] &&
            !rows[0][@"content"] && !rows[1][@"content"] && parents.count == 1 &&
            [parents isEqual:rows[1][@"parents"]] && [parents[0][@"path"] isEqual:@"notes"] &&
            [rows[2][@"kind"] isEqual:@"asset"], @"metadata batches stable siblings and streamed asset metadata by count");
      request[@"metadata"] = @NO;
      request[@"limit"] = @64;
      request[@"max_bytes"] = @([body lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
      page = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoList(page, @"items").count == 1 && [KozoStr(page, @"next") isEqual:@"1"],
            @"UTF-8 byte budget stops before next text");
      request[@"after"] = @"1";
      page = KozoJsonParse([replica answer:request store:store]);
      rows = KozoList(page, @"items");
      CHECK(rows.count == 2 && [KozoStr(page, @"next") isEqual:@"3"] &&
            [rows[0][@"content"] isEqual:@"中文"] && [rows[1][@"kind"] isEqual:@"asset"],
            @"asset adds no text bytes");

      request[@"after"] = @"3";
      request[@"max_bytes"] = @(1 << 20);
      page = KozoJsonParse([replica answer:request store:store]);
      rows = KozoList(page, @"items");
      CHECK(rows.count == 1 && [KozoStr(page, @"next") isEqual:@"4"] && [rows[0][@"content"] isEqual:largeBody],
            @"over-budget text occupies a page alone");
      request[@"after"] = @"4";
      request[@"metadata"] = @YES;
      request[@"max_bytes"] = @1;
      page = KozoJsonParse([replica answer:request store:store]);
      rows = KozoList(page, @"items");
      BOOL backup = rows.count == 1 && [KozoStr(page, @"next") isEqual:@"5"] &&
          [KozoStr(rows[0], @"content") containsString:@"kozo-local-backup"];
      request[@"after"] = @"5";
      page = KozoJsonParse([replica answer:request store:store]);
      rows = KozoList(page, @"items");
      BOOL privateZIP = rows.count == 3 && !KozoStr(page, @"next").length && [rows[0][@"kind"] isEqual:@"original"] &&
          [rows[0][@"asset"][@"hash"] isEqual:nestedAsset[@"hash"]] &&
          [rows[0][@"asset"][@"size"] isEqual:nestedAsset[@"size"]] && !rows[0][@"content"] &&
          [rows[1][@"path"] isEqual:@"empty"] && [rows[2][@"object_id"] isEqual:parents[0][@"object_id"]];
      request[@"after"] = @"8";
      page = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoList(page, @"items").count == 0 && !KozoStr(page, @"next").length, @"terminal cursor returns an empty page");
      [request removeObjectForKey:@"after"];
      [request removeObjectForKey:@"limit"];
      page = KozoJsonParse([replica answer:request store:store]);
      CHECK([KozoStr(page, @"next") isEqual:@"1"], @"one missing bound preserves legacy paging");
      request[@"limit"] = @3.5;
      CHECK([KozoStr(KozoJsonParse([replica answer:request store:store]), @"error") isEqual:@"invalid_archive_page"],
            @"fractional limit rejected");
      request[@"limit"] = @64;
      request[@"max_bytes"] = @0;
      CHECK([KozoStr(KozoJsonParse([replica answer:request store:store]), @"error") isEqual:@"invalid_archive_page"],
            @"zero byte budget rejected");
      NSString *stagedPath = [root stringByAppendingPathComponent:[NSString stringWithFormat:@"originals/%@/%@/%@.md",
          [KozoLocalStore name:LIN], [KozoLocalStore name:@"ws_1"], [KozoLocalStore name:@"中文"]]];
      NSData *stagedBytes = [NSData dataWithContentsOfFile:stagedPath];
      NSData *substitution = [@"文中" dataUsingEncoding:NSUTF8StringEncoding];
      CHECK(stagedBytes.length == substitution.length && ![stagedBytes isEqual:substitution],
            @"replacement has the same UTF-8 length");
      request[@"metadata"] = @NO;
      request[@"limit"] = @3;
      request[@"max_bytes"] = @1024;
      @try {
        CHECK([substitution writeToFile:stagedPath atomically:YES], @"replace the staged second entry");
        id damaged = KozoJsonParse([replica answer:request store:store]);
        CHECK(!KozoBool(damaged, @"ok") && [KozoStr(damaged, @"error") isEqual:@"hash_mismatch"] && !damaged[@"items"],
              @"same-length replacement must reject the entire page");
      } @finally {
        [stagedBytes writeToFile:stagedPath atomically:YES];
      }
      id verified = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoList(verified, @"items").count == 3 &&
            [KozoStr(KozoList(verified, @"items").firstObject, @"content") isEqual:body], @"retry returns the verified page");

      request[@"op"] = @"asset_send";
      request[@"sha256"] = nestedAsset[@"hash"];
      request[@"ext"] = @"zip";
      CHECK([KozoStr(KozoJsonParse([replica answer:request store:store]), @"error") isEqual:@"private_archive"],
            @"restored private archive cannot be uploaded");
      CHECK(backup && privateZIP, @"backup marker, private original, and directories with unchanged parent identity");
      NSString *key = [LIN stringByAppendingString:@"/ws_1/%00sync%2Fdoc%2Fobject"];
      request[@"op"] = @"zip_add";
      request[@"records"] = @[@{@"key" : key, @"seq" : @0, @"head" : @"{}", @"body" : body, @"dirty" : @YES}];
      CHECK(KozoBool(KozoJsonParse([replica answer:request store:store]), @"ok"), @"import part written");
      NSMutableDictionary *read = [@{@"op" : @"get", @"key" : key, @"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation} mutableCopy];
      CHECK(KozoJsonParse([replica answer:read store:store])[@"doc"] == NSNull.null, @"staged data invisible");
      request[@"op"] = @"commit";
      request[@"put"] = @[];
      request[@"del"] = @[];
      request[@"import"] = @{@"manifest" : imported[@"manifest"], @"parts" : @1, @"workspace_version" : imported[@"workspace_version"]};
      id result = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoBool(result, @"ok") && KozoNum(result[@"import"], @"workspace_version", 0) > 0, @"published import %@", result);
      store = [[KozoLocalStore alloc] initWithRoot:root];
      id retry = KozoJsonParse([replica answer:request store:store]);
      CHECK([result[@"import"] isEqual:retry[@"import"]] && !retry[@"changes"], @"receipt survives reopen");
      CHECK([KozoStr(KozoJsonParse([replica answer:read store:store])[@"doc"], @"body") isEqual:body], @"published originals");
      NSString *other = [LIN stringByAppendingString:@"/ws_1/%00sync%2Fdoc%2Fother"];
      NSMutableDictionary *staging = [@{@"op" : @"zip_begin", @"records" : @YES, @"owner" : LIN,
                                         @"ws" : @"ws_1", @"generation" : generation} mutableCopy];
      id begun = KozoJsonParse([replica answer:staging store:store]);
      CHECK(KozoBool(begun, @"ok") && [KozoStr(begun, @"manifest") hasPrefix:@"zip:"], @"records staging starts through the archive port");
      long long oldSeq = KozoNum(KozoJsonParse([replica answer:read store:store])[@"doc"], @"seq", -1);
      staging[@"op"] = @"zip_add";
      staging[@"manifest"] = begun[@"manifest"];
      staging[@"part"] = @0;
      staging[@"records"] = @[@{@"key" : key, @"seq" : @(oldSeq), @"head" : @"{}", @"body" : @"新正文\r\n"}];
      CHECK(KozoBool(KozoJsonParse([replica answer:staging store:store]), @"ok"), @"existing sequence staged");
      request[@"import"] = @{@"manifest" : begun[@"manifest"], @"parts" : @1, @"workspace_version" : begun[@"workspace_version"]};
      request[@"del"] = @[@{@"key" : key, @"seq" : @(oldSeq)}];
      CHECK(!KozoBool(KozoJsonParse([replica answer:request store:store]), @"ok") &&
            [body_of_doc(store, key) isEqual:body], @"duplicate direct and staged key rolls back");
      request[@"del"] = @[];
      request[@"put"] = @[@{@"key" : other, @"seq" : @0, @"head" : @"{}", @"body" : @"direct"}];
      id replaced = KozoJsonParse([replica answer:request store:store]);
      CHECK(KozoBool(replaced, @"ok") && KozoList(replaced, @"seqs").count == 1 &&
            [body_of_doc(store, key) isEqual:@"新正文\r\n"], @"staged update and direct put publish together");
      CHECK(![NSFileManager.defaultManager fileExistsAtPath:KozoImportDirectory(root, LIN, @"ws_1", begun[@"manifest"])],
            @"committed staging bytes removed");
      CHECK([KozoJsonParse([replica answer:request store:store])[@"seqs"] isEqual:replaced[@"seqs"]], @"only direct sequence returned on receipt replay");
      NSMutableDictionary *corrected = [request mutableCopy];
      corrected[@"put"] = @[@{@"key" : other, @"seq" : @0, @"head" : @"{}", @"body" : @"direcT"}];
      id refused = KozoJsonParse([replica answer:corrected store:store]);
      CHECK([KozoStr(refused, @"error") isEqual:@"archive_commit_conflict"] &&
            [body_of_doc(store, other) isEqual:@"direct"], @"same-length correction is a receipt conflict with no write");
      request[@"op"] = @"zip_page";
      [replica answer:@{@"op" : @"lock", @"owner" : LIN, @"ws" : @"ws_1"} store:store];
      fetch(url, @{}, @"GET", &response);
      CHECK(response.statusCode == 404 && !KozoBool(KozoJsonParse([replica answer:request store:store]), @"ok"), @"revoked reads");
      [replica changed];
      [replica verified:@{@"user" : @{@"id" : @"usr_10"}}];
      CHECK(![replica allows:request], @"old account generation rejected");
      [proxy close];
      [core close];
    } @finally {
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    }
  });
}

static NSHTTPCookie *login_cookie(NSString *name, NSString *value, NSString *domain, NSString *path, BOOL secure, NSDate *expires) {
  NSMutableDictionary *properties = [@{NSHTTPCookieName : name, NSHTTPCookieValue : value,
      NSHTTPCookieDomain : domain, NSHTTPCookiePath : path} mutableCopy];
  if (secure) properties[NSHTTPCookieSecure] = @"TRUE";
  if (expires) properties[NSHTTPCookieExpires] = expires;
  return [NSHTTPCookie cookieWithProperties:properties];
}

static KozoClient *signed_in_client(KZStub *stub, KZCreds *c, KozoCookieJar *jar) {
  KozoClient *k = [[KozoClient alloc] initWithJar:jar ?: [KozoCookieJar new] credentials:c];
  [k setOrigin:stub.origin];
  [k request:@"POST" path:@"/auth/password" body:@"{\"password\":\"paper and ink\"}"];
  return k;
}

int main(void) {
  @autoreleasepool {
    signal(SIGPIPE, SIG_IGN);
    test(@"Json: one line, slashes and non-ASCII as they are; forgiving getters", ^{
      NSString *s = KozoJsonString(@{@"id" : @7, @"path" : @"/a?b=\"c\"\n", @"ok" : @YES, @"x" : @[ @1, @2.5, NSNull.null ]});
      id v = KozoJsonParse(s);
      CHECK(KozoNum(v, @"id", -1) == 7 && [KozoStr(v, @"path") isEqualToString:@"/a?b=\"c\"\n"] && KozoBool(v, @"ok"), @"%@", s);
      CHECK(KozoList(v, @"x").count == 3 && KozoNum(v, @"ok", -1) == -1 && !KozoBool(v, @"id"), @"types kept apart");
      CHECK([KozoStr(KozoJsonParse(@"{\"a\":\"\\u4e2d\\/\"}"), @"a") isEqualToString:@"中/"], @"unicode escape");
      CHECK(![s containsString:@"\\/"] && ![s containsString:@"\n"], @"%@", s);
      uint8_t bad[] = {'a', 0xFF, 'b'};
      CHECK([KozoText([NSData dataWithBytes:bad length:3]) isEqualToString:@"a�b"], @"not UTF-8 read as U+FFFD");
    });

    test(@"CookieJar: paths, Max-Age, Expires, deletion, saved and loaded; Set-Cookie split again", ^{
      KozoCookieJar *j = [KozoCookieJar new];
      int64_t now = 1000000;
      [j take:@"kozo_access=a1; Path=/; HttpOnly; Max-Age=900" requestPath:@"/auth/password" now:now];
      [j take:@"kozo_refresh=r1; Path=/auth; HttpOnly; Max-Age=2592000" requestPath:@"/auth/password" now:now];
      CHECK([[j header:@"/api/v1/auth/me" now:now] isEqualToString:@"kozo_access=a1"], @"access only off /auth");
      CHECK([[j header:@"/auth/refresh" now:now] isEqualToString:@"kozo_refresh=r1; kozo_access=a1"], @"%@", [j header:@"/auth/refresh" now:now]);
      CHECK(![[j header:@"/authority" now:now] containsString:@"kozo_refresh"], @"/auth is not a prefix of /authority");
      CHECK([j header:@"/api" now:now + 901000].length == 0, @"access expired after 15 minutes");
      [j take:@"kozo_access=; Path=/; Max-Age=0" requestPath:@"/auth/logout" now:now];
      CHECK(![[j header:@"/" now:now] containsString:@"kozo_access"], @"deleted by Max-Age=0");
      [j take:@"old=x; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT" requestPath:@"/" now:now];
      CHECK(![[j header:@"/" now:now] containsString:@"old"], @"expired by date");
      [j take:@"later=x; Path=/; Expires=Wed, 01 Jan 2070 00:00:00 GMT" requestPath:@"/" now:now];
      CHECK([[j header:@"/" now:now] containsString:@"later"], @"not yet expired by date");
      [j take:@"dir=1" requestPath:@"/api/v1/x" now:now];
      CHECK([[j header:@"/api/v1/y" now:now] containsString:@"dir=1"] && ![[j header:@"/api/w" now:now] containsString:@"dir"], @"default path");
      KozoCookieJar *k = [KozoCookieJar new];
      [k load:[j save] now:now];
      CHECK([[k header:@"/auth/refresh" now:now] isEqualToString:[j header:@"/auth/refresh" now:now]], @"saved and loaded");
      NSArray *split = [KozoCookieJar splitSetCookie:@"a=1; Path=/; Expires=Wed, 21 Oct 2026 07:28:00 GMT, b=2; Path=/auth, c=\"x,y\""];
      CHECK(split.count == 3 && [split[0] hasSuffix:@"07:28:00 GMT"] && [split[1] isEqualToString:@"b=2; Path=/auth"], @"%@", split);
    });

    test(@"ServerUrl: only http(s) origins; invite links of a server and kozo://; Paths", ^{
      CHECK([@"https://kozo.example.com" isEqualToString:[KozoServerUrl origin:@"https://Kozo.Example.com/"]], @"origin");
      CHECK([@"http://192.168.1.20:8080" isEqualToString:[KozoServerUrl origin:@"http://192.168.1.20:8080"]], @"LAN");
      CHECK([@"http://[::1]:8080" isEqualToString:[KozoServerUrl origin:@"http://[::1]:8080"]], @"IPv6");
      CHECK(![KozoServerUrl origin:@"file:///etc/passwd"] && ![KozoServerUrl origin:@"https://a/b"], @"no path");
      CHECK(![KozoServerUrl origin:@"https://lin@kozo.example.com"] && ![KozoServerUrl origin:@"https://:80"] &&
                ![KozoServerUrl origin:@"https://a:123456"],
            @"no userinfo, no long port");
      NSArray *i = [KozoServerUrl invite:@"https://kozo.example.com/?invite=s3cr3t"];
      CHECK(i && [i[0] isEqualToString:@"https://kozo.example.com"] && [i[1] isEqualToString:@"s3cr3t"], @"https invite");
      i = [KozoServerUrl invite:@"kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=s%2B3"];
      CHECK(i && [i[0] isEqualToString:@"https://kozo.example.com"] && [i[1] isEqualToString:@"s+3"], @"kozo:// invite");
      i = [KozoServerUrl invite:@"kozo://invite?invite=abc"];
      CHECK(i && [i[0] isEqualToString:@""] && [i[1] isEqualToString:@"abc"], @"kozo:// without a server");
      CHECK(![KozoServerUrl invite:@"https://kozo.example.com/"], @"no invite");
      i = [KozoServerUrl inviteIn:@"Join me: https://kozo.example.com/?invite=x1 thanks"];
      CHECK(i && [i[1] isEqualToString:@"x1"], @"a link among words");
      CHECK([[KozoPaths encode:@"a b/纸~"] isEqualToString:@"a%20b%2F%E7%BA%B8~"], @"encode");
      CHECK([[KozoPaths media:@"ws_1" src:@"assets/7a/7a3f.png"] isEqualToString:@"/api/v1/workspaces/ws_1/assets/7a3f.png"], @"media");
      CHECK(![KozoPaths media:@"ws_1" src:@"../x"] && ![KozoPaths media:@"ws_1" src:@"/etc"] && ![KozoPaths media:@"" src:@"a"] &&
                ![KozoPaths media:@"ws_1" src:@"https://x/y"],
            @"nothing outside the workspace");
      CHECK([[KozoPaths media:@"ws_1" src:@"notes/a b?c#d.png"] isEqualToString:@"/api/v1/workspaces/ws_1/notes/a%20b%3Fc%23d.png"],
            @"each part encoded: %@", [KozoPaths media:@"ws_1" src:@"notes/a b?c#d.png"]);
      CHECK(![KozoPaths media:@"ws_1" src:@"notes//a.png"] && ![KozoPaths media:@"ws_1" src:@"notes/./a.png"] &&
                ![KozoPaths media:@"ws_1" src:@"notes/"],
            @"no empty or '.' part");
    });

    test(@"ServerUrl: video reads use HTTPS or the configured local media root", ^{
      NSString *root = @"http://127.0.0.1:9999/media";
      CHECK([KozoServerUrl allowsVideo:@"https://example.com/video.mp4" mediaRoot:@""], @"HTTPS media");
      CHECK([KozoServerUrl allowsVideo:[root stringByAppendingString:@"/clip.mp4"] mediaRoot:root], @"local proxy media");
      CHECK(![KozoServerUrl allowsVideo:@"http://192.168.1.1/a.mp4" mediaRoot:root], @"plain HTTP elsewhere");
      CHECK(![KozoServerUrl allowsVideo:@"http://127.0.0.1:9999/other" mediaRoot:root], @"outside the proxy root");
      CHECK(![KozoServerUrl allowsVideo:@"http://127.0.0.1:9999/media-other/clip.mp4" mediaRoot:root], @"require a path boundary");
    });

    test(@"Sse: names, multi-line data, comments, a blank line ends a message", ^{
      KozoSse *s = [KozoSse new];
      CHECK(![s line:@": keep-alive"] && ![s line:@""], @"comment");
      CHECK(![s line:@"event: doc.changed"] && ![s line:@"data: {\"a\":"] && ![s line:@"data:1}"], @"fields");
      KozoSseEvent *e = [s line:@""];
      CHECK(e && [e.name isEqualToString:@"doc.changed"] && [e.data isEqualToString:@"{\"a\":\n1}"], @"event");
      [s line:@"data: x"];
      CHECK([[s line:@""].name isEqualToString:@"message"], @"default name");
    });

    stores();
    store_recovery();
    replica_files();
    archive_limits();
  archive_expanded_limit();
    archive_concurrency();
    backup_originals();
    full_disk();

    KZStub *stub = [KZStub new];

    test(@"client: bounded readAll rejects overflow and leaves streaming downloads available", ^{
      NSString *url = [stub.origin stringByAppendingString:@"/api/v1/workspaces/ws_1/assets/7a3f.png"];
      NSDictionary *headers = @{@"Authorization" : @"Bearer kozo_pat_good"};
      KozoStream *overflow = [KozoClient openURL:url headers:headers error:NULL];
      CHECK(overflow.status == 200 && [overflow readAllUpTo:999] == nil, @"overflow returns no partial response");
      CHECK([overflow read:1] == nil, @"overflow closes the stream");
      KozoStream *exact = [KozoClient openURL:url headers:headers error:NULL];
      CHECK([exact readAllUpTo:1000].length == 1000, @"exactly the limit is accepted");
      [exact close];
      KozoStream *streamed = [KozoClient openURL:url headers:headers error:NULL];
      NSUInteger count = 0;
      for (NSData *frame; (frame = [streamed read:99]);) count += frame.length;
      CHECK(count == 1000, @"streaming: %lu bytes", (unsigned long)count);
      [streamed close];
    });

    test(@"CookieJar: login harvest scopes names, paths and Secure, and persists expiry", ^{
      NSDate *expires = [NSDate dateWithTimeIntervalSince1970:(int64_t)NSDate.date.timeIntervalSince1970 + 3600];
      NSHTTPCookie *access = login_cookie(@"kozo_access", @"access", @"kozo.example.com", @"/", NO, expires);
      int64_t expiryMs = (int64_t)(access.expiresDate.timeIntervalSince1970 * 1000.0), now = expiryMs - 1000;
      NSArray *all = @[
        access,
        login_cookie(@"sso", @"sso", @".example.com", @"/", NO, nil),
        login_cookie(@"kozo_access", @"wrong-path", @"kozo.example.com", @"/auth", NO, nil),
        login_cookie(@"kozo_access", @"other-domain", @"another.example.com", @"/", NO, nil),
        login_cookie(@"kozo_refresh", @"refresh", @".example.com", @"/auth", YES, nil),
        login_cookie(@"kozo_refresh", @"expired", @"kozo.example.com", @"/auth", NO,
                     [expires dateByAddingTimeInterval:-2])
      ];
      NSURL *http = [NSURL URLWithString:@"http://kozo.example.com"];
      NSURL *https = [NSURL URLWithString:@"https://kozo.example.com"];
      KozoCookieJar *jar = [KozoCookieJar new];
      [jar replaceAll:[KozoCookieJar loginCookies:all forURL:http now:now]];
      CHECK([[jar header:@"/auth/refresh" now:now] isEqualToString:@"kozo_access=access"],
            @"HTTP only takes the matching, unexpired non-Secure access cookie");
      CHECK([jar header:@"/" now:expiryMs].length == 0, @"access expires at the original deadline");
      [jar replaceAll:[KozoCookieJar loginCookies:all forURL:https now:now]];
      NSString *saved = jar.save;
      KozoCookieJar *restored = [KozoCookieJar new];
      [restored load:saved now:now];
      CHECK([[restored header:@"/auth/refresh" now:now] isEqualToString:@"kozo_refresh=refresh; kozo_access=access"],
            @"HTTPS takes both authenticated paths");
      CHECK([[restored header:@"/auth/refresh" now:expiryMs] isEqualToString:@"kozo_refresh=refresh"],
            @"absolute expiry survives persistence and the session cookie stays available");
    });

    test(@"password sign-in: its cookies kept, kozo_refresh sent only to /auth", ^{
      KZCreds *c = [KZCreds new];
      KozoCookieJar *jar = [KozoCookieJar new];
      KozoClient *k = [[KozoClient alloc] initWithJar:jar credentials:c];
      [k setOrigin:stub.origin];
      CHECK([k request:@"POST" path:@"/auth/password" body:@"{\"password\":\"nope\"}"].status == 401, @"wrong password");
      CHECK([k request:@"POST" path:@"/auth/password" body:@"{\"password\":\"paper and ink\"}"].status == 200, @"signed in");
      CHECK([[jar header:@"/auth/refresh" now:(int64_t)(NSDate.date.timeIntervalSince1970 * 1000)] containsString:@"kozo_refresh"], @"both Set-Cookie headers taken");
      @synchronized(stub.seen) {
        [stub.seen removeAllObjects];
      }
      KozoResponse *me = [k request:@"GET" path:@"/api/v1/auth/me" body:nil];
      CHECK(me.status == 200 && [me.text containsString:@"lin@example.com"], @"%@", me.text);
      NSString *seen = stub.seen[0];
      CHECK([seen containsString:@"kozo_access="] && ![seen containsString:@"kozo_refresh"], @"%@", seen);
    });

    test(@"a burst of 401s shares ONE refresh, then every request is sent again and answered", ^{
      KZCreds *c = [KZCreds new];
      KozoClient *k = signed_in_client(stub, c, nil);
      @synchronized(stub) {
        [stub.access removeAllObjects];  // the 15 minutes are over
        stub.refreshes = 0;
      }
      __block int ok = 0;
      dispatch_group_t g = dispatch_group_create();
      for (int i = 0; i < 8; i++) {
        dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          int st = [k request:@"GET" path:@"/api/v1/auth/me" body:nil].status;
          @synchronized(stub) {
            if (st == 200) ok++;
          }
        });
      }
      dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
      CHECK(ok == 8, @"answered after the refresh: %d", ok);
      CHECK(stub.refreshes == 1, @"refreshes: %d", stub.refreshes);
      CHECK(c.ended == 0, @"the session goes on");
    });

    test(@"a refresh refused ends the session: 401 answered, said once", ^{
      KZCreds *c = [KZCreds new];
      KozoClient *k = signed_in_client(stub, c, nil);
      @synchronized(stub) {
        [stub.access removeAllObjects];
      }
      stub.refreshWorks = NO;
      @try {
        CHECK([k request:@"GET" path:@"/api/v1/auth/me" body:nil].status == 401, @"401");
        CHECK(c.ended == 1, @"ended: %d", c.ended);
      } @finally {
        stub.refreshWorks = YES;
      }
    });

    test(@"a refresh answered 409 (rotated a moment ago) is the session renewed: sent again, not ended", ^{
      KZCreds *c = [KZCreds new];
      KozoClient *k = signed_in_client(stub, c, nil);
      @synchronized(stub) {
        [stub.access removeAllObjects];
        stub.refreshes = 0;
      }
      stub.refreshStatus = 409;
      @try {
        @synchronized(stub.seen) {
          [stub.seen removeAllObjects];
        }
        KozoResponse *r = [k request:@"GET" path:@"/api/v1/auth/me" body:nil];
        NSUInteger mes = 0;
        @synchronized(stub.seen) {
          for (NSString *x in stub.seen) if ([x hasPrefix:@"GET /api/v1/auth/me"]) mes++;
        }
        CHECK(r.status == 401 && c.ended == 0 && stub.refreshes == 1 && mes == 2, @"%d ended %d refreshes %d sent %lu", r.status, c.ended,
              stub.refreshes, (unsigned long)mes);
      } @finally {
        stub.refreshStatus = 0;
      }
    });

    test(@"a refresh not answered says nothing of the session: offline, the cookies kept", ^{
      KZCreds *c = [KZCreds new];
      KozoClient *k = signed_in_client(stub, c, nil);
      @synchronized(stub) {
        [stub.access removeAllObjects];
      }
      stub.refreshStatus = 503;
      @try {
        KozoResponse *r = [k request:@"GET" path:@"/api/v1/auth/me" body:nil];
        CHECK(r.status == 0 && [r.text containsString:@"\"code\":\"offline\""] && c.ended == 0, @"%d %@", r.status, r.text);
      } @finally {
        stub.refreshStatus = 0;
      }
      CHECK([k request:@"GET" path:@"/api/v1/auth/me" body:nil].status == 200, @"renewed once the server is back");
    });

    test(@"409 conflict passed through with its body, nothing renewed", ^{
      KozoClient *k = signed_in_client(stub, [KZCreds new], nil);
      stub.refreshes = 0;
      KozoResponse *r = [k request:@"PUT" path:@"/api/v1/workspaces/ws_1/doc" body:@"{\"path\":\"a.md\",\"content\":\"x\",\"base_rev\":\"r1\"}"];
      CHECK(r.status == 409 && [r.text containsString:@"current_content"], @"%@", r.text);
      CHECK(stub.refreshes == 0, @"no refresh");
    });

    test(@"API token: Bearer, no cookie; a refused token is said and never refreshed", ^{
      KZCreds *c = [KZCreds new];
      KozoClient *k = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:c];
      [k setOrigin:stub.origin];
      c.tok = @"kozo_pat_good";
      CHECK([k request:@"GET" path:@"/api/v1/auth/me" body:nil].status == 200, @"token works");
      stub.refreshes = 0;
      c.tok = @"kozo_pat_revoked";
      CHECK([k request:@"GET" path:@"/api/v1/auth/me" body:nil].status == 401, @"refused");
      CHECK(c.refused == 1 && c.tok.length == 0 && stub.refreshes == 0, @"refused, forgotten, no refresh");
    });

    test(@"redirects are never followed: the 3xx is the answer", ^{
      KozoClient *k = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:[KZCreds new]];
      [k setOrigin:stub.origin];
      KozoResponse *r = [k request:@"GET" path:@"/go" body:nil];
      CHECK(r.status == 302 && stub.seen.count && ![stub.seen.lastObject containsString:@"/api/v1/auth/me"], @"%d", r.status);
    });

    test(@"offline: status 0 and kozo.js's offline answer; no server chosen sends nothing", ^{
      KozoClient *k = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:[KZCreds new]];
      [k setOrigin:@"http://127.0.0.1:1"];
      KozoResponse *r = [k request:@"GET" path:@"/api/v1/auth/me" body:nil];
      CHECK(r.status == 0 && [r.text containsString:@"\"code\":\"offline\""], @"%@", r.text);
      [k setOrigin:@"javascript:alert(1)"];
      CHECK(k.origin.length == 0 && [k request:@"GET" path:@"/x" body:nil].status == 0, @"not an origin");
    });

    test(@"replica: disconnected body and original fetches report offline", ^{
      NSString *device = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      KozoClient *client = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:[KZCreds new]];
      [client setOrigin:@"https://kozo.example"];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:device client:client];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:device];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : LIN} store:store]), @"generation");
      [client setOrigin:nil];
      NSString *hash = [KozoLocalStore name:@"fixture"];
      NSString *base = @"/api/v1/workspaces/ws_1";
      NSMutableDictionary *q = [@{@"owner" : LIN, @"ws" : @"ws_1", @"server_ws" : @"ws_1", @"generation" : generation,
        @"op" : @"body_fetch", @"sha256" : hash, @"size" : @7,
        @"url" : [base stringByAppendingFormat:@"/sync/content/obj_1/%@", hash]} mutableCopy];
      id body = KozoJsonParse([replica answer:q store:store]);
      q[@"op"] = @"asset_stage";
      q[@"remote"] = @{@"url" : [base stringByAppendingFormat:@"/assets/%@.png", hash], @"sha256" : hash, @"size" : @7, @"ext" : @"png"};
      id asset = KozoJsonParse([replica answer:q store:store]);
      [client close];
      [NSFileManager.defaultManager removeItemAtPath:device error:NULL];
      CHECK([KozoStr(body, @"error") isEqualToString:@"offline"] && [KozoStr(asset, @"error") isEqualToString:@"offline"],
            @"body %@, asset %@", body, asset);
    });

    test(@"core: requests answered in the program's protocol, token kept once auth.me takes it", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"" cookies:@""];
      [core tell:@"kozo.token" arg:@"kozo_pat_good"];
      [core tell:@"kozo.request" arg:KozoJsonString(@{@"id" : @1, @"method" : @"GET", @"path" : @"/api/v1/auth/me", @"body" : @"", @"save" : @NO})];
      NSString *a = await_answer(core, @"\"id\":1");
      id first = KozoJsonParse(a)[0];
      CHECK(KozoNum(first, @"status", 0) == 200 && [KozoStr(first, @"body") containsString:@"usr_1"], @"%@", a);
      CHECK([p.token isEqualToString:@"kozo_pat_good"] && p.wakes > 0, @"token kept, frame asked for");
      [core tell:@"kozo.token" arg:@"kozo_pat_revoked"];
      [core tell:@"kozo.request" arg:KozoJsonString(@{@"id" : @2, @"method" : @"GET", @"path" : @"/api/v1/auth/me", @"body" : @"", @"save" : @NO})];
      CHECK([await_answer(core, @"\"id\":2") containsString:@"\"status\":401"] && p.token.length == 0, @"refused token forgotten");
      CHECK([[core said:@"kozo.origin"] isEqualToString:stub.origin] && [[core said:@"kozo.nothing"] isEqualToString:@""], @"said");
      [core close];
    });

    test(@"core: sign-in page URL, server switch forgets cookies; logout forgets everything", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"" cookies:@""];
      [core tell:@"kozo.sign_in" arg:@"/auth/github"];
      CHECK([p.loginUrl isEqualToString:[stub.origin stringByAppendingString:@"/auth/github?return_to=%2F%3Fkozo_app%3Dsigned_in"]], @"%@", p.loginUrl);
      [core tell:@"kozo.sign_in" arg:@"//evil.example/x"];
      CHECK([p.loginUrl hasPrefix:stub.origin], @"same-site paths only");
      [core signedIn:@[ @[ @"kozo_access", @"a0", @"/" ], @[ @"kozo_refresh", @"r0", @"/auth" ] ]];
      CHECK([await_answer(core, @"signed_in") containsString:@"\"host\":\"signed_in\""] && [p.cookies containsString:@"kozo_access"] &&
                [p.cookies containsString:@"kozo_refresh\t/auth\t"],
            @"cookies kept at their paths: %@", p.cookies);
      [core tell:@"kozo.server" arg:@"https://other.example"];
      CHECK([p.origin isEqualToString:@"https://other.example"] && p.cookies.length == 0, @"another server, nothing of the first");
      [core tell:@"kozo.server" arg:stub.origin];
      [core tell:@"kozo.request"
             arg:KozoJsonString(@{@"id" : @3, @"method" : @"POST", @"path" : @"/auth/password", @"body" : @"{\"password\":\"paper and ink\"}", @"save" : @NO})];
      await_answer(core, @"\"id\":3");
      CHECK([p.cookies containsString:@"kozo_refresh"], @"cookies of the password sign-in kept");
      [core tell:@"kozo.request" arg:KozoJsonString(@{@"id" : @4, @"method" : @"POST", @"path" : @"/auth/logout", @"body" : @"", @"save" : @NO})];
      await_answer(core, @"\"id\":4");
      CHECK(p.cookies.length == 0 && p.token.length == 0, @"nothing left after signing out: %@", p.cookies);
      [core close];
    });

    test(@"core: invite links: kozo:// chooses its server where none was; a server's link; not Kozo's", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:@"" token:@"" cookies:@""];
      [core tell:@"kozo.link" arg:@"kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=s%2B3"];
      NSString *a = await_answer(core, @"\"host\":\"invite\"");
      CHECK([a containsString:@"\"value\":\"s+3\""] && [[core said:@"kozo.invite"] isEqualToString:@"s+3"], @"first invite delivered");
      CHECK([[core said:@"kozo.origin"] isEqualToString:@"https://kozo.example.com"] && [p.origin isEqualToString:@"https://kozo.example.com"], @"server chosen");
      [core tell:@"kozo.invite_taken" arg:@""];
      CHECK([core said:@"kozo.invite"].length == 0, @"taken");
      CHECK(![core openLink:@"https://other.example/?invite=x2"] && [[core said:@"kozo.origin"] isEqualToString:@"https://kozo.example.com"],
            @"a server already chosen stays");
      CHECK([[core said:@"kozo.invite"] isEqualToString:@""], @"another server's invite secret is not taken for this one");
      NSString *b = await_answer(core, @"invite_elsewhere");
      CHECK([b containsString:@"\"value\":\"https://other.example\""] && ![b containsString:@"x2"], @"foreign signal contains only its server");
      CHECK([core openLink:@"kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=x3"] && [[core said:@"kozo.invite"] isEqualToString:@"x3"],
            @"the same server's invite is taken");
      CHECK([core openLink:@"kozo://invite?invite=x4"] && [[core said:@"kozo.invite"] isEqualToString:@"x4"], @"one naming no server: this one's");
      [core tell:@"kozo.invite_taken" arg:@"x3"];
      CHECK([[core said:@"kozo.invite"] isEqualToString:@"x4"], @"an older acknowledgement leaves the new invite available");
      [core tell:@"kozo.invite_taken" arg:@"x4"];
      CHECK([core said:@"kozo.invite"].length == 0, @"a matching acknowledgement consumes the current invite");
      [core tell:@"kozo.server" arg:@"https://KOZO.example.com/"];
      CHECK([[core said:@"kozo.origin"] isEqualToString:@"https://kozo.example.com"], @"same normalized server");
      CHECK([core openLink:@"kozo://invite?invite=same"], @"originless invite uses chosen server");
      [core tell:@"kozo.server" arg:@"https://kozo.example.com"];
      CHECK([[core said:@"kozo.invite"] isEqualToString:@"same"], @"same server preserves pending invite");
      CHECK(![core openLink:@"https://extra.example/?invite=private"], @"other server cannot replace pending invite");
      CHECK(![core openLink:@"kozo://invite?server=https%3A%2F%2Fextra.example%2Fpath&invite=value"],
            @"an invalid explicit origin cannot be treated as the current server");
      [core host:@"resume"];
      [core tell:@"kozo.server" arg:@"https://other.example"];
      CHECK([core said:@"kozo.invite"].length == 0, @"switch clears temporary invite");
      NSArray *replies = KozoJsonParse([core said:@"kozo.answers"]);
      CHECK(replies.count == 1 && [KozoStr(replies.firstObject, @"host") isEqualToString:@"resume"],
            @"switch drops queued invite signals and preserves unrelated replies");
      CHECK(![core openLink:@"https://example.com/page"] && ![core openLink:@"mailto:lin@example.com"], @"not Kozo's");
      [core close];
    });

    test(@"core: pickers keep their local targets; import-only never takes media", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"" cookies:@""];
      NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      [core setReplica:replica];
      NSString *owner = [[KozoPaths encode:stub.origin] stringByAppendingString:@"/local"];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : owner} store:store]), @"generation");
      CHECK(generation.length, @"local workspace authorized");
      NSString *first = KozoJsonString(@{@"owner" : owner, @"generation" : generation, @"ws" : @"ws_1", @"uid" : @11});
      NSString *second = KozoJsonString(@{@"owner" : owner, @"generation" : generation, @"ws" : @"ws_2", @"uid" : @12});
      [core tell:@"kozo.pick_import" arg:first];
      [core tell:@"kozo.pick" arg:second];
      CHECK(p.pickImports == 1 && p.picks == 1 && [p.lastPickImportWs isEqual:first] && [p.lastPickWs isEqual:second], @"frozen pickers");
      CHECK(![core handlePicked:first name:@"photo.png" type:@"image/png" source:[KZSource generated:8] importOnly:YES], @"image not imported");
      CHECK(![core handlePicked:first name:@"clip.mp4" type:@"video/mp4" source:[KZSource generated:8] importOnly:YES], @"video not imported");
      CHECK([core handlePicked:second name:@"note.md" type:@"text/markdown" source:[KZSource bytes:@"# Draft\n"] importOnly:NO], @"markdown accepted");
      id md = KozoJsonParse(KozoStr([KozoJsonParse(await_answer(core, @"note.md")) firstObject], @"value"));
      CHECK([KozoStr(md, @"ws") isEqual:@"ws_2"] && KozoNum(md, @"uid", 0) == 12 && [KozoStr(md, @"kind") isEqual:@"markdown"], @"second pick retained");
      CHECK([core handlePicked:first name:@"notes.zip" type:@"application/zip" source:[KZSource generated:10] importOnly:YES], @"zip accepted");
      id zip = KozoJsonParse(KozoStr([KozoJsonParse(await_answer(core, @"notes.zip")) firstObject], @"value"));
      CHECK([KozoStr(zip, @"ws") isEqual:@"ws_1"] && KozoNum(zip, @"uid", 0) == 11 && [KozoStr(zip, @"kind") isEqual:@"zip"], @"first pick retained");
      CHECK([[KozoCore kindOf:@"IMG_1.HEIC" type:@"image/heic" importOnly:NO] isEqual:@"asset"] &&
            [KozoCore kindOf:@"a.txt" type:@"text/plain" importOnly:NO].length == 0 &&
            [[KozoCore kindOf:@"clip.MOV" type:nil importOnly:NO] isEqual:@"asset"], @"kinds");
      [core close];
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    });

    test(@"core: an export saved where the person says, only its name answered", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.request"
             arg:KozoJsonString(@{@"id" : @5, @"method" : @"GET", @"path" : @"/api/v1/workspaces/ws_1/export/doc?path=a.md&format=md", @"body" : @"", @"save" : @YES})];
      NSString *a = await_answer(core, @"\"id\":5");
      CHECK([a containsString:@"{\\\"name\\\":\\\"a.md\\\"}"] && ![a containsString:@"data_base64"], @"%@", a);
      CHECK([p.savedName isEqualToString:@"a.md"] && [KozoText(p.saved) isEqualToString:@"# A\n"], @"saved");
      CHECK([[KozoCore fileName:@"a.md"] isEqualToString:@"a.md"] && [[KozoCore fileName:@"../../x.md"] isEqualToString:@"..-..-x.md"] &&
                [[KozoCore fileName:@".."] isEqualToString:@"export"] && [[KozoCore fileName:@"."] isEqualToString:@"export"] &&
                [[KozoCore fileName:@" "] isEqualToString:@"export"] && [[KozoCore fileName:@"a:b/c"] isEqualToString:@"a-b-c"],
            @"an export's file name never leaves its folder");
      [core close];
    });

    test(@"core: the workspace's events, by name and source ws, unknown ones dropped; resumed after a drop", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      [core setReplica:replica];
      [replica verified:@{@"user" : @{@"id" : @"usr_1"}}];
      NSString *owner = [[KozoPaths encode:stub.origin] stringByAppendingString:@"/usr_1"];
      NSString *generation = KozoStr(KozoJsonParse([replica answer:@{@"op" : @"unlock", @"owner" : owner} store:store]), @"generation");
      [stub holdEvents];
      stub.eventStreams = 0;
      [core tell:@"kozo.subscribe" arg:KozoJsonString(@{@"owner" : owner, @"generation" : generation, @"ws" : @"ws_1", @"server_ws" : @"ws_1"})];
      NSString *a = await_answer(core, @"workspace.changed");
      CHECK([a containsString:@"\"event\":\"doc.changed\""] && [a containsString:@"\"ws\":\"ws_1\""] && [a containsString:@"\\\"rev\\\":\\\"r2\\\""] &&
                ![a containsString:@"something.else"] && [a containsString:@"folder.moved"],
            @"%@", a);
      CHECK([a containsString:@"notes/a.md\\\",\\n\\\"rev"], @"multi-line data joined by \\n (its \\r\\n read as one end): %@", a);
      [stub openEvents];  // the stream drops: followed again after a second, and said
      CHECK([await_answer(core, @"\"host\":\"resumed\"") containsString:@"resumed"] && stub.eventStreams >= 2, @"resumed");
      [core close];
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    });

    test(@"events: a stream refused (401 even after a refresh) is not followed again", ^{
      KozoClient *k = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:[KZCreds new]];
      [k setOrigin:stub.origin];
      __block int heard = 0;
      KozoEvents *e = [[KozoEvents alloc] initWithClient:k];
      [e follow:@"ws_none" binding:@"ws_none" headers:@{@"X-Kozo-Expected-User" : @"usr_1"}
            said:^(NSString *ws, NSString *ev, NSString *d) { heard++; } resumed:^{}];
      usleep(300000);
      CHECK(heard == 0, @"nothing heard of a stream refused");
      [e stop];
    });

    test(@"media reader: verified offline Range, HEAD and same-port reopen; strangers 404; video pieces", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"" cookies:@""];
      NSString *device = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:device client:core.client];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:device];
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithReplica:replica error:NULL];
      replica.mediaRoot = proxy.root;
      NSString *owner = [[KozoPaths encode:stub.origin] stringByAppendingString:@"/local"];
      NSDictionary *unlock = KozoJsonParse([replica answer:@{@"owner" : owner, @"op" : @"unlock"} store:store]);
      NSMutableDictionary *q = [@{@"owner" : owner, @"ws" : @"local_1", @"generation" : KozoStr(unlock, @"generation")} mutableCopy];
      NSString *(^original)(NSString *, NSString *, NSString *, long long) =
          ^(NSString *name, NSString *ext, NSString *type, long long size) {
        id selected = KozoJsonParse([replica picked:q kind:@"asset" name:name type:type source:[KZSource generated:size]]);
        q[@"source"] = KozoStr(KozoJsonParse(KozoStr(selected, @"value")), @"source");
        q[@"op"] = @"asset_stage";
        id metadata = KozoJsonParse([replica answer:q store:store])[@"asset"];
        q[@"hash"] = KozoStr(metadata, @"hash");
        q[@"ext"] = ext;
        q[@"op"] = @"asset_open";
        return KozoStr(KozoJsonParse([replica answer:q store:store]), @"url");
      };
      NSString *root = proxy.root;
      NSString *image = original(@"image.png", @"png", @"image/png", 1000);
      NSString *url = original(@"film.mp4", @"mp4", @"video/mp4", 600000);
      CHECK(image.length && url.length, @"device image and video available offline");
      NSString *secret = [proxy.root componentsSeparatedByString:@"/"][3];
      CHECK(secret.length == 32, @"128 random bits: %@", secret);
      NSHTTPURLResponse *res;
      NSData *b = fetch(image, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(res.statusCode == 206 && [[res valueForHTTPHeaderField:@"Content-Range"] isEqualToString:@"bytes 10-19/1000"] &&
                [[res valueForHTTPHeaderField:@"Cache-Control"] isEqualToString:@"no-store"],
            @"206: %ld", (long)res.statusCode);
      const uint8_t *x = b.bytes;
      CHECK(b.length == 10 && x[0] == (uint8_t)'k', @"bytes");
      b = fetch(image, nil, @"HEAD", &res);
      CHECK(res.statusCode == 200 && b.length == 0 && [[res valueForHTTPHeaderField:@"Content-Length"] isEqualToString:@"1000"], @"HEAD");
      fetch([image stringByReplacingOccurrencesOfString:@"/media" withString:@"x/media"], nil, nil, &res);
      CHECK(res.statusCode == 404, @"wrong secret");
      fetch([proxy.root stringByAppendingString:@"/%2E%2E/%2E%2E/etc/passwd"], nil, nil, &res);
      CHECK(res.statusCode == 404, @"no way out of the workspace: %ld", (long)res.statusCode);
      fetch(image, nil, @"POST", &res);
      CHECK(res.statusCode == 405, @"GET and HEAD only");
      // The app back in front: found gone, opened again at once.
      [proxy dropListenerForTesting];
      CHECK([proxy ensureListening] && [proxy.root isEqualToString:root], @"listening again at %@", proxy.root);
      b = fetch(image, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(res.statusCode == 206 && b.length == 10, @"after ensureListening: %ld", (long)res.statusCode);
      CHECK([proxy ensureListening] && proxy.reopens == 1, @"one that listens is left as it is: %ld", proxy.reopens);
      // Gone with no one to say so: the accept thread finds out and opens it again by itself.
      [proxy dropListenerForTesting];
      BOOL back = NO;
      for (int i = 0; i < 60 && !back; i++) {
        usleep(50000);
        back = proxy.reopens >= 2;
      }
      b = fetch(image, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(back && res.statusCode == 206 && b.length == 10 && [proxy.root isEqualToString:root], @"by itself: reopens %ld, %ld",
            proxy.reopens, (long)res.statusCode);
      [core setMediaRoot:root];
      [core tell:@"kozo.media_read" arg:[NSString stringWithFormat:@"7\n1000\n300000\n%@", url]];
      NSMutableData *got = [NSMutableData new];
      double total = 0;
      BOOL ended = NO;
      int pieces = 0;
      for (int i = 0; i < 500 && !ended; i++) {
        usleep(10000);
        @synchronized(p.media) {
          for (NSArray *m in p.media) {
            CHECK([m[0] longLongValue] == 7, @"rid");
            [got appendData:m[1]];
            total = [m[2] doubleValue];
            if ([m[1] length]) pieces++;
            if (![m[3] boolValue]) ended = YES;
          }
          [p.media removeAllObjects];
        }
      }
      CHECK(ended && got.length == 300000 && total == 600000 && pieces >= 2, @"%lu bytes of 600000 in %d pieces, ended %d", (unsigned long)got.length, pieces, ended);
      const uint8_t *g = got.bytes;
      CHECK(g[0] == (uint8_t)'k' && g[299999] == (uint8_t)'k', @"the right bytes");
      [core tell:@"kozo.media_read" arg:[NSString stringWithFormat:@"8\n0\n0\n%@", url]];
      [core tell:@"kozo.media_stop" arg:@"8"];
      usleep(300000);
      @synchronized(p.media) {
        BOOL endedAfterStop = NO;
        for (NSArray *m in p.media) if (![m[3] boolValue]) endedAfterStop = YES;
        CHECK(!endedAfterStop, @"nothing more said of a read stopped");
        [p.media removeAllObjects];
      }
      [core tell:@"kozo.media_read" arg:[NSString stringWithFormat:@"9\n0\n10\n%@", [proxy.root stringByAppendingString:@"/assets/no/none.mp4"]]];
      usleep(500000);
      @synchronized(p.media) {
        CHECK(p.media.count == 1 && [p.media[0][2] doubleValue] == -2 && ![p.media[0][3] boolValue], @"unreadable: %@", p.media);
      }
      // Over-limit headers (>64) return HTTP 431.
      NSURL *pu = [NSURL URLWithString:proxy.root];
      int sfd = socket(AF_INET, SOCK_STREAM, 0);
      struct sockaddr_in sa = {.sin_len = sizeof sa, .sin_family = AF_INET, .sin_port = htons((uint16_t)pu.port.intValue)};
      sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      CHECK(connect(sfd, (struct sockaddr *)&sa, sizeof sa) == 0, @"connect proxy");
      NSMutableString *hdrReq = [NSMutableString stringWithString:@"GET /bad HTTP/1.1\r\nHost: 127.0.0.1\r\n"];
      for (int i = 0; i < 70; i++) [hdrReq appendFormat:@"X-H-%d: v\r\n", i];
      [hdrReq appendString:@"\r\n"];
      write_all(sfd, [hdrReq dataUsingEncoding:NSISOLatin1StringEncoding]);
      NSString *hdrResp = line_of(sfd);
      close(sfd);
      CHECK([hdrResp containsString:@"431"], @"expected 431, got %@", hdrResp);
      [proxy close];
      [core close];
      [NSFileManager.defaultManager removeItemAtPath:device error:NULL];
    });

    test(@"client & cookie jar reliability: Max-Age overflow clamp, atomic replaceAll, and sendOnce 401 renewal", ^{
      KozoCookieJar *jar = [KozoCookieJar new];
      [jar take:@"big=1; Path=/; Max-Age=9223372036854775807" requestPath:@"/" now:1000];
      CHECK([[jar header:@"/" now:2000] isEqualToString:@"big=1"], @"Max-Age overflow must clamp");
      __block int changes = 0;
      [jar onChange:^{ changes++; }];
      uint64_t g0 = jar.generation;
      [jar replaceAll:@[ @[ @"kozo_access", @"a0", @"/" ], @[ @"kozo_refresh", stub.refreshToken, @"/auth" ] ]];
      CHECK(jar.generation == g0 + 1 && changes == 1 &&
                [[jar header:@"/auth/refresh" now:2000] containsString:[@"kozo_refresh=" stringByAppendingString:stub.refreshToken]],
            @"replaceAll bumps generation and fires onChange once");
      KZCreds *creds = [KZCreds new];
      KozoClient *client = [[KozoClient alloc] initWithJar:jar credentials:creds];
      [client setOrigin:stub.origin];
      stub.refreshes = 0;
      @synchronized(stub.access) { [stub.access removeAllObjects]; }
      KozoResponse *res = [client sendOnce:@"PUT"
                                      path:@"/api/v1/workspaces/ws_1/doc"
                                      body:[KozoClient bytes:[@"{\"path\":\"a.md\",\"content\":\"x\",\"base_rev\":\"r1\"}" dataUsingEncoding:NSUTF8StringEncoding]]
                               contentType:@"application/json"
                                   headers:@{}];
      CHECK(res.status == 409 && stub.refreshes == 1, @"sendOnce renews 401 via /auth/refresh: status=%d refreshes=%d", res.status, stub.refreshes);
      [client close];
    });

    test(@"local store: corrupt legacy stable file falls back to valid .tmp", ^{
      NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      NSString *owner = @"https%3A%2F%2Fkozo.example/usr_1";
      NSString *key = [owner stringByAppendingString:@"/ws_1/a.md"];
      NSString *docsDir = [[root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"docs"];
      [NSFileManager.defaultManager createDirectoryAtPath:docsDir withIntermediateDirectories:YES attributes:nil error:NULL];
      NSString *hash = [KozoLocalStore name:key];
      [@"corrupt-no-newline" writeToFile:[docsDir stringByAppendingPathComponent:hash] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
      NSString *valid = [NSString stringWithFormat:@"%@\n%@\n",
          KozoJsonString(@{@"key" : key, @"seq" : @7, @"dirty" : @YES, @"updated" : @10, @"head" : @"{}"}),
          KozoJsonString(@"# Recovered")];
      [valid writeToFile:[docsDir stringByAppendingPathComponent:[hash stringByAppendingString:@".tmp"]] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      id opened = KozoJsonParse([store answer:KozoJsonString(@{@"id" : @1, @"op" : @"open", @"owner" : owner, @"ws" : @"ws_1"})]);
      NSArray *docs = KozoList(opened, @"docs");
      CHECK(KozoBool(opened, @"ok") && docs.count == 1 && KozoNum(docs[0], @"seq", 0) == 7 &&
            [KozoStr(docs[0], @"body") isEqualToString:@"# Recovered"], @"recovered from .tmp: %@", opened);
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    });

    test(@"replica asset_save and asset_copy export verified image bytes without mutating original", ^{
      NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"" cookies:@""];
      KozoLocalStore *store = [[KozoLocalStore alloc] initWithRoot:root];
      KozoReplica *replica = [[KozoReplica alloc] initWithRoot:root client:core.client];
      [core setStore:store];
      [core setReplica:replica];
      NSString *owner = [[KozoPaths encode:stub.origin] stringByAppendingString:@"/local"];
      id unlock = KozoJsonParse([replica answer:@{@"id" : @1, @"op" : @"unlock", @"owner" : owner, @"ws" : @""} store:store]);
      NSString *gen = KozoStr(unlock, @"generation");
      const uint8_t rawBytes[] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4};
      NSData *png = [NSData dataWithBytes:rawBytes length:sizeof rawBytes];
      NSMutableDictionary *q = [@{@"owner" : owner, @"ws" : @"local_1", @"generation" : gen} mutableCopy];
      KZSource *src = [KZSource new];
      src.data = png;
      src.n = (long long)png.length;
      id selected = KozoJsonParse([replica picked:q kind:@"asset" name:@"desk.png" type:@"image/png" source:src]);
      q[@"source"] = KozoStr(KozoJsonParse(KozoStr(selected, @"value")), @"source");
      q[@"op"] = @"asset_stage";
      id asset = KozoJsonParse([replica answer:q store:store])[@"asset"];
      NSString *hash = KozoStr(asset, @"hash");

      [core tell:@"kozo.store" arg:KozoJsonString(@{
        @"id" : @21, @"op" : @"asset_save", @"owner" : owner, @"ws" : @"local_1", @"generation" : gen,
        @"hash" : hash, @"ext" : @"png", @"name" : @"Desk Photo.png",
      })];
      NSString *saveAns = await_answer(core, @"\"store\":21");
      CHECK([saveAns containsString:@"\"ok\":true"] && [p.savedName isEqualToString:@"Desk Photo.png"] && [p.saved isEqualToData:png],
            @"asset_save failed: %@ name=%@", saveAns, p.savedName);

      [core tell:@"kozo.store" arg:KozoJsonString(@{
        @"id" : @22, @"op" : @"asset_copy", @"owner" : owner, @"ws" : @"local_1", @"generation" : gen,
        @"hash" : hash, @"ext" : @"png",
      })];
      NSString *copyAns = await_answer(core, @"\"store\":22");
      CHECK([copyAns containsString:@"\"ok\":true"] && [p.copiedType isEqualToString:@"image/png"] && [p.copied isEqualToData:png],
            @"asset_copy failed: %@ type=%@", copyAns, p.copiedType);

      // Original file remains intact after temp export cleanup.
      [core tell:@"kozo.store" arg:KozoJsonString(@{
        @"id" : @23, @"op" : @"asset_copy", @"owner" : owner, @"ws" : @"local_1", @"generation" : gen,
        @"hash" : hash, @"ext" : @"png",
      })];
      NSString *copyAgain = await_answer(core, @"\"store\":23");
      CHECK([copyAgain containsString:@"\"ok\":true"] && [p.copied isEqualToData:png], @"original preserved across copies");

      [core close];
      [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    });

    [stub stop];
    printf("%d passed, %d failed\n", passed, failed);
    return failed == 0 ? 0 : 1;
  }
}
