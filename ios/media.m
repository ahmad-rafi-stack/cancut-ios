// Jembatan media iOS (ARC, iOS 15.0+):
// - PHPickerViewController (galeri foto/video) & UIDocumentPickerViewController (file lain)
// - AVURLAsset probe (durasi, dimensi berotasi, FPS, audio, HDR)
// - ImageIO decode gambar (termasuk HEIC/HEIF kamera iPhone)
// - AVAssetReaderAudioMixOutput -> PCM 48 kHz stereo s16le
// - AVAssetReaderVideoCompositionOutput -> proxy MJPEG (CFR, auto-rotasi, hardware decode + JPEG)
// - AVAssetImageGenerator -> sampul cepat proyek
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <PhotosUI/PhotosUI.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern void cancut_ios_kabar(const char *jenis, const char *isi);
extern UIViewController *cancut_ios_top_vc(void);

typedef struct {
    int kind; // 0 = Video, 1 = Audio, 2 = Image
    double duration;
    uint32_t width;
    uint32_t height;
    double fps;
    int has_audio;
    int hdr;
} CanCutMediaInfo;

typedef int (*CanCutBytesCb)(void *ctx, const uint8_t *data, size_t len);
typedef int (*CanCutImageCb)(void *ctx, uint32_t w, uint32_t h, const uint8_t *rgba, size_t len);

static void write_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) {
        return;
    }
    const char *s = msg ? msg.UTF8String : "Galat media iOS";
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

static NSObject *import_lock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSObject new];
    });
    return lock;
}

static NSString *media_import_dir(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *dir = [docs stringByAppendingPathComponent:@"media"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

/// Folder sementara untuk file sensitif (mis. JSON Google Cloud OAuth) agar tidak pernah tertinggal di `Documents/media/`.
static NSString *temp_import_dir(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"import"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *sanitize_filename(NSString *name) {
    if (!name || name.length == 0) {
        return @"media";
    }
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"\\/:*?\"<>|\n\r\t"];
    NSArray<NSString *> *parts = [name componentsSeparatedByCharactersInSet:bad];
    NSString *clean = [parts componentsJoinedByString:@"-"];
    while ([clean hasPrefix:@"."]) {
        clean = [@"_" stringByAppendingString:[clean substringFromIndex:1]];
    }
    return clean.length > 0 ? clean : @"media";
}

/// Pindahkan file temp ke nama unik di `<Documents>/media/` secara thread-safe (tanpa race multi-select).
static NSString *commit_temp_file(NSURL *tmpURL, NSString *baseName, NSError **outErr) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = media_import_dir();
    NSString *clean = sanitize_filename(baseName);
    NSString *stem = [clean stringByDeletingPathExtension];
    NSString *ext = [clean pathExtension];
    if (stem.length == 0) {
        stem = @"media";
    }

    @synchronized(import_lock()) {
        NSString *dstPath = [dir stringByAppendingPathComponent:clean];
        for (int n = 2; [fm fileExistsAtPath:dstPath]; n++) {
            NSString *alt = ext.length > 0
                ? [NSString stringWithFormat:@"%@-%d.%@", stem, n, ext]
                : [NSString stringWithFormat:@"%@-%d", stem, n];
            dstPath = [dir stringByAppendingPathComponent:alt];
        }
        NSURL *dstURL = [NSURL fileURLWithPath:dstPath];
        if (![fm moveItemAtURL:tmpURL toURL:dstURL error:outErr]) {
            [fm removeItemAtURL:tmpURL error:nil];
            return nil;
        }
        return dstPath;
    }
}

/// Salin file sementara dari picker ke `<Documents>/media/` lewat file `.part` unik + commit atomik.
static NSString *import_file_url(NSURL *srcURL, NSString *suggestedName, NSString *fallbackExt, NSError **outErr) {
    if (!srcURL || !srcURL.path) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"CanCutMedia" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"Lokasi file sumber kosong" }];
        }
        return nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *srcAttr = [fm attributesOfItemAtPath:srcURL.path error:outErr];
    if (!srcAttr) {
        return nil;
    }

    NSString *ext = srcURL.pathExtension;
    if (ext.length == 0 && fallbackExt.length > 0) {
        ext = fallbackExt;
    }
    NSString *baseName = srcURL.lastPathComponent;
    if (suggestedName && suggestedName.length > 0) {
        if (ext.length > 0 && ![suggestedName.lowercaseString hasSuffix:[@"." stringByAppendingString:ext.lowercaseString]]) {
            baseName = [suggestedName stringByAppendingPathExtension:ext];
        } else {
            baseName = suggestedName;
        }
    } else if (ext.length > 0 && baseName.pathExtension.length == 0) {
        baseName = [baseName stringByAppendingPathExtension:ext];
    }

    NSString *dir = media_import_dir();
    NSString *tmpName = [NSString stringWithFormat:@".part-%@.%@", NSUUID.UUID.UUIDString, ext.length > 0 ? ext : @"tmp"];
    NSURL *tmpURL = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:tmpName]];
    if (![fm copyItemAtURL:srcURL toURL:tmpURL error:outErr]) {
        [fm removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    return commit_temp_file(tmpURL, baseName, outErr);
}

/// Salin file ke `tmp/import/` (untuk file konfigurasi JSON OAuth) lalu dihapus Rust setelah dibaca.
static NSString *import_temp_file_url(NSURL *srcURL, NSError **outErr) {
    if (!srcURL || !srcURL.path) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"CanCutMedia" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"Lokasi file sumber kosong" }];
        }
        return nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = temp_import_dir();
    NSString *clean = sanitize_filename(srcURL.lastPathComponent ?: @"client.json");
    NSString *dstPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, clean]];
    NSURL *dstURL = [NSURL fileURLWithPath:dstPath];
    if (![fm copyItemAtURL:srcURL toURL:dstURL error:outErr]) {
        [fm removeItemAtURL:dstURL error:nil];
        return nil;
    }
    return dstPath;
}

/// Fallback bila `loadFileRepresentation` gagal pada foto (mis. Live Photo / edited / iCloud tertentu):
/// tulis `UIImage` sebagai PNG (bila ber-alpha) atau JPEG berkualitas tinggi.
static BOOL image_has_alpha(UIImage *img) {
    CGImageRef cg = img.CGImage;
    if (!cg) {
        return NO;
    }
    CGImageAlphaInfo info = CGImageGetAlphaInfo(cg);
    return info == kCGImageAlphaFirst || info == kCGImageAlphaLast || info == kCGImageAlphaPremultipliedFirst || info == kCGImageAlphaPremultipliedLast;
}

static NSString *import_uiimage_fallback(UIImage *img, NSString *suggestedName, NSError **outErr) {
    if (!img) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"CanCutMedia" code:2 userInfo:@{ NSLocalizedDescriptionKey: @"Foto tidak bisa dimuat dari galeri" }];
        }
        return nil;
    }
    BOOL png = image_has_alpha(img);
    NSData *data = png ? UIImagePNGRepresentation(img) : UIImageJPEGRepresentation(img, 0.92);
    if (!data || data.length == 0) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"CanCutMedia" code:3 userInfo:@{ NSLocalizedDescriptionKey: @"Foto gagal dikodekan" }];
        }
        return nil;
    }
    NSString *ext = png ? @"png" : @"jpg";
    NSString *stem = (suggestedName && suggestedName.length > 0) ? [suggestedName stringByDeletingPathExtension] : @"foto";
    NSString *baseName = [stem stringByAppendingPathExtension:ext];
    NSString *dir = media_import_dir();
    NSURL *tmpURL = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@".part-%@.%@", NSUUID.UUID.UUIDString, ext]]];
    if (![data writeToURL:tmpURL options:NSDataWritingAtomic error:outErr]) {
        [[NSFileManager defaultManager] removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    return commit_temp_file(tmpURL, baseName, outErr);
}

/// Cari UTI konkret terbaik dari `registeredTypeIdentifiers` yang sesuai `baseType`.
static NSString *pick_concrete_uti(NSItemProvider *prov, UTType *baseType) {
    for (NSString *tid in prov.registeredTypeIdentifiers) {
        if ([tid isEqualToString:@"com.apple.live-photo-bundle"]) {
            continue;
        }
        UTType *u = [UTType typeWithIdentifier:tid];
        if (!u) {
            continue;
        }
        if ([u isEqual:UTTypeLivePhoto]) {
            continue;
        }
        if ([u conformsToType:baseType]) {
            return tid;
        }
    }
    return nil;
}

static NSString *ext_for_uti(NSString *tid) {
    if (!tid) {
        return nil;
    }
    UTType *u = [UTType typeWithIdentifier:tid];
    return u.preferredFilenameExtension;
}

// ---------- Pemilih Galeri (PHPicker) & File (UIDocumentPicker) ----------

@interface CanCutPickerDelegate : NSObject <PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
@property (nonatomic, copy) NSString *pickKind;
@property (nonatomic, assign) BOOL finished;
@end

static NSMutableSet<CanCutPickerDelegate *> *active_pickers(void) {
    static NSMutableSet<CanCutPickerDelegate *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

@implementation CanCutPickerDelegate

- (void)finishWithPaths:(NSArray<NSString *> *)paths errorMessage:(NSString *)errMsg {
    @synchronized(self) {
        if (self.finished) {
            return;
        }
        self.finished = YES;
    }
    cancut_ios_kabar("impor-selesai", "");
    if (errMsg && errMsg.length > 0) {
        NSLog(@"[CanCut] PHPicker/File error: %@", errMsg);
        cancut_ios_kabar("gagal", errMsg.UTF8String);
    }
    NSString *joined = paths.count > 0 ? [paths componentsJoinedByString:@"\n"] : @"";
    cancut_ios_kabar("terpilih", joined.UTF8String);
    dispatch_async(dispatch_get_main_queue(), ^{
        [active_pickers() removeObject:self];
    });
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    (void)presentationController;
    [self finishWithPaths:@[] errorMessage:nil];
}

- (void)loadProvider:(NSItemProvider *)prov
             wantImg:(BOOL)wantImg
             typeIds:(NSArray<NSString *> *)typeIds
               index:(NSUInteger)idx
           suggested:(NSString *)suggested
          completion:(void (^)(NSString *copiedPath, NSString *errText))done {
    if (idx < typeIds.count) {
        NSString *tid = typeIds[idx];
        NSString *fallbackExt = ext_for_uti(tid);
        [prov loadFileRepresentationForTypeIdentifier:tid completionHandler:^(NSURL *url, NSError *err) {
            @autoreleasepool {
                if (url && !err) {
                    NSError *copyErr = nil;
                    NSString *copied = import_file_url(url, suggested, fallbackExt, &copyErr);
                    if (copied) {
                        done(copied, nil);
                        return;
                    }
                    NSLog(@"[CanCut] import_file_url gagal (%@): %@", tid, copyErr.localizedDescription);
                    if (idx + 1 < typeIds.count || wantImg) {
                        [self loadProvider:prov wantImg:wantImg typeIds:typeIds index:idx + 1 suggested:suggested completion:done];
                        return;
                    }
                    done(nil, copyErr.localizedDescription ?: @"Gagal menyalin file dari galeri");
                    return;
                }
                NSLog(@"[CanCut] loadFileRepresentation gagal (%@): %@", tid, err.localizedDescription);
                if (idx + 1 < typeIds.count || wantImg) {
                    [self loadProvider:prov wantImg:wantImg typeIds:typeIds index:idx + 1 suggested:suggested completion:done];
                    return;
                }
                done(nil, err.localizedDescription ?: @"File tidak bisa dibaca dari galeri");
            }
        }];
        return;
    }

    // Fallback terakhir khusus foto: muat sebagai UIImage lalu simpan ke Documents/media.
    if (wantImg && [prov canLoadObjectOfClass:[UIImage class]]) {
        [prov loadObjectOfClass:[UIImage class] completionHandler:^(id<NSItemProviderReading> obj, NSError *err) {
            @autoreleasepool {
                if ([obj isKindOfClass:[UIImage class]] && !err) {
                    NSError *copyErr = nil;
                    NSString *copied = import_uiimage_fallback((UIImage *)obj, suggested, &copyErr);
                    if (copied) {
                        done(copied, nil);
                        return;
                    }
                    done(nil, copyErr.localizedDescription ?: @"Gagal menyimpan foto dari galeri");
                    return;
                }
                done(nil, err.localizedDescription ?: @"Foto tidak bisa dibaca dari galeri (periksa koneksi iCloud)");
            }
        }];
        return;
    }

    done(nil, @"Format media dari galeri tidak didukung iOS");
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) {
        [self finishWithPaths:@[] errorMessage:nil];
        return;
    }

    NSUInteger count = results.count;
    NSString *countMsg = [NSString stringWithFormat:@"%lu", (unsigned long)count];
    cancut_ios_kabar("impor-mulai", countMsg.UTF8String);

    NSMutableArray<id> *slots = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        [slots addObject:[NSNull null]];
    }
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    BOOL photoOnly = [self.pickKind isEqualToString:@"foto"];

    for (NSUInteger i = 0; i < count; i++) {
        PHPickerResult *res = results[i];
        NSItemProvider *prov = res.itemProvider;
        BOOL isLivePhoto = [prov hasItemConformingToTypeIdentifier:UTTypeLivePhoto.identifier];
        BOOL hasMovie = [prov hasItemConformingToTypeIdentifier:UTTypeMovie.identifier];
        BOOL hasImage = [prov hasItemConformingToTypeIdentifier:UTTypeImage.identifier];
        BOOL hasAudio = [prov hasItemConformingToTypeIdentifier:UTTypeAudio.identifier];

        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        BOOL wantImg = NO;

        if (!photoOnly && hasMovie && !isLivePhoto) {
            NSString *concrete = pick_concrete_uti(prov, UTTypeMovie);
            if (concrete) {
                [candidates addObject:concrete];
            }
            if (![candidates containsObject:UTTypeMovie.identifier]) {
                [candidates addObject:UTTypeMovie.identifier];
            }
        } else if (hasImage || isLivePhoto) {
            wantImg = YES;
            NSString *concrete = pick_concrete_uti(prov, UTTypeImage);
            if (concrete) {
                [candidates addObject:concrete];
            }
            if (![candidates containsObject:UTTypeImage.identifier]) {
                [candidates addObject:UTTypeImage.identifier];
            }
        } else if (hasAudio) {
            NSString *concrete = pick_concrete_uti(prov, UTTypeAudio);
            if (concrete) {
                [candidates addObject:concrete];
            }
            if (![candidates containsObject:UTTypeAudio.identifier]) {
                [candidates addObject:UTTypeAudio.identifier];
            }
        } else if (prov.registeredTypeIdentifiers.firstObject) {
            [candidates addObject:prov.registeredTypeIdentifiers.firstObject];
        }

        if (candidates.count == 0 && !wantImg) {
            @synchronized(errors) {
                [errors addObject:@"Item galeri tidak memiliki format yang dikenali"];
            }
            continue;
        }

        NSString *suggested = prov.suggestedName;
        dispatch_group_enter(group);
        [self loadProvider:prov wantImg:wantImg typeIds:candidates index:0 suggested:suggested completion:^(NSString *copiedPath, NSString *errText) {
            if (copiedPath) {
                @synchronized(slots) {
                    slots[i] = copiedPath;
                }
            } else {
                @synchronized(errors) {
                    [errors addObject:errText ?: @"File tidak bisa dibuka dari galeri"];
                }
            }
            dispatch_group_leave(group);
        }];
    }

    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            @synchronized(slots) {
                for (id item in slots) {
                    if ([item isKindOfClass:[NSString class]]) {
                        [paths addObject:(NSString *)item];
                    }
                }
            }
            NSString *errMsg = nil;
            @synchronized(errors) {
                if (errors.count > 0) {
                    if (paths.count == 0) {
                        errMsg = [NSString stringWithFormat:@"%lu file gagal diimpor: %@", (unsigned long)errors.count, errors.firstObject];
                    } else {
                        errMsg = [NSString stringWithFormat:@"%lu dari %lu file gagal diimpor: %@", (unsigned long)errors.count, (unsigned long)count, errors.firstObject];
                    }
                }
            }
            [self finishWithPaths:paths errorMessage:errMsg];
        }
    });
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    if (urls.count == 0) {
        [self finishWithPaths:@[] errorMessage:nil];
        return;
    }
    NSString *countMsg = [NSString stringWithFormat:@"%lu", (unsigned long)urls.count];
    cancut_ios_kabar("impor-mulai", countMsg.UTF8String);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            NSMutableArray<NSString *> *errors = [NSMutableArray array];
            BOOL isJson = [self.pickKind isEqualToString:@"json"];
            for (NSURL *u in urls) {
                BOOL scoped = [u startAccessingSecurityScopedResource];
                NSError *err = nil;
                NSString *copied = isJson ? import_temp_file_url(u, &err) : import_file_url(u, nil, nil, &err);
                if (scoped) {
                    [u stopAccessingSecurityScopedResource];
                }
                if (copied) {
                    [paths addObject:copied];
                } else {
                    [errors addObject:err.localizedDescription ?: @"File tidak bisa disalin"];
                }
            }
            NSString *errMsg = errors.count > 0
                ? [NSString stringWithFormat:@"%lu file gagal dibuka: %@", (unsigned long)errors.count, errors.firstObject]
                : nil;
            [self finishWithPaths:paths errorMessage:errMsg];
        }
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    [self finishWithPaths:@[] errorMessage:nil];
}

@end

void cancut_ios_pick(const char *kind, int many) {
    NSString *k = ns_from_cstr(kind) ?: @"media";
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = cancut_ios_top_vc();
        if (!vc) {
            cancut_ios_kabar("gagal", "Jendela iOS belum siap.");
            cancut_ios_kabar("terpilih", "");
            return;
        }
        CanCutPickerDelegate *delegate = [CanCutPickerDelegate new];
        delegate.pickKind = k;
        [active_pickers() addObject:delegate];
        if ([k isEqualToString:@"media"] || [k isEqualToString:@"foto"]) {
            PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
            cfg.selectionLimit = many ? 0 : 1;
            // Pakai representasi asli agar iOS tidak membuang waktu & RAM untuk transcode otomatis.
            cfg.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
            if ([k isEqualToString:@"foto"]) {
                cfg.filter = PHPickerFilter.imagesFilter;
            } else {
                cfg.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[ PHPickerFilter.videosFilter, PHPickerFilter.imagesFilter ]];
            }
            PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
            picker.delegate = delegate;
            picker.presentationController.delegate = delegate;
            [vc presentViewController:picker animated:YES completion:nil];
        } else {
            NSArray<UTType *> *types = [k isEqualToString:@"json"]
                ? @[ UTTypePropertyList, UTTypeXML, UTTypeJSON, UTTypePlainText, UTTypeItem ]
                : @[ UTTypeItem ];
            UIDocumentPickerViewController *doc = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
            doc.allowsMultipleSelection = (many != 0);
            doc.delegate = delegate;
            doc.presentationController.delegate = delegate;
            [vc presentViewController:doc animated:YES completion:nil];
        }
    });
}

// ---------- Probe Media (ImageIO + AVURLAsset) ----------

int cancut_ios_probe(const char *path, CanCutMediaInfo *out, char *err_buf, size_t err_cap) {
    if (!path || !out) {
        write_err(err_buf, err_cap, @"Argumen probe tidak valid");
        return 0;
    }
    memset(out, 0, sizeof(*out));
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi file tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];

        // 1. Cek gambar diam dulu (mendukung JPEG, PNG, HEIC, HEIF, Portrait/HDR multi-image, WebP, TIFF, BMP).
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (src) {
            CFStringRef utiStr = CGImageSourceGetType(src);
            UTType *ut = utiStr ? [UTType typeWithIdentifier:(__bridge NSString *)utiStr] : nil;
            BOOL isImage = ut && [ut conformsToType:UTTypeImage] && ![ut conformsToType:UTTypeMovie] && ![ut conformsToType:UTTypeVideo];
            size_t count = CGImageSourceGetCount(src);
            if (isImage && count >= 1) {
                NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
                uint32_t w = [props[(__bridge id)kCGImagePropertyPixelWidth] unsignedIntValue];
                uint32_t h = [props[(__bridge id)kCGImagePropertyPixelHeight] unsignedIntValue];
                int orient = [props[(__bridge id)kCGImagePropertyOrientation] intValue];
                if (orient >= 5 && orient <= 8) {
                    uint32_t tmp = w;
                    w = h;
                    h = tmp;
                }
                CFRelease(src);
                if (w > 0 && h > 0) {
                    out->kind = 2;
                    out->duration = 5.0;
                    out->width = w;
                    out->height = h;
                    out->fps = 0.0;
                    out->has_audio = 0;
                    out->hdr = 0;
                    return 1;
                }
                write_err(err_buf, err_cap, @"Ukuran gambar tidak valid");
                return 0;
            }
            CFRelease(src);
        }

        // 2. Video atau Audio lewat AVURLAsset.
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        NSArray<AVAssetTrack *> *vtracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        NSArray<AVAssetTrack *> *atracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        AVAssetTrack *vtrack = vtracks.firstObject;
        AVAssetTrack *atrack = atracks.firstObject;

        if (!vtrack && !atrack) {
            write_err(err_buf, err_cap, @"File tidak berisi video, audio, atau gambar yang didukung iOS");
            return 0;
        }

        double dur = CMTimeGetSeconds(asset.duration);
        if (!isfinite(dur) || dur <= 0.0) {
            CMTime td = vtrack ? vtrack.timeRange.duration : atrack.timeRange.duration;
            dur = CMTimeGetSeconds(td);
        }
        if (!isfinite(dur) || dur < 0.02) {
            write_err(err_buf, err_cap, @"Durasi media terlalu pendek atau file rusak");
            return 0;
        }

        out->duration = dur;
        out->has_audio = atrack ? 1 : 0;

        if (vtrack) {
            CGSize nat = vtrack.naturalSize;
            CGRect tr = CGRectApplyAffineTransform(CGRectMake(0, 0, nat.width, nat.height), vtrack.preferredTransform);
            out->width = (uint32_t)llround(fabs(tr.size.width));
            out->height = (uint32_t)llround(fabs(tr.size.height));
            double fps = (double)vtrack.nominalFrameRate;
            if (!isfinite(fps) || fps < 1.0 || fps > 240.0) {
                fps = 30.0;
            }
            out->fps = fps;
            out->kind = 0;

            NSArray *descs = vtrack.formatDescriptions;
            if (descs.count > 0) {
                CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)descs.firstObject;
                CFStringRef trc = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_TransferFunction);
                if (trc && (CFEqual(trc, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ) ||
                            CFEqual(trc, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG))) {
                    out->hdr = 1;
                }
            }
        } else {
            out->kind = 1;
        }
        return 1;
    }
}

// ---------- Decode Gambar (termasuk HEIC/HEIF) ke RGBA8 Premultiplied ----------

int cancut_ios_load_image(const char *path, uint32_t max_side, CanCutImageCb cb, void *ctx, char *err_buf, size_t err_cap) {
    if (!path || !cb) {
        write_err(err_buf, err_cap, @"Argumen gambar tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi gambar tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!src) {
            write_err(err_buf, err_cap, @"Gambar tidak bisa dibuka");
            return 0;
        }
        NSDictionary *opts = @{
            (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(max_side > 0 ? max_side : 4096),
            (__bridge id)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        CFRelease(src);
        if (!img) {
            write_err(err_buf, err_cap, @"Gambar tidak bisa didekode");
            return 0;
        }
        size_t w = CGImageGetWidth(img);
        size_t h = CGImageGetHeight(img);
        if (w == 0 || h == 0) {
            CGImageRelease(img);
            write_err(err_buf, err_cap, @"Gambar kosong");
            return 0;
        }
        size_t len = w * h * 4;
        uint8_t *rgba = (uint8_t *)calloc(1, len);
        if (!rgba) {
            CGImageRelease(img);
            write_err(err_buf, err_cap, @"Memori tidak cukup untuk gambar");
            return 0;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo info = kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
        CGContextRef cg = CGBitmapContextCreate(rgba, w, h, 8, w * 4, cs, info);
        CGColorSpaceRelease(cs);
        if (!cg) {
            free(rgba);
            CGImageRelease(img);
            write_err(err_buf, err_cap, @"Gagal membuat kanvas gambar");
            return 0;
        }
        CGContextDrawImage(cg, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
        CGContextRelease(cg);
        CGImageRelease(img);

        int ok = cb(ctx, (uint32_t)w, (uint32_t)h, rgba, len);
        free(rgba);
        return ok == 0 ? 1 : 0;
    }
}

// ---------- Ekstraksi Audio ke PCM 48 kHz Stereo s16le ----------

int cancut_ios_make_pcm(const char *path, CanCutBytesCb cb, void *ctx, char *err_buf, size_t err_cap) {
    if (!path || !cb) {
        write_err(err_buf, err_cap, @"Argumen PCM tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi audio tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        NSArray<AVAssetTrack *> *atracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (atracks.count == 0) {
            write_err(err_buf, err_cap, @"Media tidak memiliki track suara");
            return 0;
        }
        NSError *err = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
        if (!reader) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuka pembaca audio");
            return 0;
        }
        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVSampleRateKey: @48000,
            AVNumberOfChannelsKey: @2,
            AVLinearPCMBitDepthKey: @16,
            AVLinearPCMIsFloatKey: @NO,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };
        AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:atracks.firstObject outputSettings:settings];
        out.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:out]) {
            write_err(err_buf, err_cap, @"Track audio tidak didukung");
            return 0;
        }
        [reader addOutput:out];
        if (![reader startReading]) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Gagal mulai membaca audio");
            return 0;
        }

        size_t scratchCap = 131072;
        uint8_t *scratch = (uint8_t *)malloc(scratchCap);
        if (!scratch) {
            [reader cancelReading];
            write_err(err_buf, err_cap, @"Memori tidak cukup untuk membaca audio");
            return 0;
        }

        BOOL aborted = NO;
        while (reader.status == AVAssetReaderStatusReading) {
            @autoreleasepool {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) {
                    break;
                }
                CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
                if (block) {
                    size_t len = CMBlockBufferGetDataLength(block);
                    if (len > 0) {
                        if (len > scratchCap) {
                            uint8_t *grown = (uint8_t *)realloc(scratch, len);
                            if (!grown) {
                                CFRelease(sb);
                                [reader cancelReading];
                                aborted = YES;
                                write_err(err_buf, err_cap, @"Memori tidak cukup untuk blok audio");
                                break;
                            }
                            scratch = grown;
                            scratchCap = len;
                        }
                        if (CMBlockBufferCopyDataBytes(block, 0, len, scratch) == kCMBlockBufferNoErr) {
                            if (cb(ctx, scratch, len) != 0) {
                                CFRelease(sb);
                                [reader cancelReading];
                                aborted = YES;
                                break;
                            }
                        }
                    }
                }
                CFRelease(sb);
            }
        }
        free(scratch);
        if (aborted) {
            return 0;
        }
        if (reader.status == AVAssetReaderStatusFailed) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Pembacaan audio gagal");
            return 0;
        }
        return 1;
    }
}

// ---------- Pembuat Proxy Video MJPEG (CFR + Auto-Rotasi + Hardware Decode/JPEG) ----------

int cancut_ios_make_proxy(const char *path, uint32_t target_w, uint32_t target_h, double target_fps, CanCutBytesCb on_jpeg, void *ctx, char *err_buf, size_t err_cap) {
    if (!path || !on_jpeg || target_w < 2 || target_h < 2) {
        write_err(err_buf, err_cap, @"Argumen proxy tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi video proxy tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetTrack *vtrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!vtrack) {
            write_err(err_buf, err_cap, @"Media tidak memiliki track video");
            return 0;
        }

        CMTime dur = asset.duration;
        if (!CMTIME_IS_NUMERIC(dur) || CMTimeGetSeconds(dur) <= 0.0) {
            dur = vtrack.timeRange.duration;
        }
        CMTime trackEnd = CMTimeRangeGetEnd(vtrack.timeRange);
        if (CMTIME_IS_NUMERIC(trackEnd) && CMTimeCompare(trackEnd, dur) > 0) {
            dur = trackEnd;
        }
        double fps = (isfinite(target_fps) && target_fps >= 1.0 && target_fps <= 60.0) ? target_fps : 30.0;

        // AVMutableVideoComposition menerapkan preferredTransform (rotasi kamera iPhone),
        // memaksa CFR, konversi warna ke BT.709 (HDR -> SDR), dan menskalakan ke target_w x target_h.
        AVMutableVideoComposition *comp = [AVMutableVideoComposition videoComposition];
        comp.renderSize = CGSizeMake((CGFloat)target_w, (CGFloat)target_h);
        comp.frameDuration = CMTimeMake(1000, (int32_t)llround(fps * 1000.0));
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;

        AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
        inst.timeRange = CMTimeRangeMake(kCMTimeZero, dur);

        AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:vtrack];
        CGAffineTransform pref = vtrack.preferredTransform;
        CGRect natRect = CGRectMake(0, 0, vtrack.naturalSize.width, vtrack.naturalSize.height);
        CGRect trRect = CGRectApplyAffineTransform(natRect, pref);
        CGAffineTransform fixOrigin = CGAffineTransformMakeTranslation(-trRect.origin.x, -trRect.origin.y);
        CGAffineTransform scale = CGAffineTransformMakeScale(
            (CGFloat)target_w / MAX(fabs(trRect.size.width), 1.0),
            (CGFloat)target_h / MAX(fabs(trRect.size.height), 1.0)
        );
        CGAffineTransform finalT = CGAffineTransformConcat(CGAffineTransformConcat(pref, fixOrigin), scale);
        [layerInst setTransform:finalT atTime:kCMTimeZero];
        inst.layerInstructions = @[ layerInst ];
        comp.instructions = @[ inst ];

        NSError *err = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
        if (!reader) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuka pembaca video");
            return 0;
        }
        NSDictionary *pxSettings = @{
            (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        };
        AVAssetReaderVideoCompositionOutput *out = [AVAssetReaderVideoCompositionOutput assetReaderVideoCompositionOutputWithVideoTracks:@[ vtrack ] videoSettings:pxSettings];
        out.videoComposition = comp;
        out.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:out]) {
            write_err(err_buf, err_cap, @"Komposisi video tidak didukung untuk proxy");
            return 0;
        }
        [reader addOutput:out];
        if (![reader startReading]) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Gagal mulai mendekode video");
            return 0;
        }

        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        NSDictionary *jpgOpts = @{
            (__bridge id)kCGImageDestinationLossyCompressionQuality: @(0.78),
        };
        CFStringRef jpegUTI = (__bridge CFStringRef)UTTypeJPEG.identifier;

        BOOL aborted = NO;
        while (reader.status == AVAssetReaderStatusReading) {
            @autoreleasepool {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) {
                    break;
                }
                CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
                if (pb) {
                    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                    void *base = CVPixelBufferGetBaseAddress(pb);
                    size_t w = CVPixelBufferGetWidth(pb);
                    size_t h = CVPixelBufferGetHeight(pb);
                    size_t bpr = CVPixelBufferGetBytesPerRow(pb);

                    if (base && w > 0 && h > 0) {
                        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, base, bpr * h, NULL);
                        CGImageRef cgImg = prov ? CGImageCreate(w, h, 8, 32, bpr, srgb, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, prov, NULL, false, kCGRenderingIntentDefault) : NULL;
                        if (cgImg) {
                            CFMutableDataRef jpg = CFDataCreateMutable(kCFAllocatorDefault, 0);
                            CGImageDestinationRef dest = jpg ? CGImageDestinationCreateWithData(jpg, jpegUTI, 1, NULL) : NULL;
                            if (dest) {
                                CGImageDestinationAddImage(dest, cgImg, (__bridge CFDictionaryRef)jpgOpts);
                                if (CGImageDestinationFinalize(dest)) {
                                    if (on_jpeg(ctx, CFDataGetBytePtr(jpg), (size_t)CFDataGetLength(jpg)) != 0) {
                                        aborted = YES;
                                    }
                                }
                                CFRelease(dest);
                            }
                            if (jpg) {
                                CFRelease(jpg);
                            }
                            CGImageRelease(cgImg);
                        }
                        if (prov) {
                            CGDataProviderRelease(prov);
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                }
                CFRelease(sb);
                if (aborted) {
                    [reader cancelReading];
                    break;
                }
            }
        }
        CGColorSpaceRelease(srgb);

        if (aborted) {
            return 0;
        }
        if (reader.status == AVAssetReaderStatusFailed) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Pembuatan proxy gagal");
            return 0;
        }
        return 1;
    }
}

// ---------- Sampul Cepat Proyek (AVAssetImageGenerator) ----------

int cancut_ios_quick_cover(const char *video_path, double at_secs, const char *out_jpg_path, char *err_buf, size_t err_cap) {
    if (!video_path || !out_jpg_path) {
        write_err(err_buf, err_cap, @"Argumen sampul tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *vp = ns_from_cstr(video_path);
        NSString *op = ns_from_cstr(out_jpg_path);
        if (!vp || !op) {
            write_err(err_buf, err_cap, @"Lokasi file sampul tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:vp];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(400, 400);
        gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
        gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);

        CMTime t = CMTimeMakeWithSeconds(MAX(at_secs, 0.0), 600);
        NSError *err = nil;
        CGImageRef img = [gen copyCGImageAtTime:t actualTime:NULL error:&err];
        if (!img) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal mengambil gambar sampul");
            return 0;
        }

        NSURL *dst = [NSURL fileURLWithPath:op];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)dst, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
        if (!dest) {
            CGImageRelease(img);
            write_err(err_buf, err_cap, @"Gagal menulis file sampul");
            return 0;
        }
        NSDictionary *opts = @{ (__bridge id)kCGImageDestinationLossyCompressionQuality: @(0.82) };
        CGImageDestinationAddImage(dest, img, (__bridge CFDictionaryRef)opts);
        BOOL ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        CGImageRelease(img);
        if (!ok) {
            write_err(err_buf, err_cap, @"Gagal menyimpan JPEG sampul");
            return 0;
        }
        return 1;
    }
}

// ---------- Gambar Diam / Freeze Frame (AVAssetImageGenerator -> PNG) ----------

int cancut_ios_freeze_frame(const char *video_path, double at_secs, const char *out_png_path, char *err_buf, size_t err_cap) {
    if (!video_path || !out_png_path) {
        write_err(err_buf, err_cap, @"Argumen gambar diam tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *vp = ns_from_cstr(video_path);
        NSString *op = ns_from_cstr(out_png_path);
        if (!vp || !op) {
            write_err(err_buf, err_cap, @"Lokasi file gambar diam tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:vp];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeZero;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;

        CMTime t = CMTimeMakeWithSeconds(MAX(at_secs, 0.0), 600);
        NSError *err = nil;
        CGImageRef img = [gen copyCGImageAtTime:t actualTime:NULL error:&err];
        if (!img) {
            // Fallback toleransi kecil di dekat akhir video bila frame tepat di timestamp tidak tersedia.
            gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.1, 600);
            gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.1, 600);
            err = nil;
            img = [gen copyCGImageAtTime:t actualTime:NULL error:&err];
        }
        if (!img) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal mengambil gambar diam dari video");
            return 0;
        }

        NSURL *dst = [NSURL fileURLWithPath:op];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)dst, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
        if (!dest) {
            CGImageRelease(img);
            write_err(err_buf, err_cap, @"Gagal menulis file PNG gambar diam");
            return 0;
        }
        CGImageDestinationAddImage(dest, img, NULL);
        BOOL ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        CGImageRelease(img);
        if (!ok) {
            write_err(err_buf, err_cap, @"Gagal menyimpan PNG gambar diam");
            return 0;
        }
        return 1;
    }
}

// ---------- Ekstraksi Audio 16 kHz Mono Float32 (untuk whisper.cpp Tahap 2C) ----------

int cancut_ios_make_pcm16k_f32(const char *path, double start_secs, double dur_secs, CanCutBytesCb cb, void *ctx, char *err_buf, size_t err_cap) {
    if (!path || !cb) {
        write_err(err_buf, err_cap, @"Argumen ekstraksi audio 16 kHz tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi file audio tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (tracks.count == 0) {
            write_err(err_buf, err_cap, @"Media ini tidak memiliki suara");
            return 0;
        }
        NSError *err = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
        if (!reader) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuka pembaca audio");
            return 0;
        }
        if (start_secs > 0.0 || dur_secs > 0.0) {
            CMTime st = CMTimeMakeWithSeconds(MAX(start_secs, 0.0), 600);
            CMTime du = dur_secs > 0.0 ? CMTimeMakeWithSeconds(dur_secs, 600) : kCMTimePositiveInfinity;
            reader.timeRange = CMTimeRangeMake(st, du);
        }
        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVSampleRateKey: @16000,
            AVNumberOfChannelsKey: @1,
            AVLinearPCMBitDepthKey: @32,
            AVLinearPCMIsFloatKey: @YES,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };
        AVAssetReaderAudioMixOutput *out = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:tracks audioSettings:settings];
        out.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:out]) {
            write_err(err_buf, err_cap, @"Format audio 16 kHz tidak didukung untuk media ini");
            return 0;
        }
        [reader addOutput:out];
        if (![reader startReading]) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Gagal mulai membaca suara");
            return 0;
        }

        BOOL aborted = NO;
        while (reader.status == AVAssetReaderStatusReading) {
            @autoreleasepool {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) {
                    break;
                }
                CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
                if (block) {
                    size_t totalLen = CMBlockBufferGetDataLength(block);
                    size_t offset = 0;
                    while (offset < totalLen) {
                        char *ptr = NULL;
                        size_t chunkLen = 0;
                        OSStatus st = CMBlockBufferGetDataPointer(block, offset, &chunkLen, NULL, &ptr);
                        if (st != kCMBlockBufferNoErr || !ptr || chunkLen == 0) {
                            break;
                        }
                        if (cb(ctx, (const uint8_t *)ptr, chunkLen) != 0) {
                            aborted = YES;
                            break;
                        }
                        offset += chunkLen;
                    }
                }
                CFRelease(sb);
                if (aborted) {
                    [reader cancelReading];
                    break;
                }
            }
        }
        if (aborted) {
            return 0;
        }
        if (reader.status == AVAssetReaderStatusFailed) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Pembacaan audio 16 kHz gagal");
            return 0;
        }
        return 1;
    }
}
