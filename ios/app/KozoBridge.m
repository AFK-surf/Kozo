#import "KozoBridge.h"

#import <Network/Network.h>
#import <UIKit/UIKit.h>

#import "KozoCore.h"
#import "KozoKeychain.h"
#import "KozoLocalStore.h"
#import "KozoReplica.h"
#import "KozoMediaProxy.h"
#import "KozoPlatform.h"

// Invar's host (app_calls_api.h)
typedef void (*invar_utf8_sink_fn)(void *ctx, const char *utf8, size_t len);
typedef void (*invar_app_said_utf8_fn)(const char *name, size_t name_len, invar_utf8_sink_fn reply, void *reply_ctx);
typedef void (*invar_app_tell_utf8_fn)(const char *name, size_t name_len, const char *arg, size_t arg_len);
extern void invar_host_app_calls_utf8(invar_app_said_utf8_fn said, invar_app_tell_utf8_fn tell);

static KozoCore *core;
static KozoPlatform *platform;
static KozoMediaProxy *media;
static nw_path_monitor_t monitor;
static BOOL credentialsLocked;

static NSString *utf8(const char *s, size_t n) {
  if (!s || !n) return @"";
  return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// --- called by Invar's host on the program's thread --------------------------------------------------------------

static void said(const char *name, size_t name_len, invar_utf8_sink_fn reply, void *reply_ctx) {
  @autoreleasepool {
    NSString *s = [core said:utf8(name, name_len)];
    if (!reply || !s.length) return;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    reply(reply_ctx, d.bytes, d.length);
  }
}

static void tell(const char *name, size_t name_len, const char *arg, size_t arg_len) {
  @autoreleasepool {
    [core tell:utf8(name, name_len) arg:utf8(arg, arg_len)];
  }
}

// --- what the bridge starts with -------------------------------------------------------------------------------------

/// The bundled fonts' folder (the app's Resources/fonts), "" where they are not there.
static NSString *fonts_dir(void) {
  NSString *dir = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"fonts"];
  return [NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:@"Inter.ttf"]] ? dir : @"";
}

/// The device's store: Application Support/kozo-offline, never in a backup (the server has the documents; what is
/// unsent is this device's alone).
static NSString *store_dir(void) {
  NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
  if (!support) return nil;
  NSURL *dir = [support URLByAppendingPathComponent:@"kozo-offline" isDirectory:YES];
  if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL]) return nil;
  [dir setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
  return dir.path;
}

/// The network there or gone, as the system says it (the program finds out for itself besides): said as it changes.
static void follow_network(void) {
  monitor = nw_path_monitor_create();
  __block int last = -1;
  nw_path_monitor_set_queue(monitor, dispatch_queue_create("kozo-network", DISPATCH_QUEUE_SERIAL));
  nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
    int up = nw_path_get_status(path) == nw_path_status_satisfied ? 1 : 0;
    if (up == last) return;
    last = up;
    [core host:up ? @"online" : @"offline"];
    if (up) [core reconnectEvents];
  });
  nw_path_monitor_start(monitor);
}

static void reload_locked_credentials(void) {
  if (!credentialsLocked) return;
  OSStatus tokenStatus = errSecSuccess, cookiesStatus = errSecSuccess;
  NSString *token = [KozoKeychain read:@"token" status:&tokenStatus];
  NSString *cookies = [KozoKeychain read:@"cookies" status:&cookiesStatus];
  if (tokenStatus == errSecInteractionNotAllowed || cookiesStatus == errSecInteractionNotAllowed) return;
  credentialsLocked = NO;
  [core reloadCredentialsFromOrigin:KozoKeychain.origin token:token cookies:cookies];
}

void KozoBridgeInstall(void) {
  if (core) return;
  platform = [KozoPlatform new];
  OSStatus tokenStatus = errSecSuccess, cookiesStatus = errSecSuccess;
  NSString *token = [KozoKeychain read:@"token" status:&tokenStatus];
  NSString *cookies = [KozoKeychain read:@"cookies" status:&cookiesStatus];
  credentialsLocked = (tokenStatus == errSecInteractionNotAllowed || cookiesStatus == errSecInteractionNotAllowed);
  core = [[KozoCore alloc] initWithPlatform:platform
                                     origin:KozoKeychain.origin
                                      token:token
                                    cookies:cookies];
  platform.core = core;
  [core setFontsDir:fonts_dir()];
  NSString *directory = store_dir();
  [core setStore:[[KozoLocalStore alloc] initWithRoot:directory]];
  KozoReplica *replica = directory ? [[KozoReplica alloc] initWithRoot:directory client:core.client] : nil;
  if (replica) [core setReplica:replica];
  NSError *e = nil;
  media = replica ? [[KozoMediaProxy alloc] initWithReplica:replica error:&e] : nil;
  if (media) {
    [core setMediaRoot:media.root];
    replica.mediaRoot = media.root;
  } else {
    NSLog(@"kozo: media reader: %@", e);
  }
  NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
  [nc addObserverForName:UIApplicationWillResignActiveNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *n) {
                // Invar's display link is still running during WillResignActive (it pauses on DidEnterBackground),
                // so flush here under a background task while the program thread can still poll `kozo.answers`.
                __block UIBackgroundTaskIdentifier bg = UIBackgroundTaskInvalid;
                bg = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"kozo-flush"
                                                                  expirationHandler:^{
                                                                    if (bg != UIBackgroundTaskInvalid) {
                                                                      [UIApplication.sharedApplication endBackgroundTask:bg];
                                                                      bg = UIBackgroundTaskInvalid;
                                                                    }
                                                                  }];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                  [core flushAndDrain:1500];
                  dispatch_async(dispatch_get_main_queue(), ^{
                    if (bg != UIBackgroundTaskInvalid) {
                      [UIApplication.sharedApplication endBackgroundTask:bg];
                      bg = UIBackgroundTaskInvalid;
                    }
                  });
                });
              }];
  [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *n) {
                // Display link is paused in background; only drain already-queued SQLite writes before suspension.
                __block UIBackgroundTaskIdentifier bg = UIBackgroundTaskInvalid;
                bg = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"kozo-drain"
                                                                  expirationHandler:^{
                                                                    if (bg != UIBackgroundTaskInvalid) {
                                                                      [UIApplication.sharedApplication endBackgroundTask:bg];
                                                                      bg = UIBackgroundTaskInvalid;
                                                                    }
                                                                  }];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                  [core drainStore];
                  dispatch_async(dispatch_get_main_queue(), ^{
                    if (bg != UIBackgroundTaskInvalid) {
                      [UIApplication.sharedApplication endBackgroundTask:bg];
                      bg = UIBackgroundTaskInvalid;
                    }
                  });
                });
              }];
  [nc addObserverForName:UIApplicationProtectedDataDidBecomeAvailable
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *n) {
                reload_locked_credentials();
              }];
  [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *n) {
                reload_locked_credentials();
                [core reconnectEvents];
                if (media) {
                  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [media ensureListening];
                  });
                }
              }];
  follow_network();
  invar_host_app_calls_utf8(said, tell);
}
