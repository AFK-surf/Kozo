// What the app keeps between starts: the API token and the session's cookies in the Keychain (generic passwords of the
// service surf.afk.kozo, this device only, readable after its first unlock: never in a backup, never on another
// device), the server chosen in the app's defaults (not a secret). Something that cannot be read is nothing: the
// person signs in again.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoKeychain : NSObject
/// The secret kept as `account` ("" none).
+ (NSString *)read:(NSString *)account;
/// The secret kept as `account` ("" none), returning the Keychain OSStatus so callers can distinguish
/// `errSecInteractionNotAllowed` (device locked / prewarm) from `errSecItemNotFound`.
+ (NSString *)read:(NSString *)account status:(OSStatus *_Nullable)statusOut;
/// Keeps `value` as `account` ("" forgets it). NO where the Keychain refused.
+ (BOOL)write:(NSString *)value account:(NSString *)account;
/// The server chosen ("" none).
+ (NSString *)origin;
+ (void)keepOrigin:(NSString *)origin;
@end

NS_ASSUME_NONNULL_END
