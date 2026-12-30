#import "KozoReplica.h"

NS_ASSUME_NONNULL_BEGIN

NSString *KozoImportDirectory(NSString *root, NSString *owner, NSString *ws, NSString *manifest);
id _Nullable KozoFrozenImport(NSString *directory);
BOOL KozoImportGeneration(id _Nullable metadata, NSString *generation);
void KozoDiscardRecords(NSString *directory);
NSString *KozoPrivateZipMarker(NSString *original);
void KozoMarkPrivateZip(NSString *original);

@interface KozoReplica (Archive)
- (NSDictionary *)archive:(NSString *)op request:(NSDictionary *)request workspaceVersion:(long long)version;
- (NSDictionary *)prepareExport:(NSDictionary *)request;
@end

NS_ASSUME_NONNULL_END
