#import "KozoJson.h"

NSString *KozoJsonString(id obj) {
  if (!obj) obj = NSNull.null;
  NSJSONWritingOptions opts = NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes;
  NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:opts error:NULL];
  return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
}

id KozoJsonParse(NSString *text) {
  if (!text.length) return nil;
  NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
  if (!d) return nil;
  return [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingFragmentsAllowed error:NULL];
}

NSString *KozoText(NSData *data) {
  if (!data.length) return @"";
  NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (s) return s;
  // not UTF-8 throughout: each byte that is not part of a whole sequence read as U+FFFD
  NSMutableString *out = [NSMutableString new];
  const uint8_t *b = data.bytes;
  NSUInteger n = data.length, i = 0;
  while (i < n) {
    uint8_t c = b[i];
    NSUInteger len = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
    NSString *piece = nil;
    if (len && i + len <= n) piece = [[NSString alloc] initWithBytes:b + i length:len encoding:NSUTF8StringEncoding];
    if (piece) {
      [out appendString:piece];
      i += len;
    } else {
      [out appendString:@"�"];
      i += 1;
    }
  }
  return out;
}

static id field(id obj, NSString *key) {
  return [obj isKindOfClass:NSDictionary.class] ? ((NSDictionary *)obj)[key] : nil;
}

NSString *KozoStr(id obj, NSString *key) {
  id v = field(obj, key);
  return [v isKindOfClass:NSString.class] ? v : @"";
}

long long KozoNum(id obj, NSString *key, long long fallback) {
  id v = field(obj, key);
  if ([v isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)v) != CFBooleanGetTypeID()) return [v longLongValue];
  return fallback;
}

BOOL KozoBool(id obj, NSString *key) {
  id v = field(obj, key);
  return [v isKindOfClass:NSNumber.class] && [v boolValue] && CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID();
}

NSArray *KozoList(id obj, NSString *key) {
  id v = field(obj, key);
  return [v isKindOfClass:NSArray.class] ? v : @[];
}
