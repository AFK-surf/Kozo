// The device's store (kozo_core's local.pion has the protocol and what is in the records), as kozo.js keeps it in
// IndexedDB: the documents as they are here, unsent words among them, in files of the app's own folder, a folder for
// each person (<origin>/<user>, hashed), a file for each document. A file is written beside its place (.tmp), forced to
// the disk (fsync), moved over it in one step (rename) and its folder forced too, so one in its place is always whole,
// whatever happens to the app or the power; of one left beside it, whole and newer (the app ended between the two),
// the words are taken, a half one is let go of. Best effort: what cannot be kept is answered ok: false, never thrown.
// Called on one thread. As android/…/net/LocalStore.java.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoLocalStore : NSObject
/// The most documents kept that the server has anyway.
+ (NSUInteger)cleanMost;
/// `root` nil: nothing is kept, and every question is answered so.
- (instancetype)initWithRoot:(nullable NSString *)root;
/// The answer to `arg` (kozo.store), as JSON.
- (NSString *)answer:(NSString *)arg;
/// A file name for a key: no path of a document's is ever a path here (its SHA-256, hex).
+ (NSString *)name:(NSString *)key;
/// The <origin>/<user> a key starts with.
+ (NSString *)ownerOf:(NSString *)key;
/// Puts `data` at `path`: whole, or not at all.
- (BOOL)write:(NSString *)path data:(NSData *)data error:(NSError *_Nullable *_Nullable)error;
@end

NS_ASSUME_NONNULL_END
