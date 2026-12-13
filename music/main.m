/*
 * Dongge Music - iPadOS 13 native host.
 *
 * A WKWebView hosts the original APK assets (bridge.html + plugin.js).
 * The Android JavascriptInterface ("AndroidBridge") is re-implemented by
 * shim.js -> WKScriptMessageHandler -> NSURLSession, so all five music
 * sources keep working without rewriting the obfuscated source engine.
 *
 * Also provides: app-state persistence (Documents/appstate.json) and
 * download-to-Documents with progress callbacks.
 *
 * Build with clang only; no Xcode project, no CocoaPods, iOS 13.0 target.
 */
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>

/* Encode any NSString as a safe JS string literal (including quotes). */
static NSString *DGJSQuote(NSString *s) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:(s ?: @"")
                                                options:NSJSONWritingFragmentsAllowed
                                                  error:NULL];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"\"\"";
}

static NSString *DGDocumentsPath(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

/* Music CDNs reject or throttle requests that arrive with no Referer.
   Match the referer to the host instead of sending one global value, which
   would break the platforms that do not expect it. */
static NSString *DGRefererForURL(NSURL *url) {
    NSString *h = (url.host ?: @"").lowercaseString;
    if ([h hasSuffix:@"126.net"] || [h hasSuffix:@"163.com"] || [h hasSuffix:@"163cn.tv"]) return @"https://music.163.com/";
    if ([h hasSuffix:@"kugou.com"] || [h hasSuffix:@"kugou.net"] || [h hasSuffix:@"kgimg.com"]) return @"https://www.kugou.com/";
    if ([h hasSuffix:@"kuwo.cn"]) return @"http://www.kuwo.cn/";
    if ([h hasSuffix:@"migu.cn"] || [h hasSuffix:@"msstatic.com"]) return @"https://music.migu.cn/";
    if ([h hasSuffix:@"qq.com"]) return @"https://y.qq.com/";
    return @"";
}

static NSString *DGMediaUA(void) {
    return @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
}

#pragma mark - Loopback HTTP server + synchronous proxy

/* The APK's assets/dg_plist.html (榜单 / 歌单) talks to its native side through
 * a *synchronous* @JavascriptInterface call:  DGNative.http(url, referer) -> body.
 * WKWebView has no blocking JS->native channel, so we serve the whole web root
 * over http://127.0.0.1:PORT and answer /proxy there. shim.js then uses a
 * synchronous XMLHttpRequest against that same origin (no CORS, no async gap).
 */

static NSString *DGMimeFor(NSString *path) {
    NSString *e = path.pathExtension.lowercaseString;
    if ([e isEqualToString:@"html"] || [e isEqualToString:@"htm"]) return @"text/html; charset=utf-8";
    if ([e isEqualToString:@"js"]) return @"application/javascript; charset=utf-8";
    if ([e isEqualToString:@"css"]) return @"text/css; charset=utf-8";
    if ([e isEqualToString:@"json"]) return @"application/json; charset=utf-8";
    if ([e isEqualToString:@"png"]) return @"image/png";
    if ([e isEqualToString:@"jpg"] || [e isEqualToString:@"jpeg"]) return @"image/jpeg";
    if ([e isEqualToString:@"svg"]) return @"image/svg+xml";
    if ([e isEqualToString:@"woff2"]) return @"font/woff2";
    return @"application/octet-stream";
}

@interface DGHttpServer : NSObject
@property (nonatomic, readonly) NSInteger port;
+ (instancetype)shared;
- (BOOL)start;
- (void)serve:(int)fd;
- (void)send:(int)fd status:(NSString *)status type:(NSString *)type body:(NSData *)body;
- (void)handleProxy:(int)fd query:(NSString *)query;
- (NSString *)decode:(NSData *)data contentType:(NSString *)ct;
@end

@implementation DGHttpServer {
    int _fd;
    NSInteger _port;
    BOOL _running;
}

+ (instancetype)shared {
    static DGHttpServer *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[DGHttpServer alloc] init]; });
    return s;
}

- (NSInteger)port { return _port; }

- (BOOL)start {
    if (_running) return YES;
    _fd = socket(AF_INET, SOCK_STREAM, 0);
    if (_fd < 0) return NO;
    int on = 1;
    setsockopt(_fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));

    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = 0;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(_fd, (struct sockaddr *)&a, sizeof(a)) != 0) {
        NSLog(@"[DG] bind failed errno=%d", errno);
        close(_fd); _fd = -1; return NO;
    }
    if (listen(_fd, 64) != 0) { close(_fd); _fd = -1; return NO; }

    struct sockaddr_in got;
    socklen_t gl = sizeof(got);
    if (getsockname(_fd, (struct sockaddr *)&got, &gl) != 0) { close(_fd); _fd = -1; return NO; }
    _port = (NSInteger)ntohs(got.sin_port);
    _running = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (self->_running) {
            struct sockaddr_in cli;
            socklen_t cl = sizeof(cli);
            int c = accept(self->_fd, (struct sockaddr *)&cli, &cl);
            if (c < 0) { if (errno == EINTR) continue; break; }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                [self serve:c];
            });
        }
    });
    NSLog(@"[DG] local http server 127.0.0.1:%ld", (long)_port);
    return YES;
}

- (void)send:(int)fd status:(NSString *)status type:(NSString *)type body:(NSData *)body {
    NSMutableString *h = [NSMutableString string];
    [h appendFormat:@"HTTP/1.1 %@\r\n", status];
    [h appendFormat:@"Content-Type: %@\r\n", type];
    [h appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    [h appendString:@"Access-Control-Allow-Origin: *\r\n"];
    [h appendString:@"Cache-Control: no-cache\r\n"];
    [h appendString:@"Connection: close\r\n\r\n"];
    NSMutableData *out = [[h dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [out appendData:body];
    const uint8_t *p = out.bytes;
    size_t left = out.length;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w <= 0) break;
        p += w; left -= (size_t)w;
    }
}

- (void)serve:(int)fd {
    @autoreleasepool {
        struct timeval tv;
        tv.tv_sec = 20; tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        NSMutableData *req = [NSMutableData data];
        char buf[8192];
        while (req.length < 65536) {
            ssize_t n = recv(fd, buf, sizeof(buf), 0);
            if (n <= 0) break;
            [req appendBytes:buf length:(NSUInteger)n];
            NSString *t = [[NSString alloc] initWithData:req encoding:NSUTF8StringEncoding];
            if (t && [t containsString:@"\r\n\r\n"]) break;
        }
        NSString *head = [[NSString alloc] initWithData:req encoding:NSUTF8StringEncoding];
        if (!head.length) { close(fd); return; }
        NSString *line = [head componentsSeparatedByString:@"\r\n"].firstObject;
        NSArray *parts = [line componentsSeparatedByString:@" "];
        NSString *target = (parts.count >= 2) ? parts[1] : @"/";

        NSRange qr = [target rangeOfString:@"?"];
        NSString *path = target;
        NSString *query = @"";
        if (qr.location != NSNotFound) {
            path = [target substringToIndex:qr.location];
            query = [target substringFromIndex:qr.location + 1];
        }

        if ([path isEqualToString:@"/proxy"]) {
            [self handleProxy:fd query:query];
            close(fd);
            return;
        }

        if (path.length == 0 || [path isEqualToString:@"/"]) path = @"/index.html";
        NSString *rel = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
        rel = [rel stringByRemovingPercentEncoding] ?: rel;
        if ([rel containsString:@".."]) rel = @"__forbidden__";

        NSString *root = [[[NSBundle mainBundle] bundleURL] URLByAppendingPathComponent:@"web"].path;
        NSString *file = [root stringByAppendingPathComponent:rel];
        NSData *body = [NSData dataWithContentsOfFile:file];
        if (body.length) {
            [self send:fd status:@"200 OK" type:DGMimeFor(file) body:body];
        } else {
            [self send:fd status:@"404 Not Found" type:@"text/plain; charset=utf-8"
                   body:[@"not found" dataUsingEncoding:NSUTF8StringEncoding]];
        }
        close(fd);
    }
}

static NSString *DGQueryValue(NSString *query, NSString *key) {
    NSArray *kv = [query componentsSeparatedByString:@"&"];
    for (NSString *p in kv) {
        NSRange eq = [p rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [p substringToIndex:eq.location];
        if (![k isEqualToString:key]) continue;
        NSString *v = [p substringFromIndex:eq.location + 1];
        return [v stringByRemovingPercentEncoding] ?: v;
    }
    return @"";
}

- (NSString *)decode:(NSData *)data contentType:(NSString *)ct {
    NSStringEncoding enc = NSUTF8StringEncoding;
    NSString *low = ct.lowercaseString;
    if ([low containsString:@"gbk"] || [low containsString:@"gb2312"] || [low containsString:@"gb18030"]) {
        enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    }
    NSString *s = [[NSString alloc] initWithData:data encoding:enc];
    if (!s) s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:data
                                      encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
    return s ?: @"";
}

/* Blocking GET. Runs on the server's per-connection thread, never on main. */
- (void)handleProxy:(int)fd query:(NSString *)query {
    NSString *us = DGQueryValue(query, @"u");
    NSString *ref = DGQueryValue(query, @"ref");
    if (!us.length) {
        [self send:fd status:@"400 Bad Request" type:@"text/plain; charset=utf-8"
               body:[@"no url" dataUsingEncoding:NSUTF8StringEncoding]];
        return;
    }
    NSURL *url = [NSURL URLWithString:us];
    if (!url || !url.scheme) {
        [self send:fd status:@"400 Bad Request" type:@"text/plain; charset=utf-8"
               body:[@"bad url" dataUsingEncoding:NSUTF8StringEncoding]];
        return;
    }

    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.timeoutInterval = 15;
    r.HTTPMethod = @"GET";
    /* Mobile UA: kugou/kuwo serve HTML to desktop UA, and several JSON APIs
       only answer the mobile variant. */
    [r setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 13_5 like Mac OS X) "
                 @"AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.1 Mobile/15E148 Safari/604.1"
      forHTTPHeaderField:@"User-Agent"];
    [r setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    if (ref.length) [r setValue:ref forHTTPHeaderField:@"Referer"];

    __block NSData *out = nil;
    __block NSString *ctype = @"";
    __block NSInteger code = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    NSURLSessionDataTask *t = [[NSURLSession sharedSession] dataTaskWithRequest:r
        completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
        out = d;
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
            code = h.statusCode;
            ctype = h.allHeaderFields[@"Content-Type"] ?: @"";
        }
        dispatch_semaphore_signal(sem);
    }];
    [t resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_SEC)));

    if (!out) {
        [self send:fd status:@"502 Bad Gateway" type:@"text/plain; charset=utf-8"
               body:[@"proxy failed" dataUsingEncoding:NSUTF8StringEncoding]];
        return;
    }
    NSString *s = [self decode:out contentType:ctype];
    [self send:fd status:(code >= 400 ? [NSString stringWithFormat:@"%ld proxy", (long)code] : @"200 OK")
           type:@"text/plain; charset=utf-8"
           body:[s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]];
}

@end

#pragma mark - Downloader with progress

@interface DGDownloader : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) void (^onProgress)(double);
@property (nonatomic, copy) void (^onFinish)(BOOL ok, NSString *fileName);
@property (nonatomic, strong) NSString *fileName;
@property (nonatomic, strong) NSURLSession *session;
@end

@implementation DGDownloader

- (void)startWithURL:(NSURL *)url fileName:(NSString *)fileName {
    self.fileName = fileName;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    self.session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    [[self.session downloadTaskWithURL:url] resume];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
                         didWriteData:(int64_t)bytesWritten
                    totalBytesWritten:(int64_t)totalBytesWritten
            totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (totalBytesExpectedToWrite <= 0) return;
    double pct = (double)totalBytesWritten / (double)totalBytesExpectedToWrite * 100.0;
    if (self.onProgress) self.onProgress(pct);
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
                         didFinishDownloadingToURL:(NSURL *)location {
    NSString *dir = [DGDocumentsPath() stringByAppendingPathComponent:@"Downloads"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *dest = [dir stringByAppendingPathComponent:(self.fileName ?: @"song.mp3")];
    [[NSFileManager defaultManager] removeItemAtPath:dest error:NULL];
    BOOL ok = [[NSFileManager defaultManager] moveItemAtPath:location.path toPath:dest error:NULL];
    if (self.onFinish) self.onFinish(ok, self.fileName);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
                            didCompleteWithError:(NSError *)error {
    if (error && self.onFinish) self.onFinish(NO, self.fileName);
    [session finishTasksAndInvalidate];
}

@end

#pragma mark - View controller

@interface DGViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, strong) NSMutableArray *downloads;
/* Native playback. WKWebView's <audio> on iOS 13 (file:// origin, progressive
   http stream) reports a bogus duration and fires `ended` after a few seconds
   on these CDN links; AVPlayer handles Range/resume/background properly. */
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) id playerTimeObs;
@property (nonatomic, assign) float playerLastRate;
@property (nonatomic, copy) NSString *playerUrl;
/* Sleep timer lives in the native layer: WKWebView JS timers are frozen when
   the app is backgrounded / the screen locks, so a JS-only setInterval cannot
   reliably stop playback. NSTimer keeps running with the audio session. */
@property (nonatomic, strong) NSTimer *sleepTimer;
@property (nonatomic, assign) BOOL endOfTrackStop;
@property (nonatomic, assign) BOOL timerFired;
- (void)handleSetTimer:(NSDictionary *)b;
- (void)fireSleepTimer;
@end

@implementation DGViewController

- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.downloads = [NSMutableArray array];
    self.view.backgroundColor = [UIColor colorWithRed:0.043 green:0.055 blue:0.078 alpha:1.0];

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:nil];
    [session setActive:YES error:nil];
    [session setActive:YES error:nil];

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.allowsInlineMediaPlayback = YES;
    cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;

    WKUserContentController *ucc = [[WKUserContentController alloc] init];
    [ucc addScriptMessageHandler:self name:@"iosBridge"];
    NSURL *shimURL = [[[NSBundle mainBundle] bundleURL] URLByAppendingPathComponent:@"web/shim.js"];
    NSString *shim = [NSString stringWithContentsOfURL:shimURL encoding:NSUTF8StringEncoding error:NULL];
    if (shim.length) {
        WKUserScript *script = [[WKUserScript alloc] initWithSource:shim
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:YES];
        [ucc addUserScript:script];
    } else {
        NSLog(@"[DG] WARNING: web/shim.js missing");
    }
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

    NSURL *bundle = [[NSBundle mainBundle] bundleURL];
    NSURL *index = [bundle URLByAppendingPathComponent:@"web/index.html"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:index.path]) {
        NSLog(@"[DG] ERROR: web/index.html missing at %@", index.path);
        return;
    }

    /* Serve over http://127.0.0.1:PORT so dg_plist.html can use a synchronous
       XHR to /proxy (file:// would be cross-origin and async-only). */
    DGHttpServer *srv = [DGHttpServer shared];
    BOOL ok = [srv start];
    NSLog(@"[DG] server ok=%d port=%ld", (int)ok, (long)srv.port);
    if (ok) {
        NSString *u = [NSString stringWithFormat:@"http://127.0.0.1:%ld/index.html", (long)srv.port];
        [wv loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:u]]];
        NSLog(@"[DG] loading %@", u);
    } else {
        [wv loadFileURL:index allowingReadAccessToURL:bundle];
        NSLog(@"[DG] fallback to file:// (proxy unavailable)");
    }
}

- (void)dealloc {
    if (_playerTimeObs) [_player removeTimeObserver:_playerTimeObs];
    [_sleepTimer invalidate];
    _sleepTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)evalJS:(NSString *)js {
    if (!js.length) return;
    if ([NSThread isMainThread]) {
        [self.web evaluateJavaScript:js completionHandler:nil];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self.web evaluateJavaScript:js completionHandler:nil]; });
    }
}

#pragma mark - App state

- (NSString *)statePath {
    return [DGDocumentsPath() stringByAppendingPathComponent:@"appstate.json"];
}

- (void)pushState {
    NSString *json = [NSString stringWithContentsOfFile:[self statePath]
                                              encoding:NSUTF8StringEncoding error:NULL] ?: @"{}";
    [self evalJS:[NSString stringWithFormat:@"if(window.__initStore)window.__initStore(%@);", DGJSQuote(json)]];
}

- (void)saveState:(NSString *)json {
    [(json ?: @"{}") writeToFile:[self statePath] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

#pragma mark - WKScriptMessageHandler

- (void)userContentController:(WKUserContentController *)ucc didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *b = (NSDictionary *)message.body;
    NSString *op = b[@"op"];

    if ([op isEqualToString:@"http"])              { [self handleHTTP:b]; }
    else if ([op isEqualToString:@"result"])       { [self handleResult:b]; }
    else if ([op isEqualToString:@"download"])     { [self handleDownload:b]; }
    else if ([op isEqualToString:@"store"])        { [self saveState:b[@"json"]]; }
    else if ([op isEqualToString:@"play"])         { [self handlePlay:b]; }
    else if ([op isEqualToString:@"pause"])        { [self handlePlayerPause]; }
    else if ([op isEqualToString:@"resume"])       { [self handlePlayerResume]; }
    else if ([op isEqualToString:@"seek"])         { [self handlePlayerSeek:b]; }
    else if ([op isEqualToString:@"stop"])         { [self stopPlayer]; }
    else if ([op isEqualToString:@"settimer"])     { [self handleSetTimer:b]; }
    else if ([op isEqualToString:@"loaded"])       {
        NSLog(@"[DG] source engine ready");
        [self evalJS:@"window.__dgLog&&window.__dgLog('native','engine loaded');"];
    }
    else if ([op isEqualToString:@"log"])          { NSLog(@"[DG][web] %@", b[@"msg"]); }
}

- (void)handleHTTP:(NSDictionary *)b {
    id rid = b[@"id"] ?: @0;
    NSString *urlString = b[@"url"];
    NSDictionary *opts = @{};
    if ([b[@"opts"] isKindOfClass:[NSString class]]) {
        NSData *d = [(NSString *)b[@"opts"] dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if ([parsed isKindOfClass:[NSDictionary class]]) opts = parsed;
    }

    NSURL *url = [NSURL URLWithString:(urlString ?: @"")];
    if (!url || !url.scheme) {
        [self respond:rid ok:NO status:0 headers:@"{}" body:@"bad_url"];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    NSString *method = opts[@"method"];
    req.HTTPMethod = ([method isKindOfClass:[NSString class]] && [method length])
        ? [method uppercaseString] : @"GET";

    NSDictionary *headers = opts[@"headers"];
    if ([headers isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in headers) {
            id v = headers[k];
            if ([k isKindOfClass:[NSString class]] && v) {
                [req setValue:[NSString stringWithFormat:@"%@", v] forHTTPHeaderField:k];
            }
        }
    }
    if (![req valueForHTTPHeaderField:@"User-Agent"]) {
        /* Must be a well-formed UA: the truncated form makes several music
           gateways answer with an HTML block page instead of JSON. */
        [req setValue:@"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
          forHTTPHeaderField:@"User-Agent"];
    }
    double timeoutMs = [opts[@"timeout"] doubleValue];
    if (timeoutMs <= 0) timeoutMs = 15000.0;
    req.timeoutInterval = timeoutMs / 1000.0;

    id bodyObj = opts[@"body"];
    if ([bodyObj isKindOfClass:[NSString class]]) {
        req.HTTPBody = [(NSString *)bodyObj dataUsingEncoding:NSUTF8StringEncoding];
    } else if ([bodyObj isKindOfClass:[NSDictionary class]] || [bodyObj isKindOfClass:[NSArray class]]) {
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:bodyObj options:0 error:NULL];
    }

    /* One shared session: the source engine fires 20-30 concurrent requests per lookup. */
    static NSURLSession *dgSession;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *sc = [NSURLSessionConfiguration defaultSessionConfiguration];
        sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        sc.HTTPMaximumConnectionsPerHost = 12;
        dgSession = [NSURLSession sessionWithConfiguration:sc];
    });

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [dgSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = 0;
            NSDictionary *hdrs = @{};
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                status = http.statusCode;
                hdrs = http.allHeaderFields ?: @{};
            }
            NSString *ct = @"";
            for (NSString *k in hdrs) {
                if ([k isKindOfClass:[NSString class]] &&
                    [k caseInsensitiveCompare:@"Content-Type"] == NSOrderedSame) {
                    ct = [NSString stringWithFormat:@"%@", hdrs[k]].lowercaseString;
                    break;
                }
            }

            /* The engine's guard turns the JS string back into bytes with
               `charCodeAt(i) & 0xFF` (Latin-1). Decoding audio as UTF-8 destroys
               every byte > 0x7F, so magic sniffing fails ("guard: unknown magic").
               Text-ish payloads keep UTF-8 (JSON must stay readable). */
            NSUInteger firstByte = 0;
            BOOL hasFirst = NO;
            if (data.length) {
                const unsigned char *p = data.bytes;
                NSUInteger i = 0;
                while (i < data.length && (p[i] == ' ' || p[i] == '\t' || p[i] == '\r' || p[i] == '\n')) i++;
                if (i < data.length) { firstByte = p[i]; hasFirst = YES; }
            }
            BOOL looksJson = (hasFirst && (firstByte == '{' || firstByte == '['));
            BOOL textish = (looksJson ||
                            [ct rangeOfString:@"json"].location != NSNotFound ||
                            [ct rangeOfString:@"text/"].location != NSNotFound ||
                            [ct rangeOfString:@"javascript"].location != NSNotFound ||
                            [ct rangeOfString:@"xml"].location != NSNotFound);

            /* A probe (Range) request only needs the header bytes. If the origin
               ignores Range and streams the whole track, keep the payload small:
               pushing megabytes through evaluateJavaScript would stall the UI. */
            NSString *reqRange = [req valueForHTTPHeaderField:@"Range"];
            NSData *payload = data;
            if (reqRange.length && data.length > 65536) {
                payload = [data subdataWithRange:NSMakeRange(0, 65536)];
            }

            NSString *body = @"";
            if (payload.length) {
                if (textish) {
                    body = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
                    if (!body) {
                        NSStringEncoding gbk = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                        body = [[NSString alloc] initWithData:payload encoding:gbk] ?: @"";
                    }
                } else {
                    /* byte-preserving: one char per byte */
                    body = [[NSString alloc] initWithData:payload encoding:NSISOLatin1StringEncoding] ?: @"";
                }
            }
            NSString *hj = @"{}";
            NSData *hd = [NSJSONSerialization dataWithJSONObject:hdrs options:0 error:NULL];
            if (hd) hj = [[NSString alloc] initWithData:hd encoding:NSUTF8StringEncoding] ?: @"{}";

            /* An HTML/XML page is never a usable payload for this app: the engine's
               guard aborts the whole channel chain on it. Decide on the raw first
               byte, so binary bodies are judged without any decoding involved. */
            BOOL htmlType = (ct.length > 0 && [ct rangeOfString:@"html"].location != NSNotFound);
            BOOL looksMarkup = (htmlType || (hasFirst && firstByte == '<'));

            if (error || status >= 400 || status == 0) {
                NSString *m = [NSString stringWithFormat:@"http %ld %@ %@",
                               (long)status, url.host ?: @"",
                               error ? [NSString stringWithFormat:@"%@(%ld)", error.localizedDescription, (long)error.code] : @"-"];
                [weakSelf evalJS:[NSString stringWithFormat:@"window.__dgLog&&window.__dgLog('net',%@);",
                                  DGJSQuote(m)]];
            } else if (looksMarkup) {
                NSString *m = [NSString stringWithFormat:@"html %ld %@%@ ct=%@",
                               (long)status, url.host ?: @"", url.path ?: @"", ct];
                if (m.length > 100) m = [m substringToIndex:100];
                [weakSelf evalJS:[NSString stringWithFormat:@"window.__dgLog&&window.__dgLog('net',%@);",
                                  DGJSQuote(m)]];
            }

            /* Compact trace of the responses that matter: the engine's 64-byte
               Range probes (what the payload guard actually inspects) and any
               failure. Normal JSON calls stay silent so the log stays readable. */
            BOOL interesting = (reqRange.length > 0 || error || status < 200 || status >= 400 || looksMarkup);
            if (interesting) {
                NSString *b0 = hasFirst ? [NSString stringWithFormat:@"%02X", (unsigned)firstByte] : @"-";
                NSString *trace = [NSString stringWithFormat:@"%@%ld %@%@ ct=%@ b0=%@ n=%lu",
                                   (reqRange.length ? @"R " : @""), (long)status,
                                   url.host ?: @"", url.path ?: @"", ct, b0,
                                   (unsigned long)data.length];
                if (trace.length > 110) trace = [trace substringToIndex:110];
                [weakSelf evalJS:[NSString stringWithFormat:@"window.__dgLog&&window.__dgLog('req',%@);",
                                  DGJSQuote(trace)]];
            }

            /* Only 2xx/3xx with a non-markup body count as success. Feeding an
               error page back as a normal response poisons the source engine's
               payload guard ("guard: text/html payload"), which then aborts the
               whole channel chain — including the channels that would work. */
            BOOL ok = (!error && status >= 200 && status < 400 && !looksMarkup);

            [weakSelf respond:rid ok:ok status:status headers:hj body:body];
        }];
    [task resume];
}

- (void)respond:(id)rid ok:(BOOL)ok status:(NSInteger)status headers:(NSString *)hj body:(NSString *)body {
    NSString *js = [NSString stringWithFormat:@"if(window.__resp)window.__resp(%@,%@,%ld,%@,%@);",
                    rid, ok ? @"true" : @"false", (long)status, DGJSQuote(hj), DGJSQuote(body)];
    [self evalJS:js];
}

- (void)handleResult:(NSDictionary *)b {
    NSString *js = [NSString stringWithFormat:@"if(window.__onUrl)window.__onUrl(%@,%@);",
                    DGJSQuote(b[@"id"]), DGJSQuote(b[@"url"])];
    [self evalJS:js];
}

- (void)handleDownload:(NSDictionary *)b {
    NSString *urlString = b[@"url"];
    NSURL *url = [NSURL URLWithString:(urlString ?: @"")];
    NSString *dlId = [b[@"id"] isKindOfClass:[NSString class]] ? b[@"id"] : @"";
    NSString *rawName = [b[@"name"] isKindOfClass:[NSString class]] ? b[@"name"] : @"song.mp3";
    NSString *name = [[rawName stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
                        stringByReplacingOccurrencesOfString:@":" withString:@"_"];

    if (!url || !url.scheme) {
        [self finishDownload:dlId ok:NO name:name];
        return;
    }

    DGDownloader *dl = [[DGDownloader alloc] init];
    __weak typeof(self) weakSelf = self;
    dl.onProgress = ^(double pct) {
        [weakSelf evalJS:[NSString stringWithFormat:@"if(window.__onProgress)window.__onProgress(%@,%f);",
                          DGJSQuote(dlId), pct]];
    };
    dl.onFinish = ^(BOOL ok, NSString *fileName) {
        [weakSelf finishDownload:dlId ok:ok name:fileName];
        [weakSelf.downloads removeObject:dl];
    };
    [self.downloads addObject:dl];   /* keep alive until the task finishes */
    [dl startWithURL:url fileName:name];
}

- (void)finishDownload:(NSString *)dlId ok:(BOOL)ok name:(NSString *)name {
    [self evalJS:[NSString stringWithFormat:@"if(window.__onDownload)window.__onDownload(%@,%@,%@);",
                  DGJSQuote(dlId), ok ? @"true" : @"false", DGJSQuote(name)]];
}

#pragma mark - Native audio player

- (void)pushPlayerEvent:(NSDictionary *)ev {
    NSData *d = [NSJSONSerialization dataWithJSONObject:ev options:0 error:NULL];
    if (!d) return;
    NSString *json = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!json.length) return;
    [self evalJS:[NSString stringWithFormat:@"if(window.__player)window.__player(%@);", json]];
}

- (void)handlePlay:(NSDictionary *)b {
    NSString *us = [b[@"url"] isKindOfClass:[NSString class]] ? b[@"url"] : @"";
    NSURL *url = [NSURL URLWithString:us];
    if (!url || !url.scheme) {
        [self pushPlayerEvent:@{@"ev": @"error", @"msg": @"bad_url"}];
        return;
    }

    [self stopPlayer];

    NSMutableDictionary *assetOpts = [NSMutableDictionary dictionary];
    NSMutableDictionary *hdr = [NSMutableDictionary dictionary];
    hdr[@"User-Agent"] = DGMediaUA();
    NSString *referer = DGRefererForURL(url);
    if (referer.length) hdr[@"Referer"] = referer;
    assetOpts[@"AVURLAssetHTTPHeaderFieldsKey"] = hdr;

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:assetOpts];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    self.player = [AVPlayer playerWithPlayerItem:item];
    self.player.automaticallyWaitsToMinimizeStalling = YES;
    self.playerUrl = us;
    self.playerLastRate = 0.0f;

    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onItemEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    [nc addObserver:self selector:@selector(onItemFailed:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];
    [nc addObserver:self selector:@selector(onItemStalled:) name:AVPlayerItemPlaybackStalledNotification object:item];

    __weak typeof(self) weakSelf = self;
    self.playerTimeObs = [self.player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.5, 600)
                                                                   queue:dispatch_get_main_queue()
                                                              usingBlock:^(CMTime t) { [weakSelf playerTick]; }];

    [self.player play];
    [self pushPlayerEvent:@{@"ev": @"loadstart", @"url": us, @"referer": referer ?: @""}];
}

- (void)playerTick {
    AVPlayerItem *item = self.player.currentItem;
    if (!item) return;

    double t = CMTimeGetSeconds(self.player.currentTime);
    if (!isfinite(t) || t < 0) t = 0;
    double dur = CMTimeGetSeconds(item.duration);
    if (!isfinite(dur) || dur < 0) dur = 0;
    double buf = 0;
    NSArray *ranges = item.loadedTimeRanges;
    if (ranges.count) {
        CMTimeRange r = [[ranges lastObject] CMTimeRangeValue];
        double e = CMTimeGetSeconds(CMTimeRangeGetEnd(r));
        if (isfinite(e) && e > 0) buf = e;
    }

    NSMutableDictionary *ev = [NSMutableDictionary dictionary];
    ev[@"ev"] = @"time";
    ev[@"t"] = @(t);
    ev[@"dur"] = @(dur);
    ev[@"buf"] = @(buf);
    ev[@"st"] = @((long)item.status);
    if (item.status == AVPlayerItemStatusFailed) {
        NSError *e = item.error;
        ev[@"err"] = e.localizedDescription ?: @"item failed";
        ev[@"code"] = @((long)e.code);
    }
    [self pushPlayerEvent:ev];

    float rate = self.player.rate;
    if ((rate > 0.01f) != (self.playerLastRate > 0.01f)) {
        self.playerLastRate = rate;
        [self pushPlayerEvent:@{@"ev": rate > 0.01f ? @"playing" : @"paused"}];
    }
}

- (void)onItemEnded:(NSNotification *)n {
    /* "Stop after this track" is honoured here in the native layer. Doing it in
       JS alone is unreliable: if the JS handler bails out (or the web process
       is throttled) the item still ends and the app would keep playing the
       next track. */
    if (self.endOfTrackStop) {
        self.endOfTrackStop = NO;
        [self.sleepTimer invalidate];
        self.sleepTimer = nil;
        [self.player pause];
        [self pushPlayerEvent:@{@"ev": @"endstop"}];
        return;
    }
    [self pushPlayerEvent:@{@"ev": @"ended"}];
}
- (void)onItemStalled:(NSNotification *)n { [self pushPlayerEvent:@{@"ev": @"stalled"}]; }

- (void)handleSetTimer:(NSDictionary *)b {
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    self.endOfTrackStop = [b[@"endstop"] boolValue];
    self.timerFired = NO;

    double untilMs = [b[@"until"] doubleValue];
    if (untilMs <= 0) {
        [self evalJS:@"window.__dgLog&&window.__dgLog('timer','native timer cleared');"];
        return;
    }
    NSTimeInterval delay = (untilMs / 1000.0) - [[NSDate date] timeIntervalSince1970];
    if (delay <= 0) { [self fireSleepTimer]; return; }

    __weak typeof(self) weakSelf = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:delay
                                        repeats:NO
                                          block:^(NSTimer *tt) { [weakSelf fireSleepTimer]; }];
    /* NSRunLoopCommonModes keeps it firing even while a scroll view is tracking. */
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    self.sleepTimer = t;
    [self evalJS:[NSString stringWithFormat:
                  @"window.__dgLog&&window.__dgLog('timer','native armed %.0fs');", delay]];
}

- (void)fireSleepTimer {
    if (self.timerFired) return;
    self.timerFired = YES;
    self.endOfTrackStop = NO;
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    [self.player pause];
    [self pushPlayerEvent:@{@"ev": @"timerfired"}];
}

- (void)onItemFailed:(NSNotification *)n {
    NSError *e = n.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
    [self pushPlayerEvent:@{@"ev": @"error",
                            @"msg": e.localizedDescription ?: @"failed to play to end",
                            @"code": @((long)e.code)}];
}

- (void)handlePlayerPause  { [self.player pause]; }
- (void)handlePlayerResume {
    if (!self.player) return;
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    [self.player play];
}

- (void)handlePlayerSeek:(NSDictionary *)b {
    if (!self.player) return;
    double t = [b[@"t"] doubleValue];
    if (!isfinite(t) || t < 0) t = 0;
    [self.player seekToTime:CMTimeMakeWithSeconds(t, 600)
            toleranceBefore:kCMTimeZero
               toleranceAfter:kCMTimeZero];
}

- (void)stopPlayer {
    if (self.playerTimeObs) {
        [self.player removeTimeObserver:self.playerTimeObs];
        self.playerTimeObs = nil;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.player pause];
    self.player = nil;
    self.playerUrl = nil;
    self.playerLastRate = 0.0f;
}

#pragma mark - WKNavigationDelegate / WKUIDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self pushState];
    [self evalJS:@"if(window.__onHostReady)window.__onHostReady();"];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    NSLog(@"[DG] navigation failed: %@", error.localizedDescription);
}

- (void)webView:(WKWebView *)webView
runJavaScriptAlertPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(void))completionHandler {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
                                                               message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                                          handler:^(UIAlertAction *a) { completionHandler(); }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    decisionHandler(WKNavigationActionPolicyAllow);
}

@end

#pragma mark - App delegate

@interface DGAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation DGAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = [[DGViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([DGAppDelegate class]));
    }
}
