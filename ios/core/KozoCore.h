// The app's side of the program's calls (ui/packages/kozo_ios/src/main.pion has the protocol), as the web page's
// kozo.js is the browser's: every request, the event stream, uploads, imports and a video's reads run on the bridge's
// own threads, their answers queued for the program, which takes them before its next frame (said kozo.answers) and is
// woken for one as each arrives. Nothing here waits on the program's thread, and nothing the program calls here waits
// on the network. Pure Foundation: the system's side (KozoPlatform) keeps what lasts and talks to UIKit. As
// android/…/net/KozoCore.java.
#import <Foundation/Foundation.h>

#import "KozoClient.h"
#import "KozoLocalStore.h"

NS_ASSUME_NONNULL_BEGIN

@class KozoReplica;

/// What only the system can do, and what is kept between starts.
@protocol KozoPlatform <NSObject>
/// A frame wanted: an answer is waiting.
- (void)wake;
/// Keeps the server chosen ("" none).
- (void)keepOrigin:(NSString *)origin;
/// Keeps the API token in use, privately ("" none).
- (void)keepToken:(NSString *)token;
/// Keeps the cookies (KozoCookieJar save).
- (void)keepCookies:(NSString *)saved;
/// The system's picker for media, Markdown and ZIP with a frozen device target.
- (void)pick:(NSString *)context;
/// The system's picker restricted to Markdown and ZIP.
- (void)pickImport:(NSString *)workspace;
/// Saves an export where the person says (done(YES) once written, NO where they declined).
- (void)save:(NSString *)name type:(NSString *)type data:(NSData *)data done:(void (^)(BOOL ok))done;
@optional
/// Delivers a staged local file through the system picker.
- (void)saveFile:(NSString *)path name:(NSString *)name type:(NSString *)type done:(void (^)(BOOL ok))done;
/// Copies a staged local image file to the system pasteboard (`done(YES)` once copied).
- (void)copyImage:(NSString *)path type:(NSString *)type done:(void (^)(BOOL ok))done;
@required
/// The server's sign-in page at `url` in a login screen, back with its cookies (signedIn:).
- (void)openLogin:(NSString *)url;
/// Bytes of a video read for the program (`kozo.media_read`): handed to it on the channel `kozo.media`.
- (void)mediaRead:(long long)rid data:(NSData *)data total:(double)total more:(BOOL)more;
@end

/// A file to send as it is read (a picked document's stream).
@protocol KozoSource <KozoBody>
@optional
/// It was sent (or could not be): what it holds may go.
- (void)finished;
@end

@interface KozoCore : NSObject
/// The most of a Markdown or ZIP file imported (it travels as JSON, as the web's import does): 64 MB.

- (instancetype)initWithPlatform:(id<KozoPlatform>)platform
                          origin:(nullable NSString *)origin
                           token:(nullable NSString *)token
                         cookies:(nullable NSString *)cookies;
- (KozoClient *)client;
- (void)setMediaRoot:(NSString *)root;
/// Where a media URL of the program's is on the server (the loopback reader's mapping), nil for another URL.
- (void)setFontsDir:(NSString *)dir;
- (void)setStore:(nullable KozoLocalStore *)store;
- (void)setReplica:(KozoReplica *)replica;

/// Something of the host's the program should know: the network is there (online) or gone (offline).
- (void)host:(NSString *)what;
/// Waits for all queued local store operations to finish (used before iOS background suspension).
- (void)drainStore;
/// Posts a flush signal, waits up to `timeoutMs` for the program thread to drain it, then drains the serial store queue.
- (void)flushAndDrain:(int)timeoutMs;
/// Restores credentials once iOS protected data becomes available after a locked prewarm launch.
- (void)reloadCredentialsFromOrigin:(NSString *)origin token:(NSString *)token cookies:(NSString *)cookies;
/// Prompts the active event stream to reconnect immediately (e.g. returning from background or network recovery).
- (void)reconnectEvents;
/// Reports a picker failure to the program instead of dropping it silently.
- (void)reportPickError:(NSString *)context name:(NSString *)name kind:(NSString *)kind error:(NSString *)error;
/// The program asks for something it reads (on its own thread: answered from memory, at once).
- (NSString *)said:(NSString *)name;
/// The program asks for something done (on its own thread: handed to the bridge's, at once).
- (void)tell:(NSString *)name arg:(NSString *)arg;

/// The login screen came back from the server's sign-in with its cookies (name, value, path each).
- (void)signedIn:(NSArray<NSArray<NSString *> *> *)cookies;
/// A link the system opened the app with: its invite taken, its server chosen where none was yet. NO: not Kozo's, or
/// an invite of another server than the one in use (its secret is never sent to this one; said as `invite_elsewhere`).
- (BOOL)openLink:(NSString *)link;
/// The server chosen: everything of the one before (its cookies, a token) let go of.
- (void)useServer:(NSString *)origin;

/// Routes the pick into the scoped device store, restricting importOnly to Markdown and ZIP.
- (BOOL)handlePicked:(NSString *)context
                name:(NSString *)name
                type:(nullable NSString *)type
              source:(id<KozoSource>)src
          importOnly:(BOOL)importOnly;
/// The local picker kind: asset, markdown, zip, or an empty string for unsupported files.
+ (NSString *)kindOf:(NSString *)name type:(nullable NSString *)type importOnly:(BOOL)importOnly;
/// An export's name as a file name in a folder of the app's own: no '/' or ':', never "", "." or ".." ("export").
+ (NSString *)fileName:(NSString *)name;

/// Lets go of the event stream and the threads (the app is gone).
- (void)close;
@end

NS_ASSUME_NONNULL_END
