// A server's origin as the program hands it over (kozo_core::server_origin made it from what the person typed),
// checked again here before anything is sent there, so nothing but an http(s)://host[:port] origin is ever connected
// to; the invite links the app is opened with; and the server's paths the bridge makes itself, encoded as
// kozo_core::url_encode encodes them. As android/…/net/ServerUrl.java and Paths.java.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoServerUrl : NSObject
/// `origin` as scheme://host[:port] in lower case, or nil where it is not one.
+ (nullable NSString *)origin:(nullable NSString *)origin;
/// Video reads use HTTPS or the app's own local media proxy.
+ (BOOL)allowsVideo:(NSString *)url mediaRoot:(NSString *)mediaRoot;
/// The server ("" none named) and invite secret of a link the app was opened with
/// (kozo://invite?server=…&invite=…, or a server's https://host/?invite=…), or nil where it is not one of Kozo's.
+ (nullable NSArray<NSString *> *)invite:(nullable NSString *)link;
/// The first word of `text` (a message shared whole) that is an invite link: as `invite:`.
+ (nullable NSArray<NSString *> *)inviteIn:(nullable NSString *)text;
@end

@interface KozoPaths : NSObject
/// Percent-encodes a path segment or query value (RFC 3986 unreserved characters kept).
+ (NSString *)encode:(NSString *)s;
/// A workspace's API root.
+ (NSString *)workspace:(NSString *)ws;
/// Where a document's media file `src` (assets/7a/7a3f….jpg) is read from on the server, or nil for what is not the
/// workspace's own (an absolute path or URL, an empty, "." or ".." part). Each part of another path percent-encoded.
+ (nullable NSString *)media:(NSString *)ws src:(NSString *)src;
@end

NS_ASSUME_NONNULL_END
