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
#import <JavaScriptCore/JavaScriptCore.h>
#import <MediaPlayer/MediaPlayer.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>
#import <stdlib.h>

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

#pragma mark - Native URL resolver (JavaScriptCore)

/* Background playback problem:
 * when the screen locks / app goes to background, iOS suspends the WKWebView
 * web-content process, so the page's `ended` handler never runs and the next
 * track is never resolved. AVPlayer itself keeps playing (audio background
 * mode + AVAudioSessionCategoryPlayback), so the queue has to advance in the
 * app process. plugin.js only needs Promise/Date/JSON (no DOM), so we run the
 * very same engine.js + plugin.js inside an in-process JSContext and give it
 * a *synchronous* AndroidBridge.http backed by NSURLSession. That makes
 * window.__invoke() complete synchronously (promise chains drain inside
 * evaluateScript) and lets native resolve the next song's URL with no page
 * involved. */

static NSString *DGMD5Hex(NSString *s) {
    NSData *d = [(s ?: @"") dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char out[CC_MD5_DIGEST_LENGTH];
    CC_MD5(d.bytes, (CC_LONG)d.length, out);
    NSMutableString *m = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [m appendFormat:@"%02x", out[i]];
    return m;
}

@interface DGResolver : NSObject
+ (instancetype)shared;
- (BOOL)loadLocked;
- (void)noteResult:(NSString *)cid url:(NSString *)url;
- (NSDictionary *)syncHTTP:(NSString *)us optsJson:(NSString *)optsJson;
- (void)resolveSource:(NSString *)source
              quality:(NSString *)quality
             infoJson:(NSString *)infoJson
           completion:(void (^)(NSString *url))completion;
@end

@implementation DGResolver {
    dispatch_queue_t _q;
    JSContext *_ctx;
    BOOL _triedLoad;
    NSTimeInterval _deadline;
    NSString *_expectId;
    NSString *_resultUrl;
    NSInteger _seq;
}

+ (instancetype)shared {
    static DGResolver *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[DGResolver alloc] init]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _q = dispatch_queue_create("com.dongge.resolver", DISPATCH_QUEUE_SERIAL);
        _seq = 0;
    }
    return self;
}

- (BOOL)loadLocked {
    if (_triedLoad) return _ctx != nil;
    _triedLoad = YES;
    NSString *root = [[[NSBundle mainBundle] bundleURL] URLByAppendingPathComponent:@"web"].path;
    NSString *eng = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"engine.js"]
                                              encoding:NSUTF8StringEncoding error:NULL];
    NSString *plg = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"plugin.js"]
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (!eng.length || !plg.length) {
        NSLog(@"[DG][jsc] engine.js / plugin.js missing in bundle");
        return NO;
    }

    JSContext *ctx = [[JSContext alloc] init];
    ctx.exceptionHandler = ^(JSContext *c, JSValue *e) {
        NSLog(@"[DG][jsc] exception: %@", [e toString]);
    };

    /* Minimal browser-ish globals. plugin.js only needs window/globalThis,
       Promise, Uint8Array and AndroidBridge; engine.js adds setTimeout (used
       only for request timeouts) and crypto.getRandomValues. */
    NSString *pre =
        @"var window = globalThis;"
        @"window.globalThis = globalThis;"
        @"if (!window.crypto) { window.crypto = { getRandomValues: function(a){"
        @"  for (var i = 0; i < a.length; i++) a[i] = Math.floor(Math.random() * 256); return a; } }; }"
        @"window.addEventListener = function(){};"
        @"window.removeEventListener = function(){};"
        @"function setTimeout(fn, ms){ return 0; }"
        @"function clearTimeout(id){}"
        @"function setInterval(fn, ms){ return 0; }"
        @"function clearInterval(id){}"
        @"window.AndroidBridge = {"
        @"  http: function(id, url, opts){"
        @"    var r = __dgHttp(String(url), String(opts || '{}'));"
        @"    window.__resp(id, !!r.ok, r.status || 0, r.headers || '{}', r.body == null ? '' : String(r.body));"
        @"  },"
        @"  md5: function(s){ return String(__dgMd5(String(s))); },"
        @"  onInited: function(){}, onAlert: function(){}, onLoaded: function(){},"
        @"  onResult: function(cid, url){ __dgOnResult(String(cid), url == null ? '' : String(url)); }"
        @"};";
    [ctx evaluateScript:pre];

    __weak DGResolver *ws = self;
    ctx[@"__dgHttp"] = ^JSValue *(NSString *url, NSString *optsJson) {
        JSContext *cur = [JSContext currentContext];
        DGResolver *ss = ws;
        if (!ss) return [JSValue valueWithUndefinedInContext:cur];
        NSDictionary *r = [ss syncHTTP:url optsJson:optsJson];
        return cur ? [JSValue valueWithObject:r inContext:cur]
                   : [JSValue valueWithUndefinedInContext:cur];
    };
    ctx[@"__dgMd5"] = ^NSString *(NSString *s) { return DGMD5Hex(s ?: @""); };
    ctx[@"__dgOnResult"] = ^(id cid, id url) {
        [ws noteResult:(cid ? [NSString stringWithFormat:@"%@", cid] : @"")
                   url:(url ? [NSString stringWithFormat:@"%@", url] : @"")];
    };

    [ctx evaluateScript:eng];
    [ctx evaluateScript:plg];
    _ctx = ctx;
    JSValue *t = [ctx evaluateScript:@"typeof window.__invoke"];
    NSLog(@"[DG][jsc] resolver loaded (__invoke=%@)", [t toString]);
    return YES;
}

/* Called from JS synchronously (same thread = resolver queue). */
- (void)noteResult:(NSString *)cid url:(NSString *)url {
    if (_expectId && [cid isEqualToString:_expectId]) {
        _resultUrl = url ?: @"";
    }
}

/* Synchronous GET/POST used by the JSContext bridge. Runs on the resolver
   queue, never on main. Mirrors the header/body handling of handleHTTP: so
   plugin.js behaves identically to when it runs inside the page. */
- (NSDictionary *)syncHTTP:(NSString *)us optsJson:(NSString *)optsJson {
    NSDictionary *fail = @{@"ok": @NO, @"status": @0, @"headers": @"{}", @"body": @""};
    if (!us.length) return fail;
    if (_deadline > 0 && [[NSDate date] timeIntervalSince1970] > _deadline) return fail;

    NSDictionary *opts = @{};
    if (optsJson.length) {
        NSData *od = [optsJson dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = [NSJSONSerialization JSONObjectWithData:od options:0 error:NULL];
        if ([parsed isKindOfClass:[NSDictionary class]]) opts = parsed;
    }
    NSURL *url = [NSURL URLWithString:us];
    if (!url || !url.scheme) return fail;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    double tmo = [opts[@"timeout"] doubleValue] / 1000.0;
    if (tmo <= 0 || tmo > 8) tmo = 8;
    req.timeoutInterval = tmo;
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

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
        [req setValue:DGMediaUA() forHTTPHeaderField:@"User-Agent"];
    }
    if (![req valueForHTTPHeaderField:@"Accept"]) {
        [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    }
    id bodyObj = opts[@"body"];
    if ([bodyObj isKindOfClass:[NSString class]]) {
        req.HTTPBody = [(NSString *)bodyObj dataUsingEncoding:NSUTF8StringEncoding];
    } else if ([bodyObj isKindOfClass:[NSDictionary class]] || [bodyObj isKindOfClass:[NSArray class]]) {
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:bodyObj options:0 error:NULL];
    }

    __block NSData *out = nil;
    __block NSString *ctype = @"";
    __block NSInteger code = 0;
    __block NSString *hdrJson = @"{}";
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
            out = d;
            if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
                NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
                code = h.statusCode;
                id ct = h.allHeaderFields[@"Content-Type"] ?: h.allHeaderFields[@"content-type"];
                ctype = [ct isKindOfClass:[NSString class]] ? ct : @"";
                NSMutableDictionary *hh = [NSMutableDictionary dictionary];
                for (id k in h.allHeaderFields) {
                    hh[[k description]] = [h.allHeaderFields[k] description];
                }
                NSData *hd = [NSJSONSerialization dataWithJSONObject:hh options:0 error:NULL];
                if (hd) hdrJson = [[NSString alloc] initWithData:hd encoding:NSUTF8StringEncoding] ?: @"{}";
            }
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((tmo + 2.0) * NSEC_PER_SEC)));
    if (!out) return fail;
    NSString *body = [[DGHttpServer shared] decode:out contentType:ctype] ?: @"";
    return @{@"ok": @YES, @"status": @(code), @"headers": hdrJson, @"body": body};
}

- (void)resolveSource:(NSString *)source
              quality:(NSString *)quality
             infoJson:(NSString *)infoJson
           completion:(void (^)(NSString *))completion {
    dispatch_async(_q, ^{
        NSString *url = @"";
        if ([self loadLocked]) {
            self->_deadline = [[NSDate date] timeIntervalSince1970] + 25.0;
            self->_seq += 1;
            NSString *cid = [NSString stringWithFormat:@"nr%ld", (long)self->_seq];
            self->_expectId = cid;
            self->_resultUrl = @"";
            /* Same call the page makes: window.__invoke(callId, source, quality, infoJson) */
            NSString *js = [NSString stringWithFormat:@"window.__invoke(%@, %@, %@, JSON.parse(%@));",
                            DGJSQuote(cid), DGJSQuote(source ?: @""),
                            DGJSQuote(quality ?: @"320k"), DGJSQuote(infoJson ?: @"{}")];
            [self->_ctx evaluateScript:js];
            url = self->_resultUrl ?: @"";
            self->_deadline = 0;
            self->_expectId = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(url);
        });
    });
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

#pragma mark - Song dict helpers

/* Two UIs feed the queue with slightly different field names:
   app.js      -> { source, mid, name, singer, album, pic, dur(sec) }
   dg_plist.js -> { source, id, title, artist, album, cover, duration(ms) } */
static NSString *DGSongStr(NSDictionary *s, NSString *k1, NSString *k2) {
    if (![s isKindOfClass:[NSDictionary class]]) return @"";
    id v = k1 ? s[k1] : nil;
    if (!v && k2) v = s[k2];
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return @"";
}

static NSString *DGSongTitle(NSDictionary *s)  { return DGSongStr(s, @"title", @"name"); }
static NSString *DGSongArtist(NSDictionary *s) { return DGSongStr(s, @"artist", @"singer"); }
static NSString *DGSongCover(NSDictionary *s)  { return DGSongStr(s, @"cover", @"pic"); }

static NSString *DGSongId(NSDictionary *s) {
    for (NSString *k in @[@"id", @"mid", @"songmid", @"hash", @"songId", @"rid"]) {
        NSString *v = DGSongStr(s, k, nil);
        if (v.length) return v;
    }
    return @"";
}

/* Duration in milliseconds regardless of which UI produced the dict. */
static double DGSongDurMs(NSDictionary *s) {
    if (![s isKindOfClass:[NSDictionary class]]) return 0;
    id v = s[@"duration"];
    if ([v isKindOfClass:[NSNumber class]] && [v doubleValue] > 0) return [v doubleValue];
    if ([v isKindOfClass:[NSString class]] && [v doubleValue] > 0) return [v doubleValue];
    v = s[@"dur"];
    if ([v isKindOfClass:[NSNumber class]] && [v doubleValue] > 0) return [v doubleValue] * 1000.0;
    if ([v isKindOfClass:[NSString class]] && [v doubleValue] > 0) return [v doubleValue] * 1000.0;
    return 0;
}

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
/* Wall-clock deadline of the sleep timer (epoch seconds, 0 = off). Checked
   against [NSDate date] on a short repeating timer so suspension/drift of the
   run loop cannot lose the shot. */
@property (nonatomic, assign) NSTimeInterval timerDeadline;
/* Playback queue mirrored from the page (DG.setQueue). Native owns auto-advance
   so it keeps working while the WKWebView process is suspended in background. */
@property (nonatomic, strong) NSMutableArray *queue;
@property (nonatomic, assign) NSInteger queueIdx;
@property (nonatomic, copy) NSString *queueMode;   /* LOOP / SINGLE / SHUFFLE */
@property (nonatomic, strong) NSDictionary *nowPlaying;
@property (nonatomic, assign) BOOL resolvingNext;
@property (nonatomic, assign) NSInteger playGen;
- (void)handleSetTimer:(NSDictionary *)b;
- (void)fireSleepTimer;
- (void)onForeground;
- (void)handleQueue:(NSDictionary *)b;
- (void)startPlaybackURL:(NSString *)us;
- (void)advanceNative:(NSInteger)dir fromEnd:(BOOL)fromEnd;
- (void)tryAdvanceOrder:(NSArray *)order at:(NSInteger)pos fromEnd:(BOOL)fromEnd;
- (NSString *)musicInfoJSONForSong:(NSDictionary *)s;
- (void)setupRemoteCommands;
- (void)updateNowPlaying;
- (void)pushSyncState;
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

    self.queue = [NSMutableArray array];
    self.queueMode = @"LOOP";
    [self setupRemoteCommands];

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
    else if ([op isEqualToString:@"queue"])        { [self handleQueue:b]; }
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

- (void)handleQueue:(NSDictionary *)b {
    if (!self.queue) self.queue = [NSMutableArray array];
    NSString *listJson = [b[@"list"] isKindOfClass:[NSString class]] ? b[@"list"] : nil;
    if (listJson.length) {
        NSData *d = [listJson dataUsingEncoding:NSUTF8StringEncoding];
        id arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if ([arr isKindOfClass:[NSArray class]]) {
            self.queue = [NSMutableArray arrayWithArray:(NSArray *)arr];
        }
    }
    NSInteger idx = [b[@"idx"] integerValue];
    NSString *mode = [[b[@"mode"] description] uppercaseString];
    if (mode.length) self.queueMode = mode;
    if (!self.queueMode.length) self.queueMode = @"LOOP";
    NSInteger count = (NSInteger)self.queue.count;
    if (idx < 0) idx = 0;
    if (count > 0 && idx >= count) idx = 0;
    self.queueIdx = idx;
    if (count > 0) {
        id s = self.queue[(NSUInteger)idx];
        if ([s isKindOfClass:[NSDictionary class]]) self.nowPlaying = s;
    }
    NSLog(@"[DG] queue synced: %ld songs, idx=%ld, mode=%@", (long)count, (long)idx, self.queueMode);
}

- (NSString *)musicInfoJSONForSong:(NSDictionary *)s {
    NSString *source = DGSongStr(s, @"source", nil);
    NSString *sid = DGSongId(s);
    NSString *title = DGSongTitle(s);
    NSString *artist = DGSongArtist(s);
    NSString *album = DGSongStr(s, @"album", @"albumName");
    NSString *cover = DGSongCover(s);
    double durMs = DGSongDurMs(s);
    NSMutableDictionary *info = [@{
        @"source": source ?: @"",
        @"songmid": sid, @"id": sid, @"rid": sid, @"hash": sid,
        @"name": title ?: @"", @"title": title ?: @"",
        @"singer": artist ?: @"", @"artist": artist ?: @"",
        @"interval": @((NSInteger)llround(durMs / 1000.0)),
        @"contentId": sid, @"copyrightId": sid, @"songId": sid, @"mediaMid": @"",
        @"album": album ?: @"", @"albumName": album ?: @"", @"cover": cover ?: @"",
        @"types": @[@{@"type": @"320k", @"size": @"0"},
                    @{@"type": @"128k", @"size": @"0"},
                    @{@"type": @"flac", @"size": @"0"}],
        @"_types": @{@"128k": @{@"size": @"0"},
                     @"320k": @{@"size": @"0"},
                     @"flac": @{@"size": @"0"}}
    } mutableCopy];
    if ([s[@"extra"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *ex = s[@"extra"];
        for (id k in ex) {
            if ([k isKindOfClass:[NSString class]] && ex[k] && ex[k] != [NSNull null]) info[k] = ex[k];
        }
    }
    NSString *bvid = DGSongStr(s, @"bvid", nil);
    if (bvid.length) info[@"bvid"] = bvid;
    NSData *d = [NSJSONSerialization dataWithJSONObject:info options:0 error:NULL];
    return d ? ([[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"{}") : @"{}";
}

- (void)handlePlay:(NSDictionary *)b {
    NSString *us = [b[@"url"] isKindOfClass:[NSString class]] ? b[@"url"] : @"";
    NSURL *url = [NSURL URLWithString:us];
    if (!url || !url.scheme) {
        [self pushPlayerEvent:@{@"ev": @"error", @"msg": @"bad_url"}];
        return;
    }
    [self startPlaybackURL:us];
}

- (void)startPlaybackURL:(NSString *)us {
    NSURL *url = [NSURL URLWithString:us];
    if (!url || !url.scheme) return;

    self.playGen += 1;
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
    [self updateNowPlaying];
    [self pushPlayerEvent:@{@"ev": @"loadstart", @"url": us, @"referer": referer ?: @""}];
}

/* ============ native queue advance (works while backgrounded / locked) ============ */

- (void)onItemEnded:(NSNotification *)n {
    /* "Stop after this track" is honoured here in the native layer. Doing it in
       JS alone is unreliable: if the JS handler bails out (or the web process
       is throttled) the item still ends and the app would keep playing the
       next track. */
    if (self.endOfTrackStop) {
        self.endOfTrackStop = NO;
        self.timerDeadline = 0;
        [self.sleepTimer invalidate];
        self.sleepTimer = nil;
        [self.player pause];
        [self updateNowPlaying];
        [self pushPlayerEvent:@{@"ev": @"endstop"}];
        return;
    }
    /* WKWebView's JS is frozen once the app is in background / screen locked,
       so the page's `ended` handler will never run. Advance the queue here in
       the app process: resolve the next song's URL with the JSContext engine
       and hand it straight to AVPlayer. */
    if (self.queue.count > 0) {
        [self advanceNative:1 fromEnd:YES];
        return;
    }
    [self pushPlayerEvent:@{@"ev": @"ended"}];
}

- (void)advanceNative:(NSInteger)dir fromEnd:(BOOL)fromEnd {
    if (self.resolvingNext) return;
    NSInteger count = (NSInteger)self.queue.count;
    if (count <= 0) {
        if (fromEnd) [self pushPlayerEvent:@{@"ev": @"ended"}];
        return;
    }
    self.resolvingNext = YES;
    self.playGen += 1;
    NSInteger idx = self.queueIdx;
    if (idx < 0 || idx >= count) idx = 0;
    NSString *mode = self.queueMode.length ? self.queueMode : @"LOOP";

    NSMutableArray *order = [NSMutableArray array];
    if (fromEnd && [mode isEqualToString:@"SINGLE"]) {
        [order addObject:@(idx)];
    } else if ([mode isEqualToString:@"SHUFFLE"]) {
        NSInteger n = idx;
        if (count > 1) {
            while (n == idx) n = (NSInteger)arc4random_uniform((uint32_t)count);
        }
        [order addObject:@(n)];
    }
    /* candidates for retry / fallback: next tracks in the given direction */
    for (NSInteger i = 1; i <= count && order.count < 6; i++) {
        NSInteger n = (idx + dir * i) % count;
        if (n < 0) n += count;
        if (![order containsObject:@(n)]) [order addObject:@(n)];
    }
    [self tryAdvanceOrder:order at:0 fromEnd:fromEnd];
}

- (void)tryAdvanceOrder:(NSArray *)order at:(NSInteger)pos fromEnd:(BOOL)fromEnd {
    if (pos >= (NSInteger)order.count) {
        self.resolvingNext = NO;
        if (fromEnd) [self pushPlayerEvent:@{@"ev": @"ended"}];
        return;
    }
    NSInteger nextIdx = [order[(NSUInteger)pos] integerValue];
    if (nextIdx < 0 || nextIdx >= (NSInteger)self.queue.count) {
        [self tryAdvanceOrder:order at:pos + 1 fromEnd:fromEnd];
        return;
    }
    id obj = self.queue[(NSUInteger)nextIdx];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        [self tryAdvanceOrder:order at:pos + 1 fromEnd:fromEnd];
        return;
    }
    NSDictionary *song = (NSDictionary *)obj;
    NSString *source = DGSongStr(song, @"source", nil);
    if (!source.length) {
        [self tryAdvanceOrder:order at:pos + 1 fromEnd:fromEnd];
        return;
    }
    NSString *title = DGSongTitle(song) ?: @"";
    NSString *artist = DGSongArtist(song) ?: @"";
    NSString *infoJson = [self musicInfoJSONForSong:song];

    [self pushPlayerEvent:@{@"ev": @"resolving", @"idx": @(nextIdx),
                            @"title": title, @"artist": artist}];
    __weak typeof(self) ws = self;
    NSInteger gen = self.playGen;
    [[DGResolver shared] resolveSource:source quality:@"320k" infoJson:infoJson
                            completion:^(NSString *url) {
        DGViewController *ss = ws;
        if (!ss) return;
        /* A newer play/advance started while we were resolving -> discard. */
        if (gen != ss.playGen) return;
        NSString *u = url ?: @"";
        if (u.length < 8 || ![u hasPrefix:@"http"]) {
            NSLog(@"[DG] native resolve failed idx=%ld %@ %@ - %@", (long)nextIdx, source,
                  DGSongId(song), title);
            [ss tryAdvanceOrder:order at:pos + 1 fromEnd:fromEnd];
            return;
        }
        ss.queueIdx = nextIdx;
        ss.nowPlaying = song;
        ss.resolvingNext = NO;
        [ss startPlaybackURL:u];
        [ss pushPlayerEvent:@{@"ev": @"track", @"idx": @(nextIdx),
                              @"title": title, @"artist": artist,
                              @"cover": DGSongCover(song) ?: @"",
                              @"durMs": @(DGSongDurMs(song))}];
    }];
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
    [self updateNowPlaying];

    float rate = self.player.rate;
    if ((rate > 0.01f) != (self.playerLastRate > 0.01f)) {
        self.playerLastRate = rate;
        [self pushPlayerEvent:@{@"ev": rate > 0.01f ? @"playing" : @"paused"}];
    }
}

- (void)onItemStalled:(NSNotification *)n { [self pushPlayerEvent:@{@"ev": @"stalled"}]; }

- (void)handleSetTimer:(NSDictionary *)b {
    self.endOfTrackStop = [b[@"endstop"] boolValue];
    self.timerFired = NO;

    double untilMs = [b[@"until"] doubleValue];
    if (untilMs <= 0) {
        self.timerDeadline = 0;
        [self.sleepTimer invalidate];
        self.sleepTimer = nil;
        return;
    }
    double deadline = untilMs / 1000.0;
    self.timerDeadline = deadline;
    if (deadline <= [[NSDate date] timeIntervalSince1970]) { [self fireSleepTimer]; return; }

    /* Repeating short timer checked against wall-clock time: keeps firing in
       background while audio is active, and self-heals if one tick is delayed
       (or if the app was suspended past the deadline and comes back). */
    [self.sleepTimer invalidate];
    __weak typeof(self) weakSelf = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5
                                        repeats:YES
                                          block:^(NSTimer *tt) {
        DGViewController *ss = weakSelf;
        if (!ss) return;
        if (ss.timerDeadline > 0 && [[NSDate date] timeIntervalSince1970] >= ss.timerDeadline) {
            [ss fireSleepTimer];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    self.sleepTimer = t;
    NSLog(@"[DG] native sleep timer armed, %.0fs left", deadline - [[NSDate date] timeIntervalSince1970]);
}

- (void)fireSleepTimer {
    if (self.timerFired) return;
    self.timerFired = YES;
    self.endOfTrackStop = NO;
    self.timerDeadline = 0;
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    [self.player pause];
    [self updateNowPlaying];
    [self pushPlayerEvent:@{@"ev": @"timerfired"}];
}

- (void)onItemFailed:(NSNotification *)n {
    NSError *e = n.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
    [self pushPlayerEvent:@{@"ev": @"error",
                            @"msg": e.localizedDescription ?: @"failed to play to end",
                            @"code": @((long)e.code)}];
}

- (void)handlePlayerPause  { [self.player pause]; [self updateNowPlaying]; }
- (void)handlePlayerResume {
    if (!self.player) return;
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    [self.player play];
    [self updateNowPlaying];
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
    self.resolvingNext = NO;
}

#pragma mark - Now Playing / remote commands / foreground sync

- (void)setupRemoteCommands {
    MPRemoteCommandCenter *rc = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) ws = self;
    [rc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        dispatch_async(dispatch_get_main_queue(), ^{ [ws handlePlayerResume]; });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        dispatch_async(dispatch_get_main_queue(), ^{ [ws handlePlayerPause]; });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            DGViewController *ss = ws;
            if (!ss) return;
            if (ss.player && ss.player.rate > 0.01f) [ss handlePlayerPause];
            else [ss handlePlayerResume];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        dispatch_async(dispatch_get_main_queue(), ^{ [ws advanceNative:1 fromEnd:NO]; });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        dispatch_async(dispatch_get_main_queue(), ^{ [ws advanceNative:-1 fromEnd:NO]; });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

- (void)updateNowPlaying {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSDictionary *song = self.nowPlaying;
    if (song) {
        NSString *t = DGSongTitle(song), *a = DGSongArtist(song);
        if (t.length) info[MPMediaItemPropertyTitle] = t;
        if (a.length) info[MPMediaItemPropertyArtist] = a;
    }
    double dur = 0, pos = 0;
    if (self.player) {
        pos = CMTimeGetSeconds(self.player.currentTime);
        if (!isfinite(pos) || pos < 0) pos = 0;
        if (self.player.currentItem) {
            dur = CMTimeGetSeconds(self.player.currentItem.duration);
            if (!isfinite(dur) || dur < 0) dur = 0;
        }
    }
    if (dur <= 0 && song) dur = DGSongDurMs(song) / 1000.0;
    info[MPMediaItemPropertyPlaybackDuration] = @(dur);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(pos);
    float rate = self.player ? self.player.rate : 0;
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(rate > 0.01f ? rate : 0.0);
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

- (void)onForeground {
    if (self.timerDeadline > 0 && [[NSDate date] timeIntervalSince1970] >= self.timerDeadline) {
        [self fireSleepTimer];
    }
    [self updateNowPlaying];
    [self pushSyncState];
}

- (void)pushSyncState {
    NSDictionary *song = self.nowPlaying;
    double pos = 0, dur = 0;
    if (self.player) {
        pos = CMTimeGetSeconds(self.player.currentTime);
        if (!isfinite(pos) || pos < 0) pos = 0;
        if (self.player.currentItem) {
            dur = CMTimeGetSeconds(self.player.currentItem.duration);
            if (!isfinite(dur) || dur < 0) dur = 0;
        }
    }
    double durMs = DGSongDurMs(song);
    if (dur <= 0 && durMs > 0) dur = durMs / 1000.0;
    if (durMs <= 0 && dur > 0) durMs = dur * 1000.0;

    NSArray *q = self.queue ?: @[];
    NSData *qd = [NSJSONSerialization dataWithJSONObject:q options:0 error:NULL];
    NSString *qjson = qd ? ([[NSString alloc] initWithData:qd encoding:NSUTF8StringEncoding] ?: @"[]") : @"[]";

    NSInteger tleft = 0;
    if (self.timerDeadline > 0) {
        double left = self.timerDeadline - [[NSDate date] timeIntervalSince1970];
        tleft = left > 0 ? (NSInteger)ceil(left) : 0;
    }
    BOOL playing = self.player && self.player.rate > 0.01f;
    NSDictionary *ev = @{
        @"ev": @"sync",
        @"list": qjson,
        @"idx": @(self.queueIdx),
        @"mode": self.queueMode ?: @"LOOP",
        @"has": @(self.player != nil),
        @"title": DGSongTitle(song) ?: @"",
        @"artist": DGSongArtist(song) ?: @"",
        @"cover": DGSongCover(song) ?: @"",
        @"durMs": @(durMs),
        @"pos": @(pos),
        @"playing": @(playing),
        @"timer": @(tleft),
        @"endstop": @(self.endOfTrackStop)
    };
    [self pushPlayerEvent:ev];
}

#pragma mark - WKNavigationDelegate / WKUIDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self pushState];
    [self evalJS:@"if(window.__onHostReady)window.__onHostReady();"];
    [self pushSyncState];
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
- (void)applicationDidEnterBackground:(UIApplication *)application {
    NSLog(@"[DG] entered background");
}
- (void)applicationWillEnterForeground:(UIApplication *)application {
    UIViewController *r = self.window.rootViewController;
    if ([r isKindOfClass:[DGViewController class]]) [(DGViewController *)r onForeground];
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    UIViewController *r = self.window.rootViewController;
    if ([r isKindOfClass:[DGViewController class]]) [(DGViewController *)r onForeground];
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([DGAppDelegate class]));
    }
}
