#import <Foundation/Foundation.h>
#import "KozoCore.h"

NS_ASSUME_NONNULL_BEGIN

extern const NSUInteger KozoMaxTextBytes;
/// MIME type of a supported media extension, or nil.
NSString * _Nullable KozoMediaType(NSString *path);

/// Foundation host for authorized replica files and the window's unlock state.
@interface KozoReplica : NSObject
- (instancetype)initWithRoot:(NSString *)root client:(KozoClient *)client;
@property(nonatomic, copy) NSString *mediaRoot;
@property(nonatomic, readonly) unsigned long long epoch;
- (void)changed;
- (void)verified:(id)profile;
- (BOOL)allows:(id)scope;
- (NSDictionary *)headers:(id)scope;
- (NSString *)answer:(id)question store:(KozoLocalStore *)store;
- (nullable NSString *)picked:(id)scope kind:(NSString *)kind name:(NSString *)name type:(NSString *)type source:(id<KozoSource>)source;
- (nullable NSDictionary *)media:(NSString *)token;
@end

NS_ASSUME_NONNULL_END
