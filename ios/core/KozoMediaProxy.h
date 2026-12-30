// Where the app's images and videos are read from: a reader on this device's loopback (127.0.0.1, a port of the
// system's choosing) that asks the server for a document's media file with the session's cookies or the token
// (KozoClient), Range and all, and hands the bytes on as they come (GET and HEAD; 206 passed through;
// Cache-Control: no-store). The host's own image reader (Invar's) knows nothing of Kozo's credentials; the program names
// its media under `root` instead of the server (App::media_root). Only this app's readers know the root: it carries 128
// random bits (SecRandomCopyBytes), and anything else, or a path that is not the workspace's own media, is answered
// 404. As android/…/net/MediaProxy.java.
#import <Foundation/Foundation.h>

#import "KozoClient.h"

NS_ASSUME_NONNULL_BEGIN

@class KozoReplica;

@interface KozoMediaProxy : NSObject
/// Media of the workspace `workspace` says (the one followed), read through `client`; nil (and `error`) where no
/// loopback port could be had.
- (nullable instancetype)initWithClient:(KozoClient *)client
                              workspace:(NSString * (^)(void))workspace
                                  error:(NSError *_Nullable *_Nullable)error;
/// App::media_root: a document's `src` is read at root + "/" + src.
- (NSString *)root;
- (void)setReplica:(KozoReplica *)replica;
/// The server's path of a URL under `root`, or nil (another URL, or not a media file of the workspace).
- (nullable NSString *)serverPath:(NSString *)url;
/// Listening again if it is not (an app the system suspended may find its socket taken back): checked by connecting to
/// it, else opened again on the same port, so `root` holds. YES once it listens. Called as the app comes back.
- (BOOL)ensureListening;
/// How many times it was opened again.
- (long)reopens;
/// The listening socket gone as if the system had taken it back (tests).
- (void)dropListenerForTesting;
- (void)close;
/// A URL path's percent-escapes read as UTF-8, its query let go of.
+ (NSString *)decode:(NSString *)s;
@end

NS_ASSUME_NONNULL_END
