#import "KozoKeychain.h"

#import <Security/Security.h>

static NSString *const kService = @"surf.afk.kozo";
static NSString *const kOriginKey = @"kozo.origin";

@implementation KozoKeychain

+ (NSMutableDictionary *)query:(NSString *)account {
  return [@{
    (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
    (__bridge id)kSecAttrService : kService,
    (__bridge id)kSecAttrAccount : account,
  } mutableCopy];
}

+ (NSString *)read:(NSString *)account {
  NSMutableDictionary *q = [self query:account];
  q[(__bridge id)kSecReturnData] = @YES;
  q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
  CFTypeRef out = NULL;
  if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return @"";
  NSData *d = CFBridgingRelease(out);
  return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
}

+ (BOOL)write:(NSString *)value account:(NSString *)account {
  NSMutableDictionary *q = [self query:account];
  if (!value.length) {
    OSStatus st = SecItemDelete((__bridge CFDictionaryRef)q);
    return st == errSecSuccess || st == errSecItemNotFound;
  }
  NSData *d = [value dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *set = @{
    (__bridge id)kSecValueData : d,
    (__bridge id)kSecAttrAccessible : (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
  };
  OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)set);
  if (st == errSecItemNotFound) {
    [q addEntriesFromDictionary:set];
    st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
  }
  if (st != errSecSuccess) NSLog(@"kozo: keychain %@: %d", account, (int)st);
  return st == errSecSuccess;
}

+ (NSString *)origin {
  return [NSUserDefaults.standardUserDefaults stringForKey:kOriginKey] ?: @"";
}

+ (void)keepOrigin:(NSString *)origin {
  [NSUserDefaults.standardUserDefaults setObject:origin forKey:kOriginKey];
}

@end
