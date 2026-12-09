// Kozo's app calls on iOS: the program's hostapi::app_said / app_tell (Invar's UTF-8 app-call slots,
// packages/host/native/app_calls_api.h) handed to KozoCore, which answers from memory and hands work to its own
// threads: never blocks the program's (render) thread. Installed once by main.m before the program starts, with what
// lasts between starts read back (the server chosen, the Keychain's token and cookies), the device's store
// (Application Support/kozo-offline, kept out of backups), the loopback media reader, the bundled fonts and the
// network's comings and goings (NWPathMonitor). As android/…/Bridge.java and native/kozo_bridge.c.
#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Once, before the program's main (invar_main) runs.
void KozoBridgeInstall(void);

#ifdef __cplusplus
}
#endif
