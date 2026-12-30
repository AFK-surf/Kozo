#import "KozoCore.h"

#import "KozoEvents.h"
#import "KozoJson.h"
#import "KozoReplica.h"
#import "KozoReplicaArchive.h"
#import "KozoServerUrl.h"

static const long long kImportMax = 64LL << 20;
/// The most of a video's bytes handed to the program at once.
static const NSUInteger kMediaPiece = 256u << 10;

@interface KozoCore () <KozoCredentials>
@end

@implementation KozoCore {
  id<KozoPlatform> _platform;
  KozoCookieJar *_jar;
  KozoClient *_client;
  KozoEvents *_events;
  NSOperationQueue *_pool;
  /// A video's reads, apart from the requests: a slow film never holds up a document.
  NSOperationQueue *_media;
  /// The device's store, and its one thread: in order.
  dispatch_queue_t _storing;
  NSObject *_lock;
  NSMutableArray<NSString *> *_answers;
  NSMutableDictionary<NSNumber *, NSMutableDictionary *> *_reads;  // rid -> { stopped, stream }
  NSString *_token;
  /// The token the last auth.me took: kept from then on.
  NSString *_keptToken;
  NSString *_workspace, *_pickWorkspace, *_invite, *_mediaRoot, *_fontsDir;
  KozoLocalStore *_store;
  KozoReplica *_replica;
  NSDictionary *_subscription;
  NSString * (^_mediaPath)(NSString *url);
}

+ (long long)importMax {
  return kImportMax;
}

- (instancetype)initWithPlatform:(id<KozoPlatform>)platform origin:(NSString *)origin token:(NSString *)token cookies:(NSString *)cookies {
  if (!(self = [super init])) return nil;
  _platform = platform;
  _lock = [NSObject new];
  _answers = [NSMutableArray new];
  _reads = [NSMutableDictionary new];
  _token = [token ?: @"" copy];
  _keptToken = _token;
  _workspace = _pickWorkspace = _invite = _mediaRoot = _fontsDir = @"";
  _jar = [KozoCookieJar new];
  [_jar load:cookies now:(int64_t)(NSDate.date.timeIntervalSince1970 * 1000.0)];
  __weak KozoCore *weakSelf = self;
  KozoCookieJar *jar = _jar;
  [_jar onChange:^{
    [weakSelf.platformRef keepCookies:[jar save]];
  }];
  _client = [[KozoClient alloc] initWithJar:_jar credentials:self];
  [_client setOrigin:origin];
  _events = [[KozoEvents alloc] initWithClient:_client
      said:^(NSString *ws, NSString *event, NSString *data) {
        [weakSelf workspaceEvent:ws event:event data:data scope:nil];
      }
      resumed:^{
        [weakSelf host:@"resumed"];
      }];
  _pool = [NSOperationQueue new];
  _pool.maxConcurrentOperationCount = 4;
  _pool.name = @"kozo-net";
  _media = [NSOperationQueue new];
  _media.maxConcurrentOperationCount = 4;
  _media.name = @"kozo-media-read";
  _storing = dispatch_queue_create("kozo-store", DISPATCH_QUEUE_SERIAL);
  return self;
}

- (id<KozoPlatform>)platformRef {
  return _platform;
}

- (KozoClient *)client {
  return _client;
}

- (NSString *)workspace {
  @synchronized(_lock) {
    return _workspace;
  }
}

- (void)setMediaRoot:(NSString *)root {
  @synchronized(_lock) {
    _mediaRoot = [root copy] ?: @"";
  }
}

- (void)setMediaPath:(NSString * (^)(NSString *))mediaPath {
  @synchronized(_lock) {
    _mediaPath = [mediaPath copy];
  }
}

- (void)setFontsDir:(NSString *)dir {
  @synchronized(_lock) {
    _fontsDir = [dir copy] ?: @"";
  }
}

- (void)setStore:(KozoLocalStore *)store {
  @synchronized(_lock) {
    _store = store;
  }
}

- (void)setReplica:(KozoReplica *)replica {
  _replica = replica;
}

// --- KozoCredentials ---------------------------------------------------------------------------------------------

- (NSString *)token {
  @synchronized(_lock) {
    return _token;
  }
}

- (void)tokenRefused {
  [self keepTokenValue:@""];
}

- (void)sessionEnded {
  [self answer:KozoJsonString(@{@"unauthenticated" : @YES})];
}

// --- the program's calls ---------------------------------------------------------------------------------------------

- (void)host:(NSString *)what {
  [self answer:KozoJsonString(@{@"host" : what, @"value" : @""})];
}

- (NSString *)said:(NSString *)name {
  if ([name isEqualToString:@"kozo.answers"]) {
    @synchronized(_lock) {
      if (!_answers.count) return @"";
      NSString *out = [NSString stringWithFormat:@"[%@]", [_answers componentsJoinedByString:@","]];
      [_answers removeAllObjects];
      return out;
    }
  }
  if ([name isEqualToString:@"kozo.origin"]) return _client.origin;
  @synchronized(_lock) {
    if ([name isEqualToString:@"kozo.invite"]) return _invite;
    if ([name isEqualToString:@"kozo.media_root"]) return _mediaRoot;
    if ([name isEqualToString:@"kozo.fonts"]) return _fontsDir;
  }
  return @"";
}

- (void)workspaceEvent:(NSString *)ws event:(NSString *)event data:(NSString *)data scope:(NSDictionary *)scope {
  @synchronized(_lock) {
    if (scope != _subscription || ![_workspace isEqualToString:ws]) return;
  }
  if (scope && (![_replica allows:scope] || ![KozoStr(scope, @"server_ws") isEqualToString:ws])) return;
  NSMutableDictionary *answer = [@{@"sse" : data, @"event" : event, @"ws" : ws} mutableCopy];
  if (scope) {
    for (NSString *key in @[@"owner", @"ws", @"generation", @"server_ws"]) answer[key] = KozoStr(scope, key);
  }
  [self answer:KozoJsonString(answer)];
}

- (void)tell:(NSString *)name arg:(NSString *)arg {
  if ([name isEqualToString:@"kozo.request"]) {
    [self request:arg];
  } else if ([name isEqualToString:@"kozo.store"]) {
    [self keep:arg];
  } else if ([name isEqualToString:@"kozo.subscribe"]) {
    NSDictionary *scope = [arg hasPrefix:@"{"] ? KozoJsonParse(arg) : nil;
    if (scope && ![_replica allows:scope]) return;
    NSString *ws = scope ? KozoStr(scope, @"server_ws") : arg;
    if (scope && ([KozoStr(scope, @"owner") hasSuffix:@"/local"] ||
        [ws rangeOfString:@"^[A-Za-z0-9_-]+$" options:NSRegularExpressionSearch].location == NSNotFound)) return;
    @synchronized(_lock) {
      if (scope && [scope isEqual:_subscription]) scope = _subscription;
      _subscription = scope;
      _workspace = [ws copy];
    }
    if (scope) {
      __weak KozoCore *weakSelf = self;
      [_events follow:ws binding:scope headers:[_replica headers:scope] said:^(NSString *source, NSString *event, NSString *data) {
        [weakSelf workspaceEvent:source event:event data:data scope:scope];
      }];
    } else {
      [_events follow:ws];
    }
  } else if ([name isEqualToString:@"kozo.pick"]) {
    if ([arg hasPrefix:@"{"]) {
      [_platform pick:arg uid:0];
      return;
    }
    NSRange nl = [arg rangeOfString:@"\n"];
    NSString *pickWs = nl.location != NSNotFound ? [arg substringToIndex:nl.location] : arg;
    long long uid = 0;
    if (nl.location != NSNotFound) {
      NSString *u = [[arg substringFromIndex:nl.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
      NSScanner *sc = [NSScanner scannerWithString:u];
      if (!([sc scanLongLong:&uid] && sc.isAtEnd)) uid = 0;
    }
    NSString *target;
    @synchronized(_lock) {
      if (pickWs.length) {
        _workspace = pickWs;
        _pickWorkspace = pickWs;
      } else {
        _pickWorkspace = _workspace;
      }
      target = _pickWorkspace;
    }
    [_platform pick:target uid:uid];
  } else if ([name isEqualToString:@"kozo.pick_import"]) {
    if ([arg hasPrefix:@"{"]) {
      [_platform pickImport:arg];
      return;
    }
    NSString *importWs = [arg stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *target;
    @synchronized(_lock) {
      target = importWs.length ? importWs : _workspace;
      if (importWs.length) _workspace = importWs;
    }
    [_platform pickImport:target];
  } else if ([name isEqualToString:@"kozo.sign_in"]) {
    [self signIn:arg];
  } else if ([name isEqualToString:@"kozo.server"]) {
    [self useServer:arg];
  } else if ([name isEqualToString:@"kozo.token"]) {
    [self useToken:arg];
  } else if ([name isEqualToString:@"kozo.invite_taken"]) {
    @synchronized(_lock) {
      if (!arg.length || [arg isEqualToString:_invite]) _invite = @"";
    }
  } else if ([name isEqualToString:@"kozo.link"]) {
    [self openLink:arg];
  } else if ([name isEqualToString:@"kozo.media_read"]) {
    [self mediaRead:arg];
  } else if ([name isEqualToString:@"kozo.media_stop"]) {
    [self mediaStop:arg.longLongValue];
  }
}

/// An answer for the program, and a frame to take it in.
- (void)answer:(NSString *)json {
  @synchronized(_lock) {
    [_answers addObject:json];
  }
  [_platform wake];
}

- (void)keep:(NSString *)arg {
  KozoLocalStore *s;
  @synchronized(_lock) {
    s = _store;
  }
  KozoReplica *replica = _replica;
  unsigned long long epoch = replica.epoch;
  id q = KozoJsonParse(arg);
  void (^run)(void) = ^{
    if (epoch != replica.epoch) return;
    NSString *response = replica ? [replica answer:q store:s] : [(s ?: [[KozoLocalStore alloc] initWithRoot:nil]) answer:arg];
    if ([KozoStr(q, @"op") isEqualToString:@"lock"]) {
      NSDictionary *current;
      @synchronized(self->_lock) { current = self->_subscription; }
      NSString *ws = KozoStr(q, @"ws");
      if (current && [KozoStr(q, @"owner") isEqualToString:KozoStr(current, @"owner")] &&
          (!ws.length || [ws isEqualToString:KozoStr(current, @"ws")])) [self->_events stop];
    }
    if (epoch == replica.epoch) {
      NSMutableDictionary *fields = [KozoJsonParse(response) mutableCopy];
      NSArray *changes = KozoList(fields, @"changes");
      [fields removeObjectForKey:@"changes"];
      [self answer:fields ? KozoJsonString(fields) : response];
      for (NSDictionary *event in changes) {
        NSMutableDictionary *scope = [event mutableCopy];
        scope[@"generation"] = KozoStr(q, @"generation");
        if ([replica allows:scope]) [self answer:KozoJsonString(@{@"sync_changed" : event})];
      }
    }
  };
  NSString *op = KozoStr(q, @"op");
  if (replica && ([op isEqualToString:@"zip_save"] || [op isEqualToString:@"text_save"])) {
    [_pool addOperationWithBlock:^{ [self saveReplica:q epoch:epoch]; }];
    return;
  }
  if ([op isEqualToString:@"asset_send"] || [op isEqualToString:@"body_fetch"] || [op isEqualToString:@"asset_stage"]) {
    [_pool addOperationWithBlock:run];
  } else {
    dispatch_async(_storing, run);
  }
}

- (void)saveReplica:(NSDictionary *)q epoch:(unsigned long long)epoch {
  if (epoch != _replica.epoch) return;
  NSDictionary *fields = @{@"store" : @(KozoNum(q, @"id", 0)), @"owner" : KozoStr(q, @"owner"), @"ws" : KozoStr(q, @"ws"),
                            @"generation" : KozoStr(q, @"generation")};
  void (^result)(BOOL, NSDictionary *) = ^(BOOL ok, NSDictionary *extra) {
    if (epoch != self->_replica.epoch || ![self->_replica allows:q]) return;
    NSMutableDictionary *r = [fields mutableCopy];
    r[@"ok"] = @(ok);
    [r addEntriesFromDictionary:extra];
    [self answer:KozoJsonString(r)];
  };
  @try {
    NSDictionary *out = [_replica prepareExport:q];
    if (out[@"missing"]) {
      result(NO, @{@"error" : @"missing_entries", @"missing" : out[@"missing"]});
      return;
    }
    if (![_platform respondsToSelector:@selector(saveFile:name:type:done:)] || ![_replica allows:q]) {
      [NSFileManager.defaultManager removeItemAtPath:out[@"path"] error:NULL];
      result(NO, @{@"error" : @"not_saved"});
      return;
    }
    [_platform saveFile:out[@"path"] name:out[@"name"] type:out[@"type"] done:^(BOOL ok) {
      [NSFileManager.defaultManager removeItemAtPath:out[@"path"] error:NULL];
      result(ok, ok ? @{} : @{@"error" : @"not_saved"});
    }];
  } @catch (NSException *e) {
    result(NO, @{@"error" : e.reason ?: @"storage"});
  }
}

static NSDictionary *answer_of(long long ident, int status, NSString *body) {
  return @{@"id" : @(ident), @"status" : @(status), @"body" : body ?: @""};
}

static BOOL scoped_path(NSString *method, NSString *path, NSString *local, NSString *remote) {
  NSRange query = [path rangeOfString:@"?"];
  NSString *route = query.location == NSNotFound ? path : [path substringToIndex:query.location];
  if (remote.length) {
    if (!local.length || [remote rangeOfString:@"^[A-Za-z0-9_-]+$" options:NSRegularExpressionSearch].location == NSNotFound) return NO;
    NSString *workspace = [KozoPaths workspace:remote];
    return [route isEqualToString:workspace] || [route hasPrefix:[workspace stringByAppendingString:@"/"]];
  }
  if (local.length) return [method isEqualToString:@"POST"] && [route isEqualToString:@"/api/v1/sync/workspaces"];
  if ([method isEqualToString:@"GET"]) {
    return [@[@"/api/v1/auth/me", @"/api/v1/auth/providers", @"/api/v1/workspaces", @"/api/v1/system/health", @"/api/v1/tokens", @"/api/v1/tokens/status"] containsObject:route];
  }
  if ([method isEqualToString:@"POST"]) {
    return [route isEqualToString:@"/api/v1/sync/tokens"] || [route isEqualToString:@"/api/v1/invites/accept"];
  }
  return [method isEqualToString:@"DELETE"] &&
      [route rangeOfString:@"^/api/v1/tokens/tok_[0-9a-f]{16}$" options:NSRegularExpressionSearch].location != NSNotFound;
}

- (void)request:(NSString *)arg {
  id r = KozoJsonParse(arg);
  if (![r isKindOfClass:NSDictionary.class]) return;
  long long ident = KozoNum(r, @"id", -1);
  NSString *method = KozoStr(r, @"method"), *path = KozoStr(r, @"path"), *body = KozoStr(r, @"body");
  BOOL save = KozoBool(r, @"save");
  BOOL logout = [path isEqualToString:@"/auth/logout"];
  NSString *scopeServer = KozoStr(r, @"server_ws");
  BOOL scoped = KozoStr(r, @"owner").length || [path hasPrefix:@"/api/v1/sync/"] ||
       [path rangeOfString:@"^/api/v1/workspaces/[^/]+/(sync/.*|stages(?:/.*)?)$" options:NSRegularExpressionSearch].location != NSNotFound;
  BOOL correctPath = ![KozoStr(r, @"owner") hasSuffix:@"/local"] && scoped_path(method, path, KozoStr(r, @"ws"), scopeServer);
  if (logout) [_replica changed];
  unsigned long long epoch = _replica.epoch;
  [_pool addOperationWithBlock:^{
    if (epoch != self->_replica.epoch) return;
    NSMutableDictionary *response = [NSMutableDictionary new];
    for (NSString *key in @[@"owner", @"ws", @"generation", @"server_ws"]) response[key] = KozoStr(r, key);
    if (scoped && (!correctPath || ![self->_replica allows:r])) {
      [response addEntriesFromDictionary:answer_of(ident, 409, KozoJsonString(@{@"code" : @"account_changed"}))];
      [self answer:KozoJsonString(response)];
      return;
    }
    KozoResponse *res = [self->_client request:method path:path body:body headers:scoped ? [self->_replica headers:r] : nil];
    if (epoch != self->_replica.epoch || (scoped && ![self->_replica allows:r])) return;
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/v1/auth/me"] && res.status == 200) {
      [self->_replica verified:KozoJsonParse(res.text)];
    }
    NSString *token = self.token;
    BOOL keep = NO;
    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/v1/auth/me"] && res.status == 200 && token.length) {
      @synchronized(self->_lock) {
        // the token just typed is someone's: kept from now on
        if (![token isEqualToString:self->_keptToken]) {
          self->_keptToken = token;
          keep = YES;
        }
      }
    }
    if (keep) [self->_platform keepToken:token];
    if ([path isEqualToString:@"/auth/logout"]) {
      // signed out here whatever the server said, or did not: nothing of the session stays on the device
      [self->_jar clear];
      [self useToken:@""];
    }
    if (save && res.status >= 200 && res.status < 300) {
      [self saveExport:ident response:res];
      return;
    }
    [response addEntriesFromDictionary:answer_of(ident, res.status, res.text)];
    [self answer:KozoJsonString(response)];
  }];
}

- (void)saveExport:(long long)ident response:(KozoResponse *)res {
  id file = KozoJsonParse(res.text);
  NSData *data = [file isKindOfClass:NSDictionary.class]
                     ? [[NSData alloc] initWithBase64EncodedString:KozoStr(file, @"data_base64") options:0]
                     : nil;
  if (!data) {
    NSString *why = file ? @"not base64" : @"not JSON";
    [self answer:KozoJsonString(answer_of(ident, 0, KozoJsonString(@{
            @"code" : @"bad_export",
            @"message" : [@"The export could not be saved: " stringByAppendingString:why]
          })))];
    return;
  }
  NSString *name = KozoStr(file, @"name").length ? KozoStr(file, @"name") : @"export";
  int status = res.status;
  [_platform save:name
             type:KozoStr(file, @"content_type")
             data:data
             done:^(BOOL ok) {
               [self answer:KozoJsonString(ok ? answer_of(ident, status, KozoJsonString(@{@"name" : name}))
                                             : answer_of(ident, 0, KozoJsonString(@{
                                                 @"code" : @"not_saved",
                                                 @"message" : @"The export was not saved."
                                               })))];
             }];
}

- (void)signIn:(NSString *)url {
  NSString *o = _client.origin;
  // same-site paths only (auth.providers gives them), back to the app's own page, which the login screen ends at
  if (!o.length || ![url hasPrefix:@"/"] || [url hasPrefix:@"//"]) return;
  NSString *back = @"/?kozo_app=signed_in";
  [_platform openLogin:[NSString stringWithFormat:@"%@%@%@return_to=%@", o, url, [url containsString:@"?"] ? @"&" : @"?",
                                                  [KozoPaths encode:back]]];
}

- (void)signedIn:(NSArray<NSArray<NSString *> *> *)cookies {
  [_replica changed];
  [_jar clear];
  for (NSArray<NSString *> *c in cookies) {
    if (c.count >= 3) [_jar put:c[0] value:c[1] path:c[2]];
  }
  [self useToken:@""];
  [self answer:KozoJsonString(@{@"host" : @"signed_in", @"value" : @""})];
}

- (BOOL)openLink:(NSString *)link {
  NSArray<NSString *> *invite = [KozoServerUrl inviteIn:link];
  if (!invite) return NO;
  BOOL accepted;
  @synchronized(_lock) {
    NSString *chosen = _client.origin;
    NSString *server = invite[0];
    accepted = !server.length || !chosen.length || [server isEqualToString:chosen];
    if (accepted) {
      if (server.length && !chosen.length) [self useServer:server];
      _invite = [invite[1] copy];
    }
    // The host field comes first so a server change can drop queued invite signals without decoding other replies.
    NSString *kind = accepted ? @"invite" : @"invite_elsewhere";
    NSString *value = KozoJsonString(accepted ? _invite : server);
    [_answers addObject:[NSString stringWithFormat:@"{\"host\":\"%@\",\"value\":%@}", kind, value]];
  }
  [_platform wake];
  return accepted;
}

- (void)useServer:(NSString *)origin {
  NSString *o = origin.length ? [KozoServerUrl origin:origin] : @"";
  if (!o) return;
  @synchronized(_lock) {
    if (![o isEqualToString:_client.origin]) {
      _invite = @"";
      NSIndexSet *queued = [_answers indexesOfObjectsPassingTest:^BOOL(NSString *answer, NSUInteger index, BOOL *stop) {
        return [answer hasPrefix:@"{\"host\":\"invite\","] || [answer hasPrefix:@"{\"host\":\"invite_elsewhere\","];
      }];
      [_answers removeObjectsAtIndexes:queued];
      [_replica changed];
      [_events stop];
      [_jar clear];
      [self useToken:@""];
    }
    [_client setOrigin:o];
    [_platform keepOrigin:o];
  }
}

- (void)useToken:(NSString *)t {
  NSString *next = [t ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (![next isEqualToString:self.token]) [_replica changed];
  [self keepTokenValue:next];
}

- (void)keepTokenValue:(NSString *)next {
  BOOL forget = NO;
  @synchronized(_lock) {
    _token = next;
    if (!next.length && _keptToken.length) {
      _keptToken = @"";
      forget = YES;
    }
  }
  if (forget) [_platform keepToken:@""];
}

// --- picked files ----------------------------------------------------------------------------------------------------

- (void)upload:(NSString *)targetWs uid:(long long)uid name:(NSString *)name type:(NSString *)type source:(id<KozoSource>)src {
  NSString *ws;
  @synchronized(_lock) {
    ws = targetWs.length ? targetWs : (_pickWorkspace.length ? _pickWorkspace : _workspace);
  }
  NSString *ctype = type.length ? type : @"application/octet-stream";
  [_pool addOperationWithBlock:^{
    KozoResponse *r = ws.length
                          ? [self->_client send:@"PUT"
                                           path:[NSString stringWithFormat:@"%@/assets?name=%@", [KozoPaths workspace:ws], [KozoPaths encode:name]]
                                           body:src
                                    contentType:ctype]
                          : [[KozoResponse alloc] initWithStatus:0 body:[KozoClient offline:@"no workspace is open"]];
    if ([src respondsToSelector:@selector(finished)]) [src finished];
    [self answer:KozoJsonString(@{@"upload" : name, @"ws" : ws, @"uid" : @(uid), @"status" : @(r.status), @"body" : r.text})];
  }];
}

- (void)importFile:(NSString *)targetWs name:(NSString *)name source:(id<KozoSource>)src {
  NSString *ws;
  @synchronized(_lock) {
    ws = targetWs.length ? targetWs : _workspace;
  }
  [_pool addOperationWithBlock:^{
    KozoResponse *r;
    NSError *e = nil;
    NSData *data = [KozoCore readBounded:src most:kImportMax error:&e];
    if ([src respondsToSelector:@selector(finished)]) [src finished];
    if (data) {
      BOOL zip = [name.lowercaseString hasSuffix:@".zip"];
      NSString *body = zip ? KozoJsonString(@{@"data_base64" : [data base64EncodedStringWithOptions:0]})
                           : KozoJsonString(@{@"name" : name, @"content" : KozoText(data)});
      r = ws.length ? [self->_client request:@"POST"
                                        path:[[KozoPaths workspace:ws] stringByAppendingString:zip ? @"/import/zip" : @"/import/markdown"]
                                        body:body]
                    : [[KozoResponse alloc] initWithStatus:0 body:[KozoClient offline:@"no workspace is open"]];
    } else {
      NSString *msg = [@"The file could not be read: " stringByAppendingString:e.localizedDescription ?: @"unreadable"];
      r = [[KozoResponse alloc] initWithStatus:0
                                          body:[KozoJsonString(@{@"code" : @"unreadable", @"message" : msg}) dataUsingEncoding:NSUTF8StringEncoding]];
    }
    [self answer:KozoJsonString(@{@"import" : name, @"status" : @(r.status), @"body" : r.text})];
  }];
}

- (BOOL)handlePicked:(NSString *)targetWs
                 uid:(long long)uid
                name:(NSString *)name
                type:(NSString *)type
              source:(id<KozoSource>)src
          importOnly:(BOOL)importOnly {
  NSString *kind = [KozoCore kindOf:name type:type importOnly:importOnly];
  if (_replica && [targetWs hasPrefix:@"{"]) {
    if (!kind.length) return NO;
    NSString *localKind = [kind isEqualToString:@"upload"] ? @"asset" :
        ([name.pathExtension.lowercaseString isEqualToString:@"zip"] ? @"zip" : @"markdown");
    NSString *response = [_replica picked:KozoJsonParse(targetWs) kind:localKind name:name type:type ?: @"" source:src];
    if (response) [self answer:response];
    return response != nil;
  }

  if ([kind isEqualToString:@"upload"]) {
    [self upload:targetWs uid:uid name:name type:type source:src];
    return YES;
  }
  if ([kind isEqualToString:@"import"]) {
    [self importFile:targetWs name:name source:src];
    return YES;
  }
  if ([src respondsToSelector:@selector(finished)]) [src finished];
  return NO;
}

+ (NSString *)kindOf:(NSString *)name type:(NSString *)type importOnly:(BOOL)importOnly {
  NSString *n = name.lowercaseString, *t = type.lowercaseString ?: @"";
  if ([n hasSuffix:@".zip"] || [n hasSuffix:@".md"] || [n hasSuffix:@".markdown"]) return @"import";
  if (importOnly) return @"";
  static NSRegularExpression *media;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    media = [NSRegularExpression regularExpressionWithPattern:@"\\.(png|jpe?g|gif|webp|avif|svg|mp4|m4v|mov|webm)$" options:0 error:NULL];
  });
  if ([t hasPrefix:@"image/"] || [t hasPrefix:@"video/"] || [media firstMatchInString:n options:0 range:NSMakeRange(0, n.length)]) {
    return @"upload";
  }
  return @"";
}

+ (NSString *)fileName:(NSString *)name {
  NSString *safe = [[name stringByReplacingOccurrencesOfString:@"/" withString:@"-"] stringByReplacingOccurrencesOfString:@":" withString:@"-"];
  safe = [safe stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (![safe stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]].length) return @"export";
  return safe;
}

+ (NSData *)readBounded:(id<KozoSource>)src most:(long long)most error:(NSError **)error {
  NSError *(^tooLarge)(void) = ^{
    return [NSError errorWithDomain:@"kozo"
                               code:2
                           userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"larger than %lld MB", most >> 20]}];
  };
  if ([src length] > most) {
    if (error) *error = tooLarge();
    return nil;
  }
  NSInputStream *in = [src open:error];
  if (!in) return nil;
  [in open];
  NSMutableData *out = [NSMutableData new];
  uint8_t buf[64 * 1024];
  for (;;) {
    NSInteger n = [in read:buf maxLength:sizeof buf];
    if (n < 0) {
      if (error) *error = in.streamError;
      [in close];
      return nil;
    }
    if (n == 0) break;
    [out appendBytes:buf length:(NSUInteger)n];
    if ((long long)out.length > most) {
      if (error) *error = tooLarge();
      [in close];
      return nil;
    }
  }
  [in close];
  return out;
}

// --- a video's bytes -------------------------------------------------------------------------------------------------

/// `rid \n at \n length \n url`: that many bytes (0: to the end) from `at` of the video at `url`, handed on as they come.
- (void)mediaRead:(NSString *)arg {
  NSArray<NSString *> *f = [arg componentsSeparatedByString:@"\n"];
  if (f.count < 4) return;
  long long rid = f[0].longLongValue, at = MAX(0, f[1].longLongValue), len = MAX(0, f[2].longLongValue);
  NSString *url = [[f subarrayWithRange:NSMakeRange(3, f.count - 3)] componentsJoinedByString:@"\n"];
  NSMutableDictionary *read = [NSMutableDictionary dictionaryWithDictionary:@{@"stopped" : @NO}];
  NSString * (^mediaPath)(NSString *);
  @synchronized(_lock) {
    _reads[@(rid)] = read;
    mediaPath = _mediaPath;
  }
  [_media addOperationWithBlock:^{
    [self readVideo:rid at:at length:len url:url path:mediaPath ? mediaPath(url) : nil read:read];
    @synchronized(self->_lock) {
      [self->_reads removeObjectForKey:@(rid)];
    }
  }];
}

- (BOOL)stopped:(NSMutableDictionary *)read {
  @synchronized(_lock) {
    return [read[@"stopped"] boolValue];
  }
}

- (void)readVideo:(long long)rid at:(long long)at length:(long long)len url:(NSString *)url path:(NSString *)path read:(NSMutableDictionary *)read {
  if ([self stopped:read]) return;
  NSDictionary *range = @{@"Range" : len > 0 ? [NSString stringWithFormat:@"bytes=%lld-%lld", at, at + len - 1]
                                              : [NSString stringWithFormat:@"bytes=%lld-", at]};
  KozoStream *s = path ? [_client open:path headers:range readTimeoutMs:KozoClient.readTimeoutMs error:NULL]
                       : [KozoClient openURL:url headers:range error:NULL];
  if (!s) {
    [_platform mediaRead:rid data:[NSData data] total:-2 more:NO];
    return;
  }
  @synchronized(_lock) {
    if ([read[@"stopped"] boolValue]) {
      [s close];
      return;
    }
    read[@"stream"] = s;
  }
  int status = s.status;
  double total = -1;
  NSString *cr = [s header:@"Content-Range"];
  NSRange slash = [cr rangeOfString:@"/"];
  if (cr && slash.location != NSNotFound) {
    NSString *t = [[cr substringFromIndex:slash.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (![t isEqualToString:@"*"] && t.length) total = t.doubleValue;  // ("*": not known)
  } else if (status == 200) {
    NSString *cl = [s header:@"Content-Length"];
    if (cl.length) total = cl.doubleValue;
  }
  if (status != 200 && status != 206) {
    [s close];
    [_platform mediaRead:rid data:[NSData data] total:-2 more:NO];
    return;
  }
  long long skip = status == 200 ? at : 0;  // (a server that sent all of it: what is before `at` let go of)
  long long left = len > 0 ? len : LLONG_MAX;
  while (left > 0 && ![self stopped:read]) {
    NSData *d = [s read:(NSUInteger)MIN((long long)kMediaPiece, skip > 0 ? skip : left)];
    if (!d) break;
    if (skip > 0) {
      skip -= (long long)d.length;
      continue;
    }
    left -= (long long)d.length;
    [_platform mediaRead:rid data:d total:total more:YES];
  }
  BOOL broke = s.failed;
  [s close];
  if (![self stopped:read]) [_platform mediaRead:rid data:[NSData data] total:broke ? -2 : total more:NO];
}

- (void)mediaStop:(long long)rid {
  KozoStream *s;
  @synchronized(_lock) {
    NSMutableDictionary *read = _reads[@(rid)];
    read[@"stopped"] = @YES;
    s = read[@"stream"];
    [_reads removeObjectForKey:@(rid)];
  }
  [s close];
}

- (void)close {
  [_events stop];
  [_pool cancelAllOperations];
  [_media cancelAllOperations];
  [_client close];
}

@end
