// A workspace's event stream (GET /api/v1/workspaces/:ws/events), followed on a thread of its own, one workspace at a
// time, as kozo.js's EventSource: each of the events the program reads handed on by name with the workspace it came
// from, the stream opened again after it drops (a second, then longer, up to half a minute), and after the session is
// renewed where it was refused (401). As android/…/net/Events.java and Sse.java.
#import <Foundation/Foundation.h>

#import "KozoClient.h"

NS_ASSUME_NONNULL_BEGIN

/// One message of a server-sent events stream: its `event:` name ("message" where it gave none) and data.
@interface KozoSseEvent : NSObject
@property(nonatomic, readonly, copy) NSString *name, *data;
@end

/// A server-sent events stream read a line at a time (the WHATWG event-stream format): `event:` names the message,
/// `data:` lines are joined with newlines, a blank line ends it, `:` lines are comments (the server's keep-alives).
@interface KozoSse : NSObject
/// The next line (without its line ending): the message it ends, else nil.
- (nullable KozoSseEvent *)line:(NSString *)line;
@end

typedef void (^KozoEventListener)(NSString *ws, NSString *event, NSString *data);

@interface KozoEvents : NSObject
/// The events the program decodes (server/src/kozo/events/event.gleam).
+ (NSArray<NSString *> *)names;
/// `said(ws, event, data)` for each event, on the stream's thread; `resumed` once it is followed again after a gap
/// (what happened in it went unheard).
- (instancetype)initWithClient:(KozoClient *)client said:(KozoEventListener)said resumed:(void (^)(void))resumed;
/// Follows `ws` ("" none), letting go of the one followed before.
- (void)follow:(NSString *)ws;
- (void)follow:(NSString *)ws binding:(nullable id)binding headers:(NSDictionary<NSString *, NSString *> *)headers
          said:(KozoEventListener)said;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
