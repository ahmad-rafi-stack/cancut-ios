// Mesin ekspor native iOS (ARC, iOS 15.0+):
// - AVAssetReaderVideoCompositionOutput -> streaming NV12 BT.709 (auto-rotasi, CFR, skala)
// - AVAssetWriter (VideoToolbox hardware H.264/HEVC + AAC 48 kHz stereo, interleaved)
// - PHPhotoLibrary (PHAccessLevelAddOnly) -> simpan langsung ke Apple Photos
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *ns_from_cstr(const char *s) {
    if (!s || s[0] == '\0') {
        return nil;
    }
    return [NSString stringWithUTF8String:s];
}

static void write_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) {
        return;
    }
    const char *s = msg ? msg.UTF8String : "Galat ekspor iOS";
    size_t n = strlen(s);
    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(buf, s, n);
    buf[n] = '\0';
}

// ============================================================================
// 1. Streaming NV12 BT.709 Decoder (untuk tahap komposisi ekspor)
// ============================================================================

@interface CanCutIosDecoderObj : NSObject
@property (nonatomic, strong) AVAssetReader *reader;
@property (nonatomic, strong) AVAssetReaderVideoCompositionOutput *output;
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@end

@implementation CanCutIosDecoderObj
@end

void *cancut_ios_decoder_open_range(const char *path, double start_secs, double dur_secs, uint32_t target_w, uint32_t target_h, double target_fps, char *err_buf, size_t err_cap) {
    if (!path || target_w < 2 || target_h < 2) {
        write_err(err_buf, err_cap, @"Argumen dekoder ekspor tidak valid");
        return NULL;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi video ekspor tidak valid");
            return NULL;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetTrack *vtrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!vtrack) {
            write_err(err_buf, err_cap, @"Media tidak memiliki track video");
            return NULL;
        }

        CMTime dur = asset.duration;
        if (!CMTIME_IS_NUMERIC(dur) || CMTimeGetSeconds(dur) <= 0.0) {
            dur = vtrack.timeRange.duration;
        }
        CMTime trackEnd = CMTimeRangeGetEnd(vtrack.timeRange);
        if (CMTIME_IS_NUMERIC(trackEnd) && CMTimeCompare(trackEnd, dur) > 0) {
            dur = trackEnd;
        }
        double fps = (isfinite(target_fps) && target_fps >= 1.0 && target_fps <= 240.0) ? target_fps : 30.0;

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
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuka dekoder ekspor");
            return NULL;
        }
        if (start_secs > 0.0 || dur_secs > 0.0) {
            CMTime st = CMTimeMakeWithSeconds(MAX(start_secs, 0.0), 600);
            CMTime du = dur_secs > 0.0 ? CMTimeMakeWithSeconds(dur_secs, 600) : kCMTimePositiveInfinity;
            reader.timeRange = CMTimeRangeMake(st, du);
        }

        // NV12 BT.709 video range (cocok dengan shader.wgsl fetch NV12).
        NSDictionary *pxSettings = @{
            (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        };
        AVAssetReaderVideoCompositionOutput *out = [AVAssetReaderVideoCompositionOutput assetReaderVideoCompositionOutputWithVideoTracks:@[ vtrack ] videoSettings:pxSettings];
        out.videoComposition = comp;
        out.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:out]) {
            write_err(err_buf, err_cap, @"Output NV12 tidak didukung untuk video ini");
            return NULL;
        }
        [reader addOutput:out];
        if (![reader startReading]) {
            write_err(err_buf, err_cap, reader.error.localizedDescription ?: @"Gagal mulai membaca video");
            return NULL;
        }

        CanCutIosDecoderObj *obj = [CanCutIosDecoderObj new];
        obj.reader = reader;
        obj.output = out;
        obj.width = target_w;
        obj.height = target_h;
        return (__bridge_retained void *)obj;
    }
}

void *cancut_ios_decoder_open(const char *path, double start_secs, uint32_t target_w, uint32_t target_h, double target_fps, char *err_buf, size_t err_cap) {
    return cancut_ios_decoder_open_range(path, start_secs, 0.0, target_w, target_h, target_fps, err_buf, err_cap);
}

/// Hasil: 1 = frame terbaca, 0 = selesai (EOF), -1 = galat.
/// `out_pts_secs` diisi timestamp presentasi frame (detik), atau -1.0 bila tidak numerik.
int cancut_ios_decoder_next(void *handle, uint8_t *dst_nv12, size_t dst_len, double *out_pts_secs, char *err_buf, size_t err_cap) {
    if (out_pts_secs) {
        *out_pts_secs = -1.0;
    }
    if (!handle || !dst_nv12) {
        write_err(err_buf, err_cap, @"Handle dekoder tidak valid");
        return -1;
    }
    CanCutIosDecoderObj *obj = (__bridge CanCutIosDecoderObj *)handle;
    uint32_t w = obj.width;
    uint32_t h = obj.height;
    size_t need = (size_t)w * (size_t)h * 3 / 2;
    if (dst_len < need) {
        write_err(err_buf, err_cap, @"Penyangga NV12 terlalu kecil");
        return -1;
    }

    @autoreleasepool {
        if (obj.reader.status != AVAssetReaderStatusReading) {
            if (obj.reader.status == AVAssetReaderStatusFailed) {
                write_err(err_buf, err_cap, obj.reader.error.localizedDescription ?: @"Dekoder video gagal");
                return -1;
            }
            return 0;
        }

        CMSampleBufferRef sb = [obj.output copyNextSampleBuffer];
        if (!sb) {
            if (obj.reader.status == AVAssetReaderStatusFailed) {
                write_err(err_buf, err_cap, obj.reader.error.localizedDescription ?: @"Dekoder video berhenti dengan galat");
                return -1;
            }
            return 0;
        }

        if (out_pts_secs) {
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            if (CMTIME_IS_NUMERIC(pts)) {
                *out_pts_secs = CMTimeGetSeconds(pts);
            }
        }

        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
        if (!pb) {
            CFRelease(sb);
            return 0;
        }

        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);

        // Plane 0: Y (luma), 1 byte per piksel
        const uint8_t *srcY = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t strideY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        size_t pwY = CVPixelBufferGetWidthOfPlane(pb, 0);
        size_t phY = CVPixelBufferGetHeightOfPlane(pb, 0);
        size_t copyW = pwY < w ? pwY : w;
        size_t copyH = phY < h ? phY : h;
        if (srcY) {
            if (strideY == w && copyW == w && copyH == h) {
                memcpy(dst_nv12, srcY, (size_t)w * (size_t)h);
            } else {
                for (size_t row = 0; row < copyH; row++) {
                    memcpy(dst_nv12 + row * w, srcY + row * strideY, copyW);
                }
            }
        }

        // Plane 1: UV interleaved, 2 byte per pasangan (total lebar byte = w, tinggi = h/2)
        uint8_t *dstUV = dst_nv12 + (size_t)w * (size_t)h;
        const uint8_t *srcUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        size_t pwUVBytes = CVPixelBufferGetWidthOfPlane(pb, 1) * 2;
        size_t phUV = CVPixelBufferGetHeightOfPlane(pb, 1);
        size_t copyUVBytes = pwUVBytes < w ? pwUVBytes : w;
        size_t copyUVH = phUV < (h / 2) ? phUV : (h / 2);
        if (srcUV) {
            if (strideUV == w && copyUVBytes == w && copyUVH == (h / 2)) {
                memcpy(dstUV, srcUV, (size_t)w * (size_t)(h / 2));
            } else {
                for (size_t row = 0; row < copyUVH; row++) {
                    memcpy(dstUV + row * w, srcUV + row * strideUV, copyUVBytes);
                }
            }
        }

        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        CFRelease(sb);
        return 1;
    }
}

void cancut_ios_decoder_close(void *handle) {
    if (!handle) {
        return;
    }
    @autoreleasepool {
        CanCutIosDecoderObj *obj = (__bridge_transfer CanCutIosDecoderObj *)handle;
        if (obj.reader.status == AVAssetReaderStatusReading) {
            [obj.reader cancelReading];
        }
        obj.output = nil;
        obj.reader = nil;
    }
}

// ============================================================================
// 2. Hardware VideoToolbox H.264/HEVC + AAC Writer (AVAssetWriter Pull-Driven)
// ============================================================================

typedef int (*CanCutCancelCb)(void *ctx);

static NSString *format_writer_error(AVAssetWriter *writer, NSString *fallback) {
    NSError *we = writer.error;
    if (!we) {
        return [NSString stringWithFormat:@"%@ (status=%ld)", fallback, (long)writer.status];
    }
    NSError *ue = we.userInfo[NSUnderlyingErrorKey];
    if (ue) {
        return [NSString stringWithFormat:@"%@ (%@:%ld %@; underlying %@:%ld)",
                fallback, we.domain, (long)we.code, we.localizedDescription ?: @"", ue.domain, (long)ue.code];
    }
    return [NSString stringWithFormat:@"%@ (%@:%ld %@)",
            fallback, we.domain, (long)we.code, we.localizedDescription ?: @""];
}

@interface CanCutIosWriterObj : NSObject
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioInput;
@property (nonatomic, assign) CMAudioFormatDescriptionRef audioFmt;
@property (nonatomic, strong) dispatch_queue_t videoQueue;
@property (nonatomic, strong) dispatch_queue_t audioQueue;
@property (nonatomic, strong) NSCondition *videoCond;
@property (nonatomic, strong) dispatch_semaphore_t audioDoneSem;
@property (nonatomic, assign) FILE *audioFile;
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@property (nonatomic, assign) uint32_t fps;

// Handoff 1-slot video dilindungi oleh `videoCond`:
@property (nonatomic, assign) BOOL hasPendingVideo;
@property (nonatomic, assign) BOOL videoInUse;
@property (nonatomic, assign) uint64_t pendingFrameIdx;
@property (nonatomic, assign) const uint8_t *pendingNv12;
@property (nonatomic, assign) size_t pendingLen;
@property (nonatomic, assign) int videoResult; // 0 = menunggu, 1 = sukses, -1 = galat
@property (nonatomic, copy) NSString *videoErrorMsg;
@property (nonatomic, assign) BOOL videoFinishRequested;
@property (nonatomic, assign) BOOL videoFinished;

// Status audio & pembatalan:
@property (atomic, assign) BOOL cancelled;
@property (atomic, assign) int64_t audioSentFrames;
@property (atomic, assign) BOOL audioEof;
@property (atomic, assign) BOOL audioFinished;
@property (nonatomic, assign) BOOL audioDoneSignaled;
@property (atomic, copy) NSString *audioErrorMsg;
@end

@implementation CanCutIosWriterObj
- (void)dealloc {
    if (_audioFile) {
        fclose(_audioFile);
        _audioFile = NULL;
    }
    if (_audioFmt) {
        CFRelease(_audioFmt);
        _audioFmt = NULL;
    }
}
@end

static BOOL append_video_nv12(CanCutIosWriterObj *obj, uint64_t frame_idx, const uint8_t *nv12, size_t len, NSString **outErr) {
    uint32_t w = obj.width;
    uint32_t h = obj.height;
    size_t need = (size_t)w * (size_t)h * 3 / 2;
    if (!nv12 || len < need) {
        if (outErr) {
            *outErr = @"Ukuran data NV12 tidak sesuai";
        }
        return NO;
    }
    @autoreleasepool {
        CVPixelBufferPoolRef pool = obj.adaptor.pixelBufferPool;
        if (!pool) {
            if (outErr) {
                *outErr = @"PixelBufferPool tidak tersedia";
            }
            return NO;
        }
        CVPixelBufferRef pb = NULL;
        CVReturn cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        if (cr != kCVReturnSuccess || !pb) {
            if (outErr) {
                *outErr = [NSString stringWithFormat:@"Gagal mengalokasikan CVPixelBuffer (%d)", (int)cr];
            }
            return NO;
        }

        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *dstY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t strideY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        if (dstY) {
            if (strideY == w) {
                memcpy(dstY, nv12, (size_t)w * (size_t)h);
            } else {
                for (uint32_t row = 0; row < h; row++) {
                    memcpy(dstY + row * strideY, nv12 + (size_t)row * w, w);
                }
            }
        }
        const uint8_t *srcUV = nv12 + (size_t)w * (size_t)h;
        uint8_t *dstUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        if (dstUV) {
            if (strideUV == w) {
                memcpy(dstUV, srcUV, (size_t)w * (size_t)(h / 2));
            } else {
                for (uint32_t row = 0; row < h / 2; row++) {
                    memcpy(dstUV + row * strideUV, srcUV + (size_t)row * w, w);
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);

        CMTime pts = (600 % obj.fps == 0)
            ? CMTimeMake((int64_t)frame_idx * (int64_t)(600 / obj.fps), 600)
            : CMTimeMake((int64_t)frame_idx, (int32_t)obj.fps);
        BOOL ok = [obj.adaptor appendPixelBuffer:pb withPresentationTime:pts];
        CVPixelBufferRelease(pb);
        if (!ok && outErr) {
            *outErr = format_writer_error(obj.writer, @"Gagal mengirim frame video ke VideoToolbox");
        }
        return ok;
    }
}

static void signal_audio_done(CanCutIosWriterObj *obj) {
    if (!obj.audioDoneSignaled) {
        obj.audioDoneSignaled = YES;
        dispatch_semaphore_signal(obj.audioDoneSem);
    }
    [obj.videoCond lock];
    [obj.videoCond broadcast];
    [obj.videoCond unlock];
}

void *cancut_ios_writer_open(const char *out_path, const char *wav_path, int is_mov, uint32_t w, uint32_t h, uint32_t fps, uint32_t video_kbps, uint32_t audio_kbps, int is_hevc, char *err_buf, size_t err_cap) {
    if (!out_path || w < 2 || h < 2 || fps == 0) {
        write_err(err_buf, err_cap, @"Argumen encoder tidak valid");
        return NULL;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(out_path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi keluaran ekspor tidak valid");
            return NULL;
        }
        NSURL *url = [NSURL fileURLWithPath:p];
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];

        NSError *err = nil;
        AVFileType fileType = is_mov ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:fileType error:&err];
        if (!writer) {
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuat AVAssetWriter");
            return NULL;
        }
        writer.shouldOptimizeForNetworkUse = YES;

        // --- Input Video (Hardware VideoToolbox H.264 / HEVC, GOP 1 dtk, tanpa B-frame reorder) ---
        NSMutableDictionary *compProps = [NSMutableDictionary dictionaryWithDictionary:@{
            AVVideoAverageBitRateKey: @((NSInteger)video_kbps * 1000),
            AVVideoExpectedSourceFrameRateKey: @((NSInteger)fps),
            AVVideoMaxKeyFrameIntervalKey: @((NSInteger)fps),
            AVVideoAllowFrameReorderingKey: @NO,
        }];
        if (!is_hevc) {
            compProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
        }
        NSDictionary *videoSettings = @{
            AVVideoCodecKey: is_hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
            AVVideoWidthKey: @(w),
            AVVideoHeightKey: @(h),
            AVVideoCompressionPropertiesKey: compProps,
            AVVideoColorPropertiesKey: @{
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            },
        };
        AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
        vIn.expectsMediaDataInRealTime = NO;

        NSDictionary *pbAttrs = @{
            (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (__bridge id)kCVPixelBufferWidthKey: @(w),
            (__bridge id)kCVPixelBufferHeightKey: @(h),
            (__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vIn sourcePixelBufferAttributes:pbAttrs];

        if (![writer canAddInput:vIn]) {
            write_err(err_buf, err_cap, @"Encoder video perangkat tidak mendukung konfigurasi ini");
            return NULL;
        }
        [writer addInput:vIn];

        // --- Input Audio (AAC 48 kHz Stereo, ditarik otonom dari file wav f32le) ---
        FILE *audioFile = NULL;
        if (wav_path && wav_path[0] != '\0') {
            NSString *wp = ns_from_cstr(wav_path);
            NSDictionary *wa = wp ? [[NSFileManager defaultManager] attributesOfItemAtPath:wp error:nil] : nil;
            if (wa && [wa fileSize] >= 8) {
                audioFile = fopen(wav_path, "rb");
            }
        }
        BOOL hasAudio = (audioFile != NULL);
        AVAssetWriterInput *aIn = nil;
        CMAudioFormatDescriptionRef audioFmt = NULL;
        if (hasAudio) {
            AudioChannelLayout acl;
            memset(&acl, 0, sizeof(acl));
            acl.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
            NSDictionary *audioSettings = @{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @48000,
                AVNumberOfChannelsKey: @2,
                AVEncoderBitRateKey: @((NSInteger)audio_kbps * 1000),
                AVChannelLayoutKey: [NSData dataWithBytes:&acl length:sizeof(acl)],
            };
            aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
            aIn.expectsMediaDataInRealTime = NO;
            if (![writer canAddInput:aIn]) {
                fclose(audioFile);
                write_err(err_buf, err_cap, @"Encoder audio AAC tidak didukung");
                return NULL;
            }
            [writer addInput:aIn];

            AudioStreamBasicDescription asbd;
            memset(&asbd, 0, sizeof(asbd));
            asbd.mSampleRate = 48000.0;
            asbd.mFormatID = kAudioFormatLinearPCM;
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
            asbd.mBytesPerPacket = 4;
            asbd.mFramesPerPacket = 1;
            asbd.mBytesPerFrame = 4;
            asbd.mChannelsPerFrame = 2;
            asbd.mBitsPerChannel = 16;

            OSStatus st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, sizeof(acl), &acl, 0, NULL, NULL, &audioFmt);
            if (st != noErr || !audioFmt) {
                fclose(audioFile);
                write_err(err_buf, err_cap, @"Gagal menyiapkan format audio PCM");
                return NULL;
            }
        }

        if (![writer startWriting]) {
            if (audioFile) {
                fclose(audioFile);
            }
            if (audioFmt) {
                CFRelease(audioFmt);
            }
            write_err(err_buf, err_cap, format_writer_error(writer, @"Gagal memulai penulisan video"));
            return NULL;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        CanCutIosWriterObj *obj = [CanCutIosWriterObj new];
        obj.writer = writer;
        obj.videoInput = vIn;
        obj.adaptor = adaptor;
        obj.audioInput = aIn;
        obj.audioFmt = audioFmt;
        obj.audioFile = audioFile;
        obj.videoQueue = dispatch_queue_create("id.cancut.writer.video", DISPATCH_QUEUE_SERIAL);
        obj.audioQueue = dispatch_queue_create("id.cancut.writer.audio", DISPATCH_QUEUE_SERIAL);
        obj.videoCond = [NSCondition new];
        obj.audioDoneSem = dispatch_semaphore_create(0);
        obj.width = w;
        obj.height = h;
        obj.fps = fps;
        obj.audioFinished = !hasAudio;
        obj.audioEof = !hasAudio;
        obj.audioDoneSignaled = !hasAudio;

        __weak CanCutIosWriterObj *weakObj = obj;

        // 1. Daftarkan pull callback resmi Apple untuk videoInput.
        [vIn requestMediaDataWhenReadyOnQueue:obj.videoQueue usingBlock:^{
            CanCutIosWriterObj *strongObj = weakObj;
            if (!strongObj) {
                return;
            }
            while (strongObj.videoInput.isReadyForMoreMediaData) {
                [strongObj.videoCond lock];
                while (!strongObj.hasPendingVideo && !strongObj.videoFinishRequested && !strongObj.cancelled && strongObj.writer.status == AVAssetWriterStatusWriting) {
                    [strongObj.videoCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                }
                if (strongObj.cancelled || strongObj.writer.status != AVAssetWriterStatusWriting) {
                    if (strongObj.hasPendingVideo) {
                        strongObj.hasPendingVideo = NO;
                        strongObj.pendingNv12 = NULL;
                        strongObj.videoResult = -1;
                        if (!strongObj.videoErrorMsg) {
                            strongObj.videoErrorMsg = strongObj.cancelled
                                ? @"Ekspor dibatalkan"
                                : (strongObj.audioErrorMsg ?: format_writer_error(strongObj.writer, @"Encoder video berhenti"));
                        }
                    }
                    [strongObj.videoCond broadcast];
                    [strongObj.videoCond unlock];
                    return;
                }
                if (strongObj.videoFinishRequested && !strongObj.hasPendingVideo) {
                    [strongObj.videoCond unlock];
                    if (!strongObj.videoFinished && strongObj.writer.status == AVAssetWriterStatusWriting) {
                        [strongObj.videoInput markAsFinished];
                    }
                    [strongObj.videoCond lock];
                    strongObj.videoFinished = YES;
                    [strongObj.videoCond broadcast];
                    [strongObj.videoCond unlock];
                    return;
                }

                uint64_t fidx = strongObj.pendingFrameIdx;
                const uint8_t *nv12 = strongObj.pendingNv12;
                size_t len = strongObj.pendingLen;
                strongObj.videoInUse = YES;
                [strongObj.videoCond unlock];

                NSString *appendErr = nil;
                BOOL ok = append_video_nv12(strongObj, fidx, nv12, len, &appendErr);

                [strongObj.videoCond lock];
                strongObj.videoInUse = NO;
                strongObj.hasPendingVideo = NO;
                strongObj.pendingNv12 = NULL;
                strongObj.videoResult = ok ? 1 : -1;
                if (!ok) {
                    strongObj.videoErrorMsg = appendErr ?: @"Gagal mengirim frame video ke VideoToolbox";
                }
                [strongObj.videoCond broadcast];
                [strongObj.videoCond unlock];
                if (!ok) {
                    return;
                }
            }
        }];

        // 2. Daftarkan pull callback resmi Apple untuk audioInput (otonom membaca chunk 2048 sampel dari wav).
        if (hasAudio) {
            [aIn requestMediaDataWhenReadyOnQueue:obj.audioQueue usingBlock:^{
                CanCutIosWriterObj *strongObj = weakObj;
                if (!strongObj) {
                    return;
                }
                while (strongObj.audioInput.isReadyForMoreMediaData) {
                    @autoreleasepool {
                        if (strongObj.cancelled || strongObj.audioFinished || strongObj.writer.status != AVAssetWriterStatusWriting) {
                            signal_audio_done(strongObj);
                            return;
                        }
                        float fbuf[2048 * 2];
                        size_t gotFrames = strongObj.audioFile ? fread(fbuf, sizeof(float) * 2, 2048, strongObj.audioFile) : 0;
                        if (gotFrames == 0) {
                            if (strongObj.audioFile) {
                                fclose(strongObj.audioFile);
                                strongObj.audioFile = NULL;
                            }
                            strongObj.audioEof = YES;
                            if (!strongObj.audioFinished && strongObj.writer.status == AVAssetWriterStatusWriting) {
                                [strongObj.audioInput markAsFinished];
                                strongObj.audioFinished = YES;
                            }
                            signal_audio_done(strongObj);
                            return;
                        }

                        int16_t pcm[2048 * 2];
                        for (size_t i = 0; i < gotFrames * 2; i++) {
                            float v = fbuf[i];
                            if (!isfinite(v)) {
                                v = 0.0f;
                            } else if (v > 1.0f) {
                                v = 1.0f;
                            } else if (v < -1.0f) {
                                v = -1.0f;
                            }
                            pcm[i] = (int16_t)llroundf(v * 32767.0f);
                        }

                        size_t bytes = gotFrames * 4;
                        CMBlockBufferRef block = NULL;
                        OSStatus st = CMBlockBufferCreateWithMemoryBlock(
                            kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
                            kCMBlockBufferAssureMemoryNowFlag, &block
                        );
                        if (st != kCMBlockBufferNoErr || !block) {
                            strongObj.audioErrorMsg = [NSString stringWithFormat:@"Gagal mengalokasikan blok audio (%d)", (int)st];
                            [strongObj.writer cancelWriting];
                            signal_audio_done(strongObj);
                            return;
                        }
                        st = CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes);
                        if (st != kCMBlockBufferNoErr) {
                            CFRelease(block);
                            strongObj.audioErrorMsg = [NSString stringWithFormat:@"Gagal menyalin sampel audio (%d)", (int)st];
                            [strongObj.writer cancelWriting];
                            signal_audio_done(strongObj);
                            return;
                        }

                        CMTime pts = CMTimeMake(strongObj.audioSentFrames, 48000);
                        CMSampleBufferRef sb = NULL;
                        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                            kCFAllocatorDefault, block, strongObj.audioFmt, (CMItemCount)gotFrames, pts, NULL, &sb
                        );
                        CFRelease(block);
                        if (st != noErr || !sb) {
                            strongObj.audioErrorMsg = [NSString stringWithFormat:@"Gagal membuat CMSampleBuffer audio (%d)", (int)st];
                            [strongObj.writer cancelWriting];
                            signal_audio_done(strongObj);
                            return;
                        }

                        BOOL ok = [strongObj.audioInput appendSampleBuffer:sb];
                        CFRelease(sb);
                        if (!ok) {
                            strongObj.audioErrorMsg = format_writer_error(strongObj.writer, @"Gagal menulis audio AAC");
                            signal_audio_done(strongObj);
                            return;
                        }
                        strongObj.audioSentFrames += (int64_t)gotFrames;
                    }
                }
            }];
        }

        return (__bridge_retained void *)obj;
    }
}

/// Kirim 1 frame video ke pull-loop `videoQueue`. Memeriksa `cancel_cb` tiap ~50 ms agar responsif terhadap Batal.
/// Hasil: 1 = terkirim, 0 = dibatalkan, -1 = galat (termasuk timeout beserta diagnostik lengkap).
int cancut_ios_writer_video(void *handle, uint64_t frame_idx, const uint8_t *nv12, size_t len, CanCutCancelCb cancel_cb, void *cancel_ctx, char *err_buf, size_t err_cap) {
    if (!handle || !nv12) {
        write_err(err_buf, err_cap, @"Argumen frame video tidak valid");
        return -1;
    }
    CanCutIosWriterObj *obj = (__bridge CanCutIosWriterObj *)handle;

    @autoreleasepool {
        [obj.videoCond lock];
        if (obj.cancelled) {
            [obj.videoCond unlock];
            write_err(err_buf, err_cap, @"Ekspor dibatalkan");
            return 0;
        }
        if (obj.writer.status != AVAssetWriterStatusWriting) {
            NSString *msg = obj.audioErrorMsg ?: format_writer_error(obj.writer, @"Encoder video berhenti");
            [obj.videoCond unlock];
            write_err(err_buf, err_cap, msg);
            return -1;
        }

        obj.pendingFrameIdx = frame_idx;
        obj.pendingNv12 = nv12;
        obj.pendingLen = len;
        obj.videoResult = 0;
        obj.videoErrorMsg = nil;
        obj.hasPendingVideo = YES;
        [obj.videoCond broadcast];

        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30.0];
        while (obj.hasPendingVideo && obj.videoResult == 0) {
            if (obj.cancelled || (cancel_cb && cancel_cb(cancel_ctx) != 0)) {
                obj.cancelled = YES;
                obj.hasPendingVideo = NO;
                [obj.videoCond broadcast];
                while (obj.videoInUse) {
                    [obj.videoCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
                }
                obj.pendingNv12 = NULL;
                [obj.videoCond unlock];
                write_err(err_buf, err_cap, @"Ekspor dibatalkan");
                return 0;
            }
            if (obj.writer.status != AVAssetWriterStatusWriting) {
                obj.hasPendingVideo = NO;
                [obj.videoCond broadcast];
                while (obj.videoInUse) {
                    [obj.videoCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
                }
                obj.pendingNv12 = NULL;
                NSString *msg = obj.audioErrorMsg ?: format_writer_error(obj.writer, @"Encoder video berhenti");
                [obj.videoCond unlock];
                write_err(err_buf, err_cap, msg);
                return -1;
            }
            if ([[NSDate date] compare:deadline] == NSOrderedDescending) {
                obj.hasPendingVideo = NO;
                [obj.videoCond broadcast];
                while (obj.videoInUse) {
                    [obj.videoCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
                }
                obj.pendingNv12 = NULL;
                BOOL vReady = obj.videoInput.isReadyForMoreMediaData;
                BOOL aReady = obj.audioInput ? obj.audioInput.isReadyForMoreMediaData : NO;
                NSString *diag = [NSString stringWithFormat:
                    @"Encoder video terlalu lama merespons (frame=%llu, status=%ld, vReady=%d, aReady=%d, aFrames=%lld, aEof=%d, err=%@)",
                    (unsigned long long)frame_idx, (long)obj.writer.status, (int)vReady, (int)aReady,
                    (long long)obj.audioSentFrames, (int)obj.audioEof,
                    obj.audioErrorMsg ?: obj.writer.error.localizedDescription ?: @"none"];
                [obj.videoCond unlock];
                NSLog(@"[CanCut] %@", diag);
                write_err(err_buf, err_cap, diag);
                return -1;
            }
            [obj.videoCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }

        int res = obj.videoResult;
        NSString *errMsg = obj.videoErrorMsg ?: obj.audioErrorMsg;
        [obj.videoCond unlock];

        if (res != 1) {
            write_err(err_buf, err_cap, errMsg ?: format_writer_error(obj.writer, @"Gagal menulis frame video"));
            return -1;
        }
        return 1;
    }
}

int cancut_ios_writer_finish(void *handle, int cancel, char *err_buf, size_t err_cap) {
    if (!handle) {
        return 1;
    }
    @autoreleasepool {
        CanCutIosWriterObj *obj = (__bridge_transfer CanCutIosWriterObj *)handle;
        if (cancel) {
            obj.cancelled = YES;
            [obj.videoCond lock];
            obj.hasPendingVideo = NO;
            obj.videoFinishRequested = YES;
            [obj.videoCond broadcast];
            [obj.videoCond unlock];

            [obj.writer cancelWriting];
            // Pastikan callback video & audio sudah keluar sebelum obj dibebaskan (anti-deadlock).
            dispatch_sync(obj.videoQueue, ^{});
            dispatch_sync(obj.audioQueue, ^{
                if (obj.audioFile) {
                    fclose(obj.audioFile);
                    obj.audioFile = NULL;
                }
            });
            return 1;
        }

        // 1. Tutup track video secara bersih di videoQueue (membangunkan callback yang mungkin menunggu).
        [obj.videoCond lock];
        obj.videoFinishRequested = YES;
        [obj.videoCond broadcast];
        [obj.videoCond unlock];

        dispatch_sync(obj.videoQueue, ^{
            if (obj.videoInput && !obj.videoFinished && obj.writer.status == AVAssetWriterStatusWriting) {
                [obj.videoInput markAsFinished];
                obj.videoFinished = YES;
            }
        });

        // 2. Tunggu track audio selesai menarik seluruh sisa wav (atau berhenti bila writer gagal).
        if (obj.audioInput && !obj.audioFinished) {
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30.0];
            while (dispatch_semaphore_wait(obj.audioDoneSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC))) != 0) {
                if (obj.writer.status != AVAssetWriterStatusWriting) {
                    break;
                }
                if ([[NSDate date] compare:deadline] == NSOrderedDescending) {
                    obj.cancelled = YES;
                    [obj.writer cancelWriting];
                    dispatch_sync(obj.audioQueue, ^{
                        if (obj.audioFile) {
                            fclose(obj.audioFile);
                            obj.audioFile = NULL;
                        }
                    });
                    write_err(err_buf, err_cap, [NSString stringWithFormat:@"Encoder audio terlalu lama selesai (aFrames=%lld, aEof=%d)", (long long)obj.audioSentFrames, (int)obj.audioEof]);
                    return 0;
                }
            }
            dispatch_sync(obj.audioQueue, ^{
                if (obj.audioFile) {
                    fclose(obj.audioFile);
                    obj.audioFile = NULL;
                }
                if (obj.audioInput && !obj.audioFinished && obj.writer.status == AVAssetWriterStatusWriting) {
                    [obj.audioInput markAsFinished];
                    obj.audioFinished = YES;
                }
            });
        }

        if (obj.writer.status != AVAssetWriterStatusWriting) {
            write_err(err_buf, err_cap, obj.audioErrorMsg ?: format_writer_error(obj.writer, @"Penulisan video gagal sebelum finalisasi"));
            return 0;
        }

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [obj.writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        if (obj.writer.status != AVAssetWriterStatusCompleted) {
            write_err(err_buf, err_cap, obj.audioErrorMsg ?: format_writer_error(obj.writer, @"Finalisasi file MP4 gagal"));
            return 0;
        }
        return 1;
    }
}

// ============================================================================
// 3. Simpan Hasil Video / Gambar ke Apple Photos (PHAccessLevelAddOnly)
// ============================================================================

int cancut_ios_save_to_photos(const char *path, int is_video, char *err_buf, size_t err_cap) {
    if (!path || path[0] == '\0') {
        write_err(err_buf, err_cap, @"Lokasi file kosong");
        return 0;
    }
    @autoreleasepool {
        NSString *p = ns_from_cstr(path);
        if (!p) {
            write_err(err_buf, err_cap, @"Lokasi file Photos tidak valid");
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:p];

        __block PHAuthorizationStatus authStatus = PHAuthorizationStatusNotDetermined;
        dispatch_semaphore_t authSem = dispatch_semaphore_create(0);
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
            authStatus = status;
            dispatch_semaphore_signal(authSem);
        }];
        dispatch_semaphore_wait(authSem, DISPATCH_TIME_FOREVER);

        if (authStatus != PHAuthorizationStatusAuthorized && authStatus != PHAuthorizationStatusLimited) {
            write_err(err_buf, err_cap, @"Izin menyimpan ke Apple Photos ditolak. Aktifkan di Pengaturan > CanCut > Foto.");
            return 0;
        }

        __block BOOL saved = NO;
        __block NSError *saveErr = nil;
        dispatch_semaphore_t saveSem = dispatch_semaphore_create(0);
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            if (is_video) {
                [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
            } else {
                [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:url];
            }
        } completionHandler:^(BOOL success, NSError *error) {
            saved = success;
            saveErr = error;
            dispatch_semaphore_signal(saveSem);
        }];
        dispatch_semaphore_wait(saveSem, DISPATCH_TIME_FOREVER);

        if (!saved) {
            write_err(err_buf, err_cap, saveErr.localizedDescription ?: @"Gagal menyimpan ke Apple Photos");
            return 0;
        }
        return 1;
    }
}

// ============================================================================
// 4. Penulis Audio-Only AAC (M4A) dari Raw f32le 48 kHz Stereo (Tahap 2B ubah.rs)
// ============================================================================

int cancut_ios_write_m4a(const char *raw_f32_path, const char *out_path, uint32_t audio_kbps, CanCutCancelCb cancel_cb, void *cancel_ctx, char *err_buf, size_t err_cap) {
    if (!raw_f32_path || !out_path) {
        write_err(err_buf, err_cap, @"Argumen konversi M4A tidak valid");
        return 0;
    }
    @autoreleasepool {
        NSString *op = ns_from_cstr(out_path);
        if (!op) {
            write_err(err_buf, err_cap, @"Lokasi keluaran M4A tidak valid");
            return 0;
        }
        FILE *fp = fopen(raw_f32_path, "rb");
        if (!fp) {
            write_err(err_buf, err_cap, @"File sumber audio sementara tidak bisa dibuka");
            return 0;
        }

        NSURL *url = [NSURL fileURLWithPath:op];
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];

        NSError *err = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeAppleM4A error:&err];
        if (!writer) {
            fclose(fp);
            write_err(err_buf, err_cap, err.localizedDescription ?: @"Gagal membuat encoder M4A");
            return 0;
        }
        writer.shouldOptimizeForNetworkUse = YES;

        AudioChannelLayout acl;
        memset(&acl, 0, sizeof(acl));
        acl.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
        NSDictionary *audioSettings = @{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC),
            AVSampleRateKey: @48000,
            AVNumberOfChannelsKey: @2,
            AVEncoderBitRateKey: @((NSInteger)(audio_kbps > 0 ? audio_kbps : 192) * 1000),
            AVChannelLayoutKey: [NSData dataWithBytes:&acl length:sizeof(acl)],
        };
        AVAssetWriterInput *aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
        aIn.expectsMediaDataInRealTime = NO;
        if (![writer canAddInput:aIn]) {
            fclose(fp);
            write_err(err_buf, err_cap, @"Encoder AAC M4A tidak didukung");
            return 0;
        }
        [writer addInput:aIn];

        AudioStreamBasicDescription asbd;
        memset(&asbd, 0, sizeof(asbd));
        asbd.mSampleRate = 48000.0;
        asbd.mFormatID = kAudioFormatLinearPCM;
        asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        asbd.mBytesPerPacket = 4;
        asbd.mFramesPerPacket = 1;
        asbd.mBytesPerFrame = 4;
        asbd.mChannelsPerFrame = 2;
        asbd.mBitsPerChannel = 16;

        CMAudioFormatDescriptionRef fmt = NULL;
        OSStatus fmtSt = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, sizeof(acl), &acl, 0, NULL, NULL, &fmt);
        if (fmtSt != noErr || !fmt) {
            fclose(fp);
            write_err(err_buf, err_cap, @"Gagal menyiapkan format audio M4A");
            return 0;
        }

        if (![writer startWriting]) {
            CFRelease(fmt);
            fclose(fp);
            write_err(err_buf, err_cap, format_writer_error(writer, @"Gagal memulai penulisan M4A"));
            return 0;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        dispatch_queue_t q = dispatch_queue_create("id.cancut.m4a", DISPATCH_QUEUE_SERIAL);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block int64_t sentFrames = 0;
        __block BOOL cancelled = NO;
        __block BOOL signaled = NO;
        __block NSString *failMsg = nil;

        [aIn requestMediaDataWhenReadyOnQueue:q usingBlock:^{
            while (aIn.isReadyForMoreMediaData) {
                @autoreleasepool {
                    if (signaled) {
                        return;
                    }
                    if (cancel_cb && cancel_cb(cancel_ctx) != 0) {
                        cancelled = YES;
                        [writer cancelWriting];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    if (writer.status != AVAssetWriterStatusWriting) {
                        failMsg = format_writer_error(writer, @"Encoder M4A berhenti");
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    float fbuf[2048 * 2];
                    size_t got = fread(fbuf, sizeof(float) * 2, 2048, fp);
                    if (got == 0) {
                        [aIn markAsFinished];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    int16_t pcm[2048 * 2];
                    for (size_t i = 0; i < got * 2; i++) {
                        float v = fbuf[i];
                        if (!isfinite(v)) v = 0.0f;
                        else if (v > 1.0f) v = 1.0f;
                        else if (v < -1.0f) v = -1.0f;
                        pcm[i] = (int16_t)llroundf(v * 32767.0f);
                    }
                    size_t bytes = got * 4;
                    CMBlockBufferRef block = NULL;
                    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
                        kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
                        kCMBlockBufferAssureMemoryNowFlag, &block
                    );
                    if (st != kCMBlockBufferNoErr || !block) {
                        failMsg = @"Gagal mengalokasikan blok audio M4A";
                        [writer cancelWriting];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    st = CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes);
                    if (st != kCMBlockBufferNoErr) {
                        CFRelease(block);
                        failMsg = @"Gagal menyalin sampel audio M4A";
                        [writer cancelWriting];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    CMSampleBufferRef sb = NULL;
                    st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        kCFAllocatorDefault, block, fmt, (CMItemCount)got, CMTimeMake(sentFrames, 48000), NULL, &sb
                    );
                    CFRelease(block);
                    if (st != noErr || !sb) {
                        failMsg = @"Gagal membuat sample buffer M4A";
                        [writer cancelWriting];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    BOOL ok = [aIn appendSampleBuffer:sb];
                    CFRelease(sb);
                    if (!ok) {
                        failMsg = format_writer_error(writer, @"Gagal mengirim audio ke encoder M4A");
                        [writer cancelWriting];
                        signaled = YES;
                        dispatch_semaphore_signal(done);
                        return;
                    }
                    sentFrames += (int64_t)got;
                }
            }
        }];

        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        dispatch_sync(q, ^{});
        fclose(fp);
        CFRelease(fmt);

        if (cancelled) {
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }
        if (failMsg || writer.status != AVAssetWriterStatusWriting) {
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            write_err(err_buf, err_cap, failMsg ?: format_writer_error(writer, @"Konversi M4A gagal"));
            return 0;
        }
        dispatch_semaphore_t finSem = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(finSem);
        }];
        dispatch_semaphore_wait(finSem, DISPATCH_TIME_FOREVER);
        if (writer.status != AVAssetWriterStatusCompleted) {
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            write_err(err_buf, err_cap, format_writer_error(writer, @"Finalisasi file M4A gagal"));
            return 0;
        }
        return 1;
    }
}
