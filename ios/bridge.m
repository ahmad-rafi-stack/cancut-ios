// Jembatan Objective-C (ARC) untuk CanCut iOS (deployment target iOS 15.0+).
// Tahap 1A: sandbox paths, safe area + keyboard virtual, clipboard, share sheet,
// AVAudioSession, idle timer, memory warning, dan log/alert.
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#include <stdlib.h>
#include <string.h>

extern void cancut_ios_kabar(const char *jenis, const char *isi);
extern void cancut_ios_memory_warning(void);
extern void cancut_ios_set_background(int in_bg);

static CGFloat g_kb_height = 0.0;
static BOOL g_observers_ready = NO;
static BOOL g_was_background = NO;

static NSString *ns_from_cstr(const char *s) {
    if (!s || s[0] == '\0') {
        return nil;
    }
    return [NSString stringWithUTF8String:s];
}

static void run_main(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

// Mengekspos helper window/VC ke ios/media.m (PHPicker & AVFoundation).
UIWindow *cancut_ios_active_window(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) {
        return nil;
    }
    UIWindow *fallback = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow) {
                return w;
            }
            if (!fallback && !w.hidden) {
                fallback = w;
            }
        }
    }
    return fallback;
}

UIViewController *cancut_ios_top_vc(void) {
    UIWindow *w = cancut_ios_active_window();
    UIViewController *vc = w.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static void send_edges(CGFloat kbHeight) {
    g_kb_height = kbHeight;
    UIWindow *w = cancut_ios_active_window();
    if (!w) {
        return;
    }
    UIEdgeInsets s = w.safeAreaInsets;
    CGFloat bottom = MAX(s.bottom, kbHeight);
    NSString *msg = [NSString stringWithFormat:@"%.2f,%.2f,%.2f,%.2f", s.left, s.top, s.right, bottom];
    cancut_ios_kabar("tepi", msg.UTF8String);
}

// ---------- Penangkap papan ketik tersembunyi (UIKeyInput) ----------

@interface CanCutKeySink : UIView <UIKeyInput, UITextInputTraits>
@property (nonatomic, strong) UIToolbar *bar;
@end

@implementation CanCutKeySink

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // Jangan pakai hidden = YES agar keyboard pihak ketiga (Gboard) tetap menampilkan inputAccessoryView.
        self.hidden = NO;
        self.alpha = 0.01;
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 44)];
        tb.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
        UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"Selesai" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
        tb.items = @[ flex, done ];
        [tb sizeToFit];
        self.bar = tb;
    }
    return self;
}

- (void)dismissKeyboard {
    [self resignFirstResponder];
    UIWindow *w = cancut_ios_active_window();
    if (w) {
        [w endEditing:YES];
    }
    cancut_ios_kabar("tutup-papan", "");
}

- (UIView *)inputAccessoryView {
    return self.bar;
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (BOOL)hasText {
    return YES;
}

- (UIReturnKeyType)returnKeyType {
    return UIReturnKeyDone;
}

- (void)insertText:(NSString *)text {
    if (!text || text.length == 0) {
        return;
    }
    if ([text isEqualToString:@"\n"]) {
        // Input single-line akan melepas fokus di egui lalu menutup keyboard lewat cancut_ios_keyboard(0).
        // Input multiline (mis. teks judul) tetap terbuka agar Enter membuat baris baru; tombol "Selesai" selalu tersedia.
        cancut_ios_kabar("masuk", "");
    } else {
        cancut_ios_kabar("ketik", text.UTF8String);
    }
}

- (void)deleteBackward {
    cancut_ios_kabar("hapus", "1");
}

- (UITextAutocorrectionType)autocorrectionType {
    return UITextAutocorrectionTypeDefault;
}

@end

static CanCutKeySink *g_sink = nil;

static CanCutKeySink *ensure_sink(void) {
    UIViewController *vc = cancut_ios_top_vc();
    if (!vc || !vc.view) {
        return nil;
    }
    if (!g_sink) {
        g_sink = [[CanCutKeySink alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
    }
    if (g_sink.superview != vc.view) {
        [g_sink removeFromSuperview];
        [vc.view addSubview:g_sink];
    }
    return g_sink;
}

static void configure_audio_session(void) {
    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:&err];
    if (err) {
        NSLog(@"[CanCut] AVAudioSession setCategory error: %@", err.localizedDescription);
        err = nil;
    }
    [session setActive:YES error:&err];
    if (err) {
        NSLog(@"[CanCut] AVAudioSession setActive error: %@", err.localizedDescription);
    }
}

// ---------- Pengamat sistem ----------

@interface CanCutObserver : NSObject
@end

@implementation CanCutObserver

- (void)onMemoryWarning:(NSNotification *)note {
    (void)note;
    cancut_ios_memory_warning();
    cancut_ios_kabar("memori", "");
}

- (void)onWillResignActive:(NSNotification *)note {
    (void)note;
    // Blokir submission Metal baru segera sebelum iOS mensuspend GPU.
    g_was_background = YES;
    cancut_ios_set_background(1);
    cancut_ios_kabar("latar", "1");
}

- (void)onDidEnterBackground:(NSNotification *)note {
    (void)note;
    g_was_background = YES;
    cancut_ios_set_background(1);
    cancut_ios_kabar("latar", "1");
}

- (void)onWillEnterForeground:(NSNotification *)note {
    (void)note;
    cancut_ios_set_background(0);
}

- (void)onDidBecomeActive:(NSNotification *)note {
    (void)note;
    cancut_ios_set_background(0);
    if (g_was_background) {
        g_was_background = NO;
        configure_audio_session();
        cancut_ios_kabar("latar", "0");
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        send_edges(g_kb_height);
    });
}

- (void)onAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeNum) {
        return;
    }
    AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
    if (type == AVAudioSessionInterruptionTypeBegan) {
        cancut_ios_kabar("jeda-audio", "");
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        configure_audio_session();
        cancut_ios_kabar("audio-pulih", "");
    }
}

- (void)onAudioRouteChange:(NSNotification *)note {
    NSNumber *reasonNum = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    if (!reasonNum) {
        return;
    }
    AVAudioSessionRouteChangeReason reason = (AVAudioSessionRouteChangeReason)reasonNum.unsignedIntegerValue;
    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        cancut_ios_kabar("jeda-audio", "");
    }
}

- (void)onKeyboardChange:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    CGRect endFrame = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    UIWindow *w = cancut_ios_active_window();
    if (!w) {
        return;
    }
    CGRect inWin = [w convertRect:endFrame fromView:nil];
    CGFloat kb = MAX(0.0, CGRectGetHeight(w.bounds) - CGRectGetMinY(inWin));
    send_edges(kb);
}

- (void)onKeyboardHide:(NSNotification *)note {
    (void)note;
    send_edges(0.0);
    // Lepaskan fokus teks egui supaya keyboard (terutama Gboard) tidak muncul ulang.
    cancut_ios_kabar("tutup-papan", "");
}

- (void)onLayoutSignal:(NSNotification *)note {
    (void)note;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        send_edges(g_kb_height);
    });
}

@end

static CanCutObserver *g_observer = nil;

void cancut_ios_early_init(void) {
    configure_audio_session();
    if (!g_observers_ready) {
        g_observers_ready = YES;
        g_observer = [CanCutObserver new];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:g_observer selector:@selector(onMemoryWarning:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onAudioRouteChange:) name:AVAudioSessionRouteChangeNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onKeyboardChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onKeyboardHide:) name:UIKeyboardWillHideNotification object:nil];
        [nc addObserver:g_observer selector:@selector(onLayoutSignal:) name:UIDeviceOrientationDidChangeNotification object:nil];
    }
}

// ---------- Fungsi C FFI yang dipanggil dari src/sistem/ios.rs ----------

size_t cancut_ios_dirs(char *buf, size_t cap) {
    @autoreleasepool {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSHomeDirectory();
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        NSString *tmp = NSTemporaryDirectory() ?: caches;
        NSString *res = [NSBundle mainBundle].resourcePath ?: docs;
        NSString *joined = [NSString stringWithFormat:@"%@\n%@\n%@\n%@", docs, caches, tmp, res];
        const char *utf8 = joined.UTF8String;
        size_t len = strlen(utf8);
        if (len >= cap) {
            len = cap > 0 ? cap - 1 : 0;
        }
        if (len > 0) {
            memcpy(buf, utf8, len);
        }
        if (cap > 0) {
            buf[len] = '\0';
        }
        return len;
    }
}

void cancut_ios_share(const char *path) {
    NSString *p = ns_from_cstr(path);
    if (!p) {
        return;
    }
    run_main(^{
        UIViewController *vc = cancut_ios_top_vc();
        if (!vc) {
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[ url ] applicationActivities:nil];
        avc.popoverPresentationController.sourceView = vc.view;
        avc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
        [vc presentViewController:avc animated:YES completion:nil];
    });
}

int cancut_ios_browse(const char *url) {
    NSString *s = ns_from_cstr(url);
    if (!s) {
        return 0;
    }
    NSURL *u = [NSURL URLWithString:s];
    if (!u) {
        return 0;
    }
    run_main(^{
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
    });
    return 1;
}

void cancut_ios_keyboard(int show) {
    run_main(^{
        if (show) {
            CanCutKeySink *sink = ensure_sink();
            if (sink && !sink.isFirstResponder) {
                [sink becomeFirstResponder];
            }
        } else {
            if (g_sink && g_sink.isFirstResponder) {
                [g_sink resignFirstResponder];
            }
            // Paksa tutup semua keyboard (termasuk Gboard) pada window aktif.
            UIWindow *w = cancut_ios_active_window();
            if (w) {
                [w endEditing:YES];
            }
        }
    });
}

void cancut_ios_copy(const char *text) {
    NSString *s = ns_from_cstr(text);
    if (!s) {
        return;
    }
    run_main(^{
        [UIPasteboard generalPasteboard].string = s;
    });
}

char *cancut_ios_paste(void) {
    @autoreleasepool {
        __block NSString *s = nil;
        if ([NSThread isMainThread]) {
            s = [UIPasteboard generalPasteboard].string;
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{
                s = [UIPasteboard generalPasteboard].string;
            });
        }
        if (!s || s.length == 0) {
            return NULL;
        }
        const char *utf8 = s.UTF8String;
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
}

static UIBackgroundTaskIdentifier g_bg_task = 0;
static BOOL g_bg_init = NO;

void cancut_ios_busy(int on) {
    run_main(^{
        if (!g_bg_init) {
            g_bg_task = UIBackgroundTaskInvalid;
            g_bg_init = YES;
        }
        UIApplication *app = [UIApplication sharedApplication];
        app.idleTimerDisabled = (on != 0);
        if (on) {
            if (g_bg_task == UIBackgroundTaskInvalid) {
                g_bg_task = [app beginBackgroundTaskWithName:@"CanCutExport" expirationHandler:^{
                    NSLog(@"[CanCut] Waktu tugas latar belakang habis; ekspor dijeda sampai aplikasi dibuka kembali.");
                    if (g_bg_task != UIBackgroundTaskInvalid) {
                        [app endBackgroundTask:g_bg_task];
                        g_bg_task = UIBackgroundTaskInvalid;
                    }
                }];
            }
        } else if (g_bg_task != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:g_bg_task];
            g_bg_task = UIBackgroundTaskInvalid;
        }
    });
}

void cancut_ios_light_bars(int light) {
    (void)light;
    run_main(^{
        UIViewController *vc = cancut_ios_top_vc();
        if (vc) {
            [vc setNeedsStatusBarAppearanceUpdate];
        }
        send_edges(g_kb_height);
    });
}

void cancut_ios_fullscreen(int on, int wide) {
    (void)on;
    (void)wide;
    run_main(^{
        UIViewController *vc = cancut_ios_top_vc();
        if (vc) {
            [vc setNeedsStatusBarAppearanceUpdate];
        }
    });
}

void cancut_ios_log(const char *text) {
    if (!text) {
        return;
    }
    NSLog(@"[CanCut] %s", text);
}

void cancut_ios_alert(const char *text) {
    NSString *msg = ns_from_cstr(text) ?: @"Terjadi galat.";
    run_main(^{
        UIViewController *vc = cancut_ios_top_vc();
        if (!vc) {
            return;
        }
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"CanCut" message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

// ---------- Penyimpanan Rahasia (Keychain + Fallback Brankas Privat TrollStore) ----------

static NSString *const kCanCutKeychainService = @"id.cancut.app";

static void write_secret_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) {
        return;
    }
    const char *s = msg ? msg.UTF8String : "Gagal mengakses brankas sistem";
    size_t n = strlen(s);
    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(buf, s, n);
    buf[n] = '\0';
}

static NSString *secret_vault_path(NSString *name) {
    NSData *raw = [name dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(raw.bytes, (CC_LONG)raw.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    // Simpan di Library/Application Support (BUKAN Documents/) agar tidak pernah tampil di aplikasi Files.
    NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!appSup || appSup.length == 0) {
        appSup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    }
    NSString *dir = [[appSup stringByAppendingPathComponent:@"CanCut"] stringByAppendingPathComponent:@"vault"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = @{ NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication };
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:attrs error:nil];
    NSURL *dirURL = [NSURL fileURLWithPath:dir isDirectory:YES];
    [dirURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return [dir stringByAppendingPathComponent:[hex stringByAppendingString:@".dat"]];
}

void cancut_ios_free(void *ptr) {
    free(ptr);
}

/// Simpan rahasia ke iOS Keychain; jika ad-hoc/TrollStore mengembalikan -34018 (errSecMissingEntitlement)
/// atau galat Keychain lain, otomatis fallback ke brankas privat terenkripsi (FileProtection + no-backup).
/// Return: 1 = tersimpan di Keychain, 2 = tersimpan di fallback brankas privat, 0 = gagal.
int cancut_ios_secret_save(const char *name, const char *value, char *err_buf, size_t err_cap) {
    @autoreleasepool {
        NSString *key = ns_from_cstr(name);
        if (!key || !value) {
            write_secret_err(err_buf, err_cap, @"Nama atau nilai rahasia kosong");
            return 0;
        }
        NSData *data = [NSData dataWithBytes:value length:strlen(value)];
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kCanCutKeychainService,
            (__bridge id)kSecAttrAccount: key,
        };
        NSDictionary *addItem = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kCanCutKeychainService,
            (__bridge id)kSecAttrAccount: key,
            (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            (__bridge id)kSecValueData: data,
        };
        OSStatus st = SecItemAdd((__bridge CFDictionaryRef)addItem, NULL);
        if (st == errSecDuplicateItem) {
            NSDictionary *update = @{
                (__bridge id)kSecValueData: data,
                (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            };
            st = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
        }
        NSString *vaultPath = secret_vault_path(key);
        if (st == errSecSuccess) {
            // Hapus salinan fallback lama bila Keychain sukses agar tidak ada duplikat.
            [[NSFileManager defaultManager] removeItemAtPath:vaultPath error:nil];
            return 1;
        }
        // Fallback aman untuk binary ad-hoc (mis. TrollStore -34018 errSecMissingEntitlement).
        NSError *werr = nil;
        NSDataWritingOptions opts = NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication;
        if (![data writeToFile:vaultPath options:opts error:&werr]) {
            NSString *msg = [NSString stringWithFormat:@"Keychain gagal (%d) dan brankas lokal gagal: %@", (int)st, werr.localizedDescription ?: @"tidak diketahui"];
            write_secret_err(err_buf, err_cap, msg);
            return 0;
        }
        NSURL *fileURL = [NSURL fileURLWithPath:vaultPath];
        [fileURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        // Tulis kode status Keychain di err_buf untuk dicatat sekali ke crash.log oleh Rust.
        write_secret_err(err_buf, err_cap, [NSString stringWithFormat:@"%d", (int)st]);
        return 2;
    }
}

/// Baca rahasia dari Keychain, lalu cek fallback brankas privat bila tidak ditemukan atau Keychain -34018.
/// Return: 1 = ditemukan (*out_val harus dibebaskan dengan cancut_ios_free), 0 = tidak ada.
int cancut_ios_secret_load(const char *name, char **out_val) {
    if (out_val) {
        *out_val = NULL;
    }
    @autoreleasepool {
        NSString *key = ns_from_cstr(name);
        if (!key || !out_val) {
            return 0;
        }
        NSData *found = nil;
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kCanCutKeychainService,
            (__bridge id)kSecAttrAccount: key,
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        };
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (st == errSecSuccess && result && CFGetTypeID(result) == CFDataGetTypeID()) {
            found = CFBridgingRelease(result);
        } else {
            if (result) {
                CFRelease(result);
            }
            NSString *vaultPath = secret_vault_path(key);
            if ([[NSFileManager defaultManager] fileExistsAtPath:vaultPath]) {
                found = [NSData dataWithContentsOfFile:vaultPath];
            }
        }
        if (!found) {
            return 0;
        }
        size_t len = (size_t)found.length;
        char *buf = (char *)malloc(len + 1);
        if (!buf) {
            return 0;
        }
        if (len > 0) {
            memcpy(buf, found.bytes, len);
        }
        buf[len] = '\0';
        *out_val = buf;
        return 1;
    }
}

/// Hapus rahasia dari Keychain maupun fallback brankas privat.
int cancut_ios_secret_delete(const char *name, char *err_buf, size_t err_cap) {
    @autoreleasepool {
        NSString *key = ns_from_cstr(name);
        if (!key) {
            return 1;
        }
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kCanCutKeychainService,
            (__bridge id)kSecAttrAccount: key,
        };
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)query);
        (void)st;
        NSString *vaultPath = secret_vault_path(key);
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:vaultPath]) {
            NSError *rerr = nil;
            if (![fm removeItemAtPath:vaultPath error:&rerr]) {
                write_secret_err(err_buf, err_cap, rerr.localizedDescription ?: @"Gagal menghapus brankas lokal");
                return 0;
            }
        }
        return 1;
    }
}
