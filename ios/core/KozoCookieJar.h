// The session's cookies for the one server the app talks to (host-only: a new server starts an empty jar), kept as the
// server sets them (RFC 6265 paths and expiry): the 15-minute kozo_access (Path=/) and the 30-day kozo_refresh
// (Path=/auth). Saved by the app in the Keychain as `save` writes it: one line a cookie, tab-separated. As
// android/…/net/CookieJar.java. Thread-safe; times are Unix milliseconds.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoCookieJar : NSObject
/// What runs (on the caller's thread) after the jar changed: the app saves it.
- (void)onChange:(nullable void (^)(void))changed;
/// Takes one Set-Cookie header of an answer to a request for `requestPath`.
- (void)take:(nullable NSString *)setCookie requestPath:(NSString *)requestPath now:(int64_t)now;
- (uint64_t)generation;
- (void)take:(nullable NSString *)setCookie requestPath:(NSString *)requestPath now:(int64_t)now generation:(uint64_t)generation;
/// A cookie the app was handed another way (the login screen's), at a path, until the session ends.
- (void)put:(NSString *)name value:(NSString *)value path:(NSString *)path;
/// Atomically replaces all cookies, advancing generation and notifying once. Rows carry name, value, path and optional Unix ms expiry.
- (void)replaceAll:(NSArray<NSArray<NSString *> *> *)cookies;
/// The Cookie header for a request to `path` ("" none): longer paths first, as RFC 6265 5.4.
- (NSString *)header:(NSString *)path now:(int64_t)now;
- (void)clear;
/// One line a cookie: name, path, expiry and value, tab-separated.
- (NSString *)save;
/// Puts back what `save` wrote, dropping what has expired since.
- (void)load:(nullable NSString *)saved now:(int64_t)now;

/// Filters WebKit login cookies for this origin and prepares rows for replaceAll:.
+ (NSArray<NSArray<NSString *> *> *)loginCookies:(NSArray<NSHTTPCookie *> *)cookies forURL:(NSURL *)url now:(int64_t)now;
/// RFC 6265 5.1.4: the request path is the cookie's, or under it.
+ (BOOL)path:(NSString *)requestPath matches:(NSString *)cookiePath;
/// RFC 6265 5.1.4: the directory of the request's path.
+ (NSString *)defaultPath:(NSString *)requestPath;
/// The Set-Cookie headers of one answer, as Foundation joins them into one field ("a=1; Path=/, b=2; Expires=Wed, 21
/// Oct 2026 …"): split again where a comma starts another cookie (`name=`), not within an Expires date.
+ (NSArray<NSString *> *)splitSetCookie:(nullable NSString *)joined;
@end

NS_ASSUME_NONNULL_END
