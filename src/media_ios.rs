//! Pembungkus Rust untuk `ios/media.m` (AVFoundation + ImageIO).
use crate::media::{Asset, Frame, Job, Library, Pcm, ReelWriter, proxy_size};
use crate::model::*;
use anyhow::{Context, Result, anyhow, bail};
use std::ffi::{CString, c_char, c_int, c_void};
use std::fs::File;
use std::io::{Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

#[repr(C)]
#[derive(Default)]
struct CanCutMediaInfo {
    kind: c_int,
    duration: f64,
    width: u32,
    height: u32,
    fps: f64,
    has_audio: c_int,
    hdr: c_int,
}

type BytesCb = unsafe extern "C" fn(*mut c_void, *const u8, usize) -> c_int;
type ImageCb = unsafe extern "C" fn(*mut c_void, u32, u32, *const u8, usize) -> c_int;

unsafe extern "C" {
    fn cancut_ios_probe(path: *const c_char, out: *mut CanCutMediaInfo, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_load_image(path: *const c_char, max_side: u32, cb: ImageCb, ctx: *mut c_void, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_make_pcm(path: *const c_char, cb: BytesCb, ctx: *mut c_void, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_make_proxy(path: *const c_char, target_w: u32, target_h: u32, target_fps: f64, on_jpeg: BytesCb, ctx: *mut c_void, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_quick_cover(video_path: *const c_char, at_secs: f64, out_jpg_path: *const c_char, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_freeze_frame(video_path: *const c_char, at_secs: f64, out_png_path: *const c_char, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_make_pcm16k_f32(path: *const c_char, start_secs: f64, dur_secs: f64, cb: BytesCb, ctx: *mut c_void, err_buf: *mut c_char, err_cap: usize) -> c_int;
}

fn cpath(p: &Path) -> Result<CString> {
    CString::new(p.to_string_lossy().as_bytes()).map_err(|_| anyhow!("Lokasi file tidak valid"))
}

fn err_str(buf: &[u8]) -> String {
    let n = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    let s = String::from_utf8_lossy(&buf[..n]).into_owned();
    if s.trim().is_empty() { "Galat media iOS".into() } else { s }
}

pub fn probe(path: &Path) -> Result<Media> {
    let meta = std::fs::metadata(path).with_context(|| format!("File tidak bisa dibuka: {}", path.display()))?;
    if !meta.is_file() {
        bail!("Bukan file: {}", path.display());
    }
    let cp = cpath(path)?;
    let mut info = CanCutMediaInfo::default();
    let mut err = [0u8; 512];
    let ok = unsafe { cancut_ios_probe(cp.as_ptr(), &mut info, err.as_mut_ptr().cast(), err.len()) };
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    if ok == 0 {
        bail!("{name} tidak bisa dibaca ({})", err_str(&err));
    }
    let kind = match info.kind {
        0 => MediaKind::Video,
        1 => MediaKind::Audio,
        2 => MediaKind::Image,
        _ => bail!("{name} tidak berisi video, audio, atau gambar"),
    };
    let mtime = meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0, |d| d.as_secs());
    Ok(Media {
        id: 0,
        path: path.to_string_lossy().into_owned(),
        name,
        kind,
        duration: if kind == MediaKind::Image { 5 * TPS } else { ticks(info.duration) },
        width: info.width,
        height: info.height,
        fps: info.fps,
        has_audio: info.has_audio != 0 && kind != MediaKind::Image,
        hdr: info.hdr != 0,
        size: meta.len(),
        mtime,
        credit: String::new(),
    })
}

pub fn load_image(path: &Path, max: u32) -> Result<Frame> {
    let cp = cpath(path)?;
    let mut out: Option<Frame> = None;
    let mut err = [0u8; 512];

    unsafe extern "C" fn cb(ctx: *mut c_void, w: u32, h: u32, rgba: *const u8, len: usize) -> c_int {
        if ctx.is_null() || rgba.is_null() || len == 0 {
            return 1;
        }
        let slot = unsafe { &mut *(ctx as *mut Option<Frame>) };
        let data = unsafe { std::slice::from_raw_parts(rgba, len) }.to_vec();
        *slot = Some(Frame::new(w, h, data));
        0
    }

    let ok = unsafe { cancut_ios_load_image(cp.as_ptr(), max, cb, (&mut out as *mut Option<Frame>).cast(), err.as_mut_ptr().cast(), err.len()) };
    if ok == 0 {
        bail!("{}", err_str(&err));
    }
    out.ok_or_else(|| anyhow!("Gambar kosong"))
}

pub fn make_pcm(lib: &Library, a: &Asset, j: &Job) -> Result<()> {
    let (tmp, out) = (lib.file(&a.key, "pcm.part"), lib.file(&a.key, "pcm"));
    let cp = cpath(Path::new(&a.media.path))?;
    let total = (secs(a.media.duration) * 192_000.0).max(1.0);

    struct State<'a> {
        f: std::io::BufWriter<File>,
        j: &'a Job,
        total: f64,
        n: u64,
        err: Option<anyhow::Error>,
    }

    unsafe extern "C" fn cb(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
        let st = unsafe { &mut *(ctx as *mut State<'_>) };
        if st.j.cancelled() {
            st.err = Some(anyhow!("Dibatalkan"));
            return 1;
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        if let Err(e) = st.f.write_all(slice) {
            st.err = Some(e.into());
            return 1;
        }
        st.n += len as u64;
        st.j.set((st.n as f64 / st.total) as f32);
        0
    }

    let mut st = State { f: std::io::BufWriter::with_capacity(1 << 18, File::create(&tmp)?), j, total, n: 0, err: None };
    let mut err_buf = [0u8; 512];
    let ok = unsafe { cancut_ios_make_pcm(cp.as_ptr(), cb, (&mut st as *mut State<'_>).cast(), err_buf.as_mut_ptr().cast(), err_buf.len()) };
    if let Some(e) = st.err {
        drop(st.f);
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if ok == 0 {
        drop(st.f);
        let _ = std::fs::remove_file(&tmp);
        bail!("{}", err_str(&err_buf));
    }
    st.f.flush()?;
    drop(st.f);
    std::fs::rename(&tmp, &out)?;
    *a.pcm.write().unwrap() = Some(Arc::new(Pcm::open(&out)?));
    Ok(())
}

pub fn make_proxy(lib: &Library, a: &Arc<Asset>, j: &Job) -> Result<()> {
    let reel = a.proxy.clone().ok_or_else(|| anyhow!("Bukan klip video"))?;
    let (w, h) = proxy_size(a.media.width, a.media.height);
    let total = (secs(a.media.duration) * reel.fps).max(1.0);
    let cp = cpath(Path::new(&a.media.path))?;

    struct State<'a> {
        lib: &'a Library,
        reel: Arc<crate::media::Reel>,
        wr: ReelWriter,
        j: &'a Job,
        total: f64,
        last: usize,
        err: Option<anyhow::Error>,
    }

    unsafe extern "C" fn cb(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
        let st = unsafe { &mut *(ctx as *mut State<'_>) };
        if st.j.cancelled() {
            st.err = Some(anyhow!("Dibatalkan"));
            return 1;
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        if let Err(e) = st.wr.push(slice) {
            st.err = Some(e);
            return 1;
        }
        let n = st.reel.len();
        st.j.set(n as f32 / st.total as f32);
        if n > st.last + 20 || st.last == 0 {
            st.last = n;
            st.lib.ping();
        }
        0
    }

    let fps = reel.fps;
    let mut st = State { lib, reel: reel.clone(), wr: ReelWriter::new(reel)?, j, total, last: 0, err: None };
    let mut err_buf = [0u8; 512];
    let ok = unsafe { cancut_ios_make_proxy(cp.as_ptr(), w, h, fps, cb, (&mut st as *mut State<'_>).cast(), err_buf.as_mut_ptr().cast(), err_buf.len()) };
    if let Some(e) = st.err {
        if !j.cancelled() {
            *a.error.lock().unwrap() = Some(format!("{e:#}"));
        }
        return Err(e);
    }
    if ok == 0 {
        let e = anyhow!("{}", err_str(&err_buf));
        *a.error.lock().unwrap() = Some(format!("{e:#}"));
        return Err(e);
    }
    st.wr.finish().inspect_err(|e| {
        *a.error.lock().unwrap() = Some(format!("{e:#}"));
    })
}

pub fn quick_cover(video_path: &Path, at_secs: f64, out: &Path) -> Result<()> {
    if let Some(parent) = out.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = out.with_extension("sementara.jpg");
    let cp = cpath(video_path)?;
    let co = cpath(&tmp)?;
    let mut err = [0u8; 512];
    let ok = unsafe { cancut_ios_quick_cover(cp.as_ptr(), at_secs, co.as_ptr(), err.as_mut_ptr().cast(), err.len()) };
    if ok == 0 {
        let _ = std::fs::remove_file(&tmp);
        bail!("{}", err_str(&err));
    }
    std::fs::rename(&tmp, out)?;
    Ok(())
}

/// Simpan 1 frame asli sebagai PNG lewat `AVAssetImageGenerator` (auto-rotasi).
pub fn freeze_frame(video_path: &Path, at_secs: f64, out_png: &Path) -> Result<()> {
    if let Some(parent) = out_png.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = out_png.with_extension("sementara.png");
    let cp = cpath(video_path)?;
    let co = cpath(&tmp)?;
    let mut err = [0u8; 512];
    let ok = unsafe { cancut_ios_freeze_frame(cp.as_ptr(), at_secs, co.as_ptr(), err.as_mut_ptr().cast(), err.len()) };
    if ok == 0 {
        let _ = std::fs::remove_file(&tmp);
        bail!("{}", err_str(&err));
    }
    std::fs::rename(&tmp, out_png)?;
    Ok(())
}

/// Ekstrak audio 48 kHz stereo dari file media sebagai raw `f32le` (format masukan `IosWriter` & `write_m4a`).
pub fn extract_audio_f32(path: &Path, out_f32: &Path, cancel: &AtomicBool) -> Result<()> {
    let cp = cpath(path)?;
    struct State<'a> {
        f: std::io::BufWriter<File>,
        cancel: &'a AtomicBool,
        err: Option<anyhow::Error>,
        tail: Option<u8>,
    }
    unsafe extern "C" fn cb(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
        let st = unsafe { &mut *(ctx as *mut State<'_>) };
        if st.cancel.load(Relaxed) {
            st.err = Some(anyhow!("Dibatalkan"));
            return 1;
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        let mut i = 0;
        let mut tmp = [0u8; 4096];
        let mut out_n = 0usize;
        if let Some(prev) = st.tail.take()
            && !slice.is_empty()
        {
            let sample = i16::from_le_bytes([prev, slice[0]]) as f32 / 32768.0;
            tmp[out_n..out_n + 4].copy_from_slice(&sample.to_le_bytes());
            out_n += 4;
            i = 1;
        }
        while i + 1 < slice.len() {
            let sample = i16::from_le_bytes([slice[i], slice[i + 1]]) as f32 / 32768.0;
            if out_n + 4 > tmp.len() {
                if let Err(e) = st.f.write_all(&tmp[..out_n]) {
                    st.err = Some(e.into());
                    return 1;
                }
                out_n = 0;
            }
            tmp[out_n..out_n + 4].copy_from_slice(&sample.to_le_bytes());
            out_n += 4;
            i += 2;
        }
        if i < slice.len() {
            st.tail = Some(slice[i]);
        }
        if out_n > 0
            && let Err(e) = st.f.write_all(&tmp[..out_n])
        {
            st.err = Some(e.into());
            return 1;
        }
        0
    }
    let mut st = State { f: std::io::BufWriter::with_capacity(1 << 18, File::create(out_f32)?), cancel, err: None, tail: None };
    let mut err_buf = [0u8; 512];
    let ok = unsafe { cancut_ios_make_pcm(cp.as_ptr(), cb, (&mut st as *mut State<'_>).cast(), err_buf.as_mut_ptr().cast(), err_buf.len()) };
    if let Some(e) = st.err {
        drop(st.f);
        let _ = std::fs::remove_file(out_f32);
        return Err(e);
    }
    if ok == 0 {
        drop(st.f);
        let _ = std::fs::remove_file(out_f32);
        bail!("{}", err_str(&err_buf));
    }
    st.f.flush()?;
    Ok(())
}

/// Ekstrak audio 48 kHz stereo 16-bit langsung menjadi file WAV RIFF tanpa menampung di RAM.
pub fn extract_audio_wav(path: &Path, out_wav: &Path, cancel: &AtomicBool) -> Result<()> {
    let cp = cpath(path)?;
    let mut f = File::create(out_wav)?;
    // Tulis header WAV 44 byte sementara (ukuran diisi setelah selesai).
    f.write_all(b"RIFF\0\0\0\0WAVEfmt \x10\0\0\0\x01\0\x02\0")?;
    f.write_all(&(SAMPLE_RATE as u32).to_le_bytes())?;
    f.write_all(&(SAMPLE_RATE as u32 * 4).to_le_bytes())?;
    f.write_all(b"\x04\0\x10\0data\0\0\0\0")?;

    struct State<'a> {
        f: std::io::BufWriter<File>,
        cancel: &'a AtomicBool,
        bytes: u64,
        err: Option<anyhow::Error>,
    }
    unsafe extern "C" fn cb(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
        let st = unsafe { &mut *(ctx as *mut State<'_>) };
        if st.cancel.load(Relaxed) {
            st.err = Some(anyhow!("Dibatalkan"));
            return 1;
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        if let Err(e) = st.f.write_all(slice) {
            st.err = Some(e.into());
            return 1;
        }
        st.bytes += len as u64;
        0
    }
    let mut st = State { f: std::io::BufWriter::with_capacity(1 << 18, f), cancel, bytes: 0, err: None };
    let mut err_buf = [0u8; 512];
    let ok = unsafe { cancut_ios_make_pcm(cp.as_ptr(), cb, (&mut st as *mut State<'_>).cast(), err_buf.as_mut_ptr().cast(), err_buf.len()) };
    if let Some(e) = st.err {
        drop(st.f);
        let _ = std::fs::remove_file(out_wav);
        return Err(e);
    }
    if ok == 0 {
        drop(st.f);
        let _ = std::fs::remove_file(out_wav);
        bail!("{}", err_str(&err_buf));
    }
    let mut inner = st.f.into_inner()?;
    let data_bytes = st.bytes.min((u32::MAX - 44) as u64) as u32;
    inner.seek(SeekFrom::Start(4))?;
    inner.write_all(&(36 + data_bytes).to_le_bytes())?;
    inner.seek(SeekFrom::Start(40))?;
    inner.write_all(&data_bytes.to_le_bytes())?;
    inner.flush()?;
    Ok(())
}

/// Ekstrak audio 16 kHz mono `f32` langsung via `AVAssetReaderAudioMixOutput` (untuk `whisper.cpp`).
/// Dibatasi maksimal 60 menit (~230 MB) agar aman di RAM 3 GB iPhone 7 Plus.
pub fn extract_pcm16k_f32(path: &Path, start_secs: f64, dur_secs: f64, cancel: &AtomicBool) -> Result<Vec<f32>> {
    const MAX_SAMPLES: usize = 16_000 * 3600;
    let cp = cpath(path)?;
    struct State<'a> {
        samples: Vec<f32>,
        cancel: &'a AtomicBool,
        err: Option<anyhow::Error>,
        tail: Vec<u8>,
    }
    unsafe extern "C" fn cb(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
        let st = unsafe { &mut *(ctx as *mut State<'_>) };
        if st.cancel.load(Relaxed) {
            st.err = Some(anyhow!("Dibatalkan"));
            return 1;
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        let mut i = 0;
        if !st.tail.is_empty() {
            while st.tail.len() < 4 && i < slice.len() {
                st.tail.push(slice[i]);
                i += 1;
            }
            if st.tail.len() == 4 {
                if st.samples.len() >= MAX_SAMPLES {
                    st.err = Some(anyhow!("Audio terlalu panjang untuk transkrip sekaligus di iOS (maksimal 60 menit)"));
                    return 1;
                }
                st.samples.push(f32::from_le_bytes([st.tail[0], st.tail[1], st.tail[2], st.tail[3]]));
                st.tail.clear();
            }
        }
        let rem = &slice[i..];
        let chunks = rem.chunks_exact(4);
        let leftover = chunks.remainder();
        if st.samples.len() + chunks.len() > MAX_SAMPLES {
            st.err = Some(anyhow!("Audio terlalu panjang untuk transkrip sekaligus di iOS (maksimal 60 menit)"));
            return 1;
        }
        st.samples.reserve(chunks.len());
        for c in chunks {
            st.samples.push(f32::from_le_bytes([c[0], c[1], c[2], c[3]]));
        }
        st.tail.extend_from_slice(leftover);
        0
    }
    let mut st = State { samples: Vec::new(), cancel, err: None, tail: Vec::with_capacity(4) };
    let mut err_buf = [0u8; 512];
    let ok = unsafe {
        cancut_ios_make_pcm16k_f32(
            cp.as_ptr(),
            start_secs,
            dur_secs,
            cb,
            (&mut st as *mut State<'_>).cast(),
            err_buf.as_mut_ptr().cast(),
            err_buf.len(),
        )
    };
    if let Some(e) = st.err {
        return Err(e);
    }
    if ok == 0 {
        bail!("{}", err_str(&err_buf));
    }
    Ok(st.samples)
}
