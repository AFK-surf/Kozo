#import "KozoPlatform.h"

#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "KozoKeychain.h"
#import "KozoLoginController.h"

// Invar's host (ios_app.m, post.h): a frame asked for from any thread; a message posted to the program's channel.
extern void mb_host_wake_now(void);
extern void mb_post(const char *channel, const char *json, size_t len, const uint8_t *bytes, size_t blen);

/// A picked file, copied to a folder of the app's own, sent as it is read and let go of once sent.
@interface KozoPickedFile : NSObject <KozoSource>
@property(nonatomic, strong) NSURL *url;
/// What to remove once it is sent (its own folder).
@property(nonatomic, strong) NSURL *dir;
@end

@implementation KozoPickedFile
- (NSInputStream *)open:(NSError **)error {
  NSInputStream *s = [NSInputStream inputStreamWithURL:self.url];
  if (!s && error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:nil];
  return s;
}
- (long long)length {
  NSNumber *n;
  return [self.url getResourceValue:&n forKey:NSURLFileSizeKey error:NULL] && n ? n.longLongValue : -1;
}
- (void)finished {
  [NSFileManager.defaultManager removeItemAtURL:self.dir ?: self.url error:NULL];
}
@end

/// A new folder of the app's own for one picked or exported file.
static NSURL *own_folder(NSString *kind) {
  NSURL *d = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:kind isDirectory:YES];
  d = [d URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
  [NSFileManager.defaultManager createDirectoryAtURL:d withIntermediateDirectories:YES attributes:nil error:NULL];
  return d;
}

static NSString *mime_of(NSString *name) {
  UTType *t = [UTType typeWithFilenameExtension:name.pathExtension];
  return t.preferredMIMEType ?: @"";
}

/// One open picker: where what it gives goes (the workspace and upload as it was asked for), and whether only imports.
@interface KozoPick : NSObject <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property(nonatomic, weak) KozoCore *core;
@property(nonatomic, copy) NSString *workspace;
@property(nonatomic) BOOL importOnly;
@property(nonatomic, copy, nullable) void (^gone)(void);
@end

@implementation KozoPick

- (void)send:(NSURL *)url dir:(NSURL *)dir name:(NSString *)name {
  KozoPickedFile *f = [KozoPickedFile new];
  f.url = url;
  f.dir = dir;
  KozoCore *core = self.core;
  if (!core || ![core handlePicked:self.workspace name:name type:mime_of(name) source:f importOnly:self.importOnly]) {
    [f finished];
  }
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
  [picker dismissViewControllerAnimated:YES completion:nil];
  for (PHPickerResult *r in results) {
    NSItemProvider *p = r.itemProvider;
    BOOL movie = [p hasItemConformingToTypeIdentifier:UTTypeMovie.identifier];
    NSString *type = movie ? UTTypeMovie.identifier : UTTypeImage.identifier;
    if (!movie && ![p hasItemConformingToTypeIdentifier:type]) continue;
    NSString *rawSuggested = p.suggestedName.length ? p.suggestedName : (movie ? @"video" : @"image");
    NSString *suggested = [KozoCore fileName:rawSuggested];
    [p loadFileRepresentationForTypeIdentifier:type
                             completionHandler:^(NSURL *url, NSError *error) {
                               if (!url) {
                                 [self.core reportPickError:self.workspace name:suggested kind:@"asset" error:@"unreadable"];
                                 return;
                               }
                               // (the system's copy is gone once this returns: ours is taken now)
                               NSURL *dir = own_folder(@"kozo-pick");
                               NSString *ext = url.pathExtension.length ? url.pathExtension : (movie ? @"mov" : @"jpg");
                               NSString *name = suggested.pathExtension.length ? suggested : [suggested stringByAppendingPathExtension:ext];
                               NSURL *to = [dir URLByAppendingPathComponent:[KozoCore fileName:name]];
                               if (![NSFileManager.defaultManager copyItemAtURL:url toURL:to error:NULL]) {
                                 [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
                                 [self.core reportPickError:self.workspace name:name kind:@"asset" error:@"storage"];
                                 return;
                               }
                               [self send:to dir:dir name:name];
                             }];
  }
  if (self.gone) self.gone();
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  NSArray<NSURL *> *picked = [urls copy];
  NSString *workspace = self.workspace;
  BOOL importOnly = self.importOnly;
  KozoCore *core = self.core;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    for (NSURL *u in picked) {
      // (picked as a copy: the file is the app's own, in its Inbox; moved to a folder of its own and let go of once sent)
      NSURL *dir = own_folder(@"kozo-pick");
      NSString *name = [KozoCore fileName:u.lastPathComponent ?: @"file"];
      NSURL *to = [dir URLByAppendingPathComponent:name];
      BOOL scoped = [u startAccessingSecurityScopedResource];
      BOOL ok = [NSFileManager.defaultManager moveItemAtURL:u toURL:to error:NULL] ||
                [NSFileManager.defaultManager copyItemAtURL:u toURL:to error:NULL];
      if (scoped) [u stopAccessingSecurityScopedResource];
      if (ok) {
        [self send:to dir:dir name:name];
      } else {
        [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
        NSString *kind = [KozoCore kindOf:name type:mime_of(name) importOnly:importOnly];
        [core reportPickError:workspace name:name kind:kind.length ? kind : @"asset" error:@"unreadable"];
      }
    }
  });
  if (self.gone) self.gone();
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)picker {
  if (self.gone) self.gone();
}

@end

/// The export waiting for its place (one at a time: an export asked for while another waits ends that one unsaved).
@interface KozoSave : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, strong) NSURL *dir;
@property(nonatomic, copy, nullable) void (^done)(BOOL ok);
- (void)end:(BOOL)ok;
@end

@implementation KozoSave
- (void)end:(BOOL)ok {
  void (^done)(BOOL) = self.done;
  self.done = nil;
  [NSFileManager.defaultManager removeItemAtURL:self.dir error:NULL];
  if (done) done(ok);
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  [self end:urls.count > 0];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)picker {
  [self end:NO];
}
@end

@implementation KozoPlatform {
  KozoPick *_pick;  // the picker open (its delegate: UIKit holds it weakly)
  KozoSave *_save;
}

+ (UIViewController *)front {
  UIWindow *key = nil;
  for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
    if (![s isKindOfClass:UIWindowScene.class]) continue;
    for (UIWindow *w in ((UIWindowScene *)s).windows) {
      if (w.isKeyWindow || !key) key = w;
    }
  }
  UIViewController *c = key.rootViewController;
  while (c.presentedViewController && !c.presentedViewController.isBeingDismissed) c = c.presentedViewController;
  return c;
}

- (void)wake {
  mb_host_wake_now();
}

- (void)keepOrigin:(NSString *)origin {
  [KozoKeychain keepOrigin:origin];
}

- (void)keepToken:(NSString *)token {
  [KozoKeychain write:token account:@"token"];
}

- (void)keepCookies:(NSString *)saved {
  [KozoKeychain write:saved account:@"cookies"];
}

- (void)mediaRead:(long long)rid data:(NSData *)data total:(double)total more:(BOOL)more {
  NSString *json = [NSString stringWithFormat:@"[%lld,%.0f,%d]", rid, total, more ? 1 : 0];
  mb_post("kozo.media", json.UTF8String, strlen(json.UTF8String), data.length ? data.bytes : NULL, data.length);
}

/// A picker for the next pick, frozen to the workspace and upload the program asked for.
- (KozoPick *)pickFor:(NSString *)workspace importOnly:(BOOL)importOnly {
  KozoPick *p = [KozoPick new];
  p.core = self.core;
  p.workspace = workspace;
  p.importOnly = importOnly;
  __weak KozoPlatform *weakSelf = self;
  __weak KozoPick *weakPick = p;
  p.gone = ^{
    KozoPlatform *me = weakSelf;
    if (me && me->_pick == weakPick) me->_pick = nil;
  };
  _pick = p;
  return p;
}

- (UIDocumentPickerViewController *)filesFor:(KozoPick *)p {
  NSMutableArray<UTType *> *types = [NSMutableArray new];
  UTType *md = [UTType typeWithFilenameExtension:@"md"], *markdown = [UTType typeWithFilenameExtension:@"markdown"];
  if (md) [types addObject:md];
  if (markdown && ![types containsObject:markdown]) [types addObject:markdown];
  [types addObjectsFromArray:@[ UTTypeZIP, UTTypePlainText ]];
  if (!p.importOnly) [types addObjectsFromArray:@[ UTTypeImage, UTTypeMovie, UTTypeMP3, UTTypeMPEG4Audio ]];
  UIDocumentPickerViewController *d = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
  d.allowsMultipleSelection = YES;
  d.delegate = p;
  return d;
}

- (void)pick:(NSString *)workspace {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIViewController *front = KozoPlatform.front;
    if (!front) return;
    KozoPick *p = [self pickFor:workspace importOnly:NO];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"Photo Library"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
                                          // (no leave of the Photos library asked: the system's picker gives only what is chosen)
                                          PHPickerConfiguration *c = [PHPickerConfiguration new];
                                          c.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[ PHPickerFilter.imagesFilter, PHPickerFilter.videosFilter ]];
                                          c.selectionLimit = 0;
                                          c.preferredAssetRepresentationMode = [workspace hasPrefix:@"{"]
                                              ? PHPickerConfigurationAssetRepresentationModeCurrent
                                              : PHPickerConfigurationAssetRepresentationModeCompatible;
                                          PHPickerViewController *ph = [[PHPickerViewController alloc] initWithConfiguration:c];
                                          ph.delegate = p;
                                          [KozoPlatform.front presentViewController:ph animated:YES completion:nil];
                                        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Choose File"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
                                          [KozoPlatform.front presentViewController:[self filesFor:p] animated:YES completion:nil];
                                        }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                          style:UIAlertActionStyleCancel
                                        handler:^(UIAlertAction *x) {
                                          if (p.gone) p.gone();
                                        }]];
    // (an iPad shows it as a popover: from the middle of the screen, no arrow)
    UIPopoverPresentationController *pop = a.popoverPresentationController;
    if (pop) {
      pop.sourceView = front.view;
      pop.sourceRect = CGRectMake(CGRectGetMidX(front.view.bounds), CGRectGetMidY(front.view.bounds), 0, 0);
      pop.permittedArrowDirections = 0;
    }
    [front presentViewController:a animated:YES completion:nil];
  });
}

- (void)pickImport:(NSString *)workspace {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIViewController *front = KozoPlatform.front;
    if (!front) return;
    [front presentViewController:[self filesFor:[self pickFor:workspace importOnly:YES]] animated:YES completion:nil];
  });
}

- (void)saveFile:(NSString *)path name:(NSString *)name type:(NSString *)type done:(void (^)(BOOL ok))done {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSURL *dir = own_folder(@"kozo-export");
    NSURL *file = [dir URLByAppendingPathComponent:[KozoCore fileName:name]];
    if (![NSFileManager.defaultManager copyItemAtURL:[NSURL fileURLWithPath:path] toURL:file error:NULL]) {
      [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
      done(NO);
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      UIViewController *front = KozoPlatform.front;
      if (!front || front.presentedViewController) {
        [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
        done(NO);
        return;
      }
      [self->_save end:NO];
      KozoSave *save = [KozoSave new];
      save.dir = dir;
      save.done = done;
      self->_save = save;
      UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[file] asCopy:YES];
      picker.delegate = save;
      [front presentViewController:picker animated:YES completion:nil];
    });
  });
}

- (void)copyImage:(NSString *)path type:(NSString *)type done:(void (^)(BOOL ok))done {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) {
      done(NO);
      return;
    }
    UTType *ut = type.length ? [UTType typeWithMIMEType:type] : nil;
    if (!ut) ut = [UTType typeWithFilenameExtension:path.pathExtension];
    NSString *uti = ut.identifier ?: UTTypePNG.identifier;
    NSMutableDictionary<NSString *, id> *item = [NSMutableDictionary new];
    item[uti] = data;
    if (![uti isEqualToString:UTTypePNG.identifier]) {
      UIImage *img = [UIImage imageWithData:data];
      NSData *png = img ? UIImagePNGRepresentation(img) : nil;
      if (png.length) item[UTTypePNG.identifier] = png;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [UIPasteboard.generalPasteboard setItems:@[item]];
      done(YES);
    });
  });
}

- (void)save:(NSString *)name type:(NSString *)type data:(NSData *)data done:(void (^)(BOOL))done {
  dispatch_async(dispatch_get_main_queue(), ^{
    [self->_save end:NO];
    KozoSave *s = [KozoSave new];
    s.dir = own_folder(@"kozo-export");
    s.done = done;
    NSURL *file = [s.dir URLByAppendingPathComponent:[KozoCore fileName:name]];
    UIViewController *front = KozoPlatform.front;
    if (!front || front.presentedViewController || ![data writeToURL:file atomically:YES]) {
      [s end:NO];
      return;
    }
    self->_save = s;
    UIDocumentPickerViewController *d = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[ file ] asCopy:YES];
    d.delegate = s;
    [front presentViewController:d animated:YES completion:nil];
  });
}

- (void)openLogin:(NSString *)url {
  dispatch_async(dispatch_get_main_queue(), ^{
    __weak KozoPlatform *weakSelf = self;
    KozoLoginController *login = [[KozoLoginController alloc] initWithURL:url
                                                                 signedIn:^(NSArray<NSArray<NSString *> *> *cookies) {
                                                                   [weakSelf.core signedIn:cookies];
                                                                 }];
    UIViewController *front = KozoPlatform.front;
    if (!login || !front) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:login];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [front presentViewController:nav animated:YES completion:nil];
  });
}

@end
