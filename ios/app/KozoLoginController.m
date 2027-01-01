#import "KozoLoginController.h"
#import "KozoCookieJar.h"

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

static BOOL web_scheme(NSURL *url) {
  NSString *scheme = url.scheme.lowercaseString;
  return [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
}

static NSString *origin_of(NSURL *u) {
  if (!web_scheme(u) || !u.host.length) return nil;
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
  BOOL aboutSubframe = action.targetFrame && !action.targetFrame.isMainFrame &&
      [action.request.URL.scheme.lowercaseString isEqualToString:@"about"];
  if (!web_scheme(action.request.URL) && !aboutSubframe) {
    decisionHandler(WKNavigationActionPolicyCancel);
    return;
  }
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
  WKHTTPCookieStore *store = _web.configuration.websiteDataStore.httpCookieStore;
  [store getAllCookies:^(NSArray<NSHTTPCookie *> *all) {
    int64_t now = (int64_t)(NSDate.date.timeIntervalSince1970 * 1000.0);
    NSArray *cookies = [KozoCookieJar loginCookies:all forURL:self->_url now:now];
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
