// Jembatan HTTP native iOS (ARC, NSURLSession, iOS 15.0+).
// Dipakai untuk Google OAuth Device Flow, Google Drive Resumable Sync (Tahap 2A),
// serta pengunduhan model whisper.cpp di Tahap 2C — tanpa ureq/aws-lc/ring di iOS.
#import <AuthenticationServices/AuthenticationServices.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern UIWindow *cancut_ios_active_window(void);

typedef int (*CanCutHttpCancelCb)(void *ctx);
typedef void (*CanCutHttpProgressCb)(void *ctx, uint64_t sent_bytes);
typedef int (*CanCutHttpStatusCb)(void *ctx, int status, const char *headers);
typedef int (*CanCutHttpChunkCb)(void *ctx, const uint8_t *data, size_t len);

static void write_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) {
        return;
    }
    const char *s = msg ? msg.UTF8String : "Galat jaringan iOS";
    size_t n = strlen(s);
    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(buf, s, n);
    buf[n] = '\0';
}

static NSString *ns_from_cstr(const char *s) {
    if (!s || s[0] == '\0') {
        return nil;
    }
    return [NSString stringWithUTF8String:s];
}

static char *dup_headers(NSHTTPURLResponse *resp) {
    if (!resp) {
        return NULL;
    }
    NSMutableString *out = [NSMutableString string];
    NSDictionary *fields = resp.allHeaderFields;
    for (id rawKey in fields) {
        id rawVal = fields[rawKey];
        if (!rawKey || !rawVal) {
            continue;
        }
        NSString *k = [[NSString stringWithFormat:@"%@", rawKey] lowercaseString];
        NSString *v = [NSString stringWithFormat:@"%@", rawVal];
        k = [[k stringByReplacingOccurrencesOfString:@"\r" withString:@""] stringByReplacingOccurrencesOfString:@"\n" withString:@""];
        v = [[v stringByReplacingOccurrencesOfString:@"\r" withString:@""] stringByReplacingOccurrencesOfString:@"\n" withString:@""];
        [out appendFormat:@"%@: %@\n", k, v];
    }
    const char *utf8 = out.UTF8String;
    if (!utf8) {
        return NULL;
    }
    size_t len = strlen(utf8);
    char *copy = (char *)malloc(len + 1);
    if (copy) {
        memcpy(copy, utf8, len + 1);
    }
    return copy;
}

static void apply_headers(NSMutableURLRequest *req, const char *headers_cstr, const char *user_agent) {
    BOOL hasUA = NO;
    if (headers_cstr && headers_cstr[0] != '\0') {
        NSString *raw = [NSString stringWithUTF8String:headers_cstr];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (line.length == 0) {
                continue;
            }
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound || colon.location == 0) {
                continue;
            }
            NSString *k = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (k.length == 0) {
                continue;
            }
            if ([k.lowercaseString isEqualToString:@"user-agent"]) {
                hasUA = YES;
            }
            [req setValue:v forHTTPHeaderField:k];
        }
    }
    if (!hasUA && user_agent && user_agent[0] != '\0') {
        NSString *ua = [NSString stringWithUTF8String:user_agent];
        if (ua) {
            [req setValue:ua forHTTPHeaderField:@"User-Agent"];
        }
    }
}

@interface CanCutHttpDelegate : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
@property (nonatomic, assign) BOOL followRedirects;
@property (nonatomic, assign) BOOL httpsOnly;
@property (nonatomic, assign) size_t maxBytes;
@property (nonatomic, assign) BOOL streamMode;
@property (nonatomic, assign) CanCutHttpStatusCb statusCb;
@property (nonatomic, assign) CanCutHttpChunkCb chunkCb;
@property (nonatomic, assign) CanCutHttpProgressCb progressCb;
@property (nonatomic, assign) void *cbCtx;
@property (nonatomic, strong) NSMutableData *body;
@property (nonatomic, assign) int statusCode;
@property (nonatomic, strong) NSHTTPURLResponse *httpResp;
@property (nonatomic, copy) NSString *errorText;
@property (nonatomic, assign) BOOL cancelledByCb;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation CanCutHttpDelegate

- (instancetype)init {
    self = [super init];
    if (self) {
        _body = [NSMutableData data];
        _done = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    (void)task;
    (void)response;
    if (!self.followRedirects) {
        // Penting: Google Drive resumable upload memakai 308 Resume Incomplete, bukan redirect!
        completionHandler(nil);
        return;
    }
    if (self.httpsOnly && ![request.URL.scheme.lowercaseString isEqualToString:@"https"]) {
        self.errorText = @"Pengalihan ke alamat HTTP tidak aman ditolak";
        self.cancelledByCb = YES;
        completionHandler(nil);
        return;
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.httpResp = (NSHTTPURLResponse *)response;
        self.statusCode = (int)self.httpResp.statusCode;
    }
    if (self.streamMode && self.statusCb) {
        char *hdrs = dup_headers(self.httpResp);
        int keep = self.statusCb(self.cbCtx, self.statusCode, hdrs ? hdrs : "");
        free(hdrs);
        if (!keep) {
            self.cancelledByCb = YES;
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    if (self.cancelledByCb) {
        [dataTask cancel];
        return;
    }
    if (self.streamMode && self.chunkCb) {
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t len = (size_t)data.length;
        if (len > 0) {
            int keep = self.chunkCb(self.cbCtx, bytes, len);
            if (!keep) {
                self.cancelledByCb = YES;
                [dataTask cancel];
            }
        }
        return;
    }
    if (self.maxBytes > 0 && self.body.length + data.length > self.maxBytes) {
        self.errorText = @"Respons server melebihi batas ukuran";
        self.cancelledByCb = YES;
        [dataTask cancel];
        return;
    }
    [self.body appendData:data];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
   didSendBodyData:(int64_t)bytesSent
    totalBytesSent:(int64_t)totalBytesSent
totalBytesExpectedToSend:(int64_t)totalBytesExpectedToSend {
    (void)session;
    (void)task;
    (void)bytesSent;
    (void)totalBytesExpectedToSend;
    if (self.progressCb && totalBytesSent >= 0) {
        self.progressCb(self.cbCtx, (uint64_t)totalBytesSent);
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (error && !self.cancelledByCb) {
        self.errorText = error.localizedDescription ?: @"Sambungan jaringan gagal";
    }
    dispatch_semaphore_signal(self.done);
}

@end

static NSURLSession *make_session(CanCutHttpDelegate *delegate, uint32_t timeout_secs) {
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.URLCache = nil;
    cfg.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
    cfg.HTTPShouldSetCookies = NO;
    // Samakan dengan ureq: idle/per-read 60 detik, batas global sesuai timeout_secs.
    cfg.timeoutIntervalForRequest = 60.0;
    cfg.timeoutIntervalForResource = (timeout_secs > 0 ? (NSTimeInterval)timeout_secs : 60.0);
    NSOperationQueue *q = [[NSOperationQueue alloc] init];
    q.maxConcurrentOperationCount = 1;
    q.qualityOfService = NSQualityOfServiceUserInitiated;
    return [NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:q];
}

static BOOL wait_task(NSURLSessionTask *task, CanCutHttpDelegate *delegate, CanCutHttpCancelCb cancel_cb, void *cb_ctx) {
    BOOL cancelled = NO;
    for (;;) {
        if (dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC))) == 0) {
            break;
        }
        if (cancel_cb && cancel_cb(cb_ctx)) {
            cancelled = YES;
            delegate.cancelledByCb = YES;
            [task cancel];
            // Tunggu singkat agar delegate selesai tanpa meninggalkan referensi aktif.
            dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
            break;
        }
    }
    return cancelled;
}

void cancut_ios_net_free(void *ptr) {
    free(ptr);
}

/// Permintaan HTTP umum (GET/POST/PUT/PATCH/DELETE) dengan body di memori hingga `max_bytes`.
/// Mengembalikan 1 jika mendapat respons HTTP (termasuk 308/4xx/5xx), 0 jika error transport atau dibatalkan.
int cancut_ios_http_request(
    const char *method,
    const char *url_cstr,
    const char *headers_cstr,
    const char *user_agent,
    const uint8_t *body,
    size_t body_len,
    uint32_t timeout_secs,
    size_t max_bytes,
    int follow_redirects,
    CanCutHttpCancelCb cancel_cb,
    void *cb_ctx,
    int *out_status,
    char **out_headers,
    uint8_t **out_body,
    size_t *out_body_len,
    char *err_buf,
    size_t err_cap
) {
    if (out_status) *out_status = 0;
    if (out_headers) *out_headers = NULL;
    if (out_body) *out_body = NULL;
    if (out_body_len) *out_body_len = 0;

    @autoreleasepool {
        NSString *urlStr = ns_from_cstr(url_cstr);
        NSString *mStr = ns_from_cstr(method) ?: @"GET";
        NSURL *url = urlStr ? [NSURL URLWithString:urlStr] : nil;
        if (!url) {
            write_err(err_buf, err_cap, @"Alamat URL tidak valid");
            return 0;
        }

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = mStr;
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        apply_headers(req, headers_cstr, user_agent);
        if (body && body_len > 0) {
            req.HTTPBody = [NSData dataWithBytes:body length:body_len];
        } else if ([mStr isEqualToString:@"PUT"] || [mStr isEqualToString:@"POST"] || [mStr isEqualToString:@"PATCH"]) {
            // Pastikan Content-Length: 0 terkirim untuk PUT kosong (probe Google Drive `bytes */size`).
            if (![req valueForHTTPHeaderField:@"Content-Length"]) {
                [req setValue:@"0" forHTTPHeaderField:@"Content-Length"];
            }
        }

        CanCutHttpDelegate *delegate = [CanCutHttpDelegate new];
        delegate.followRedirects = (follow_redirects != 0);
        delegate.httpsOnly = [url.scheme.lowercaseString isEqualToString:@"https"];
        delegate.maxBytes = max_bytes;
        delegate.streamMode = NO;

        NSURLSession *session = make_session(delegate, timeout_secs);
        NSURLSessionDataTask *task = [session dataTaskWithRequest:req];
        [task resume];
        BOOL cancelled = wait_task(task, delegate, cancel_cb, cb_ctx);
        if (cancelled) {
            [session invalidateAndCancel];
            [session.delegateQueue waitUntilAllOperationsAreFinished];
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }
        [session finishTasksAndInvalidate];
        [session.delegateQueue waitUntilAllOperationsAreFinished];

        if (delegate.errorText) {
            write_err(err_buf, err_cap, delegate.errorText);
            return 0;
        }
        if (delegate.statusCode <= 0) {
            write_err(err_buf, err_cap, @"Server tidak memberi jawaban HTTP");
            return 0;
        }

        if (out_status) *out_status = delegate.statusCode;
        if (out_headers) *out_headers = dup_headers(delegate.httpResp);
        size_t len = (size_t)delegate.body.length;
        if (out_body && out_body_len && len > 0) {
            uint8_t *buf = (uint8_t *)malloc(len);
            if (!buf) {
                write_err(err_buf, err_cap, @"Memori tidak cukup");
                if (out_headers && *out_headers) {
                    free(*out_headers);
                    *out_headers = NULL;
                }
                return 0;
            }
            memcpy(buf, delegate.body.bytes, len);
            *out_body = buf;
            *out_body_len = len;
        }
        return 1;
    }
}

/// Unggah potongan file `(file_path, offset, slice_len)` via `PUT` tanpa menahan file penuh di RAM.
/// Menggunakan file irisan sementara (maks `PART`, 4 MiB di iOS) + `uploadTaskWithRequest:fromFile:`
/// agar streaming kernel zero-copy, progres `didSendBodyData`, dan status `308` bekerja 100% stabil.
int cancut_ios_http_upload_slice(
    const char *url_cstr,
    const char *headers_cstr,
    const char *user_agent,
    const char *file_path,
    uint64_t offset,
    uint64_t slice_len,
    uint32_t timeout_secs,
    CanCutHttpCancelCb cancel_cb,
    CanCutHttpProgressCb progress_cb,
    void *cb_ctx,
    int *out_status,
    char **out_headers,
    uint8_t **out_body,
    size_t *out_body_len,
    char *err_buf,
    size_t err_cap
) {
    if (out_status) *out_status = 0;
    if (out_headers) *out_headers = NULL;
    if (out_body) *out_body = NULL;
    if (out_body_len) *out_body_len = 0;

    @autoreleasepool {
        NSString *urlStr = ns_from_cstr(url_cstr);
        NSString *srcPath = ns_from_cstr(file_path);
        NSURL *url = urlStr ? [NSURL URLWithString:urlStr] : nil;
        if (!url || !srcPath || slice_len == 0) {
            write_err(err_buf, err_cap, @"Argumen unggahan tidak valid");
            return 0;
        }

        // Salin potongan `slice_len` (<= 4 MiB) ke file sementara dengan buffer 64 KiB (hemat RAM 3 GB).
        NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"cancut-part-%@.bin", NSUUID.UUID.UUIDString]];
        int inFd = open(srcPath.fileSystemRepresentation, O_RDONLY);
        if (inFd < 0) {
            write_err(err_buf, err_cap, @"File yang akan diunggah tidak bisa dibuka");
            return 0;
        }
        int outFd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (outFd < 0) {
            close(inFd);
            write_err(err_buf, err_cap, @"Tidak bisa membuat file sementara unggahan");
            return 0;
        }

        const size_t bufCap = 65536;
        uint8_t *buf = (uint8_t *)malloc(bufCap);
        if (!buf) {
            close(inFd);
            close(outFd);
            unlink(tmpPath.fileSystemRepresentation);
            write_err(err_buf, err_cap, @"Memori tidak cukup");
            return 0;
        }
        uint64_t rem = slice_len;
        uint64_t cur = offset;
        BOOL copyOk = YES;
        while (rem > 0) {
            if (cancel_cb && cancel_cb(cb_ctx)) {
                copyOk = NO;
                write_err(err_buf, err_cap, @"Dibatalkan");
                break;
            }
            size_t want = rem < bufCap ? (size_t)rem : bufCap;
            ssize_t r = pread(inFd, buf, want, (off_t)cur);
            if (r <= 0) {
                copyOk = NO;
                write_err(err_buf, err_cap, @"File berubah atau gagal dibaca saat diunggah");
                break;
            }
            size_t offW = 0;
            while (offW < (size_t)r) {
                ssize_t w = write(outFd, buf + offW, (size_t)r - offW);
                if (w <= 0) {
                    copyOk = NO;
                    write_err(err_buf, err_cap, @"Ruang sementara penuh saat menyiapkan unggahan");
                    break;
                }
                offW += (size_t)w;
            }
            if (!copyOk) {
                break;
            }
            cur += (uint64_t)r;
            rem -= (uint64_t)r;
        }
        free(buf);
        close(inFd);
        close(outFd);

        if (!copyOk) {
            unlink(tmpPath.fileSystemRepresentation);
            return 0;
        }

        NSURL *sliceURL = [NSURL fileURLWithPath:tmpPath];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"PUT";
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        apply_headers(req, headers_cstr, user_agent);
        [req setValue:[NSString stringWithFormat:@"%llu", (unsigned long long)slice_len] forHTTPHeaderField:@"Content-Length"];

        CanCutHttpDelegate *delegate = [CanCutHttpDelegate new];
        delegate.followRedirects = NO;
        delegate.httpsOnly = [url.scheme.lowercaseString isEqualToString:@"https"];
        delegate.maxBytes = (1 << 20);
        delegate.streamMode = NO;
        delegate.progressCb = progress_cb;
        delegate.cbCtx = cb_ctx;

        NSURLSession *session = make_session(delegate, timeout_secs);
        NSURLSessionUploadTask *task = [session uploadTaskWithRequest:req fromFile:sliceURL];
        [task resume];
        BOOL cancelled = wait_task(task, delegate, cancel_cb, cb_ctx);
        if (cancelled) {
            [session invalidateAndCancel];
            [session.delegateQueue waitUntilAllOperationsAreFinished];
            unlink(tmpPath.fileSystemRepresentation);
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }
        [session finishTasksAndInvalidate];
        [session.delegateQueue waitUntilAllOperationsAreFinished];
        unlink(tmpPath.fileSystemRepresentation);

        if (delegate.errorText) {
            write_err(err_buf, err_cap, delegate.errorText);
            return 0;
        }
        if (delegate.statusCode <= 0) {
            write_err(err_buf, err_cap, @"Server tidak memberi jawaban HTTP");
            return 0;
        }

        if (out_status) *out_status = delegate.statusCode;
        if (out_headers) *out_headers = dup_headers(delegate.httpResp);
        size_t len = (size_t)delegate.body.length;
        if (out_body && out_body_len && len > 0) {
            uint8_t *respBuf = (uint8_t *)malloc(len);
            if (!respBuf) {
                write_err(err_buf, err_cap, @"Memori tidak cukup");
                if (out_headers && *out_headers) {
                    free(*out_headers);
                    *out_headers = NULL;
                }
                return 0;
            }
            memcpy(respBuf, delegate.body.bytes, len);
            *out_body = respBuf;
            *out_body_len = len;
        }
        return 1;
    }
}

/// Unduh streaming langsung ke callback Rust (hemat RAM 3 GB; siap untuk media Drive & model whisper.cpp).
/// Mengembalikan: 1 = selesai penuh, 2 = dihentikan oleh callback (mis. status tak diharapkan / batal), 0 = error transport.
int cancut_ios_http_download(
    const char *url_cstr,
    const char *headers_cstr,
    const char *user_agent,
    uint32_t timeout_secs,
    int follow_redirects,
    CanCutHttpCancelCb cancel_cb,
    CanCutHttpStatusCb status_cb,
    CanCutHttpChunkCb chunk_cb,
    void *cb_ctx,
    int *out_status,
    char *err_buf,
    size_t err_cap
) {
    if (out_status) *out_status = 0;

    @autoreleasepool {
        NSString *urlStr = ns_from_cstr(url_cstr);
        NSURL *url = urlStr ? [NSURL URLWithString:urlStr] : nil;
        if (!url) {
            write_err(err_buf, err_cap, @"Alamat URL unduhan tidak valid");
            return 0;
        }

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"GET";
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        apply_headers(req, headers_cstr, user_agent);

        CanCutHttpDelegate *delegate = [CanCutHttpDelegate new];
        delegate.followRedirects = (follow_redirects != 0);
        delegate.httpsOnly = [url.scheme.lowercaseString isEqualToString:@"https"];
        delegate.streamMode = YES;
        delegate.statusCb = status_cb;
        delegate.chunkCb = chunk_cb;
        delegate.cbCtx = cb_ctx;

        NSURLSession *session = make_session(delegate, timeout_secs);
        NSURLSessionDataTask *task = [session dataTaskWithRequest:req];
        [task resume];
        BOOL cancelled = wait_task(task, delegate, cancel_cb, cb_ctx);
        if (out_status) *out_status = delegate.statusCode;

        if (cancelled) {
            [session invalidateAndCancel];
            [session.delegateQueue waitUntilAllOperationsAreFinished];
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 2;
        }
        if (delegate.cancelledByCb) {
            [session invalidateAndCancel];
            [session.delegateQueue waitUntilAllOperationsAreFinished];
            if (delegate.errorText) {
                write_err(err_buf, err_cap, delegate.errorText);
                return 0;
            }
            return 2;
        }
        [session finishTasksAndInvalidate];
        [session.delegateQueue waitUntilAllOperationsAreFinished];

        if (delegate.errorText) {
            write_err(err_buf, err_cap, delegate.errorText);
            return 0;
        }
        if (delegate.statusCode <= 0) {
            write_err(err_buf, err_cap, @"Server tidak memberi jawaban HTTP");
            return 0;
        }
        return 1;
    }
}

// ---------- OAuth PKCE Native iOS (ASWebAuthenticationSession & SecRandom) ----------

int cancut_ios_random_bytes(uint8_t *buf, size_t len) {
    if (!buf || len == 0) {
        return 0;
    }
    return SecRandomCopyBytes(kSecRandomDefault, len, buf) == errSecSuccess ? 1 : 0;
}

@interface CanCutAuthAnchor : NSObject <ASWebAuthenticationPresentationContextProviding>
@end

@implementation CanCutAuthAnchor
- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)session {
    (void)session;
    return cancut_ios_active_window();
}
@end

/// Buka `ASWebAuthenticationSession` untuk OAuth 2.0 Authorization Code + PKCE native iOS.
/// `prefersEphemeralWebBrowserSession = NO` agar memakai sesi Google yang sudah masuk di Safari.
/// Mengembalikan 1 jika callback URL diterima (`*out_callback_url` dibebaskan dengan `cancut_ios_net_free`), 0 jika batal/gagal.
int cancut_ios_web_auth(
    const char *url_cstr,
    const char *scheme_cstr,
    CanCutHttpCancelCb cancel_cb,
    void *cb_ctx,
    char **out_callback_url,
    char *err_buf,
    size_t err_cap
) {
    if (out_callback_url) {
        *out_callback_url = NULL;
    }
    @autoreleasepool {
        NSString *urlStr = ns_from_cstr(url_cstr);
        NSString *scheme = ns_from_cstr(scheme_cstr);
        NSURL *url = urlStr ? [NSURL URLWithString:urlStr] : nil;
        if (!url || !scheme) {
            write_err(err_buf, err_cap, @"Alamat login Google tidak valid");
            return 0;
        }

        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSString *resultURL = nil;
        __block NSString *resultErr = nil;
        __block ASWebAuthenticationSession *session = nil;
        __block CanCutAuthAnchor *anchor = [CanCutAuthAnchor new];

        dispatch_async(dispatch_get_main_queue(), ^{
            session = [[ASWebAuthenticationSession alloc] initWithURL:url
                                                    callbackURLScheme:scheme
                                                    completionHandler:^(NSURL * _Nullable callbackURL, NSError * _Nullable error) {
                if (callbackURL) {
                    resultURL = callbackURL.absoluteString;
                } else if (error) {
                    if ([error.domain isEqualToString:ASWebAuthenticationSessionErrorDomain] &&
                        error.code == ASWebAuthenticationSessionErrorCodeCanceledLogin) {
                        resultErr = @"Dibatalkan";
                    } else {
                        resultErr = error.localizedDescription ?: @"Login Google gagal";
                    }
                } else {
                    resultErr = @"Login Google tidak mengembalikan jawaban";
                }
                dispatch_semaphore_signal(done);
            }];
            session.presentationContextProvider = anchor;
            session.prefersEphemeralWebBrowserSession = NO;
            if (![session start]) {
                resultErr = @"Halaman login Google tidak bisa dibuka";
                dispatch_semaphore_signal(done);
            }
        });

        BOOL cancelled = NO;
        for (;;) {
            if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC))) == 0) {
                break;
            }
            if (cancel_cb && cancel_cb(cb_ctx)) {
                cancelled = YES;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [session cancel];
                });
                dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
                break;
            }
        }

        // Bebaskan referensi session & anchor di main queue setelah selesai.
        dispatch_async(dispatch_get_main_queue(), ^{
            session = nil;
            anchor = nil;
        });

        if (cancelled) {
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }
        if (!resultURL || resultURL.length == 0) {
            write_err(err_buf, err_cap, resultErr ?: @"Login Google dibatalkan");
            return 0;
        }
        const char *utf8 = resultURL.UTF8String;
        size_t len = strlen(utf8);
        char *copy = (char *)malloc(len + 1);
        if (!copy) {
            write_err(err_buf, err_cap, @"Memori tidak cukup");
            return 0;
        }
        memcpy(copy, utf8, len + 1);
        if (out_callback_url) {
            *out_callback_url = copy;
        } else {
            free(copy);
        }
        return 1;
    }
}
