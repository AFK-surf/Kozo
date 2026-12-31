#import "KozoMediaProxy.h"

#import <Security/Security.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/stat.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#import "KozoReplica.h"

static BOOL send_text(int fd, NSString *s);
static NSString *read_line(int fd);

@implementation KozoMediaProxy {
  KozoReplica *_replica;
  NSString *_secret;
  int _fd;        // the listening socket (-1: none: being opened again)
  int _wake[2];   // self-pipe to interrupt poll() cleanly before closing _fd
  long _gen;      // moves on each time it is opened again
  int _port;
  long _reopens;
  NSOperationQueue *_pool;
  volatile BOOL _closed;
}

/// A socket listening on 127.0.0.1:`port` (0: one of the system's choosing), or -1 (`errno` says why).
static int listen_on(int port, int *bound) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
  // (the same port again at once after the system took the last one back: root's URL names it)
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);  // 127.0.0.1 itself, as root's URL names it
  socklen_t alen = sizeof a;
  if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 || listen(fd, 50) != 0 || getsockname(fd, (struct sockaddr *)&a, &alen) != 0) {
    int e = errno;
    close(fd);
    errno = e;
    return -1;
  }
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  if (bound) *bound = ntohs(a.sin_port);
  return fd;
}

- (instancetype)initWithReplica:(KozoReplica *)replica error:(NSError **)error {
  if (!(self = [super init])) return nil;
  _replica = replica;
  _wake[0] = _wake[1] = -1;
  if (pipe(_wake) != 0) {
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return nil;
  }
  for (int i = 0; i < 2; i++) {
    fcntl(_wake[i], F_SETFD, FD_CLOEXEC);
    int fl = fcntl(_wake[i], F_GETFL, 0);
    if (fl >= 0) fcntl(_wake[i], F_SETFL, fl | O_NONBLOCK);
  }
  uint8_t r[16];
  if (SecRandomCopyBytes(kSecRandomDefault, sizeof r, r) != errSecSuccess) {
    if (error) *error = [NSError errorWithDomain:@"kozo.media" code:1 userInfo:@{NSLocalizedDescriptionKey : @"no random bytes"}];
    return nil;
  }
  NSMutableString *hex = [NSMutableString new];
  for (size_t i = 0; i < sizeof r; i++) [hex appendFormat:@"%02x", r[i]];
  _secret = hex;
  _fd = listen_on(0, &_port);
  if (_fd < 0) {
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return nil;
  }
  _pool = [NSOperationQueue new];
  _pool.maxConcurrentOperationCount = 6;
  _pool.name = @"kozo-media";
  NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(accept) object:nil];
  t.name = @"kozo-media-accept";
  [t start];
  return self;
}

- (void)dealloc {
  if (_wake[0] >= 0) close(_wake[0]);
  if (_wake[1] >= 0) close(_wake[1]);
}

- (void)wakeAccept {
  if (_wake[1] >= 0) {
    uint8_t b = 1;
    ssize_t ignored = write(_wake[1], &b, 1);
    (void)ignored;
  }
}

- (NSString *)root {
  return [NSString stringWithFormat:@"http://127.0.0.1:%d/%@/media", _port, _secret];
}

- (long)reopens {
  @synchronized(self) {
    return _reopens;
  }
}

/// The listening socket let go of and opened again on the same port (an app the system suspended may find it taken
/// back): YES once it listens. The accept thread moves to the new one.
- (BOOL)reopen {
  @synchronized(self) {
    if (_closed) return NO;
    if (_fd >= 0) {
      shutdown(_fd, SHUT_RDWR);
      close(_fd);
      _fd = -1;
    }
    _gen++;
    [self wakeAccept];
    // Wait briefly if the accept thread is closing its dup()'d copy of the old listening socket.
    for (int tries = 0; tries < 25; tries++) {
      _fd = listen_on(_port, NULL);
      if (_fd >= 0 || errno != EADDRINUSE) break;
      usleep(5000);
    }
    if (_fd < 0) return NO;
    _reopens++;
    [self wakeAccept];
    return YES;
  }
}

- (BOOL)listening {
  @synchronized(self) {
    if (_closed || _fd < 0) return NO;
  }
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return NO;
  struct timeval tv = {.tv_sec = 1};
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons((uint16_t)_port)};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  BOOL ok = NO;
  if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0) {
    NSString *probe = [NSString stringWithFormat:@"HEAD /%@/media/_kozo_ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", _secret];
    if (send_text(fd, probe)) {
      NSString *status = read_line(fd);
      ok = status && [status containsString:@" 204 "];
    }
  }
  close(fd);
  return ok;
}

- (BOOL)ensureListening {
  if (_closed) return NO;
  return [self listening] || [self reopen];
}

- (void)dropListenerForTesting {
  @synchronized(self) {
    if (_fd >= 0) {
      shutdown(_fd, SHUT_RDWR);
      close(_fd);
      _fd = -1;
    }
    [self wakeAccept];
  }
}

- (void)close {
  @synchronized(self) {
    _closed = YES;
    if (_fd >= 0) {
      shutdown(_fd, SHUT_RDWR);
      close(_fd);
      _fd = -1;
    }
    [self wakeAccept];
  }
  [_pool cancelAllOperations];
}

- (void)accept {
  useconds_t backoff = 100000;
  while (!_closed) {
    int fd = -1;
    long gen;
    @synchronized(self) {
      if (_fd >= 0) fd = dup(_fd);
      gen = _gen;
    }
    if (fd < 0) {
      // (none: opened again, a little later each time it cannot be)
      struct pollfd wp = {.fd = _wake[0], .events = POLLIN};
      if (poll(&wp, 1, (int)(backoff / 1000)) > 0 && (wp.revents & POLLIN)) {
        uint8_t drain[64];
        while (read(_wake[0], drain, sizeof drain) > 0) {}
        if (_closed) return;
        continue;
      }
      backoff = MIN(backoff * 2, 2000000);
      BOOL still;
      @synchronized(self) {
        still = _fd < 0 && _gen == gen;
      }
      if (still) [self reopen];  // (unless someone opened it again meanwhile)
      continue;
    }
    struct pollfd pfds[2] = {
      {.fd = fd, .events = POLLIN},
      {.fd = _wake[0], .events = POLLIN},
    };
    int pr = poll(pfds, 2, -1);
    if (pr < 0) {
      int pe = errno;
      close(fd);
      if (pe == EINTR) continue;
      if (_closed) return;
      continue;
    }
    if (pfds[1].revents & POLLIN) {
      uint8_t drain[64];
      while (read(_wake[0], drain, sizeof drain) > 0) {}
      close(fd);
      if (_closed) return;
      continue;
    }
    if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
      close(fd);
      if (_closed) return;
      BOOL moved;
      @synchronized(self) {
        moved = _gen != gen;
      }
      if (moved) continue;
      usleep(backoff);
      backoff = MIN(backoff * 2, 2000000);
      @synchronized(self) {
        moved = _gen != gen;
      }
      if (!moved) [self reopen];
      continue;
    }
    int c = accept(fd, NULL, NULL);
    int acceptErr = errno;
    close(fd);
    if (c < 0) {
      if (_closed) return;
      if (acceptErr == EINTR || acceptErr == ECONNABORTED) continue;
      if (acceptErr == EAGAIN || acceptErr == EWOULDBLOCK) {
        usleep(1000);
        continue;
      }
      BOOL moved;
      @synchronized(self) {
        moved = _gen != gen;
      }
      if (moved) continue;  // (opened again already: the new one taken)
      // The socket is gone (the system took it back while the app was suspended): opened again on the same port.
      usleep(backoff);
      backoff = MIN(backoff * 2, 2000000);
      @synchronized(self) {
        moved = _gen != gen;
      }
      if (!moved) [self reopen];
      continue;
    }
    backoff = 100000;
    int fl = fcntl(c, F_GETFL, 0);
    if (fl >= 0 && (fl & O_NONBLOCK)) fcntl(c, F_SETFL, fl & ~O_NONBLOCK);
    int one = 1;
    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct timeval tv = {.tv_sec = 30};
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    [_pool addOperationWithBlock:^{
      [self serve:c];
      close(c);
    }];
  }
}

static BOOL send_all(int fd, const void *p, size_t n) {
  const uint8_t *b = p;
  while (n > 0) {
    ssize_t k = send(fd, b, n, 0);
    if (k < 0 && errno == EINTR) continue;
    if (k <= 0) return NO;
    b += k;
    n -= (size_t)k;
  }
  return YES;
}

static BOOL send_text(int fd, NSString *s) {
  NSData *d = [s dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:YES];
  return send_all(fd, d.bytes, d.length);
}

static void answer(int fd, int status, NSString *reason) {
  send_text(fd, [NSString stringWithFormat:@"HTTP/1.1 %d %@\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status, reason]);
}

/// One line of the request, its \r\n let go of; nil where the reader went away or it is too long.
static NSString *read_line(int fd) {
  NSMutableData *b = [NSMutableData new];
  for (;;) {
    uint8_t c;
    ssize_t n = recv(fd, &c, 1, 0);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return b.length ? [[NSString alloc] initWithData:b encoding:NSISOLatin1StringEncoding] : nil;
    if (c == '\n') break;
    if (c != '\r') [b appendBytes:&c length:1];
    if (b.length > 8192) return nil;
  }
  return [[NSString alloc] initWithData:b encoding:NSISOLatin1StringEncoding];
}

- (void)serveLocal:(int)fd token:(NSString *)token method:(NSString *)method range:(NSString *)range {
  NSDictionary *media = [_replica media:token];
  if (!media) {
    answer(fd, 404, @"Not Found");
    return;
  }
  int file = open([media[@"path"] fileSystemRepresentation], O_RDONLY | O_CLOEXEC);
  if (file < 0) {
    answer(fd, 404, @"Not Found");
    return;
  }
  struct stat st;
  if (fstat(file, &st) != 0 || !S_ISREG(st.st_mode)) {
    close(file);
    answer(fd, 404, @"Not Found");
    return;
  }
  long long size = st.st_size, first = 0, end = size - 1;
  if (range) {
    BOOL valid = [range rangeOfString:@"^bytes=[0-9]*-[0-9]*$" options:NSRegularExpressionSearch].location != NSNotFound;
    if (valid) {
      NSArray<NSString *> *bounds = [[range substringFromIndex:6] componentsSeparatedByString:@"-"];
      if (bounds[0].length) {
        first = bounds[0].longLongValue;
        if (bounds[1].length) end = MIN(end, bounds[1].longLongValue);
      } else {
        valid = bounds[1].length > 0;
        first = MAX(0, size - bounds[1].longLongValue);
      }
      valid = valid && first <= end;
    }
    if (!valid) {
      close(file);
      send_text(fd, [NSString stringWithFormat:@"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */%lld\r\n"
        "Content-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", size]);
      return;
    }
  }
  long long left = end - first + 1;
  NSString *status = range ? [NSString stringWithFormat:@"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes %lld-%lld/%lld\r\n",
                              first, end, size] : @"HTTP/1.1 200 OK\r\n";
  NSString *head = [NSString stringWithFormat:@"%@Content-Type: %@\r\nContent-Length: %lld\r\n"
    "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", status, media[@"mime"], left];
  if ([_replica media:token] && send_text(fd, head) && [method isEqualToString:@"GET"] && lseek(file, first, SEEK_SET) >= 0) {
    uint8_t bytes[64 * 1024];
    while (left > 0 && [_replica media:token]) {
      ssize_t n = read(file, bytes, (size_t)MIN(left, (long long)sizeof bytes));
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0 || !send_all(fd, bytes, (size_t)n)) break;
      left -= n;
    }
  }
  close(file);
}

- (void)serve:(int)fd {
  @autoreleasepool {
    NSString *request = read_line(fd);
    if (!request) return;
    NSMutableDictionary<NSString *, NSString *> *heads = [NSMutableDictionary new];
    int headerCount = 0;
    for (NSString *h; (h = read_line(fd)) && h.length;) {
      if (++headerCount > 64) {
        answer(fd, 431, @"Request Header Fields Too Large");
        return;
      }
      NSRange colon = [h rangeOfString:@":"];
      if (colon.location != NSNotFound && colon.location > 0) {
        NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
        heads[[[h substringToIndex:colon.location] stringByTrimmingCharactersInSet:ws].lowercaseString] =
            [[h substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:ws];
      }
    }
    NSArray<NSString *> *parts = [request componentsSeparatedByString:@" "];
    if (parts.count < 2 || !([parts[0] isEqualToString:@"GET"] || [parts[0] isEqualToString:@"HEAD"])) {
      answer(fd, 405, @"Method Not Allowed");
      return;
    }
    NSString *prefix = [NSString stringWithFormat:@"/%@/media/", _secret];
    NSString *resource = [parts[1] hasPrefix:prefix] ? [KozoMediaProxy decode:[parts[1] substringFromIndex:prefix.length]] : @"";
    if ([resource isEqualToString:@"_kozo_ping"]) {
      answer(fd, 204, @"No Content");
      return;
    }
    NSString *local = @"_kozo_local_media/";
    if ([resource hasPrefix:local]) {
      [self serveLocal:fd token:[resource substringFromIndex:local.length] method:parts[0] range:heads[@"range"]];
    } else {
      answer(fd, 404, @"Not Found");
    }
  }
}

+ (NSString *)decode:(NSString *)s {
  NSRange q = [s rangeOfString:@"?"];
  if (q.location != NSNotFound) s = [s substringToIndex:q.location];
  NSMutableData *b = [NSMutableData new];
  for (NSUInteger i = 0; i < s.length; i++) {
    unichar c = [s characterAtIndex:i];
    if (c == '%' && i + 2 < s.length) {
      unsigned v = 0;
      NSString *hex = [s substringWithRange:NSMakeRange(i + 1, 2)];
      NSScanner *sc = [NSScanner scannerWithString:hex];
      if ([hex rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet]].location ==
              NSNotFound &&
          [sc scanHexInt:&v]) {
        uint8_t byte = (uint8_t)v;
        [b appendBytes:&byte length:1];
        i += 2;
        continue;
      }
    }
    NSString *one = [s substringWithRange:[s rangeOfComposedCharacterSequenceAtIndex:i]];
    i += one.length - 1;
    [b appendData:[one dataUsingEncoding:NSUTF8StringEncoding]];
  }
  return [[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding] ?: @"";
}

@end
