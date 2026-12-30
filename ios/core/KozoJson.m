#import "KozoJson.h"

NSString *KozoJsonString(id obj) {
  if (!obj) obj = NSNull.null;
  NSJSONWritingOptions opts = NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes;
  NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:opts error:NULL];
  return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
}

static id restore_strings(id value) {
  if ([value isKindOfClass:NSString.class]) return [value substringFromIndex:1];
  if ([value isKindOfClass:NSArray.class]) {
    NSMutableArray *list = [NSMutableArray new];
    for (id item in value) [list addObject:restore_strings(item)];
    return list;
  }
  if ([value isKindOfClass:NSDictionary.class]) {
    NSMutableDictionary *map = [NSMutableDictionary new];
    for (NSString *key in value) map[restore_strings(key)] = restore_strings(value[key]);
    return map;
  }
  return value;
}

id KozoJsonParse(NSString *text) {
  if (!text.length) return nil;
  NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) return nil;
  if (![text containsString:@"\uFEFF"] && [text rangeOfString:@"\\ufeff" options:NSCaseInsensitiveSearch].location == NSNotFound) {
    return [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL];
  }
  // Foundation consumes a leading BOM in JSON string values. Prefix strings during parsing so it is ordinary content.
  const uint8_t *bytes = data.bytes;
  NSMutableData *tagged = [NSMutableData dataWithCapacity:data.length];
  BOOL inString = NO;
  NSUInteger start = 0;
  for (NSUInteger at = 0; at < data.length; at++) {
    if (inString && bytes[at] == '\\') {
      if (++at == data.length) return nil;
    } else if (bytes[at] == '"') {
      inString = !inString;
      if (inString) {
        [tagged appendBytes:bytes + start length:at + 1 - start];
        [tagged appendBytes:"x" length:1];
        start = at + 1;
      }
    }
  }
  [tagged appendBytes:bytes + start length:data.length - start];
  id value = [NSJSONSerialization JSONObjectWithData:tagged options:NSJSONReadingFragmentsAllowed error:NULL];
  return value ? restore_strings(value) : nil;
}

NSString *KozoUTF8(NSData *data) {
  if (!data) return nil;
  NSUInteger skip = 0;
  const uint8_t *bytes = data.bytes;
  NSMutableString *prefix = nil;
  while (skip + 3 <= data.length && bytes[skip] == 0xef && bytes[skip + 1] == 0xbb && bytes[skip + 2] == 0xbf) {
    if (!prefix) prefix = [NSMutableString new];
    [prefix appendString:@"\uFEFF"];
    skip += 3;
  }
  if (!skip) return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  NSString *text = [[NSString alloc] initWithBytes:bytes + skip length:data.length - skip encoding:NSUTF8StringEncoding];
  return text ? [prefix stringByAppendingString:text] : nil;
}

NSString *KozoText(NSData *data) {
  if (!data.length) return @"";
  NSString *s = KozoUTF8(data);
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
