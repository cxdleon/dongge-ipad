/*
 * 影视仓 iOS (iPadOS 13) — WKWebView host + native system player.
 *
 * Playback has two paths:
 *   1) Native  : AVPlayerViewController (the iPad system player) — preferred.
 *                AVURLAsset carries User-Agent / Referer, so sources that
 *                require headers still play. 2x via player.rate.
 *   2) HTML5   : <video> inside WKWebView — fallback / desktop preview.
 *
 * UI is served over loopback http://127.0.0.1:PORT because a file:// page
 * cannot reliably load remote HLS media.
 */
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonCrypto.h>

#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>

static NSString *TBMediaUA(void) {
    return @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
           @"(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
}

/* 播放前 DNS 预检：若服务端仍返回无 DNS 记录的占位域名
 * （如 https://app.wanglaoshi.xn--fiqs8s/hls/index.m3u8），
 * 直接交给 AVPlayer 只会弹系统「未能找到使用指定主机名的服务器」。
 * v6 已通过每台设备独立注册消除该占位域名的根因，此处仅作兜底。 */
static BOOL TBHostResolvable(NSString *urlString) {
    NSURL *u = [NSURL URLWithString:urlString];
    NSString *host = u.host;
    if (!host.length) return NO;
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    int err = getaddrinfo([host UTF8String], NULL, &hints, &res);
    if (err != 0) {
        NSLog(@"[TVDB] DNS unresolved: %@ (%s)", host, gai_strerror(err));
        return NO;
    }
    freeaddrinfo(res);
    return YES;
}

static NSString *TBJSQuote(NSString *s) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:(s ?: @"")
                                                options:NSJSONWritingFragmentsAllowed
                                                  error:NULL];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"\"\"";
}

/* 接口返回不一定是 UTF-8：XML 源常见 GBK/GB2312。先按 Content-Type 的
 * charset 解码，没有就依次试 UTF-8 → GB18030 → Latin1（兜底不返回空串）。 */
static NSString *TBDecodeBody(NSData *data, NSURLResponse *resp) {
    if (!data.length) return @"";
    NSString *charset = @"";
    NSString *ctype = @"";
    if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
        NSString *ct = ((NSHTTPURLResponse *)resp).allHeaderFields[@"Content-Type"];
        if ([ct isKindOfClass:[NSString class]]) {
            ctype = ct.lowercaseString;
            NSRange r = [ct rangeOfString:@"charset=" options:NSCaseInsensitiveSearch];
            if (r.location != NSNotFound) {
                charset = [[ct substringFromIndex:r.location + r.length]
                           stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                charset = [charset stringByTrimmingCharactersInSet:
                           [NSCharacterSet characterSetWithCharactersInString:@"\"';"]];
                charset = charset.lowercaseString;
            }
        }
    }
    /* 图片/二进制响应（例如「图片配置」）逐字节按 Latin1 传给 JS，
     * 让 JS 端自己解 base64；不能走 UTF-8/GBK 解码，否则字节会被破坏。 */
    BOOL textual = (ctype.length == 0) ||
                   [ctype rangeOfString:@"text/"].location != NSNotFound ||
                   [ctype rangeOfString:@"json"].location != NSNotFound ||
                   [ctype rangeOfString:@"xml"].location != NSNotFound ||
                   [ctype rangeOfString:@"javascript"].location != NSNotFound ||
                   [ctype rangeOfString:@"html"].location != NSNotFound;
    if (!textual && ctype.length) {
        return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    }
    NSStringEncoding enc = NSUTF8StringEncoding;
    if ([charset hasPrefix:@"gb"]) {
        enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    } else if ([charset isEqualToString:@"big5"]) {
        enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingBig5);
    }
    NSString *s = [[NSString alloc] initWithData:data encoding:enc];
    if (s) return s;
    s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (s) return s;
    s = [[NSString alloc] initWithData:data
                              encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
    if (s) return s;
    return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
}

static NSString *TBMimeFor(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"html"] || [ext isEqualToString:@"htm"]) return @"text/html; charset=utf-8";
    if ([ext isEqualToString:@"js"])   return @"application/javascript; charset=utf-8";
    if ([ext isEqualToString:@"css"])  return @"text/css; charset=utf-8";
    if ([ext isEqualToString:@"json"]) return @"application/json; charset=utf-8";
    if ([ext isEqualToString:@"png"])  return @"image/png";
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) return @"image/jpeg";
    if ([ext isEqualToString:@"svg"])  return @"image/svg+xml";
    if ([ext isEqualToString:@"woff2"]) return @"font/woff2";
    if ([ext isEqualToString:@"otf"])    return @"font/otf";
    if ([ext isEqualToString:@"ttf"])    return @"font/ttf";
    if ([ext isEqualToString:@"webp"])   return @"image/webp";
    return @"application/octet-stream";
}

#pragma mark - Loopback HTTP server

@interface TBHttpServer : NSObject
@property (nonatomic, readonly) NSInteger port;
@property (nonatomic, readonly) BOOL running;
+ (instancetype)shared;
- (BOOL)start;
@end

@implementation TBHttpServer {
    int _listenFd;
    NSInteger _port;
    BOOL _running;
}

+ (instancetype)shared {
    static TBHttpServer *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[TBHttpServer alloc] init]; });
    return s;
}

- (NSInteger)port { return _port; }
- (BOOL)running { return _running; }

- (BOOL)start {
    if (_running) return YES;

    _listenFd = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFd < 0) return NO;

    int on = 1;
    setsockopt(_listenFd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = 0;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(_listenFd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        NSLog(@"[TVDB] bind failed errno=%d", errno);
        close(_listenFd); _listenFd = -1; return NO;
    }
    if (listen(_listenFd, 64) != 0) {
        NSLog(@"[TVDB] listen failed errno=%d", errno);
        close(_listenFd); _listenFd = -1; return NO;
    }

    struct sockaddr_in got;
    socklen_t glen = sizeof(got);
    if (getsockname(_listenFd, (struct sockaddr *)&got, &glen) != 0) {
        close(_listenFd); _listenFd = -1; return NO;
    }
    _port = (NSInteger)ntohs(got.sin_port);
    _running = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self acceptLoop];
    });

    NSLog(@"[TVDB] local http server 127.0.0.1:%ld", (long)_port);
    return YES;
}

- (void)acceptLoop {
    while (_running) {
        struct sockaddr_in cli;
        socklen_t cl = sizeof(cli);
        int c = accept(_listenFd, (struct sockaddr *)&cli, &cl);
        if (c < 0) {
            if (errno == EINTR) continue;
            break;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self handleClient:c];
        });
    }
}

- (void)handleClient:(int)fd {
    @autoreleasepool {
        struct timeval tv;
        tv.tv_sec = 6; tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        char buf[8192];
        ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
        if (n <= 0) { close(fd); return; }
        buf[n] = 0;

        NSString *reqLine = [[NSString stringWithUTF8String:buf]
                             componentsSeparatedByString:@"\r\n"].firstObject;
        NSArray *parts = [reqLine componentsSeparatedByString:@" "];
        NSString *path = (parts.count >= 2) ? parts[1] : @"/";

        NSRange qr = [path rangeOfString:@"?"];
        if (qr.location != NSNotFound) path = [path substringToIndex:qr.location];
        path = [path stringByRemovingPercentEncoding] ?: path;

        if ([path isEqualToString:@"/"] || path.length == 0) path = @"/index.html";

        NSString *rel = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
        if ([rel containsString:@".."]) rel = @"__forbidden__";

        NSString *webRoot = [[[NSBundle mainBundle] bundleURL]
                             URLByAppendingPathComponent:@"web"].path;
        NSString *filePath = [webRoot stringByAppendingPathComponent:rel];

        NSData *body = [NSData dataWithContentsOfFile:filePath];
        NSMutableString *hdr = [NSMutableString string];

        if (body.length) {
            [hdr appendString:@"HTTP/1.1 200 OK\r\n"];
            [hdr appendFormat:@"Content-Type: %@\r\n", TBMimeFor(filePath)];
            [hdr appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
        } else {
            body = [@"not found" dataUsingEncoding:NSUTF8StringEncoding];
            [hdr appendString:@"HTTP/1.1 404 Not Found\r\n"];
            [hdr appendString:@"Content-Type: text/plain; charset=utf-8\r\n"];
            [hdr appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
        }
        [hdr appendString:@"Access-Control-Allow-Origin: *\r\n"];
        [hdr appendString:@"Cache-Control: no-cache, no-store\r\n"];
        [hdr appendString:@"Connection: close\r\n\r\n"];

        NSMutableData *out = [[hdr dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        [out appendData:body];

        const uint8_t *p = out.bytes;
        size_t left = out.length;
        while (left > 0) {
            ssize_t w = write(fd, p, left);
            if (w <= 0) break;
            p += w; left -= (size_t)w;
        }
        close(fd);
    }
}

@end

#pragma mark - Native system player

/* AVPlayerViewController 自带「完成」按钮；用户在播放器里点关闭时
 * 我们收不到任何回调，所以用子类拦 viewDidDisappear 把状态同步回 JS。 */
@interface TBPlayerVC : AVPlayerViewController
@property (nonatomic, copy) void (^onUserClose)(void);
@end

@implementation TBPlayerVC {
    BOOL _closed;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (_closed) return;
    if (self.presentingViewController == nil) {
        _closed = YES;
        if (self.onUserClose) self.onUserClose();
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _closed = NO;
}

@end

/*
 * Wraps AVPlayerViewController (the iPad system player).
 * Deliberately avoids KVO: status is polled once after a short delay, which
 * cannot crash if the item is deallocated mid-flight.
 */
@interface TBPlayer : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) TBPlayerVC *vc;
@property (nonatomic, copy) void (^onError)(NSString *msg);
@property (nonatomic, copy) void (^onEnded)(void);
@property (nonatomic, copy) void (^onClosed)(void);
@property (nonatomic, copy) void (^onRate)(float rate, BOOL canFastForward);
@property (nonatomic, assign) BOOL presented;
@property (nonatomic, assign) BOOL suppressClose;
@end

@implementation TBPlayer

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_player) {
        [_player pause];
        [_player replaceCurrentItemWithPlayerItem:nil];
    }
}

- (void)playURL:(NSString *)urlString
        referer:(NSString *)referer
     userAgent:(NSString *)ua
          rate:(float)rate
        title:(NSString *)title
         from:(UIViewController *)host {

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (self.onError) self.onError(@"播放地址无效");
        return;
    }

    /* Build asset with HTTP headers — this is why native beats <video>. */
    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
    NSMutableDictionary *hdrs = [NSMutableDictionary dictionary];
    hdrs[@"User-Agent"] = (ua.length ? ua : TBMediaUA());
    if (referer.length) hdrs[@"Referer"] = referer;
    /* Private-but-stable key understood by AVURLAsset. */
    opts[@"AVURLAssetHTTPHeaderFieldsKey"] = hdrs;
    opts[@"AVURLAssetAllowsCellularAccessKey"] = @YES;

    AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:url options:opts];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];

    if (!self.player) {
        self.player = [[AVPlayer alloc] init];
    } else {
        [self.player pause];
    }
    [self.player replaceCurrentItemWithPlayerItem:item];

    if (!self.vc) {
        self.vc = [[TBPlayerVC alloc] init];
        self.vc.showsPlaybackControls = YES;
        if (@available(iOS 9.0, *)) {
            self.vc.allowsPictureInPicturePlayback = NO;
        }
        __weak typeof(self) ws = self;
        self.vc.onUserClose = ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            if (ss.suppressClose) { ss.suppressClose = NO; return; }
            ss.presented = NO;
            [ss.player pause];
            NSLog(@"[TVDB] native player closed by user");
            if (ss.onClosed) ss.onClosed();
        };
    }
    self.vc.player = self.player;

    /* 媒体播放必须走 playback 通道，否则 iPad 侧边静音开关会吃掉声音 */
    @try {
        AVAudioSession *as = [AVAudioSession sharedInstance];
        [as setCategory:AVAudioSessionCategoryPlayback error:nil];
        [as setActive:YES error:nil];
    } @catch (NSException *e) {
        NSLog(@"[TVDB] audio session: %@", e.reason);
    }

    /* iPad requires fullscreen presentation for AVPlayerViewController. */
    self.vc.modalPresentationStyle = UIModalPresentationFullScreen;

    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(itemEnded:)
        name:AVPlayerItemDidPlayToEndTimeNotification
        object:item];

    [self.player play];
    if (rate > 0.01f && rate != 1.0f) {
        self.player.rate = rate;
    }

    if (!self.presented) {
        self.presented = YES;
        [host presentViewController:self.vc animated:YES completion:^{
            NSLog(@"[TVDB] native player presented rate=%.1f", (double)self.player.rate);
        }];
    }

    /* 倍速要「重新按一遍」：HLS 起播时会把自己的 rate 重置为 1.0/0，
     * 而 iOS 13 没有 defaultRate，只能延时补两次。
     * 只在「还没真正开始播」（进度 < 0.6s）时才补，避免把用户手动暂停的
     * 播放器又拉起来。 */
    void (^reapply)(double) = ^(double delay) {
        __weak typeof(self) ws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss || !ss.presented) return;
            AVPlayerItem *cur = ss.player.currentItem;
            if (!cur) return;

            if (cur.status == AVPlayerItemStatusFailed) {
                NSString *msg = cur.error.localizedDescription ?: @"未知播放错误";
                NSLog(@"[TVDB] native play failed: %@", msg);
                [ss dismiss:^{
                    if (ss.onError) ss.onError(msg);
                }];
                return;
            }

            double t = CMTimeGetSeconds(ss.player.currentTime);
            if (rate > 1.01f && t < 0.6 && cur.status == AVPlayerItemStatusReadyToPlay) {
                if (fabs(ss.player.rate - rate) > 0.01f) {
                    ss.player.rate = rate;
                    NSLog(@"[TVDB] re-apply rate %.2f", (double)rate);
                }
            }
            NSLog(@"[TVDB] native status=%ld t=%.2f rate=%.2f canFF=%d",
                  (long)cur.status, t, (double)ss.player.rate,
                  (int)cur.canPlayFastForward);
            if (ss.onRate) ss.onRate((float)ss.player.rate, cur.canPlayFastForward);
        });
    };
    reapply(2.0);
    reapply(5.5);
}

- (void)itemEnded:(NSNotification *)n {
    if (self.onEnded) self.onEnded();
}

- (void)setRate:(float)rate {
    if (self.player) self.player.rate = rate;
}

- (void)pause { [self.player pause]; }

- (void)resume {
    if (self.player) [self.player play];
}

- (void)dismiss:(void (^)(void))completion {
    if (!self.presented) return;      /* 已经关掉了，别重复回调 */
    self.presented = NO;
    self.suppressClose = YES;
    UIViewController *host = self.vc.presentingViewController;
    [self.player pause];
    if (!host) {
        self.suppressClose = NO;
        if (completion) completion();
        return;
    }
    [host dismissViewControllerAnimated:YES completion:^{
        if (completion) completion();
    }];
}

- (void)stop {
    [self dismiss:nil];
    [self.player pause];
    [self.player replaceCurrentItemWithPlayerItem:nil];
}

@end

#pragma mark - 东哥影视加密 API 客户端（精确复刻 ze/e.smali + ze/c.smali + xf/a.smali）

static NSString *DGPubB64(void) {
    return @"MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDUM5+/y8sPsWkd1/RQS64X259E"
           @"UwxFXFE5HlA65MqrxnPs0JqoSRojSDy5QhwvROlaD6TwRQHKMY2OAZ6SnQeUJsCh"
           @"TEFIR9qUkwrs3/MVUMxjsv6JS6Oe/juclyJGTgVmDhB55EafXsD0SQYVj/QXXsxR"
           @"6ewR5E2kL52yAAD4yQIDAQAB";
}

/* PKCS#1 私钥 DER（由 APK 内 ze/j.smali 的 PKCS#8 私钥剥离 26 字节头得到） */
static NSString *DGPrivPKCS1B64(void) {
    return @"MIICXAIBAAKBgHuoSq1i4tc0Jo009aM2xOEHRXiRjcbm8ZXehqxRsYpsXzLDAega"
           @"SYaXE6LgKssABaaYinrVAQW18GLGFNcDa+uPF1Zj5gjAsuK2PL3ZYhZ2zFI9POg1"
           @"Omfv6FwXVlN/29RtAzdxPcFC0UsHCmU98I/3AiNb7Apt4I9keUqpAPWNAgMBAAEC"
           @"gYACR/uAsVdP8wVXC4gQh70gDZtJex3rcm04f49qdGNbE166OAC8AGgk1HqnQY1o"
           @"i0qPZTcAxxcqvM1/dPoDcWu3ORKnFlfRZpVV6/FYXwc3GaNZ13jXVxU+7UNsmof6"
           @"HbXXMfr0TEhiXdbf+ZOWw3fcAL2HSA25TAIPsIiimeSnHQJBANXAmpBDeDXsZBeb"
           @"Rz0a0elzmP1x35Kl8RITKpjWwfVN+LGkyZy1iBwvCF8rOkJs899E7cwo7jqikUcv"
           @"hTDOE3cCQQCUGRT47BgvkanBuVL1TIjD4Z8Hv21xHoUoSvOsiSv4P1IiqzvO4d2h"
           @"LuYHCagcoE6twQQaB9pnd6a/1voVDFgbAkEAoX4UyK3Q4pyoupUca3QZ59DoY4Nn"
           @"MLqiuc81PafzfkvcewpPMFCOdwypvI1CRPFgBu1i4/6AjlhIfonOjSME3QJBAI9F"
           @"/J4cegF7IAmEapdZJW6rVZi/PveSmSuz5y1hvyH40FMt6TxqEmme33arhvG6vKMn"
           @"+fnc4xP6E13Ackvul0UCQD/+XIstWy9zYVIbGjlcueTB15z43XE19BWi4vsm12SH"
           @"yENj+K29fZlatX3jGwl4c/i9axvKGreZWCn6XvJPN2Q=";
}

static NSString *DGSalt(void) { return @"&zvdvdvddbfikkkumtmdwqppp?|4Y!s!2br"; }
static NSString *DGRandChars(void) {
    return @"zxcvbnmlkjhgfdsaqwertyuiopQWERTYUIOPASDFGHJKLZXCVBNM1234567890";
}

static NSString *DGRand16(void) {
    NSString *chars = DGRandChars();
    NSMutableString *s = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 16; i++) {
        uint32_t idx = arc4random_uniform((uint32_t)chars.length);
        [s appendFormat:@"%C", [chars characterAtIndex:idx]];
    }
    return s;
}

/* Android xf/o.c() 的等价实现：每台设备首次安装生成唯一 32 位大写十六进制
 * deviceId（MD5 风格），持久化保存。绝不能所有安装共用同一个 new_key，
 * 否则服务端会把共享账号 app_user_id=50920692 划入 P2P 灰度，
 * vurlDetail/showOne 一律返回无 DNS 的占位域名 app.wanglaoshi.中国。 */
static NSString *DGNewDeviceKey(void) {
    uint8_t buf[16];
    arc4random_buf(buf, sizeof(buf));
    NSMutableString *s = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < 16; i++) [s appendFormat:@"%02X", buf[i]];
    return s;
}
static NSString *DGOldDeviceKey(void) {
    return @"ABCDEFGHIJKLMNOPQRSTUVWXYZ012345";
}

/* xf/a.c: AES key/iv 字符串补齐到 16 字节，不足补 '0'，超出截断 */
static NSData *DGKeyData(NSString *s) {
    NSString *k = s ?: @"";
    while (k.length < 16) k = [k stringByAppendingString:@"0"];
    if (k.length > 16) k = [k substringToIndex:16];
    return [k dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *DGHexUpper(NSData *d) {
    const uint8_t *b = d.bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:d.length * 2];
    for (NSUInteger i = 0; i < d.length; i++) [s appendFormat:@"%02X", b[i]];
    return s;
}

static NSData *DGHexData(NSString *hex) {
    NSString *h = [[hex stringByReplacingOccurrencesOfString:@"\n" withString:@""]
                   stringByReplacingOccurrencesOfString:@" " withString:@""];
    NSMutableData *d = [NSMutableData dataWithCapacity:h.length / 2];
    for (NSUInteger i = 0; i + 1 < h.length; i += 2) {
        unsigned int v = 0;
        if ([[NSScanner scannerWithString:[h substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&v]) {
            uint8_t byte = (uint8_t)v;
            [d appendBytes:&byte length:1];
        }
    }
    return d;
}

static NSData *DGAesCBC(NSData *input, NSString *key, NSString *iv, BOOL encrypt) {
    NSData *kd = DGKeyData(key), *ivd = DGKeyData(iv);
    size_t outLen = 0;
    uint8_t *out = malloc(input.length + kCCBlockSizeAES128 + 16);
    if (!out) return nil;
    CCCryptorStatus st = CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt,
                                 kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 kd.bytes, kCCKeySizeAES128, ivd.bytes,
                                 input.bytes, input.length,
                                 out, input.length + kCCBlockSizeAES128 + 16, &outLen);
    NSData *res = (st == kCCSuccess) ? [NSData dataWithBytes:out length:outLen] : nil;
    free(out);
    return res;
}

static NSString *DGAesHexEncrypt(NSString *plain, NSString *key, NSString *iv) {
    NSData *out = DGAesCBC([plain dataUsingEncoding:NSUTF8StringEncoding], key, iv, YES);
    return out ? DGHexUpper(out) : @"";
}

static NSString *DGAesHexDecrypt(NSString *hex, NSString *key, NSString *iv) {
    NSData *out = DGAesCBC(DGHexData(hex), key, iv, NO);
    return out ? [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] : nil;
}

static NSString *DGMD5Upper(NSString *s) {
    CC_MD5_CTX ctx;
    CC_MD5_Init(&ctx);
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    CC_MD5_Update(&ctx, d.bytes, (CC_LONG)d.length);
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5_Final(digest, &ctx);
    NSMutableString *out = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [out appendFormat:@"%02X", digest[i]];
    return out;
}

static SecKeyRef DGPublicKey(void) {
    static SecKeyRef key = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *der = [[NSData alloc] initWithBase64EncodedString:DGPubB64() options:0];
        NSDictionary *attr = @{
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
            (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
            (__bridge id)kSecAttrKeySizeInBits: @1024
        };
        CFErrorRef err = NULL;
        key = SecKeyCreateWithData((__bridge CFDataRef)der, (__bridge CFDictionaryRef)attr, &err);
        if (err) { CFRelease(err); err = NULL; }
    });
    return key;
}

static SecKeyRef DGPrivateKey(void) {
    static SecKeyRef key = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *der = [[NSData alloc] initWithBase64EncodedString:DGPrivPKCS1B64() options:0];
        NSDictionary *attr = @{
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
            (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
            (__bridge id)kSecAttrKeySizeInBits: @1024
        };
        CFErrorRef err = NULL;
        key = SecKeyCreateWithData((__bridge CFDataRef)der, (__bridge CFDictionaryRef)attr, &err);
        if (err) { CFRelease(err); err = NULL; }
    });
    return key;
}

static NSString *DGRsaEncrypt(NSString *plain) {
    SecKeyRef k = DGPublicKey();
    if (!k) return @"";
    CFErrorRef err = NULL;
    CFDataRef out = SecKeyCreateEncryptedData(k, kSecKeyAlgorithmRSAEncryptionPKCS1,
                                              (__bridge CFDataRef)[plain dataUsingEncoding:NSUTF8StringEncoding],
                                              &err);
    if (err) { CFRelease(err); err = NULL; }
    if (!out) return @"";
    NSString *b64 = [((__bridge NSData *)out) base64EncodedStringWithOptions:0];
    CFRelease(out);
    return b64;
}

static NSString *DGRsaDecrypt(NSString *b64) {
    SecKeyRef k = DGPrivateKey();
    if (!k) return nil;
    NSData *inp = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!inp) return nil;
    CFErrorRef err = NULL;
    CFDataRef out = SecKeyCreateDecryptedData(k, kSecKeyAlgorithmRSAEncryptionPKCS1,
                                              (__bridge CFDataRef)inp, &err);
    if (err) { CFRelease(err); err = NULL; }
    if (!out) return nil;
    NSString *s = [[NSString alloc] initWithData:(__bridge NSData *)out encoding:NSUTF8StringEncoding];
    CFRelease(out);
    return s;
}

static NSString *DGFormEscape(NSString *s) {
    NSString *v = s ?: @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:v.length];
    for (NSUInteger i = 0; i < v.length; i++) {
        unichar c = [v characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~') {
            [out appendFormat:@"%C", c];
        } else if (c == ' ') {
            [out appendString:@"+"];
        } else {
            NSData *b = [[NSString stringWithCharacters:&c length:1] dataUsingEncoding:NSUTF8StringEncoding];
            const uint8_t *p = b.bytes;
            for (NSUInteger j = 0; j < b.length; j++) [out appendFormat:@"%%%02X", p[j]];
        }
    }
    return out;
}

@interface DGAPI : NSObject
+ (instancetype)shared;
- (void)request:(NSString *)path
         params:(NSDictionary *)params
          token:(id)token
           host:(NSString *)host
         reqId:(id)rid
      respond:(void (^)(id rid, NSDictionary *result))respond;
@end

@implementation DGAPI

+ (instancetype)shared {
    static DGAPI *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[DGAPI alloc] init]; });
    return s;
}

- (NSString *)deviceKey {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *k = [ud stringForKey:@"dg_device_key"];
    if (!k.length) {
        k = DGNewDeviceKey();
        [ud setObject:k forKey:@"dg_device_key"];
        [ud synchronize];
    }
    return k;
}

- (void)rotateDeviceKey {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:DGNewDeviceKey() forKey:@"dg_device_key"];
    [ud removeObjectForKey:@"dg_token"];
    [ud synchronize];
}

- (NSString *)storedToken {
    return [[NSUserDefaults standardUserDefaults] stringForKey:@"dg_token"] ?: @"";
}

- (void)saveToken:(NSString *)token {
    if (token.length) {
        [[NSUserDefaults standardUserDefaults] setObject:token forKey:@"dg_token"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
}

- (NSString *)buildBody:(NSDictionary *)params token:(NSString *)token {
    NSString *key = DGRand16(), *iv = DGRand16();
    NSString *keys = DGRsaEncrypt([NSString stringWithFormat:@"{\"key\":\"%@\",\"iv\":\"%@\"}", key, iv]);
    NSData *pj = [NSJSONSerialization dataWithJSONObject:(params ?: @{}) options:0 error:NULL];
    NSString *pjs = pj ? [[NSString alloc] initWithData:pj encoding:NSUTF8StringEncoding] : @"{}";
    NSString *reqKey = DGAesHexEncrypt(pjs, key, iv);
    long long time = (long long)[[NSDate date] timeIntervalSince1970];
    NSString *raw = [NSString stringWithFormat:
        @"token_id=,token=%@,phone_type=1,request_key=%@,app_id=1,time=%lld,keys=%@",
        token, reqKey, time, keys];
    NSString *sig = DGMD5Upper([raw stringByAppendingString:[NSString stringWithFormat:@"*%@", DGSalt()]]);

    NSMutableArray *kv = [NSMutableArray array];
    NSArray *pairs = @[
        @"token", token,
        @"token_id", @"",
        @"phone_type", @"1",
        @"time", [NSString stringWithFormat:@"%lld", time],
        @"phone_model", @"apple-ipad",
        @"keys", keys,
        @"request_key", reqKey,
        @"signature", sig,
        @"app_id", @"1",
        @"ad_version", @"1"
    ];
    for (NSUInteger i = 0; i + 1 < pairs.count; i += 2) {
        [kv addObject:[NSString stringWithFormat:@"%@=%@",
                       DGFormEscape(pairs[i]), DGFormEscape(pairs[i + 1])]];
    }
    return [kv componentsJoinedByString:@"&"];
}

- (NSDictionary *)decryptResponse:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return json;
    id d = json[@"data"];
    if (![d isKindOfClass:[NSDictionary class]] || !d[@"response_key"] || !d[@"keys"]) return json;
    NSString *kvJson = DGRsaDecrypt([d[@"keys"] description]);
    if (!kvJson) return json;
    NSDictionary *kv = [NSJSONSerialization JSONObjectWithData:[kvJson dataUsingEncoding:NSUTF8StringEncoding]
                                                       options:0 error:NULL];
    if (![kv isKindOfClass:[NSDictionary class]] || !kv[@"key"] || !kv[@"iv"]) return json;
    NSString *plain = DGAesHexDecrypt([d[@"response_key"] description],
                                      [kv[@"key"] description], [kv[@"iv"] description]);
    if (!plain) return json;
    id obj = [NSJSONSerialization JSONObjectWithData:[plain dataUsingEncoding:NSUTF8StringEncoding]
                                              options:0 error:NULL];
    NSMutableDictionary *out = [json mutableCopy];
    out[@"data"] = obj ?: @{};
    return out;
}

- (void)request:(NSString *)path
         params:(NSDictionary *)params
          token:(id)token
           host:(NSString *)host
         reqId:(id)rid
      respond:(void (^)(id rid, NSDictionary *result))respond {
    NSString *tok;
    if (token == nil || token == [NSNull null]) tok = [self storedToken];
    else if ([token isKindOfClass:[NSString class]]) tok = (NSString *)token;
    else tok = [self storedToken];
    if (!tok.length) tok = @"";
    if (tok.length > 10 && [tok containsString:@"."]) [self saveToken:tok];

    NSString *base = host.length ? host : @"https://api.anctjd.com";
    NSString *urlStr = [base stringByAppendingString:([path hasPrefix:@"/"] ? path : [NSString stringWithFormat:@"/%@", path])];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { respond(rid, @{@"code": @(-1), @"msg": @"bad_url", @"data": @{}}); return; }

    NSString *body = [self buildBody:params token:tok];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/x-www-form-urlencoded; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [req setValue:@"2610023" forHTTPHeaderField:@"Version"];
    [req setValue:@"com.u50442ca2b.o57f7c394a.h9c257d8cd20261023" forHTTPHeaderField:@"PackageName"];
    [req setValue:@"3.0.6.3.1" forHTTPHeaderField:@"Ver"];
    [req setValue:@"3.0.6.3.1" forHTTPHeaderField:@"api-ver"];
    [req setValue:base forHTTPHeaderField:@"Referer"];
    [req setValue:@"zh_cn" forHTTPHeaderField:@"lang"];
    [req setValue:@"GZ0001" forHTTPHeaderField:@"code"];
    [req setValue:[self deviceKey] forHTTPHeaderField:@"deviceId"];
    [req setValue:@"okhttp/3.15" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    req.timeoutInterval = 20.0;

    static NSURLSession *dgSession;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *sc = [NSURLSessionConfiguration defaultSessionConfiguration];
        sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        sc.HTTPMaximumConnectionsPerHost = 8;
        dgSession = [NSURLSession sessionWithConfiguration:sc];
    });

    __block NSURLSessionDataTask *task = nil;
    __block BOOL retried = NO;
    task = [dgSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSDictionary *res;
            if (error || !data.length) {
                res = @{@"code": @(-2), @"msg": error.localizedDescription ?: @"网络错误", @"data": @{}};
            } else {
                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    res = @{@"code": @(-3), @"msg": @"响应解析失败", @"data": @{}};
                } else {
                    res = [self decryptResponse:parsed];
                }
            }
            NSInteger code = [res[@"code"] integerValue];
            NSLog(@"[DGAPI] %@ -> code=%ld msg=%@", path, (long)code, res[@"msg"] ?: @"");
            // 主域失败时自动切换备用域重试一次
            if (!retried && (code == -2 || code == -3 || code == 423 || code == 404)
                && [base isEqualToString:@"https://api.anctjd.com"]) {
                retried = YES;
                [self request:path params:params token:tok host:@"https://api.nstpsw.com"
                       reqId:rid respond:respond];
                return;
            }
            respond(rid, res);
        }];
    [task resume];
}

@end

#pragma mark - View controller

@interface TBViewController : UIViewController <WKScriptMessageHandler,
                                                WKNavigationDelegate,
                                                WKUIDelegate,
                                                UIGestureRecognizerDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, strong) TBPlayer *np;
@end

@interface TBViewController ()
- (void)retryPlayForVodId:(NSString *)vodId
                   vurlId:(NSString *)vurlId
                 referer:(NSString *)referer
                      ua:(NSString *)ua
                    rate:(float)rate
                   title:(NSString *)title
                 attempt:(int)attempt;
@end

@implementation TBViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    NSLog(@"[TVDB] step1 viewDidLoad");

    self.view.backgroundColor = [UIColor colorWithRed:0.082 green:0.086 blue:0.11 alpha:1.0];

    /* Native system player */
    self.np = [[TBPlayer alloc] init];
    __weak typeof(self) ws = self;
    self.np.onError = ^(NSString *msg) {
        [ws evalJS:[NSString stringWithFormat:
                    @"if(window.__tbNativeError)window.__tbNativeError(%@);",
                    TBJSQuote(msg ?: @"播放失败")]];
    };
    self.np.onEnded = ^{
        [ws evalJS:@"if(window.__tbNativeEnded)window.__tbNativeEnded();"];
    };
    self.np.onClosed = ^{
        [ws evalJS:@"if(window.__tbNativeClosed)window.__tbNativeClosed();"];
    };
    self.np.onRate = ^(float r, BOOL canFF) {
        [ws evalJS:[NSString stringWithFormat:
            @"if(window.__tbNativeRate)window.__tbNativeRate(%.2f,%d);",
            (double)r, (int)canFF]];
    };

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.allowsInlineMediaPlayback = YES;
    cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;

    WKUserContentController *ucc = [[WKUserContentController alloc] init];
    [ucc addScriptMessageHandler:self name:@"tboxBridge"];
    cfg.userContentController = ucc;

    WKWebView *wv = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
    wv.navigationDelegate = self;
    wv.UIDelegate = self;
    wv.opaque = NO;
    wv.backgroundColor = [UIColor clearColor];
    wv.scrollView.backgroundColor = [UIColor clearColor];
    wv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:wv];
    self.web = wv;

    [NSLayoutConstraint activateConstraints:@[
        [wv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [wv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [wv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [wv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];

    /* iOS 13 WKWebView 在嵌套滚动容器内有 touch→click 丢失的问题：
     * 挂一个与系统手势并存的原生命中手势，把坐标交给 JS 做兜底分发。
     * cancelsTouchesInView=NO 保证 WebView 自己的正常点击不受影响。 */
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                                   initWithTarget:self action:@selector(onWebViewTap:)];
    tap.delegate = self;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    [wv addGestureRecognizer:tap];

    /* Start loopback server and load from http origin */
    TBHttpServer *srv = [TBHttpServer shared];
    BOOL ok = [srv start];
    NSLog(@"[TVDB] step2 server ok=%d port=%ld", (int)ok, (long)srv.port);

    if (ok) {
        NSString *u = [NSString stringWithFormat:@"http://127.0.0.1:%ld/index.html",
                       (long)srv.port];
        NSLog(@"[TVDB] step3 loading %@", u);
        [wv loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:u]]];
    } else {
        /* Fallback: file:// (media may not play, but UI still shows) */
        NSURL *bundle = [[NSBundle mainBundle] bundleURL];
        NSURL *index = [bundle URLByAppendingPathComponent:@"web/index.html"];
        NSLog(@"[TVDB] step3 fallback file:// %@", index.path);
        [wv loadFileURL:index allowingReadAccessToURL:bundle];
    }
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

#pragma mark - 原生点击兜底

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)onWebViewTap:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateRecognized) return;
    CGPoint p = [g locationInView:self.web];
    /* 延迟 180ms：若 WebView 自身的 click 已正常处理，JS 的 __lastHandled 会拦下兜底，
     * 避免重复打开详情页；若 click 被吞掉，则由 __nativeTap 命中并 .click() 补发。 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *js = [NSString stringWithFormat:
            @"(function(){try{return window.__nativeTap?window.__nativeTap(%.1f,%.1f):'no';}"
            @"catch(e){return 'err:'+e.message;}})()", p.x, p.y];
        [self.web evaluateJavaScript:js completionHandler:^(id result, NSError *err) {
            if (err) NSLog(@"[TVDB] nativeTap error: %@", err.localizedDescription);
            else NSLog(@"[TVDB] nativeTap(%.0f,%.0f) -> %@", p.x, p.y, result);
        }];
    });
}

- (void)evalJS:(NSString *)js {
    if (!js.length) return;
    if ([NSThread isMainThread]) {
        [self.web evaluateJavaScript:js completionHandler:nil];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.web evaluateJavaScript:js completionHandler:nil];
        });
    }
}

#pragma mark - JS bridge

- (void)userContentController:(WKUserContentController *)ucc
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *b = (NSDictionary *)message.body;
    NSString *op = b[@"op"];

    if ([op isEqualToString:@"http"]) {
        [self handleHTTP:b];
    } else if ([op isEqualToString:@"api"]) {
        [self handleAPI:b];
    } else if ([op isEqualToString:@"playvideo"]) {
        [self handlePlayVideo:b];
    } else if ([op isEqualToString:@"pausevideo"]) {
        [self.np pause];
    } else if ([op isEqualToString:@"resumevideo"]) {
        [self.np resume];
    } else if ([op isEqualToString:@"stopvideo"]) {
        [self.np stop];
    } else if ([op isEqualToString:@"setrate"]) {
        [self.np setRate:[b[@"rate"] floatValue]];
    } else if ([op isEqualToString:@"log"]) {
        NSLog(@"[TVDB][web] %@", b[@"msg"]);
    }
}

/* 设备身份：1:1 复刻 Android SplashPresenter.getTokenAsync + xf/o.c
 * old_key = UTDID（固定占位），new_key = 本机首次安装随机生成的 32 位大写十六进制 deviceId。
 * 首次启动 signIn 报「用户不存在」时走 signUp 注册；若 deviceId 撞库则轮换重试。
 * 每台 iPad 独立账号，才能从 vurlDetail/showOne 拿到真实 vd.wmvbo.com CDN 地址。 */
- (void)handleDeviceAuth:(id)rid {
    __weak typeof(self) ws = self;
    DGAPI *api = [DGAPI shared];
    NSString *dk = [api deviceKey];
    NSDictionary *p = @{ @"old_key": DGOldDeviceKey(), @"new_key": dk };
    [api request:@"App/Authentication/Device/signIn" params:p token:@""
           host:nil reqId:rid respond:^(id r, NSDictionary *result) {
        id d = result[@"data"];
        NSString *tok = [d isKindOfClass:[NSDictionary class]] ? d[@"token"] : nil;
        if ([result[@"code"] integerValue] == 200 &&
            [tok isKindOfClass:[NSString class]] && tok.length) {
            [[DGAPI shared] saveToken:tok];
            NSLog(@"[DGAPI] device signIn ok deviceKey=%@", dk);
            [ws respondAPI:r result:result];
            return;
        }
        NSLog(@"[DGAPI] device signIn miss (%@ %@), try signUp", result[@"code"], result[@"msg"]);
        [ws tryDeviceSignUp:rid attempt:0];
    }];
}

- (void)tryDeviceSignUp:(id)rid attempt:(int)attempt {
    if (attempt >= 4) {
        [self respondAPI:rid result:@{@"code": @(-10), @"msg": @"设备注册失败", @"data": @{}}];
        return;
    }
    __weak typeof(self) ws = self;
    DGAPI *api = [DGAPI shared];
    NSString *dk = [api deviceKey];
    NSDictionary *p = @{
        @"old_key": DGOldDeviceKey(),
        @"new_key": dk,
        @"phone_type": @"1",
        @"code": @"GZ0001"
    };
    [api request:@"App/Authentication/Device/signUp" params:p token:@""
           host:nil reqId:rid respond:^(id r, NSDictionary *result) {
        id d = result[@"data"];
        NSString *tok = [d isKindOfClass:[NSDictionary class]] ? d[@"token"] : nil;
        if ([result[@"code"] integerValue] == 200 &&
            [tok isKindOfClass:[NSString class]] && tok.length) {
            [[DGAPI shared] saveToken:tok];
            NSLog(@"[DGAPI] device signUp ok deviceKey=%@ uid=%@", dk,
                  [d isKindOfClass:[NSDictionary class]] ? (d[@"app_user_id"] ?: @"") : @"");
            [ws respondAPI:r result:result];
            return;
        }
        NSLog(@"[DGAPI] device signUp failed attempt=%d code=%@ msg=%@",
              attempt, result[@"code"], result[@"msg"]);
        [[DGAPI shared] rotateDeviceKey];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [ws tryDeviceSignUp:rid attempt:attempt + 1];
        });
    }];
}

- (void)handleAPI:(NSDictionary *)b {
    id rid = b[@"id"] ?: @0;
    NSString *path = b[@"path"];
    if (!path.length) {
        [self respondAPI:rid result:@{@"code": @(-1), @"msg": @"missing_path", @"data": @{}}];
        return;
    }
    if ([path isEqualToString:@"App/Authentication/Device/signIn"]) {
        [self handleDeviceAuth:rid];
        return;
    }
    NSDictionary *params = [b[@"params"] isKindOfClass:[NSDictionary class]] ? b[@"params"] : @{};
    id token = (b[@"token"] == [NSNull null]) ? nil : b[@"token"]; // nil = 使用本地保存的 token；@"" = 强制空 token
    NSString *host = [b[@"host"] isKindOfClass:[NSString class]] ? b[@"host"] : nil;
    __weak typeof(self) ws = self;
    [[DGAPI shared] request:path params:params token:token host:host reqId:rid
                    respond:^(id r, NSDictionary *result) {
                        [ws respondAPI:r result:result];
                    }];
}

- (void)respondAPI:(id)rid result:(NSDictionary *)result {
    NSError *jerr = nil;
    NSData *jdata = [NSJSONSerialization dataWithJSONObject:(result ?: @{})
                                                    options:0 error:&jerr];
    if (!jdata) {
        NSLog(@"[DGAPI] serialize error: %@", jerr.localizedDescription);
        jdata = [@"{\"code\":-5,\"msg\":\"serialize\",\"data\":{}}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    NSString *json = [[NSString alloc] initWithData:jdata encoding:NSUTF8StringEncoding] ?: @"{}";
    [self evalJS:[NSString stringWithFormat:
                  @"if(window.__dgResp)window.__dgResp(%@,%@);",
                  TBJSQuote([rid description]), TBJSQuote(json)]];
}

- (void)notifyPlayError:(NSString *)msg {
    [self evalJS:[NSString stringWithFormat:
                  @"if(window.__tbNativeError)window.__tbNativeError(%@);",
                  TBJSQuote(msg ?: @"播放失败")]];
}

- (void)startNativePlay:(NSString *)url
               referer:(NSString *)referer
                    ua:(NSString *)ua
                  rate:(float)rate
                 title:(NSString *)title {
    NSLog(@"[TVDB] native play %@ rate=%.1f", url, (double)rate);
    /* Present from the topmost controller */
    UIViewController *host = self;
    while (host.presentedViewController &&
           !host.presentedViewController.isBeingDismissed) {
        host = host.presentedViewController;
    }
    [self.np playURL:url referer:referer userAgent:ua rate:rate title:title from:host];
}

- (void)handlePlayVideo:(NSDictionary *)b {
    NSString *url = [b[@"url"] isKindOfClass:[NSString class]] ? b[@"url"] : @"";
    if (!url.length) return;
    NSString *vodId = [b[@"vodId"] isKindOfClass:[NSString class]] ? b[@"vodId"] : @"";
    NSString *vurlId = [b[@"vurlId"] isKindOfClass:[NSString class]] ? b[@"vurlId"] : @"";
    NSString *referer = [b[@"referer"] isKindOfClass:[NSString class]] ? b[@"referer"] : @"";
    /* CDN 会按 Referer 分流：带 API 域名 Referer 时 vd.wmvbo.com 会 302 到
     * 无 DNS 的 app.wanglaoshi.xn--fiqs8s/hls2/index.m3u8，导致 AVPlayer 报主机名错误。
     * 只放行 showMap 下发的播放 Referer，API 域名一律剥离。 */
    if (referer.length &&
        ([referer containsString:@"anctjd.com"] || [referer containsString:@"nstpsw.com"] ||
         [referer containsString:@"wjwyms.com"] || [referer containsString:@"r4u3kw.com"] ||
         [referer containsString:@"ug2wcj.com"] || [referer containsString:@"127.0.0.1"])) {
        NSLog(@"[TVDB] drop bad play referer: %@", referer);
        referer = @"";
    }
    NSString *ua = [b[@"ua"] isKindOfClass:[NSString class]] ? b[@"ua"] : nil;
    float rate = [b[@"rate"] floatValue];
    if (rate <= 0.01f) rate = 1.0f;
    NSString *title = [b[@"title"] isKindOfClass:[NSString class]] ? b[@"title"] : @"";

    if (TBHostResolvable(url)) {
        [self startNativePlay:url referer:referer ua:ua rate:rate title:title];
        return;
    }

    /* 兜底：服务端偶尔仍返回无 DNS 记录的占位域名，自动重取 vurlDetail。
     * v6 起每台设备独立注册真实 deviceId，正常应直接拿到 vd.wmvbo.com CDN。 */
    NSLog(@"[TVDB] 播放地址主机不可解析，自动重取片源 vodId=%@ vurlId=%@ url=%@", vodId, vurlId, url);
    [self notifyPlayError:@"片源服务器返回无效地址，正在自动重取…"];
    [self retryPlayForVodId:vodId vurlId:vurlId referer:referer ua:ua rate:rate title:title attempt:0];
}

- (void)retryPlayForVodId:(NSString *)vodId
                   vurlId:(NSString *)vurlId
                 referer:(NSString *)referer
                      ua:(NSString *)ua
                    rate:(float)rate
                   title:(NSString *)title
                 attempt:(int)attempt {
    /* v8: 必须使用 Vurl/show 返回的真实 vurl_id，不能用 d_id(vodId)，否则会取到别的影片 */
    NSString *lookupId = vurlId.length ? vurlId : vodId;
    if (!lookupId.length || attempt >= 4) {
        [self notifyPlayError:@"片源仍返回 P2P 占位域名，请删除 App 重装以重新注册独立设备号后重试"];
        return;
    }
    NSString *host = (attempt % 2 == 0) ? @"https://api.anctjd.com" : @"https://api.nstpsw.com";
    __weak typeof(self) ws = self;
    [[DGAPI shared] request:@"App/Resource/Vod/vurlDetail"
                     params:@{@"vurl_id": lookupId}
                      token:nil
                       host:host
                     reqId:@0
                    respond:^(id r, NSDictionary *result) {
        NSArray *list = [result[@"data"] isKindOfClass:[NSArray class]] ? result[@"data"] : nil;
        for (NSDictionary *item in list) {
            NSString *u = [item[@"url"] isKindOfClass:[NSString class]] ? item[@"url"] : @"";
            if (u.length && TBHostResolvable(u)) {
                NSLog(@"[TVDB] 重取片源成功 attempt=%d url=%@", attempt, u);
                [ws startNativePlay:u referer:referer ua:ua rate:rate title:title];
                return;
            }
        }
        double delays[] = {1.5, 3.0, 5.0, 8.0};
        double d = delays[MIN(attempt, 3)];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [ws retryPlayForVodId:vodId vurlId:vurlId referer:referer ua:ua rate:rate title:title attempt:attempt + 1];
        });
    }];
}

- (void)handleHTTP:(NSDictionary *)b {
    id rid = b[@"id"] ?: @0;
    NSString *urlString = b[@"url"];
    NSString *method = b[@"method"] ?: @"GET";
    NSDictionary *headers =
        [b[@"headers"] isKindOfClass:[NSDictionary class]] ? b[@"headers"] : @{};
    NSString *body = [b[@"body"] isKindOfClass:[NSString class]] ? b[@"body"] : @"";

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) { [self respondHTTP:rid ok:NO status:0 body:@"bad_url"]; return; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = [method uppercaseString];

    for (NSString *k in headers) {
        id v = headers[k];
        if ([k isKindOfClass:[NSString class]] && v) {
            [req setValue:[NSString stringWithFormat:@"%@", v] forHTTPHeaderField:k];
        }
    }
    if (![req valueForHTTPHeaderField:@"User-Agent"]) {
        [req setValue:@"okhttp/3.15" forHTTPHeaderField:@"User-Agent"];
    }
    req.timeoutInterval = 15.0;

    if (body.length && ![method isEqualToString:@"GET"]) {
        req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    }

    static NSURLSession *tbSession;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *sc =
            [NSURLSessionConfiguration defaultSessionConfiguration];
        sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        sc.HTTPMaximumConnectionsPerHost = 12;
        tbSession = [NSURLSession sessionWithConfiguration:sc];
    });

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task =
        [tbSession dataTaskWithRequest:req
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger status = 0;
                NSString *bodyStr = @"";
                if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                    status = ((NSHTTPURLResponse *)response).statusCode;
                }
                if (data.length && !error) {
                    bodyStr = TBDecodeBody(data, response);
                }
                [weakSelf respondHTTP:rid ok:(!error && status < 400)
                               status:status body:bodyStr];
            }];
    [task resume];
}

- (void)respondHTTP:(id)rid ok:(BOOL)ok status:(NSInteger)status body:(NSString *)body {
    NSDictionary *d = @{
        @"id": [rid description],
        @"ok": @((int)ok),
        @"status": @(status),
        @"body": (body ?: @"")
    };
    NSData *jdata = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
    NSString *json = jdata ? [[NSString alloc] initWithData:jdata
                                                   encoding:NSUTF8StringEncoding]
                           : @"{}";
    [self evalJS:[NSString stringWithFormat:
                  @"if(window.__tbResp)window.__tbResp(%@);", TBJSQuote(json)]];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    NSLog(@"[TVDB] page loaded OK");
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    NSLog(@"[TVDB] provisional nav error: %@", error.localizedDescription);
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
    NSLog(@"[TVDB] nav failed: %@", error.localizedDescription);
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    decisionHandler(WKNavigationActionPolicyAllow);
}

#pragma mark - WKUIDelegate

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
    NSLog(@"[TVDB] alert: %@", message);
    completionHandler();
}

@end

#pragma mark - App delegate

/* Must be a UIResponder subclass — an NSObject delegate breaks launch on iOS 13. */
@interface TBAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation TBAppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    NSLog(@"[TVDB] step0 didFinishLaunching");

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = [[TBViewController alloc] init];
    [self.window makeKeyAndVisible];

    NSLog(@"[TVDB] window visible");
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil,
                                 NSStringFromClass([TBAppDelegate class]));
    }
}
