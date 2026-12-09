// Kozo's iOS entry: the bridge installed (KozoBridge), then the program (ui/packages/kozo_ios, built by pionc with
// --entry-symbol invar_main), which starts UIKit through Invar's host (ios_app.m: UIApplicationMain, MBSceneDelegate).
#import "KozoBridge.h"

extern int invar_main(int argc, char **argv);

int main(int argc, char **argv) {
  @autoreleasepool {
    KozoBridgeInstall();
  }
  return invar_main(argc, argv);
}
