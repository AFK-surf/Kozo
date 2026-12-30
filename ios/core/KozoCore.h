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
/// The system's pickers for media, Markdown and ZIP files, for `workspace` and the upload `uid` the program asked
/// for (handlePicked with both: frozen as the picker opens, whatever is asked after).
- (void)pick:(NSString *)workspace uid:(long long)uid;
/// The system's document picker restricted to Markdown and ZIP imports only.
- (void)pickImport:(NSString *)workspace;
/// Saves an export where the person says (done(YES) once written, NO where they declined).
- (void)save:(NSString *)name type:(NSString *)type data:(NSData *)data done:(void (^)(BOOL ok))done;
@optional
/// Delivers a staged local file through the system picker.
- (void)saveFile:(NSString *)path name:(NSString *)name type:(NSString *)type done:(void (^)(BOOL ok))done;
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
+ (long long)importMax;

- (instancetype)initWithPlatform:(id<KozoPlatform>)platform
                          origin:(nullable NSString *)origin
                           token:(nullable NSString *)token
                         cookies:(nullable NSString *)cookies;
- (KozoClient *)client;
- (NSString *)workspace;
- (void)setMediaRoot:(NSString *)root;
/// Where a media URL of the program's is on the server (the loopback reader's mapping), nil for another URL.
- (void)setMediaPath:(nullable NSString *_Nullable (^)(NSString *url))mediaPath;
- (void)setFontsDir:(NSString *)dir;
- (void)setStore:(nullable KozoLocalStore *)store;
- (void)setReplica:(KozoReplica *)replica;

/// Something of the host's the program should know: the network is there (online) or gone (offline).
- (void)host:(NSString *)what;
/// The program asks for something it reads (on its own thread: answered from memory, at once).
- (NSString *)said:(NSString *)name;
/// The program asks for something done (on its own thread: handed to the bridge's, at once).
- (void)tell:(NSString *)name arg:(NSString *)arg;

/// The login screen came back from the server's sign-in with its cookies (name, value, path each).
- (void)signedIn:(NSArray<NSArray<NSString *> *> *)cookies;
/// An invite link the app was opened with (KozoServerUrl invite:).
- (void)invited:(NSString *)secret;
/// A link the system opened the app with: its invite taken, its server chosen where none was yet. NO: not Kozo's, or
/// an invite of another server than the one in use (its secret is never sent to this one; said as `invite_elsewhere`).
- (BOOL)openLink:(NSString *)link;
/// The server chosen: everything of the one before (its cookies, a token) let go of.
- (void)useServer:(NSString *)origin;

/// Uploads a picked image or video into `targetWs` ("" the picker's) for the upload `uid`, streamed as it is read
/// (PUT …/assets).
- (void)upload:(NSString *)targetWs uid:(long long)uid name:(NSString *)name type:(nullable NSString *)type source:(id<KozoSource>)src;
/// Imports a picked Markdown file (import.markdown) or ZIP (import.zip) into `targetWs` ("" the current one).
- (void)importFile:(NSString *)targetWs name:(NSString *)name source:(id<KozoSource>)src;
/// Routes a picked file into `targetWs`: only Markdown/ZIP imports where `importOnly`. NO: nothing of Kozo's.
- (BOOL)handlePicked:(NSString *)targetWs
                 uid:(long long)uid
                name:(NSString *)name
                type:(nullable NSString *)type
              source:(id<KozoSource>)src
          importOnly:(BOOL)importOnly;
/// What a picked file is: "upload" (images, videos), "import" (Markdown, ZIP), or "" (nothing of Kozo's).
+ (NSString *)kindOf:(NSString *)name type:(nullable NSString *)type importOnly:(BOOL)importOnly;
/// An export's name as a file name in a folder of the app's own: no '/' or ':', never "", "." or ".." ("export").
+ (NSString *)fileName:(NSString *)name;

/// Lets go of the event stream and the threads (the app is gone).
- (void)close;
@end

NS_ASSUME_NONNULL_END
