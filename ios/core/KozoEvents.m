#import "KozoEvents.h"

#import "KozoServerUrl.h"

@implementation KozoSseEvent
- (instancetype)initWithName:(NSString *)name data:(NSString *)data {
  if ((self = [super init])) {
    _name = [name copy];
    _data = [data copy];
  }
  return self;
}
@end

@implementation KozoSse {
  NSString *_name;
  NSMutableString *_data;
}

- (instancetype)init {
  if ((self = [super init])) _name = @"";
  return self;
}

- (KozoSseEvent *)line:(NSString *)line {
  if (!line.length) {
    KozoSseEvent *e = _data ? [[KozoSseEvent alloc] initWithName:_name.length ? _name : @"message" data:_data] : nil;
    _name = @"";
    _data = nil;
    return e;
  }
  if ([line hasPrefix:@":"]) return nil;
  NSRange colon = [line rangeOfString:@":"];
  NSString *field = colon.location == NSNotFound ? line : [line substringToIndex:colon.location];
  NSString *value = colon.location == NSNotFound ? @"" : [line substringFromIndex:colon.location + 1];
  if ([value hasPrefix:@" "]) value = [value substringFromIndex:1];
  if ([field isEqualToString:@"event"]) {
    _name = value;
  } else if ([field isEqualToString:@"data"]) {
    if (!_data) _data = [NSMutableString new];
    else [_data appendString:@"\n"];
    [_data appendString:value];
  }
  return nil;
}

@end

@implementation KozoEvents {
  KozoClient *_client;
  NSCondition *_cond;
  NSThread *_thread;
  KozoStream *_open;
  NSString *_following;
  id _binding;
  BOOL _reconnectRequested;
}

+ (NSArray<NSString *> *)names {
  return @[ @"doc.changed", @"doc.moved", @"doc.deleted", @"folder.moved", @"folder.deleted", @"workspace.changed" ];
}

- (instancetype)initWithClient:(KozoClient *)client {
  if ((self = [super init])) {
    _client = client;
    _cond = [NSCondition new];
    _following = @"";
  }
  return self;
}

- (void)follow:(NSString *)ws binding:(id)binding headers:(NSDictionary *)headers
          said:(KozoEventListener)said resumed:(void (^)(void))resumed {
  [_cond lock];
  BOOL same = [ws isEqualToString:_following] && binding == _binding && _thread && !_thread.isFinished;
  [_cond unlock];
  if (same) return;
  [self stop];
  if (!ws.length) return;
  [_cond lock];
  _following = [ws copy];
  _binding = binding;
  NSMutableDictionary *accept = [headers mutableCopy];
  accept[@"Accept"] = @"text/event-stream";
  NSThread *t = [[NSThread alloc] initWithBlock:^{
    [self run:ws headers:accept said:said resumed:resumed];
  }];
  t.name = @"kozo-events";
  _thread = t;
  [_cond unlock];
  [t start];
}

- (void)reconnect {
  KozoStream *s;
  [_cond lock];
  _reconnectRequested = YES;
  s = _open;
  _open = nil;
  [_cond broadcast];
  [_cond unlock];
  [s close];
}

- (void)stop {
  [_cond lock];
  _following = @"";
  _binding = nil;
  _thread = nil;
  KozoStream *s = _open;
  _open = nil;
  [_cond broadcast];
  [_cond unlock];
  [s close];
}

- (BOOL)current:(NSString *)ws {
  [_cond lock];
  BOOL yes = _thread == NSThread.currentThread && [ws isEqualToString:_following];
  [_cond unlock];
  return yes;
}

- (void)run:(NSString *)ws headers:(NSDictionary *)headers said:(KozoEventListener)said resumed:(void (^)(void))resumed {
  double backoff = 1000;
  BOOL before = NO;
  NSString *path = [NSString stringWithFormat:@"/api/v1/workspaces/%@/events", [KozoPaths encode:ws]];
  NSSet *wanted = [NSSet setWithArray:KozoEvents.names];
  while ([self current:ws]) {
    BOOL heard = NO;
    @autoreleasepool {
      KozoStream *s = [_client open:path headers:headers readTimeoutMs:45000 error:NULL];
      if (s) {
        [_cond lock];
        BOOL still = _thread == NSThread.currentThread;
        if (still) _open = s;
        [_cond unlock];
        if (!still) {
          [s close];
          return;
        }
        // refused even after the client renewed the session (it said so): nothing to follow
        if (s.status == 401 || s.status == 403 || s.status == 404 || s.status == 409) {
          [s close];
          return;
        }
        NSString *ct = [[s header:@"Content-Type"] lowercaseString];
        if (s.status == 200 && [ct hasPrefix:@"text/event-stream"]) {
          if (before) resumed();
          before = YES;
          KozoSse *sse = [KozoSse new];
          for (NSString *line; [self current:ws] && (line = [s readLine]);) {
            heard = YES;
            KozoSseEvent *e = [sse line:line];
            if (e && [wanted containsObject:e.name] && [self current:ws]) said(ws, e.name, e.data);
          }
        }
        [s close];
        [_cond lock];
        if (_open == s) _open = nil;
        [_cond unlock];
      }
    }
    if (heard) backoff = 1000;
    [_cond lock];
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:backoff / 1000.0];
    while (_thread == NSThread.currentThread && [ws isEqualToString:_following] && !_reconnectRequested) {
      if (![_cond waitUntilDate:until]) break;
    }
    if (_reconnectRequested) {
      _reconnectRequested = NO;
      backoff = 1000;
    } else {
      backoff = MIN(backoff * 2, 30000);
    }
    [_cond unlock];
  }
}

@end
