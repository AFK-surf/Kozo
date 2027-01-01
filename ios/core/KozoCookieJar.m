#import "KozoCookieJar.h"

@interface KozoCookie : NSObject
@property(nonatomic, copy) NSString *name, *value, *path;
/// Unix ms; INT64_MAX: until the session ends (kept across starts, as a browser restoring tabs).
@property(nonatomic) int64_t expires;
@end
@implementation KozoCookie
@end

@implementation KozoCookieJar {
  // in the order first set (a LinkedHashMap's): a header lists cookies of one path length in that order
  NSMutableArray<KozoCookie *> *_cookies;
  void (^_changed)(void);
  uint64_t _generation;
}

- (instancetype)init {
  if ((self = [super init])) _cookies = [NSMutableArray new];
  return self;
}

- (void)onChange:(void (^)(void))changed {
  @synchronized(self) {
    _changed = [changed copy];
  }
}

- (void)changedNow:(void (^)(void))after {
  if (after) after();
}

- (NSUInteger)indexOf:(NSString *)name path:(NSString *)path {
  for (NSUInteger i = 0; i < _cookies.count; i++) {
    if ([_cookies[i].name isEqualToString:name] && [_cookies[i].path isEqualToString:path]) return i;
  }
  return NSNotFound;
}

- (void)set:(NSString *)name value:(NSString *)value path:(NSString *)path expires:(int64_t)expires {
  NSUInteger at = [self indexOf:name path:path];
  KozoCookie *c = at == NSNotFound ? [KozoCookie new] : _cookies[at];
  c.name = name;
  c.value = value;
  c.path = path;
  c.expires = expires;
  if (at == NSNotFound) [_cookies addObject:c];
}

static NSDate *http_date(NSString *v) {
  static NSArray<NSDateFormatter *> *formats;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSMutableArray *f = [NSMutableArray new];
    for (NSString *p in @[ @"EEE, dd MMM yyyy HH:mm:ss zzz", @"EEE, d MMM yyyy HH:mm:ss zzz", @"dd MMM yyyy HH:mm:ss zzz" ]) {
      NSDateFormatter *d = [NSDateFormatter new];
      d.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
      d.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
      d.dateFormat = p;
      [f addObject:d];
    }
    formats = f;
  });
  @synchronized(formats) {
    for (NSDateFormatter *d in formats) {
      NSDate *date = [d dateFromString:v];
      if (date) return date;
    }
  }
  return nil;
}

- (BOOL)takeLocked:(NSString *)setCookie requestPath:(NSString *)requestPath now:(int64_t)now {
  if (!setCookie) return NO;
  NSArray<NSString *> *parts = [setCookie componentsSeparatedByString:@";"];
  NSRange eq = [parts[0] rangeOfString:@"="];
  if (eq.location == NSNotFound || eq.location == 0) return NO;
  NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
  NSString *name = [[parts[0] substringToIndex:eq.location] stringByTrimmingCharactersInSet:ws];
  NSString *value = [[parts[0] substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:ws];
  if (value.length >= 2 && [value hasPrefix:@"\""] && [value hasSuffix:@"\""]) {
    value = [value substringWithRange:NSMakeRange(1, value.length - 2)];
  }
  NSString *path = nil;
  int64_t expires = INT64_MAX;
  BOOL maxAgeSeen = NO;
  for (NSUInteger i = 1; i < parts.count; i++) {
    NSString *a = [parts[i] stringByTrimmingCharactersInSet:ws];
    NSRange e = [a rangeOfString:@"="];
    NSString *k = [(e.location == NSNotFound ? a : [a substringToIndex:e.location]) stringByTrimmingCharactersInSet:ws].lowercaseString;
    NSString *v = e.location == NSNotFound ? @"" : [[a substringFromIndex:e.location + 1] stringByTrimmingCharactersInSet:ws];
    if ([k isEqualToString:@"path"] && [v hasPrefix:@"/"]) {
      path = v;
    } else if ([k isEqualToString:@"max-age"]) {
      NSScanner *sc = [NSScanner scannerWithString:v];
      long long s;
      // (an attribute that is not a number is ignored, RFC 6265 5.2.2)
      if (v.length && [sc scanLongLong:&s] && sc.isAtEnd) {
        if (s <= 0) {
          expires = 0;
        } else {
          int64_t cap = (INT64_MAX - now) / 1000;
          expires = s >= cap ? INT64_MAX : now + s * 1000;
        }
        maxAgeSeen = YES;
      }
    } else if ([k isEqualToString:@"expires"] && !maxAgeSeen) {
      NSDate *d = http_date(v);
      if (d) expires = (int64_t)(d.timeIntervalSince1970 * 1000.0);
    }
  }
  if (!path) path = [KozoCookieJar defaultPath:requestPath];
  if (expires <= now) {
    NSUInteger at = [self indexOf:name path:path];
    if (at == NSNotFound) return NO;
    [_cookies removeObjectAtIndex:at];
    return YES;
  }
  [self set:name value:value path:path expires:expires];
  return YES;
}

- (void)take:(NSString *)setCookie requestPath:(NSString *)requestPath now:(int64_t)now {
  [self take:setCookie requestPath:requestPath now:now generation:self.generation];
}

- (uint64_t)generation {
  @synchronized(self) { return _generation; }
}

- (void)take:(NSString *)setCookie requestPath:(NSString *)requestPath now:(int64_t)now generation:(uint64_t)generation {
  void (^after)(void);
  @synchronized(self) {
    if (generation != _generation || ![self takeLocked:setCookie requestPath:requestPath now:now]) return;
    after = _changed;
  }
  [self changedNow:after];
}

- (void)put:(NSString *)name value:(NSString *)value path:(NSString *)path {
  void (^after)(void);
  @synchronized(self) {
    [self set:name value:value path:path expires:INT64_MAX];
    after = _changed;
  }
  [self changedNow:after];
}

- (void)replaceAll:(NSArray<NSArray<NSString *> *> *)cookies {
  void (^after)(void);
  @synchronized(self) {
    _generation++;
    [_cookies removeAllObjects];
    for (NSArray<NSString *> *c in cookies) {
      if (c.count >= 3) [self set:c[0] value:c[1] path:c[2] expires:c.count >= 4 ? c[3].longLongValue : INT64_MAX];
    }
    after = _changed;
  }
  [self changedNow:after];
}

+ (NSArray<NSArray<NSString *> *> *)loginCookies:(NSArray<NSHTTPCookie *> *)cookies forURL:(NSURL *)url now:(int64_t)now {
  NSString *scheme = url.scheme.lowercaseString, *host = url.host.lowercaseString;
  BOOL https = [scheme isEqualToString:@"https"];
  if (!host.length || (!https && ![scheme isEqualToString:@"http"])) return @[];
  NSMutableArray *rows = [NSMutableArray new];
  for (NSHTTPCookie *cookie in cookies) {
    BOOL access = [cookie.name isEqualToString:@"kozo_access"] && [cookie.path isEqualToString:@"/"];
    BOOL refresh = [cookie.name isEqualToString:@"kozo_refresh"] && [cookie.path isEqualToString:@"/auth"];
    if ((!access && !refresh) || (cookie.isSecure && !https)) continue;
    NSString *domain = cookie.domain.lowercaseString;
    if (![host isEqualToString:domain] &&
        !([domain hasPrefix:@"."] && ([host hasSuffix:domain] || [host isEqualToString:[domain substringFromIndex:1]]))) continue;
    NSDate *date = cookie.expiresDate;
    int64_t expires = date ? (int64_t)(date.timeIntervalSince1970 * 1000.0) : INT64_MAX;
    if (expires > now) [rows addObject:@[cookie.name, cookie.value, cookie.path, [@(expires) stringValue]]];
  }
  return rows;
}

- (NSString *)header:(NSString *)path now:(int64_t)now {
  @synchronized(self) {
    NSMutableArray<KozoCookie *> *out = [NSMutableArray new];
    for (KozoCookie *c in _cookies) {
      if (c.expires > now && [KozoCookieJar path:path matches:c.path]) [out addObject:c];
    }
    // (stable: one path length in the order set)
    [out sortWithOptions:NSSortStable
         usingComparator:^NSComparisonResult(KozoCookie *a, KozoCookie *b) {
           if (a.path.length == b.path.length) return NSOrderedSame;
           return a.path.length > b.path.length ? NSOrderedAscending : NSOrderedDescending;
         }];
    NSMutableString *b = [NSMutableString new];
    for (KozoCookie *c in out) {
      if (b.length) [b appendString:@"; "];
      [b appendFormat:@"%@=%@", c.name, c.value];
    }
    return b;
  }
}

- (void)clear {
  void (^after)(void);
  @synchronized(self) {
    _generation++;
    if (!_cookies.count) return;
    [_cookies removeAllObjects];
    after = _changed;
  }
  [self changedNow:after];
}

- (NSString *)save {
  @synchronized(self) {
    NSMutableString *b = [NSMutableString new];
    for (KozoCookie *c in _cookies) [b appendFormat:@"%@\t%@\t%lld\t%@\n", c.name, c.path, c.expires, c.value];
    return b;
  }
}

- (void)load:(NSString *)saved now:(int64_t)now {
  @synchronized(self) {
    _generation++;
    [_cookies removeAllObjects];
    if (!saved) return;
    for (NSString *line in [saved componentsSeparatedByString:@"\n"]) {
      NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];
      if (f.count < 4) continue;
      // (the value is the rest of the line: split at most into four, as Java's split("\t", 4))
      NSString *value = [[f subarrayWithRange:NSMakeRange(3, f.count - 3)] componentsJoinedByString:@"\t"];
      NSScanner *sc = [NSScanner scannerWithString:f[2]];
      long long expires;
      if (![sc scanLongLong:&expires] || !sc.isAtEnd) continue;  // a line not of ours
      if (expires > now) [self set:f[0] value:value path:f[1] expires:expires];
    }
  }
}

+ (BOOL)path:(NSString *)requestPath matches:(NSString *)cookiePath {
  NSRange q = [requestPath rangeOfString:@"?"];
  NSString *p = q.location == NSNotFound ? requestPath : [requestPath substringToIndex:q.location];
  if (!p.length) p = @"/";
  if ([p isEqualToString:cookiePath]) return YES;
  if (![p hasPrefix:cookiePath]) return NO;
  return [cookiePath hasSuffix:@"/"] || [p characterAtIndex:cookiePath.length] == '/';
}

+ (NSString *)defaultPath:(NSString *)requestPath {
  NSRange q = [requestPath rangeOfString:@"?"];
  NSString *p = q.location == NSNotFound ? requestPath : [requestPath substringToIndex:q.location];
  if (![p hasPrefix:@"/"]) return @"/";
  NSRange last = [p rangeOfString:@"/" options:NSBackwardsSearch];
  return last.location == 0 ? @"/" : [p substringToIndex:last.location];
}

+ (NSArray<NSString *> *)splitSetCookie:(NSString *)joined {
  if (!joined.length) return @[];
  static NSRegularExpression *next;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    // a comma followed by a cookie's name and its '=' (an Expires date's comma is followed by a day number)
    next = [NSRegularExpression regularExpressionWithPattern:@",(?=\\s*[!#$%&'*+\\-.^_`|~0-9A-Za-z]+=)" options:0 error:NULL];
  });
  NSMutableArray<NSString *> *out = [NSMutableArray new];
  __block NSUInteger from = 0;
  [next enumerateMatchesInString:joined
                         options:0
                           range:NSMakeRange(0, joined.length)
                      usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags flags, BOOL *stop) {
                        [out addObject:[joined substringWithRange:NSMakeRange(from, m.range.location - from)]];
                        from = NSMaxRange(m.range);
                      }];
  [out addObject:[joined substringFromIndex:from]];
  NSMutableArray<NSString *> *trimmed = [NSMutableArray new];
  for (NSString *s in out) {
    NSString *t = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (t.length) [trimmed addObject:t];
  }
  return trimmed;
}

@end
