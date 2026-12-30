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
@property(atomic) long long lastPickUid;
@property(atomic, copy) NSString *lastPickWs, *lastPickImportWs, *origin, *token, *cookies, *loginUrl, *savedName;
@property(atomic, strong) NSData *saved;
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
- (void)pick:(NSString *)ws uid:(long long)uid {
  self.picks++;
  self.lastPickWs = ws;
  self.lastPickUid = uid;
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
    CHECK(KozoBool(ask(s, @"keep_folder", @{@"key" : [LIN stringByAppendingString:@"/ws_1/"], @"value" : @"{}"}), @"ok"), @"folder");
    CHECK(KozoBool(ask(s, @"keep_session", @{@"key" : @"o", @"value" : @"{\"u\":1}"}), @"ok"), @"session");
    KozoLocalStore *t = [[KozoLocalStore alloc] initWithRoot:root];
    NSArray *docs = docs_of(t, LIN);
    CHECK(docs.count == 2, @"%@", docs);
    for (id d in docs) CHECK([KozoStr(d, @"body") isEqualToString:KozoBool(d, @"dirty") ? words : @""], @"%@", d);
    CHECK([words isEqualToString:body_of_doc(t, key)] && [@"c" isEqualToString:body_of_doc(t, [LIN stringByAppendingString:@"/ws_1/clean.md"])] &&
              !body_of_doc(t, [LIN stringByAppendingString:@"/x"]),
          @"each whole");
    CHECK([KozoStr(ask(t, @"session", @{@"key" : @"o"}), @"value") isEqualToString:@"{\"u\":1}"], @"session read");
    NSArray *folders = ask(t, @"open", @{@"owner" : LIN})[@"folders"];
    CHECK(folders.count == 1 && [KozoStr(folders[0], @"value") isEqualToString:@"{}"], @"%@", folders);
    CHECK([commit(t, doc(key, 1, YES, [words stringByAppendingString:@"2"]), @"")[@"seqs"] isEqual:@[ @3 ]], @"counted on");
  });

  test(@"store: nothing of one person's is another's; signing out keeps what is unsent", ^{
    KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:root];
    CHECK(docs_of(s, MIRA).count == 0 && docs_of(s, @"https%3A%2F%2Fother.example/usr_1").count == 0, @"nothing");
    commit(s, doc([MIRA stringByAppendingString:@"/ws_1/a.md"], 0, NO, @"mira"), @"");
    ask(s, @"forget", @{@"owner" : LIN});
    NSArray *left = docs_of(s, LIN);
    CHECK(left.count == 1 && [KozoStr(left[0], @"body") isEqualToString:[words stringByAppendingString:@"2"]], @"%@", left);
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
    @autoreleasepool {
      KozoLocalStore *s = [[KozoLocalStore alloc] initWithRoot:r2];
      id saved = docs_of(s, LIN).firstObject;
      CHECK([KozoStr(saved, @"body") isEqualToString:body] && [KozoStr(saved, @"head") isEqualToString:head] &&
            KozoNum(saved, @"seq", 0) == 21, @"v1 metadata and texts");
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
    long long seq = KozoNum(docs_of(s, LIN).firstObject, @"seq", 0);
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
    for (NSString *op in @[ @"session", @"keep_session", @"keep_folder", @"open", @"get", @"forget" ]) {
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
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithClient:core.client workspace:^NSString * { return @""; } error:NULL];
      [proxy setReplica:replica];
      replica.mediaRoot = proxy.root;
      NSMutableDictionary *request = [@{@"owner" : LIN, @"ws" : @"ws_1", @"generation" : generation} mutableCopy];
      id event = KozoJsonParse([replica picked:request kind:@"asset" name:@"test.mp4" type:@"video/mp4" source:[KZSource generated:48 << 20]]);
      request[@"op"] = @"asset_stage";
      request[@"source"] = KozoStr(KozoJsonParse(KozoStr(event, @"value")), @"source");
      NSDictionary *asset = KozoJsonParse([replica answer:request store:store])[@"asset"];
      CHECK(KozoNum(asset, @"size", -1) == (48 << 20), @"original copied");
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
    replica_files();
    full_disk();

    KZStub *stub = [KZStub new];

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

    test(@"core: a 48 MB video streamed to PUT …/assets with its length, never held whole", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.subscribe" arg:@""];
      [core tell:@"kozo.pick" arg:@"ws_1\n42"];
      CHECK(p.picks == 1 && [p.lastPickWs isEqualToString:@"ws_1"] && p.lastPickUid == 42, @"picker asked for ws_1, upload 42");
      long long n = 48LL << 20;
      long before = max_rss_mb();
      KZSource *src = [KZSource generated:n];
      [core upload:@"" uid:p.lastPickUid name:@"trip film.mp4" type:@"video/mp4" source:src];
      NSString *a = await_answer(core, @"\"upload\"");
      CHECK([a containsString:@"\"upload\":\"trip film.mp4\""] && [a containsString:@"\"status\":201"] && [a containsString:@"\"ws\":\"ws_1\""] &&
                [a containsString:@"\"uid\":42"],
            @"%@", a);
      NSString *want = [NSString stringWithFormat:@"%lld", n];
      CHECK(stub.uploaded == n && [stub.uploadLength isEqualToString:want], @"bytes %lld length %@", stub.uploaded,
            stub.uploadLength);
      CHECK([a containsString:@"name=trip%20film.mp4"], @"name encoded: %@", a);
      CHECK(src.done, @"the source let go of once sent");
      long grew = max_rss_mb() - before;
      CHECK(grew < 32, @"streamed: the most memory grew by %ld MB", grew);
      [core close];
    });

    test(@"core: Markdown and ZIP imports as import.markdown / import.zip; 64 MB the most", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.pick" arg:@"ws_1"];
      [core importFile:@"" name:@"纸.md" source:[KZSource bytes:@"# 纸\n"]];
      CHECK([await_answer(core, @"\"import\"") containsString:@"\"status\":200"], @"imported");
      CHECK([stub.imported hasPrefix:@"markdown "] && [stub.imported containsString:@"\"content\":\"# 纸\\n\""], @"%@", stub.imported);
      [core importFile:@"" name:@"notes.zip" source:[KZSource generated:10]];
      await_answer(core, @"notes.zip");
      CHECK([stub.imported hasPrefix:@"zip "] && [stub.imported containsString:@"\"data_base64\":\"a2tra2tra2traw==\""], @"%@", stub.imported);
      [core importFile:@"" name:@"huge.zip" source:[KZSource generated:KozoCore.importMax + 1]];
      NSString *a = await_answer(core, @"huge.zip");
      CHECK([a containsString:@"\"status\":0"] && [a containsString:@"unreadable"] && [a containsString:@"larger than 64 MB"], @"%@", a);
      CHECK([[KozoCore kindOf:@"IMG_1.HEIC" type:@"image/heic" importOnly:NO] isEqualToString:@"upload"] &&
                [KozoCore kindOf:@"a.txt" type:@"text/plain" importOnly:NO].length == 0 &&
                [[KozoCore kindOf:@"clip.MOV" type:nil importOnly:NO] isEqualToString:@"upload"],
            @"kinds");
      [core close];
    });

    test(@"core: kozo.pick_import uses import-only picker and rejects media uploads", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      stub.uploaded = 0;
      stub.imported = @"";
      [core tell:@"kozo.pick_import" arg:@"ws_1"];
      CHECK(p.pickImports == 1 && p.picks == 0, @"pickImport called instead of pick");
      CHECK(![core handlePicked:@"ws_1" uid:0 name:@"photo.png" type:@"image/png" source:[KZSource generated:8] importOnly:YES], @"png rejected");
      CHECK(![core handlePicked:@"ws_1" uid:0 name:@"clip.mp4" type:@"video/mp4" source:[KZSource generated:8] importOnly:YES], @"mp4 rejected");
      CHECK(stub.uploaded == 0, @"no asset upload triggered");
      CHECK([core handlePicked:@"ws_1" uid:0 name:@"note.md" type:@"text/markdown" source:[KZSource bytes:@"# Import\n"] importOnly:YES], @"md accepted");
      CHECK([await_answer(core, @"note.md") containsString:@"\"status\":200"], @"md imported");
      CHECK([stub.importedWs isEqualToString:@"ws_1"] && [stub.imported hasPrefix:@"markdown "] && [stub.imported containsString:@"\"name\":\"note.md\""],
            @"%@", stub.imported);
      [core close];
    });

    test(@"core: a pick's (workspace, uid) frozen: a cancelled import in ws_1 never takes a later pick in ws_2", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      stub.imported = stub.importedWs = @"";
      [core tell:@"kozo.pick_import" arg:@"ws_1"];
      CHECK([p.lastPickImportWs isEqualToString:@"ws_1"], @"pickImport bound to ws_1");
      [core tell:@"kozo.pick" arg:@"ws_2\n1"];
      CHECK([p.lastPickWs isEqualToString:@"ws_2"], @"pick bound to ws_2");
      // (what the platform was handed as it opened: the workspace and the upload's uid)
      NSString *frozenWs = p.lastPickWs;
      long long frozenUid = p.lastPickUid;
      CHECK(frozenUid == 1, @"the uid handed with the pick: %lld", frozenUid);
      [core tell:@"kozo.pick" arg:@"ws_1\n9"];  // another pick asked while the first one's picker was still open
      CHECK(p.lastPickUid == 9 && frozenUid == 1, @"each pick its own uid");
      CHECK([core handlePicked:frozenWs uid:frozenUid name:@"two.md" type:@"text/markdown" source:[KZSource bytes:@"# Two\n"] importOnly:NO],
            @"md imported in ws_2");
      CHECK([await_answer(core, @"two.md") containsString:@"\"status\":200"], @"import succeeded");
      CHECK([stub.importedWs isEqualToString:@"ws_2"], @"import landed in ws_2, not ws_1: %@", stub.importedWs);
      [core close];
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
      [stub holdEvents];
      stub.eventStreams = 0;
      [core tell:@"kozo.subscribe" arg:@"ws_1"];
      NSString *a = await_answer(core, @"workspace.changed");
      CHECK([a containsString:@"\"event\":\"doc.changed\""] && [a containsString:@"\"ws\":\"ws_1\""] && [a containsString:@"\\\"rev\\\":\\\"r2\\\""] &&
                ![a containsString:@"something.else"] && [a containsString:@"folder.moved"],
            @"%@", a);
      CHECK([a containsString:@"notes/a.md\\\",\\n\\\"rev"], @"multi-line data joined by \\n (its \\r\\n read as one end): %@", a);
      [stub openEvents];  // the stream drops: followed again after a second, and said
      CHECK([await_answer(core, @"\"host\":\"resumed\"") containsString:@"resumed"] && stub.eventStreams >= 2, @"resumed");
      [core close];
    });

    test(@"events: a stream refused (401 even after a refresh) is not followed again", ^{
      KozoClient *k = [[KozoClient alloc] initWithJar:[KozoCookieJar new] credentials:[KZCreds new]];
      [k setOrigin:stub.origin];
      __block int heard = 0;
      KozoEvents *e = [[KozoEvents alloc] initWithClient:k
                                                    said:^(NSString *ws, NSString *ev, NSString *d) {
                                                      heard++;
                                                    }
                                                 resumed:^{
                                                 }];
      [e follow:@"ws_none"];
      usleep(300000);
      CHECK(heard == 0, @"nothing heard of a stream refused");
      [e stop];
    });

    test(@"media reader: Range passed with the credential, 206 handed back, HEAD, no-store; strangers 404", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.subscribe" arg:@"ws_1"];
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithClient:core.client
                                                           workspace:^NSString * {
                                                             return core.workspace;
                                                           }
                                                               error:NULL];
      CHECK([proxy.root hasPrefix:@"http://127.0.0.1:"] && [proxy.root hasSuffix:@"/media"], @"%@", proxy.root);
      NSString *secret = [proxy.root componentsSeparatedByString:@"/"][3];
      CHECK(secret.length == 32, @"128 random bits: %@", secret);
      NSHTTPURLResponse *res;
      NSData *b = fetch([proxy.root stringByAppendingString:@"/assets/7a/7a3f.png"], @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(res.statusCode == 206 && [[res valueForHTTPHeaderField:@"Content-Range"] isEqualToString:@"bytes 10-19/1000"] &&
                [[res valueForHTTPHeaderField:@"Cache-Control"] isEqualToString:@"no-store"],
            @"206: %ld", (long)res.statusCode);
      const uint8_t *x = b.bytes;
      CHECK(b.length == 10 && x[0] == (uint8_t)70 && [stub.lastRange isEqualToString:@"bytes=10-19"], @"bytes");
      b = fetch([proxy.root stringByAppendingString:@"/assets/7a/7a3f.png"], nil, @"HEAD", &res);
      CHECK(res.statusCode == 200 && b.length == 0 && [[res valueForHTTPHeaderField:@"Content-Length"] isEqualToString:@"1000"], @"HEAD");
      fetch([[proxy.root stringByReplacingOccurrencesOfString:@"/media" withString:@"x/media"] stringByAppendingString:@"/assets/7a/7a3f.png"], nil, nil, &res);
      CHECK(res.statusCode == 404, @"wrong secret");
      fetch([proxy.root stringByAppendingString:@"/%2E%2E/%2E%2E/etc/passwd"], nil, nil, &res);
      CHECK(res.statusCode == 404, @"no way out of the workspace: %ld", (long)res.statusCode);
      fetch([proxy.root stringByAppendingString:@"/assets/7a/7a3f.png"], nil, @"POST", &res);
      CHECK(res.statusCode == 405, @"GET and HEAD only");
      CHECK([[proxy serverPath:[proxy.root stringByAppendingString:@"/assets/7a/7a3f.png"]] isEqualToString:@"/api/v1/workspaces/ws_1/assets/7a3f.png"], @"path");
      CHECK(![proxy serverPath:@"https://kozo.example/assets/7a/7a3f.png"], @"another URL is not the reader's");
      [proxy close];
      [core close];
    });

    test(@"media reader: its socket taken back (an app suspended): listening again on the same port, root unchanged", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.subscribe" arg:@"ws_1"];
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithClient:core.client
                                                           workspace:^NSString * {
                                                             return core.workspace;
                                                           }
                                                               error:NULL];
      NSString *root = proxy.root, *url = [root stringByAppendingString:@"/assets/7a/7a3f.png"];
      NSHTTPURLResponse *res;
      fetch(url, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(res.statusCode == 206, @"before: %ld", (long)res.statusCode);
      // The app back in front: found gone, opened again at once.
      [proxy dropListenerForTesting];
      CHECK([proxy ensureListening] && [proxy.root isEqualToString:root], @"listening again at %@", proxy.root);
      NSData *b = fetch(url, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(res.statusCode == 206 && b.length == 10, @"after ensureListening: %ld", (long)res.statusCode);
      CHECK([proxy ensureListening] && proxy.reopens == 1, @"one that listens is left as it is: %ld", proxy.reopens);
      // Gone with no one to say so: the accept thread finds out and opens it again by itself.
      [proxy dropListenerForTesting];
      BOOL back = NO;
      for (int i = 0; i < 60 && !back; i++) {
        usleep(50000);
        back = proxy.reopens >= 2;
      }
      b = fetch(url, @{@"Range" : @"bytes=10-19"}, nil, &res);
      CHECK(back && res.statusCode == 206 && b.length == 10 && [proxy.root isEqualToString:root], @"by itself: reopens %ld, %ld",
            proxy.reopens, (long)res.statusCode);
      [proxy close];
      [core close];
    });

    test(@"video reads (kozo.media_read): a range in pieces to the program, its total; stopped; unreadable said", ^{
      KZPlatform *p = [KZPlatform new];
      KozoCore *core = [[KozoCore alloc] initWithPlatform:p origin:stub.origin token:@"kozo_pat_good" cookies:@""];
      [core tell:@"kozo.subscribe" arg:@"ws_1"];
      KozoMediaProxy *proxy = [[KozoMediaProxy alloc] initWithClient:core.client
                                                           workspace:^NSString * {
                                                             return core.workspace;
                                                           }
                                                               error:NULL];
      [core setMediaPath:^NSString *(NSString *url) {
        return [proxy serverPath:url];
      }];
      NSString *url = [proxy.root stringByAppendingString:@"/assets/fi/film.mp4"];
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
      CHECK([stub.lastRange isEqualToString:@"bytes=1000-300999"], @"%@", stub.lastRange);
      const uint8_t *g = got.bytes;
      CHECK(g[0] == (uint8_t)(1000 * 7 + 1000 / 256) && g[299999] == (uint8_t)(300999 * 7 + 300999 / 256), @"the right bytes");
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
      [proxy close];
      [core close];
    });

    [stub stop];
    printf("%d passed, %d failed\n", passed, failed);
    return failed == 0 ? 0 : 1;
  }
}
