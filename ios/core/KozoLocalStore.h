// The SQLite device copy. V1 files are read during migration and preserved in place.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KozoLocalStore : NSObject
/// `root` nil: nothing is kept, and every question is answered so.
- (instancetype)initWithRoot:(nullable NSString *)root;
/// The answer to `arg` (kozo.store), as JSON.
- (NSString *)answer:(NSString *)arg;
/// A file name for a key: no path of a document's is ever a path here (its SHA-256, hex).
+ (NSString *)name:(NSString *)key;
/// The <origin>/<user> a key starts with.
+ (NSString *)ownerOf:(NSString *)key;
@end

NS_ASSUME_NONNULL_END
