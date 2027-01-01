// HTTP to the one Kozo server the app is set to, as the web page's kozo.js does it from a browser: the session's
// cookies (KozoCookieJar) or an API token (Authorization: Bearer), and a request answered 401 sent once more after one
// POST /auth/refresh that every request failing together shares (a second rotation of the same refresh token would be
// its reuse, which ends the session). 409 from the refresh means it was rotated a moment ago: the cookies are new
// already. With a token there is nothing to renew: its 401 is the token refused. Redirects are never followed.
// Blocking: called on the bridge's own threads, never the program's. NSURLSession underneath, its own cookies, cache
// and credentials off. As android/…/net/KozoClient.java.
#import <Foundation/Foundation.h>

#import "KozoCookieJar.h"

NS_ASSUME_NONNULL_BEGIN

/// The credential in use beside the cookies, and what to say when one ends.
@protocol KozoCredentials <NSObject>
/// The API token to send ("" none: the session's cookies).
- (NSString *)token;
/// The token was refused (401): it is forgotten.
- (void)tokenRefused;
/// The session could not be renewed: the program shows the sign-in page.
- (void)sessionEnded;
@end

/// A request's body, opened again when it is sent again (after a refresh): a file is read anew, not kept.
@protocol KozoBody <NSObject>
- (nullable NSInputStream *)open:(NSError **)error;
/// Its length in bytes, -1 not known (sent chunked).
- (long long)length;
@end

/// A whole answer. Status 0: the server could not be reached (`body` says why, as kozo.js's offline).
@interface KozoResponse : NSObject
@property(nonatomic, readonly) int status;
@property(nonatomic, readonly) NSData *body;
- (instancetype)initWithStatus:(int)status body:(NSData *)body;
- (NSString *)text;
@end

/// An answer read as it comes (SSE, media): closed by its reader. Reads block until bytes come or it ends.
@interface KozoStream : NSObject
@property(nonatomic, readonly) int status;
- (nullable NSString *)header:(NSString *)name;
/// Up to `max` bytes, nil at its end (or where it broke off: `failed`).
- (nullable NSData *)read:(NSUInteger)max;
/// One line, its \n, \r\n or \r let go of (as BufferedReader.readLine), nil at the end.
- (nullable NSString *)readLine;
/// The rest of it, nil where it broke off.
/// Buffered replies are limited to 64 MiB. Use read: for streaming downloads.
- (nullable NSData *)readAll;
- (nullable NSData *)readAllUpTo:(NSUInteger)limit;
@property(nonatomic, readonly) BOOL failed;
- (void)close;
@end

@interface KozoClient : NSObject
+ (int)readTimeoutMs;

- (instancetype)initWithJar:(KozoCookieJar *)jar credentials:(id<KozoCredentials>)creds NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The server's origin (checked: KozoServerUrl origin:); "" none.
- (void)setOrigin:(nullable NSString *)origin;
- (NSString *)origin;

/// Same JSON request with a frozen synchronization account constraint.
- (KozoResponse *)request:(NSString *)method path:(NSString *)path body:(nullable NSString *)jsonBody
                  headers:(nullable NSDictionary<NSString *, NSString *> *)headers;
/// Send a transfer part once. The shared client owns retries.
- (KozoResponse *)sendOnce:(NSString *)method path:(NSString *)path body:(id<KozoBody>)body
               contentType:(NSString *)contentType headers:(NSDictionary<NSString *, NSString *> *)headers;
/// `method path` with a JSON (or no) body, read whole.
- (KozoResponse *)request:(NSString *)method path:(NSString *)path body:(nullable NSString *)jsonBody;
/// `method path` with a body read as it is sent (an upload: never held whole), its answer read whole.
- (KozoResponse *)send:(NSString *)method
                  path:(NSString *)path
                  body:(nullable id<KozoBody>)body
           contentType:(nullable NSString *)contentType;
/// A GET read as it comes (`readTimeoutMs` 0: no limit, as an event stream's), headers added; nil (and `error`) where
/// it could not be asked.
- (nullable KozoStream *)open:(NSString *)path
                      headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                readTimeoutMs:(int)readTimeoutMs
                        error:(NSError *_Nullable *_Nullable)error;
/// A GET of any http(s) URL, no credentials sent (a video linked from elsewhere).
+ (nullable KozoStream *)openURL:(NSString *)url
                         headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                           error:(NSError *_Nullable *_Nullable)error;

+ (NSData *)offline:(NSString *)why;
+ (id<KozoBody>)bytes:(NSData *)data;
/// Lets go of the session (the app is gone).
- (void)close;
@end

NS_ASSUME_NONNULL_END
