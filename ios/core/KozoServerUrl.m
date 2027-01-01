#import "KozoServerUrl.h"

@implementation KozoServerUrl

+ (NSString *)origin:(NSString *)origin {
  if (!origin) return nil;
  NSString *t = [origin stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSString *lower = t.lowercaseString;
  NSString *scheme, *rest;
  if ([lower hasPrefix:@"https://"]) {
    scheme = @"https";
    rest = [lower substringFromIndex:8];
  } else if ([lower hasPrefix:@"http://"]) {
    scheme = @"http";
    rest = [lower substringFromIndex:7];
  } else {
    return nil;
  }
  if ([rest hasSuffix:@"/"]) rest = [rest substringToIndex:rest.length - 1];
  if (!rest.length) return nil;
  for (NSUInteger i = 0; i < rest.length; i++) {
    unichar c = [rest characterAtIndex:i];
    BOOL ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == ':' || c == '[' ||
              c == ']' || c == '_';
    if (!ok) return nil;
  }
  NSUInteger portAt;
  if ([rest characterAtIndex:0] == '[') {
    NSRange close = [rest rangeOfString:@"]" options:NSBackwardsSearch];
    if (close.location == NSNotFound || close.location < 2) return nil;
    if (close.location + 1 < rest.length && [rest characterAtIndex:close.location + 1] != ':') return nil;
    portAt = close.location + 1;
  } else {
    NSRange colon = [rest rangeOfString:@":"];
    if (colon.location == 0 || [rest characterAtIndex:0] == '.') return nil;
    portAt = colon.location == NSNotFound ? rest.length : colon.location;
  }
  if (portAt < rest.length) {
    NSString *port = [rest substringFromIndex:portAt + 1];
    if (!port.length || port.length > 5) return nil;
    for (NSUInteger i = 0; i < port.length; i++) {
      unichar c = [port characterAtIndex:i];
      if (c < '0' || c > '9') return nil;
    }
  }
  return [NSString stringWithFormat:@"%@://%@", scheme, rest];
}

+ (BOOL)allowsVideo:(NSString *)url mediaRoot:(NSString *)mediaRoot {
  NSURLComponents *target = [NSURLComponents componentsWithString:url];
  if (!target.host.length || target.user || target.password) return NO;
  NSString *scheme = target.scheme.lowercaseString;
  return [scheme isEqualToString:@"https"] ||
      ([scheme isEqualToString:@"http"] && mediaRoot.length && [url hasPrefix:[mediaRoot stringByAppendingString:@"/"]]);
}

+ (NSArray<NSString *> *)invite:(NSString *)link {
  if (!link) return nil;
  NSString *t = [link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSString *secret = [self query:t key:@"invite"];
  if (!secret.length) return nil;
  NSString *server;
  if ([t.lowercaseString hasPrefix:@"kozo://"]) {
    // kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=<secret>
    NSString *s = [self query:t key:@"server"];
    server = s.length ? [self origin:[self decode:s]] : @"";
    if (!server) return nil;
  } else {
    // (the host ends at the first '/' after "://", or at the query: as ServerUrl.java's indexOf("://") + 3)
    NSRange sep = [t rangeOfString:@"://"];
    NSUInteger from = sep.location == NSNotFound ? 2 : sep.location + 3;
    NSUInteger q = [t rangeOfString:@"?"].location;
    NSUInteger slash = NSNotFound;
    if (from <= t.length) slash = [t rangeOfString:@"/" options:0 range:NSMakeRange(from, t.length - from)].location;
    NSUInteger qEnd = q == NSNotFound ? t.length : q;
    NSUInteger end = slash == NSNotFound ? qEnd : MIN(slash, qEnd);
    server = [self origin:[t substringToIndex:end]];
    if (!server) return nil;
  }
  return @[ server, [self decode:secret] ];
}

+ (NSArray<NSString *> *)inviteIn:(NSString *)text {
  if (!text) return nil;
  for (NSString *word in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
    if (!word.length) continue;
    NSArray *found = [self invite:word];
    if (found) return found;
  }
  return nil;
}

+ (NSString *)query:(NSString *)url key:(NSString *)key {
  NSRange q = [url rangeOfString:@"?"];
  if (q.location == NSNotFound) return nil;
  NSUInteger start = q.location + 1;
  NSRange hash = [url rangeOfString:@"#" options:0 range:NSMakeRange(start, url.length - start)];
  NSString *qs = [url substringWithRange:NSMakeRange(start, (hash.location == NSNotFound ? url.length : hash.location) - start)];
  for (NSString *kv in [qs componentsSeparatedByString:@"&"]) {
    NSRange eq = [kv rangeOfString:@"="];
    if (eq.location != NSNotFound && eq.location > 0 && [[kv substringToIndex:eq.location] isEqualToString:key]) {
      return [kv substringFromIndex:eq.location + 1];
    }
  }
  return nil;
}

/// As java.net.URLDecoder: '+' is a space, %XX a byte of UTF-8; what cannot be decoded is left as it was.
+ (NSString *)decode:(NSString *)s {
  NSString *d = [[s stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByRemovingPercentEncoding];
  return d ?: s;
}

@end

@implementation KozoPaths

+ (NSString *)encode:(NSString *)s {
  NSMutableString *b = [NSMutableString new];
  NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
  const uint8_t *p = utf8.bytes;
  for (NSUInteger i = 0; i < utf8.length; i++) {
    uint8_t c = p[i];
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' ||
        c == '~') {
      [b appendFormat:@"%c", c];
    } else {
      [b appendFormat:@"%%%02X", c];
    }
  }
  return b;
}

+ (NSString *)workspace:(NSString *)ws {
  return [@"/api/v1/workspaces/" stringByAppendingString:[self encode:ws]];
}

+ (NSString *)media:(NSString *)ws src:(NSString *)src {
  if (!ws.length || !src.length || [src hasPrefix:@"/"] || [src containsString:@"://"] || [src containsString:@".."]) return nil;
  if ([src hasPrefix:@"assets/"]) {
    NSRange slash = [src rangeOfString:@"/" options:NSBackwardsSearch];
    NSString *base = [src substringFromIndex:slash.location + 1];
    return [NSString stringWithFormat:@"%@/assets/%@", [self workspace:ws], [self encode:base]];
  }
  // (each part of another path encoded as itself: a '?' or '#' in a name never becomes the request's query or fragment)
  NSMutableArray<NSString *> *parts = [NSMutableArray new];
  for (NSString *part in [src componentsSeparatedByString:@"/"]) {
    if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return nil;
    [parts addObject:[self encode:part]];
  }
  return [NSString stringWithFormat:@"%@/%@", [self workspace:ws], [parts componentsJoinedByString:@"/"]];
}

@end
