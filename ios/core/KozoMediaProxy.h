// Streams verified device originals to the app's image and video readers on loopback.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class KozoReplica;

@interface KozoMediaProxy : NSObject
/// Serve authorized originals from the device replica on loopback.
- (nullable instancetype)initWithReplica:(KozoReplica *)replica error:(NSError *_Nullable *_Nullable)error;
/// Root URL for this replica's short-lived media handles.
- (NSString *)root;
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
