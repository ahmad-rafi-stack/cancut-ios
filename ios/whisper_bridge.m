// Jembatan C/Objective-C statis ke whisper.cpp (CPU + ARM64 NEON + Apple Accelerate, tanpa Metal).
// Dirancang aman untuk Apple A10 (iPhone 7 Plus, iOS 15.8.8, RAM 3 GB):
// - cparams.use_gpu = false (bebas crash shader Metal di apple3)
// - progress_callback real-time (0..100%) + abort_callback (tombol Batal)
// - Selalu memanggil whisper_free() segera setelah selesai/batal agar RAM langsung lega.
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "whisper.h"

typedef int (*CanCutWhisperCancelCb)(void *ctx);
typedef void (*CanCutWhisperProgressCb)(void *ctx, int progress);
typedef void (*CanCutWhisperSegmentCb)(void *ctx, int64_t from_ms, int64_t to_ms, const char *text);

static void write_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) {
        return;
    }
    const char *s = msg ? msg.UTF8String : "Galat transkrip Whisper";
    size_t n = strlen(s);
    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(buf, s, n);
    buf[n] = '\0';
}

static void whisper_quiet_log(enum ggml_log_level level, const char *text, void *user_data) {
    (void)user_data;
    if (level == GGML_LOG_LEVEL_ERROR && text) {
        NSLog(@"[CanCut-Whisper] %s", text);
    }
}

typedef struct {
    CanCutWhisperCancelCb cancel_cb;
    CanCutWhisperProgressCb progress_cb;
    void *cb_ctx;
} CanCutWhisperUser;

static void on_whisper_progress(struct whisper_context *ctx, struct whisper_state *state, int progress, void *user_data) {
    (void)ctx;
    (void)state;
    CanCutWhisperUser *u = (CanCutWhisperUser *)user_data;
    if (u && u->progress_cb) {
        u->progress_cb(u->cb_ctx, progress);
    }
}

static bool on_whisper_abort(void *user_data) {
    CanCutWhisperUser *u = (CanCutWhisperUser *)user_data;
    if (u && u->cancel_cb) {
        return u->cancel_cb(u->cb_ctx) != 0;
    }
    return false;
}

/// Jalankan inferensi whisper.cpp pada buffer PCM 16 kHz mono float32.
/// Return: 1 = sukses, 0 = dibatalkan, -1 = galat.
int cancut_ios_whisper_run(
    const char *model_path,
    const float *samples,
    int n_samples,
    const char *lang,
    int max_len,
    int split_on_word,
    const char *prompt,
    int n_threads,
    CanCutWhisperCancelCb cancel_cb,
    CanCutWhisperProgressCb progress_cb,
    CanCutWhisperSegmentCb seg_cb,
    void *cb_ctx,
    char *err_buf,
    size_t err_cap
) {
    if (!model_path || model_path[0] == '\0' || !samples || n_samples <= 0) {
        write_err(err_buf, err_cap, @"Argumen transkrip Whisper tidak valid");
        return -1;
    }
    @autoreleasepool {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            whisper_log_set(whisper_quiet_log, NULL);
        });

        if (cancel_cb && cancel_cb(cb_ctx) != 0) {
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }

        struct whisper_context_params cparams = whisper_context_default_params();
        // Kunci ke CPU + ARM NEON + Accelerate (tanpa Metal) demi stabilitas 100% di Apple A10 iOS 15.8.
        cparams.use_gpu = false;
        cparams.flash_attn = false;

        struct whisper_context *ctx = whisper_init_from_file_with_params(model_path, cparams);
        if (!ctx) {
            write_err(err_buf, err_cap, @"Model suara gagal dimuat (file rusak atau RAM penuh; tutup aplikasi lain lalu coba lagi)");
            return -1;
        }

        CanCutWhisperUser user = { cancel_cb, progress_cb, cb_ctx };
        struct whisper_full_params wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
        wparams.n_threads = n_threads > 0 ? n_threads : 2;
        wparams.translate = false;
        wparams.no_context = false;
        wparams.single_segment = false;
        wparams.print_special = false;
        wparams.print_progress = false;
        wparams.print_realtime = false;
        wparams.print_timestamps = false;
        wparams.token_timestamps = true;
        wparams.max_len = max_len > 0 ? max_len : 42;
        wparams.split_on_word = (split_on_word != 0);
        wparams.language = (lang && lang[0] != '\0') ? lang : "auto";
        wparams.initial_prompt = (prompt && prompt[0] != '\0') ? prompt : NULL;
        wparams.progress_callback = on_whisper_progress;
        wparams.progress_callback_user_data = &user;
        wparams.abort_callback = on_whisper_abort;
        wparams.abort_callback_user_data = &user;

        int rc = whisper_full(ctx, wparams, samples, n_samples);
        if (cancel_cb && cancel_cb(cb_ctx) != 0) {
            whisper_free(ctx);
            write_err(err_buf, err_cap, @"Dibatalkan");
            return 0;
        }
        if (rc != 0) {
            whisper_free(ctx);
            write_err(err_buf, err_cap, [NSString stringWithFormat:@"Transkrip Whisper gagal (kode %d)", rc]);
            return -1;
        }

        int n_seg = whisper_full_n_segments(ctx);
        for (int i = 0; i < n_seg; i++) {
            int64_t t0_ms = whisper_full_get_segment_t0(ctx, i) * 10;
            int64_t t1_ms = whisper_full_get_segment_t1(ctx, i) * 10;
            const char *txt = whisper_full_get_segment_text(ctx, i);
            if (seg_cb && txt && txt[0] != '\0') {
                seg_cb(cb_ctx, t0_ms, t1_ms, txt);
            }
        }

        whisper_free(ctx);
        return 1;
    }
}
