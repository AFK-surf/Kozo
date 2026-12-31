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
  return [self read:account status:NULL];
}

+ (NSString *)read:(NSString *)account status:(OSStatus *)statusOut {
  NSMutableDictionary *q = [self query:account];
  q[(__bridge id)kSecReturnData] = @YES;
  q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
  CFTypeRef out = NULL;
  OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
  if (statusOut) *statusOut = st;
  if (st != errSecSuccess || !out) {
    if (st != errSecItemNotFound) NSLog(@"kozo: keychain read %@: %d", account, (int)st);
    return @"";
  }
  NSData *d = CFBridgingRelease(out);
  return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
}

+ (BOOL)write:(NSString *)value account:(NSString *)account {
  for (int attempt = 0; attempt < 2; attempt++) {
    NSMutableDictionary *q = [self query:account];
    if (!value.length) {
      OSStatus st = SecItemDelete((__bridge CFDictionaryRef)q);
      if (st == errSecSuccess || st == errSecItemNotFound) return YES;
      if (attempt == 1) NSLog(@"kozo: keychain delete %@: %d", account, (int)st);
      continue;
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
    if (st == errSecSuccess) return YES;
    if (attempt == 1) NSLog(@"kozo: keychain %@: %d", account, (int)st);
  }
  return NO;
}

+ (NSString *)origin {
  return [NSUserDefaults.standardUserDefaults stringForKey:kOriginKey] ?: @"";
}

+ (void)keepOrigin:(NSString *)origin {
  [NSUserDefaults.standardUserDefaults setObject:origin forKey:kOriginKey];
}

@end
