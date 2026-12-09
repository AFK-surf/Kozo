#import "KozoLoginController.h"

#import <WebKit/WebKit.h>

@interface KozoLoginController () <WKNavigationDelegate>
@end

@implementation KozoLoginController {
  NSURL *_url;
  NSString *_origin;
  WKWebView *_web;
  BOOL _done;
  void (^_signedIn)(NSArray<NSArray<NSString *> *> *);
}

static NSString *origin_of(NSURL *u) {
  if (!u.scheme.length || !u.host.length) return nil;
  NSString *host = [u.host containsString:@":"] ? [NSString stringWithFormat:@"[%@]", u.host] : u.host;
  return u.port ? [NSString stringWithFormat:@"%@://%@:%@", u.scheme.lowercaseString, host.lowercaseString, u.port]
                : [NSString stringWithFormat:@"%@://%@", u.scheme.lowercaseString, host.lowercaseString];
}

- (instancetype)initWithURL:(NSString *)url signedIn:(void (^)(NSArray<NSArray<NSString *> *> *))signedIn {
  NSURL *u = [NSURL URLWithString:url];
  NSString *origin = u ? origin_of(u) : nil;
  if (!origin) return nil;
  if ((self = [super initWithNibName:nil bundle:nil])) {
    _url = u;
    _origin = origin;
    _signedIn = [signedIn copy];
  }
  return self;
}

+ (BOOL)isBack:(NSURL *)u origin:(NSString *)origin {
  if (!u || ![origin_of(u) isEqualToString:origin]) return NO;
  NSString *path = u.path;
  if (path.length && ![path isEqualToString:@"/"]) return NO;
  for (NSURLQueryItem *q in [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO].queryItems) {
    if ([q.name isEqualToString:@"kozo_app"]) return [q.value isEqualToString:@"signed_in"];
  }
  return NO;
}

+ (BOOL)domain:(NSString *)domain matches:(NSString *)host {
  NSString *d = domain.lowercaseString, *h = host.lowercaseString;
  if ([d hasPrefix:@"."]) d = [d substringFromIndex:1];
  return [h isEqualToString:d] || [h hasSuffix:[@"." stringByAppendingString:d]];
}

- (void)loadView {
  WKWebViewConfiguration *c = [WKWebViewConfiguration new];
  // (its own store, in memory: the sign-in's cookies never reach the system's or another screen's)
  c.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  _web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:c];
  _web.navigationDelegate = self;
  self.view = _web;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = _url.host;
  self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                                                        target:self
                                                                                        action:@selector(cancel)];
  [_web loadRequest:[NSURLRequest requestWithURL:_url]];
}

- (void)cancel {
  _done = YES;
  [self forget:^{
  }];
  [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
  if (!_done && action.targetFrame.isMainFrame != NO && [KozoLoginController isBack:action.request.URL origin:_origin]) {
    decisionHandler(WKNavigationActionPolicyCancel);
    [self back];
    return;
  }
  decisionHandler(WKNavigationActionPolicyAllow);
}

/// The app's page on its server after the sign-in: the session taken, and this screen closed.
- (void)back {
  _done = YES;
  NSString *host = _url.host;
  WKHTTPCookieStore *store = _web.configuration.websiteDataStore.httpCookieStore;
  [store getAllCookies:^(NSArray<NSHTTPCookie *> *all) {
    NSMutableArray<NSArray<NSString *> *> *cookies = [NSMutableArray new];
    for (NSHTTPCookie *c in all) {
      if (![KozoLoginController domain:c.domain matches:host]) continue;
      if (c.expiresDate && c.expiresDate.timeIntervalSinceNow <= 0) continue;  // (one the server ended: not taken)
      // each at the path the server set it at: kozo_access at /, kozo_refresh at /auth alone
      [cookies addObject:@[ c.name, c.value, c.path.length ? c.path : @"/" ]];
    }
    [self forget:^{
      if (cookies.count) self->_signedIn(cookies);
      [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
    }];
  }];
}

/// Nothing of the sign-in left in the web view's store.
- (void)forget:(void (^)(void))then {
  [_web.configuration.websiteDataStore removeDataOfTypes:WKWebsiteDataStore.allWebsiteDataTypes
                                           modifiedSince:NSDate.distantPast
                                       completionHandler:then];
}

@end
