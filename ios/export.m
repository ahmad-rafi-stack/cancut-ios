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

void *cancut_ios_decoder_open(const char *path, double start_secs, uint32_t target_w, uint32_t target_h, double target_fps, char *err_buf, size_t err_cap) {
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
        if (start_secs > 0.0) {
            CMTime st = CMTimeMakeWithSeconds(start_secs, 600);
            reader.timeRange = CMTimeRangeMake(st, kCMTimePositiveInfinity);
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
// 2. Hardware VideoToolbox H.264/HEVC + AAC Writer (AVAssetWriter)
// ============================================================================

@interface CanCutIosWriterObj : NSObject
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property (nonatomic, strong) AVAssetWriterInput *audioInput;
@property (nonatomic, assign) CMAudioFormatDescriptionRef audioFmt;
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@property (nonatomic, assign) uint32_t fps;
@property (nonatomic, assign) BOOL videoFinished;
@property (nonatomic, assign) BOOL audioFinished;
@end

@implementation CanCutIosWriterObj
- (void)dealloc {
    if (_audioFmt) {
        CFRelease(_audioFmt);
        _audioFmt = NULL;
    }
}
@end

void *cancut_ios_writer_open(const char *out_path, int is_mov, uint32_t w, uint32_t h, uint32_t fps, uint32_t video_kbps, uint32_t audio_kbps, int is_hevc, int has_audio, char *err_buf, size_t err_cap) {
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

        // --- Input Video (Hardware VideoToolbox H.264 / HEVC) ---
        NSMutableDictionary *compProps = [NSMutableDictionary dictionaryWithDictionary:@{
            AVVideoAverageBitRateKey: @((NSInteger)video_kbps * 1000),
            AVVideoMaxKeyFrameIntervalKey: @((NSInteger)fps * 2),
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

        // --- Input Audio (AAC 48 kHz Stereo, opsional bila proyek tanpa audio) ---
        AVAssetWriterInput *aIn = nil;
        CMAudioFormatDescriptionRef audioFmt = NULL;
        if (has_audio) {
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
                write_err(err_buf, err_cap, @"Encoder audio AAC tidak didukung");
                return NULL;
            }
            [writer addInput:aIn];

            // Deskripsi format PCM sumber: 48 kHz, stereo, s16le interleaved.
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
                write_err(err_buf, err_cap, @"Gagal menyiapkan format audio PCM");
                return NULL;
            }
        }

        if (![writer startWriting]) {
            if (audioFmt) {
                CFRelease(audioFmt);
            }
            write_err(err_buf, err_cap, writer.error.localizedDescription ?: @"Gagal memulai penulisan video");
            return NULL;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        CanCutIosWriterObj *obj = [CanCutIosWriterObj new];
        obj.writer = writer;
        obj.videoInput = vIn;
        obj.adaptor = adaptor;
        obj.audioInput = aIn;
        obj.audioFmt = audioFmt;
        obj.width = w;
        obj.height = h;
        obj.fps = fps;
        obj.audioFinished = !has_audio;
        return (__bridge_retained void *)obj;
    }
}

/// Non-blocking: 1 = frame terkirim, 0 = encoder belum siap (backpressure), -1 = galat.
int cancut_ios_writer_video(void *handle, uint64_t frame_idx, const uint8_t *nv12, size_t len, char *err_buf, size_t err_cap) {
    if (!handle || !nv12) {
        write_err(err_buf, err_cap, @"Argumen frame video tidak valid");
        return -1;
    }
    CanCutIosWriterObj *obj = (__bridge CanCutIosWriterObj *)handle;
    uint32_t w = obj.width;
    uint32_t h = obj.height;
    size_t need = (size_t)w * (size_t)h * 3 / 2;
    if (len < need) {
        write_err(err_buf, err_cap, @"Ukuran data NV12 tidak sesuai");
        return -1;
    }
    if (obj.writer.status != AVAssetWriterStatusWriting) {
        write_err(err_buf, err_cap, obj.writer.error.localizedDescription ?: @"Encoder video berhenti");
        return -1;
    }
    if (!obj.videoInput.isReadyForMoreMediaData) {
        return 0;
    }

    @autoreleasepool {
        CVPixelBufferPoolRef pool = obj.adaptor.pixelBufferPool;
        if (!pool) {
            write_err(err_buf, err_cap, @"PixelBufferPool tidak tersedia");
            return -1;
        }
        CVPixelBufferRef pb = NULL;
        CVReturn cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        if (cr != kCVReturnSuccess || !pb) {
            write_err(err_buf, err_cap, @"Gagal mengalokasikan CVPixelBuffer");
            return -1;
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

        CMTime pts = CMTimeMake((int64_t)frame_idx, (int32_t)obj.fps);
        BOOL ok = [obj.adaptor appendPixelBuffer:pb withPresentationTime:pts];
        CVPixelBufferRelease(pb);
        if (!ok) {
            write_err(err_buf, err_cap, obj.writer.error.localizedDescription ?: @"Gagal mengirim frame video ke VideoToolbox");
            return -1;
        }
        return 1;
    }
}

/// Non-blocking: 1 = audio terkirim, 0 = encoder audio belum siap, -1 = galat.
int cancut_ios_writer_audio(void *handle, int64_t sample_offset, const int16_t *pcm, uint32_t num_frames, char *err_buf, size_t err_cap) {
    if (!handle || !pcm || num_frames == 0) {
        return 1;
    }
    CanCutIosWriterObj *obj = (__bridge CanCutIosWriterObj *)handle;
    if (!obj.audioInput || obj.audioFinished) {
        return 1;
    }
    if (obj.writer.status != AVAssetWriterStatusWriting) {
        write_err(err_buf, err_cap, obj.writer.error.localizedDescription ?: @"Encoder audio berhenti");
        return -1;
    }
    if (!obj.audioInput.isReadyForMoreMediaData) {
        return 0;
    }

    @autoreleasepool {
        size_t bytes = (size_t)num_frames * 4;
        CMBlockBufferRef block = NULL;
        OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes, 0, &block);
        if (st != kCMBlockBufferNoErr || !block) {
            write_err(err_buf, err_cap, @"Gagal mengalokasikan blok audio");
            return -1;
        }
        st = CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes);
        if (st != kCMBlockBufferNoErr) {
            CFRelease(block);
            write_err(err_buf, err_cap, @"Gagal menyalin sampel audio");
            return -1;
        }

        CMTime pts = CMTimeMake(sample_offset, 48000);
        CMSampleBufferRef sb = NULL;
        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, obj.audioFmt, (CMItemCount)num_frames, pts, NULL, &sb);
        CFRelease(block);
        if (st != noErr || !sb) {
            write_err(err_buf, err_cap, @"Gagal membuat CMSampleBuffer audio");
            return -1;
        }

        BOOL ok = [obj.audioInput appendSampleBuffer:sb];
        CFRelease(sb);
        if (!ok) {
            write_err(err_buf, err_cap, obj.writer.error.localizedDescription ?: @"Gagal menulis audio AAC");
            return -1;
        }
        return 1;
    }
}

void cancut_ios_writer_mark_video_done(void *handle) {
    if (!handle) {
        return;
    }
    CanCutIosWriterObj *obj = (__bridge CanCutIosWriterObj *)handle;
    if (obj.videoInput && !obj.videoFinished && obj.writer.status == AVAssetWriterStatusWriting) {
        [obj.videoInput markAsFinished];
        obj.videoFinished = YES;
    }
}

void cancut_ios_writer_mark_audio_done(void *handle) {
    if (!handle) {
        return;
    }
    CanCutIosWriterObj *obj = (__bridge CanCutIosWriterObj *)handle;
    if (obj.audioInput && !obj.audioFinished && obj.writer.status == AVAssetWriterStatusWriting) {
        [obj.audioInput markAsFinished];
        obj.audioFinished = YES;
    }
}

int cancut_ios_writer_finish(void *handle, int cancel, char *err_buf, size_t err_cap) {
    if (!handle) {
        return 1;
    }
    @autoreleasepool {
        CanCutIosWriterObj *obj = (__bridge_transfer CanCutIosWriterObj *)handle;
        if (cancel) {
            [obj.writer cancelWriting];
            return 1;
        }
        if (obj.videoInput && !obj.videoFinished) {
            [obj.videoInput markAsFinished];
            obj.videoFinished = YES;
        }
        if (obj.audioInput && !obj.audioFinished) {
            [obj.audioInput markAsFinished];
            obj.audioFinished = YES;
        }
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [obj.writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        if (obj.writer.status != AVAssetWriterStatusCompleted) {
            write_err(err_buf, err_cap, obj.writer.error.localizedDescription ?: @"Finalisasi file MP4 gagal");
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
