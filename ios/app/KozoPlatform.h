// The system's side of KozoCore (KozoPlatform in KozoCore.h): what is kept between starts (KozoKeychain), a frame asked
// for as an answer arrives, a video's bytes posted to the program, and the screens only UIKit has: Photos or Files to
// add media or a Markdown/ZIP file (each picked file streamed from a copy of its own, into the workspace and upload the
// pick was asked for), Files alone to import, the system's "save to Files" for an export, and the sign-in screen.
// UIKit is touched on the main thread only.
#import <UIKit/UIKit.h>

#import "KozoCore.h"

NS_ASSUME_NONNULL_BEGIN

@interface KozoPlatform : NSObject <KozoPlatform>
/// The core to hand what is picked to (set once both exist).
@property(nonatomic, weak) KozoCore *core;
/// The screen in front, to present over (nil: no window yet).
+ (nullable UIViewController *)front;
@end

NS_ASSUME_NONNULL_END
