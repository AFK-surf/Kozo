// The server's own sign-in (GET /auth/{provider}, e.g. GitHub's OAuth) in a login screen, for the session cookies it
// ends with: Kozo's server sets kozo_access (Path=/) and kozo_refresh (Path=/auth) on its callback and sends the
// browser back to return_to, the app's page (/?kozo_app=signed_in), which this screen never loads: it takes the
// cookies of the server's host, each at its own path, from the web view's store (an ephemeral one: nothing of it
// outlives the screen), forgets them there, and closes. Only the sign-in runs in a web view; Kozo itself is drawn
// natively. Cancel leaves it, signed out as before. As android/…/LoginActivity.java.
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoLoginController : UIViewController
/// `url` the sign-in page; `signedIn(cookies)` with (name, value, path) each, on the main thread, once it ended there.
- (nullable instancetype)initWithURL:(NSString *)url signedIn:(void (^)(NSArray<NSArray<NSString *> *> *cookies))signedIn;
/// Whether `url` is the app's own page on `origin` after the sign-in (/?kozo_app=signed_in).
+ (BOOL)isBack:(NSURL *)url origin:(NSString *)origin;
/// Whether a cookie of `domain` is the server's at `host` (host-only, or a domain cookie of it).
+ (BOOL)domain:(NSString *)domain matches:(NSString *)host;
@end

NS_ASSUME_NONNULL_END
