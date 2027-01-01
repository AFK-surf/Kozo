#import "KozoClient.h"

#import <stdatomic.h>

#import "KozoJson.h"
#import "KozoServerUrl.h"

static const int kConnectTimeoutMs = 15000, kReadTimeoutMs = 60000, kMeTimeoutMs = 8000;
/// More than this waiting to be read and the stream stops reading from the network until it is (a slow reader of a
/// video never makes the whole file wait in memory).
static const NSUInteger kHoldMost = 1u << 20, kHoldResume = 256u << 10;

@implementation KozoResponse
- (instancetype)initWithStatus:(int)status body:(NSData *)body {
  if ((self = [super init])) {
    _status = status;
    _body = body ?: [NSData data];
  }
  return self;
}
- (NSString *)text {
  return KozoText(_body);
}
@end

// --- one exchange's answer, as it comes ---------------------------------------------------------------------------

@interface KozoStream ()
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic, strong) id<KozoBody> body;
@property(nonatomic, copy, nullable) void (^onResponse)(NSHTTPURLResponse *r);
- (void)responded:(NSHTTPURLResponse *)r;
- (void)got:(NSData *)data;
- (void)ended:(nullable NSError *)error;
- (BOOL)waitResponse:(NSError **)error within:(double)seconds;
@end

@implementation KozoStream {
  NSCondition *_cond;
  NSMutableData *_buf;
  NSUInteger _taken;  // of _buf, read already
  BOOL _responded, _done, _suspended, _closed;
  NSError *_error;
  NSHTTPURLResponse *_response;
  NSData *_pushback;  // a readLine's lone \r: whether \n follows is seen with the next bytes
}

- (instancetype)init {
  if ((self = [super init])) {
    _cond = [NSCondition new];
    _buf = [NSMutableData new];
  }
  return self;
}

- (void)responded:(NSHTTPURLResponse *)r {
  if (self.onResponse) self.onResponse(r);
  [_cond lock];
  _response = r;
  _status = (int)r.statusCode;
  _responded = YES;
  [_cond broadcast];
  [_cond unlock];
}

- (void)got:(NSData *)data {
  [_cond lock];
  [_buf appendData:data];
  if (_buf.length - _taken > kHoldMost && !_suspended && !_closed) {
    _suspended = YES;
    [self.task suspend];
  }
  [_cond broadcast];
  [_cond unlock];
}

- (void)ended:(NSError *)error {
  [_cond lock];
  _done = YES;
  _error = error;
  [_cond broadcast];
  [_cond unlock];
}

- (BOOL)waitResponse:(NSError **)error within:(double)seconds {
  [_cond lock];
  NSDate *until = seconds > 0 ? [NSDate dateWithTimeIntervalSinceNow:seconds] : NSDate.distantFuture;
  while (!_responded && !_done) {
    if (![_cond waitUntilDate:until]) break;
  }
  BOOL ok = _responded;
  if (!ok && !_done) {
    // (no answer in time: an event stream's, which has no idle limit of its own)
    [_cond unlock];
    [self.task cancel];
    if (error) *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    return NO;
  }
  NSError *e = _error;
  [_cond unlock];
  if (!ok && error) *error = e ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorUnknown userInfo:nil];
  return ok;
}

- (NSString *)header:(NSString *)name {
  return [_response valueForHTTPHeaderField:name];
}

- (BOOL)failed {
  [_cond lock];
  BOOL f = _done && _error && !_closed;
  [_cond unlock];
  return f;
}

- (NSData *)read:(NSUInteger)max {
  [_cond lock];
  while (_buf.length == _taken && !_done && !_closed) [_cond wait];
  NSUInteger have = _buf.length - _taken;
  if (!have || _closed) {
    [_cond unlock];
    return nil;
  }
  NSUInteger n = MIN(have, max);
  NSData *out = [_buf subdataWithRange:NSMakeRange(_taken, n)];
  _taken += n;
  if (_taken == _buf.length) {
    _buf.length = 0;
    _taken = 0;
  } else if (_taken > kHoldMost) {
    [_buf replaceBytesInRange:NSMakeRange(0, _taken) withBytes:NULL length:0];
    _taken = 0;
  }
  if (_suspended && _buf.length - _taken < kHoldResume) {
    _suspended = NO;
    [self.task resume];
  }
  [_cond unlock];
  return out;
}

- (NSString *)readLine {
  NSMutableData *line = [NSMutableData new];
  for (;;) {
    NSData *b = _pushback ?: [self read:1];
    _pushback = nil;
    if (!b) return line.length ? KozoText(line) : nil;
    uint8_t c = ((const uint8_t *)b.bytes)[0];
    if (c == '\n') return KozoText(line);
    if (c == '\r') {
      NSData *next = [self read:1];
      if (next && ((const uint8_t *)next.bytes)[0] != '\n') _pushback = next;
      return KozoText(line);
    }
    [line appendData:b];
  }
}

- (NSData *)readAll {
  return [self readAllUpTo:64u << 20];
}

- (NSData *)readAllUpTo:(NSUInteger)limit {
  NSMutableData *all = [NSMutableData new];
  for (;;) {
    @autoreleasepool {
      NSData *frame = [self read:64 * 1024];
      if (!frame) break;
      if (frame.length > limit - all.length) {
        [self close];
        return nil;
      }
      [all appendData:frame];
    }
  }
  return self.failed ? nil : all;
}

- (void)close {
  [_cond lock];
  _closed = YES;
  [_cond broadcast];
  [_cond unlock];
  [self.task cancel];
}

@end

// --- the session's delegate: each task's events to its stream ---------------------------------------------------

@interface KozoSessionDelegate : NSObject <NSURLSessionDataDelegate>
- (void)add:(KozoStream *)s;
@end

@implementation KozoSessionDelegate {
  NSMutableDictionary<NSNumber *, KozoStream *> *_streams;
}
- (instancetype)init {
  if ((self = [super init])) _streams = [NSMutableDictionary new];
  return self;
}
- (void)add:(KozoStream *)s {
  @synchronized(_streams) {
    _streams[@(s.task.taskIdentifier)] = s;
  }
}
- (KozoStream *)of:(NSURLSessionTask *)t {
  @synchronized(_streams) {
    return _streams[@(t.taskIdentifier)];
  }
}
- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
  completionHandler(nil);  // never followed: the 3xx is the answer
}
- (void)URLSession:(NSURLSession *)session
                  task:(NSURLSessionTask *)task
     needNewBodyStream:(void (^)(NSInputStream *))completionHandler {
  completionHandler([[self of:task].body open:NULL]);
}
- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
  KozoStream *s = [self of:dataTask];
  if ([response isKindOfClass:NSHTTPURLResponse.class]) [s responded:(NSHTTPURLResponse *)response];
  completionHandler([response isKindOfClass:NSHTTPURLResponse.class] ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
  [[self of:dataTask] got:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  KozoStream *s;
  @synchronized(_streams) {
    s = _streams[@(task.taskIdentifier)];
    [_streams removeObjectForKey:@(task.taskIdentifier)];
  }
  [s ended:error];
}
@end

static NSURLSession *new_session(KozoSessionDelegate *delegate) {
  NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  c.HTTPCookieStorage = nil;
  c.HTTPShouldSetCookies = NO;
  c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
  c.URLCache = nil;
  c.URLCredentialStorage = nil;
  c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  c.timeoutIntervalForResource = 365.0 * 86400;
  c.HTTPMaximumConnectionsPerHost = 8;
  NSOperationQueue *q = [NSOperationQueue new];
  q.maxConcurrentOperationCount = 1;
  q.name = @"kozo-net-delegate";
  return [NSURLSession sessionWithConfiguration:c delegate:delegate delegateQueue:q];
}

// --- bodies ----------------------------------------------------------------------------------------------------------

@interface KozoDataBody : NSObject <KozoBody>
@property(nonatomic, strong) NSData *data;
@end
@implementation KozoDataBody
- (NSInputStream *)open:(NSError **)error {
  return [NSInputStream inputStreamWithData:self.data];
}
- (long long)length {
  return (long long)self.data.length;
}
- (id)copyWithZone:(NSZone *)z {
  return self;
}
@end

// --- the client ------------------------------------------------------------------------------------------------------

typedef NS_ENUM(NSInteger, KozoRenewal) { KozoRenewed, KozoEnded, KozoNoAnswer };

@implementation KozoClient {
  KozoCookieJar *_jar;
  __weak id<KozoCredentials> _creds;
  NSString *_origin;
  NSObject *_refreshing;
  /// Moves on with every refresh: a request that began before one shares its outcome instead of refreshing again.
  _Atomic(long long) _refreshes;
  KozoRenewal _lastRefresh;
  KozoSessionDelegate *_delegate;
  NSURLSession *_session;
}

+ (int)readTimeoutMs {
  return kReadTimeoutMs;
}

- (instancetype)initWithJar:(KozoCookieJar *)jar credentials:(id<KozoCredentials>)creds {
  if ((self = [super init])) {
    _jar = jar;
    _creds = creds;
    _origin = @"";
    _refreshing = [NSObject new];
    _lastRefresh = KozoNoAnswer;
    _delegate = [KozoSessionDelegate new];
    _session = new_session(_delegate);
  }
  return self;
}

- (void)setOrigin:(NSString *)o {
  NSString *checked = o.length ? [KozoServerUrl origin:o] : @"";
  @synchronized(self) {
    _origin = checked ?: @"";
  }
}

- (NSString *)origin {
  @synchronized(self) {
    return _origin;
  }
}

+ (NSData *)offline:(NSString *)why {
  NSString *s = KozoJsonString(@{@"code" : @"offline", @"message" : [@"Offline: " stringByAppendingString:why ?: @""]});
  return [s dataUsingEncoding:NSUTF8StringEncoding];
}

+ (id<KozoBody>)bytes:(NSData *)data {
  KozoDataBody *b = [KozoDataBody new];
  b.data = data ?: [NSData data];
  return b;
}

- (KozoResponse *)request:(NSString *)method path:(NSString *)path body:(NSString *)jsonBody {
  return [self request:method path:path body:jsonBody headers:nil];
}

- (KozoResponse *)request:(NSString *)method path:(NSString *)path body:(NSString *)jsonBody headers:(NSDictionary *)headers {
  NSData *b = jsonBody.length ? [jsonBody dataUsingEncoding:NSUTF8StringEncoding] : nil;
  return [self send:method path:path body:b ? [KozoClient bytes:b] : nil contentType:b ? @"application/json" : nil headers:headers];
}

- (KozoResponse *)sendOnce:(NSString *)method path:(NSString *)path body:(id<KozoBody>)body
               contentType:(NSString *)contentType headers:(NSDictionary *)headers {
  if (![path hasPrefix:@"/"] || [path hasPrefix:@"//"]) {
    return [[KozoResponse alloc] initWithStatus:0 body:[KozoClient offline:@"invalid path"]];
  }
  return [self send:method path:path body:body contentType:contentType headers:headers];
}

- (KozoResponse *)send:(NSString *)method path:(NSString *)path body:(id<KozoBody>)body contentType:(NSString *)contentType {
  return [self send:method path:path body:body contentType:contentType headers:nil];
}

- (KozoResponse *)send:(NSString *)method path:(NSString *)path body:(id<KozoBody>)body
           contentType:(NSString *)contentType headers:(NSDictionary *)headers {
  NSError *e = nil;
  KozoStream *s = [self exchange:method path:path body:body contentType:contentType headers:headers readTimeoutMs:kReadTimeoutMs error:&e];
  if (!s) return [[KozoResponse alloc] initWithStatus:0 body:[KozoClient offline:e.localizedDescription ?: @"unreachable"]];
  NSData *all = [s readAll];
  [s close];
  if (!all) return [[KozoResponse alloc] initWithStatus:0 body:[KozoClient offline:@"the answer broke off"]];
  return [[KozoResponse alloc] initWithStatus:s.status body:all];
}

- (KozoStream *)open:(NSString *)path headers:(NSDictionary *)headers readTimeoutMs:(int)readTimeoutMs error:(NSError **)error {
  return [self exchange:@"GET" path:path body:nil contentType:nil headers:headers readTimeoutMs:readTimeoutMs error:error];
}

static NSError *io_error(NSString *why) {
  return [NSError errorWithDomain:@"kozo" code:1 userInfo:@{NSLocalizedDescriptionKey : why}];
}

- (KozoStream *)exchange:(NSString *)method
                    path:(NSString *)path
                    body:(id<KozoBody>)body
             contentType:(NSString *)contentType
                 headers:(NSDictionary *)headers
           readTimeoutMs:(int)readTimeoutMs
                   error:(NSError **)error {
  NSString *o = self.origin;
  uint64_t generation = _jar.generation;
  if (!o.length) {
    if (error) *error = io_error(@"no server is chosen");
    return nil;
  }
  if (![path hasPrefix:@"/"]) {
    if (error) *error = io_error([@"not a path of the server: " stringByAppendingString:path]);
    return nil;
  }
  for (int attempt = 0;; attempt++) {
    long long seen = atomic_load(&_refreshes);
    NSString *token = [_creds token] ?: @"";
    KozoStream *s = [self once:o method:method path:path body:body contentType:contentType headers:headers
                 readTimeoutMs:readTimeoutMs token:token error:error];
    if (!s) return nil;
    if (s.status != 401) return s;
    if (token.length) {
      // a token is not renewed: refused (unless the program let go of it meanwhile)
      if ([token isEqualToString:[_creds token] ?: @""]) [_creds tokenRefused];
      return s;
    }
    if (attempt > 0 || [path hasPrefix:@"/auth/"]) return s;
    if (generation != _jar.generation || ![o isEqualToString:self.origin]) return s;
    KozoRenewal how = [self refresh:seen expectedOrigin:o expectedGeneration:generation];
    if (how == KozoEnded) return s;
    [s close];
    if (how == KozoNoAnswer) {
      if (error) *error = io_error(@"the session could not be renewed");
      return nil;
    }
  }
}

- (KozoStream *)once:(NSString *)o
              method:(NSString *)method
                path:(NSString *)path
                body:(id<KozoBody>)body
         contentType:(NSString *)contentType
             headers:(NSDictionary *)headers
       readTimeoutMs:(int)readTimeoutMs
               token:(NSString *)token
               error:(NSError **)error {
  uint64_t generation = _jar.generation;
  if (![o isEqualToString:self.origin]) {
    if (error) *error = io_error(@"server changed");
    return nil;
  }
  NSURL *url = [NSURL URLWithString:[o stringByAppendingString:path]];
  if (!url) {
    if (error) *error = io_error([@"not a URL: " stringByAppendingString:path]);
    return nil;
  }
  NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
  r.HTTPMethod = method;
  r.HTTPShouldHandleCookies = NO;
  r.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  // (auth.me is what the app starts with: no server soon is no server)
  BOOL first = [path isEqualToString:@"/api/v1/auth/me"];
  int idle = first ? kMeTimeoutMs : (readTimeoutMs > 0 ? MAX(readTimeoutMs, kConnectTimeoutMs) : 0);
  r.timeoutInterval = idle > 0 ? idle / 1000.0 : 365.0 * 86400;
  // (bytes as the server sends them: a media file's Content-Length and ranges stay its own)
  [r setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
  BOOL hasAuth = headers[@"Authorization"] != nil || headers[@"Cookie"] != nil;
  if (!hasAuth) {
    if (token.length) {
      [r setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    } else {
      NSString *cookie = [_jar header:path now:(int64_t)(NSDate.date.timeIntervalSince1970 * 1000.0)];
      if (cookie.length) [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    }
  }
  for (NSString *k in headers) [r setValue:headers[k] forHTTPHeaderField:k];
  if (body) {
    if (contentType) [r setValue:contentType forHTTPHeaderField:@"Content-Type"];
    long long n = [body length];
    if (n >= 0) [r setValue:[NSString stringWithFormat:@"%lld", n] forHTTPHeaderField:@"Content-Length"];
    NSError *e = nil;
    NSInputStream *in = [body open:&e];
    if (!in) {
      if (error) *error = e ?: io_error(@"the body could not be read");
      return nil;
    }
    r.HTTPBodyStream = in;
  } else if ([method isEqualToString:@"POST"] || [method isEqualToString:@"PUT"]) {
    r.HTTPBody = [NSData data];
    [r setValue:@"0" forHTTPHeaderField:@"Content-Length"];
  }
  KozoStream *s = [KozoStream new];
  s.body = body;
  KozoCookieJar *jar = _jar;
  __weak KozoClient *weakSelf = self;
  s.onResponse = ^(NSHTTPURLResponse *res) {
    if (![o isEqualToString:weakSelf.origin]) return;
    for (NSString *c in [KozoCookieJar splitSetCookie:[res valueForHTTPHeaderField:@"Set-Cookie"]]) {
      [jar take:c requestPath:path now:(int64_t)(NSDate.date.timeIntervalSince1970 * 1000.0) generation:generation];
    }
  };
  s.task = [_session dataTaskWithRequest:r];
  [_delegate add:s];
  [s.task resume];
  // (an event stream has no idle limit once it is open, but no server soon is no server)
  if (![s waitResponse:error within:idle > 0 ? 0 : 2 * kConnectTimeoutMs / 1000.0]) return nil;
  return s;
}

/// One POST /auth/refresh for every request that failed since `seen`: the session goes on (renewed, or renewed by
/// another a moment ago: 409), is over (refused: 401, 403), or is as it was (no answer).
- (KozoRenewal)refresh:(long long)seen expectedOrigin:(NSString *)expectedOrigin expectedGeneration:(uint64_t)expectedGeneration {
  @synchronized(_refreshing) {
    if (expectedGeneration != _jar.generation || ![expectedOrigin isEqualToString:self.origin]) return KozoNoAnswer;
    if (atomic_load(&_refreshes) != seen) return _lastRefresh;
    KozoRenewal how = KozoNoAnswer;
    KozoStream *s = [self once:expectedOrigin method:@"POST" path:@"/auth/refresh" body:nil contentType:nil headers:nil
                 readTimeoutMs:kReadTimeoutMs token:@"" error:NULL];
    if (s) {
      int st = s.status;
      how = (st >= 200 && st < 300) || st == 409 ? KozoRenewed : (st == 401 || st == 403) ? KozoEnded : KozoNoAnswer;
      [s readAll];
      [s close];
    }
    _lastRefresh = how;
    atomic_store(&_refreshes, seen + 1);
    if (how == KozoEnded && expectedGeneration == _jar.generation && [expectedOrigin isEqualToString:self.origin]) {
      [_creds sessionEnded];
    }
    return how;
  }
}

+ (KozoStream *)openURL:(NSString *)url headers:(NSDictionary *)headers error:(NSError **)error {
  static KozoSessionDelegate *delegate;
  static NSURLSession *session;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    delegate = [KozoSessionDelegate new];
    session = new_session(delegate);
  });
  NSURL *u = [NSURL URLWithString:url];
  if (!u || !([u.scheme isEqualToString:@"https"] || [u.scheme isEqualToString:@"http"])) {
    if (error) *error = io_error(@"not an http(s) URL");
    return nil;
  }
  NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u];
  r.timeoutInterval = kReadTimeoutMs / 1000.0;
  [r setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
  for (NSString *k in headers) [r setValue:headers[k] forHTTPHeaderField:k];
  KozoStream *s = [KozoStream new];
  s.task = [session dataTaskWithRequest:r];
  [delegate add:s];
  [s.task resume];
  return [s waitResponse:error within:0] ? s : nil;
}

- (void)close {
  [_session invalidateAndCancel];
}

@end
