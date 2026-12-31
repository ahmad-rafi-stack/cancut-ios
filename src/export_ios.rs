//! Pembungkus Rust untuk `ios/export.m` (AVAssetReader NV12 + AVAssetWriter VideoToolbox H.264/AAC).
use crate::compositor::{Compositor, Nv12, align, new_texture};
use crate::export::{Codec, Progress, Renderer, Settings, canvas, free_bytes};
use crate::media::Library;
use crate::model::*;
use anyhow::{Result, anyhow, bail};
use eframe::wgpu;
use std::collections::VecDeque;
use std::ffi::{CString, c_char, c_int, c_void};
use std::fs::File;
use std::io::{BufReader, Read};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn cancut_ios_decoder_open(path: *const c_char, start_secs: f64, target_w: u32, target_h: u32, target_fps: f64, err_buf: *mut c_char, err_cap: usize) -> *mut c_void;
    fn cancut_ios_decoder_next(handle: *mut c_void, dst_nv12: *mut u8, dst_len: usize, out_pts_secs: *mut f64, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_decoder_close(handle: *mut c_void);

    fn cancut_ios_writer_open(out_path: *const c_char, is_mov: c_int, w: u32, h: u32, fps: u32, video_kbps: u32, audio_kbps: u32, is_hevc: c_int, has_audio: c_int, err_buf: *mut c_char, err_cap: usize) -> *mut c_void;
    fn cancut_ios_writer_video(handle: *mut c_void, frame_idx: u64, nv12: *const u8, len: usize, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_writer_audio(handle: *mut c_void, sample_offset: i64, pcm: *const i16, num_frames: u32, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_writer_mark_video_done(handle: *mut c_void);
    fn cancut_ios_writer_mark_audio_done(handle: *mut c_void);
    fn cancut_ios_writer_finish(handle: *mut c_void, cancel: c_int, err_buf: *mut c_char, err_cap: usize) -> c_int;
}

static IOS_NV_ID: AtomicU64 = AtomicU64::new(1);

fn cpath(p: &Path) -> Result<CString> {
    CString::new(p.to_string_lossy().as_bytes()).map_err(|_| anyhow!("Lokasi file tidak valid"))
}

fn err_str(buf: &[u8]) -> String {
    let n = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    let s = String::from_utf8_lossy(&buf[..n]).into_owned();
    if s.trim().is_empty() { "Galat ekspor iOS".into() } else { s }
}

// ---------- Pull-based Streaming NV12 Decoder ----------

pub struct IosDecoder {
    handle: *mut c_void,
    fps: f64,
    w: u32,
    h: u32,
    next: usize,
    cur_pts: Option<f64>,
    cur: Option<Arc<Nv12>>,
    ended: bool,
}

unsafe impl Send for IosDecoder {}

impl IosDecoder {
    pub fn start(m: &Media, from: Ticks, w: u32, h: u32) -> Result<Self> {
        let fps = m.fps.clamp(1.0, 240.0);
        let first = ((secs(from) * fps + 1e-3).floor() as usize).min(((secs(m.duration) * fps) as usize).saturating_sub(1));
        let start_secs = if first > 0 { (first as f64 / fps - 0.0005).max(0.0) } else { 0.0 };
        let cp = cpath(Path::new(&m.path))?;
        let mut err = [0u8; 512];
        let handle = unsafe { cancut_ios_decoder_open(cp.as_ptr(), start_secs, w, h, fps, err.as_mut_ptr().cast(), err.len()) };
        if handle.is_null() {
            bail!("{} tidak bisa dibaca: {}", m.name, err_str(&err));
        }
        Ok(IosDecoder { handle, fps, w, h, next: first, cur_pts: None, cur: None, ended: false })
    }

    pub fn frame(&mut self, t: Ticks, name: &str) -> Result<Arc<Nv12>> {
        let target = secs(t.max(0));
        let half = 0.5 / self.fps;
        let size = (self.w as usize) * (self.h as usize) * 3 / 2;
        while !self.ended && (self.cur.is_none() || self.cur_pts.is_none_or(|pts| pts + half < target)) {
            let mut buf = self.cur.take().and_then(Arc::into_inner).map(|old| old.data).unwrap_or_else(|| vec![0u8; size]);
            if buf.len() != size {
                buf.resize(size, 0);
            }
            let mut pts = -1.0f64;
            let mut err = [0u8; 512];
            let r = unsafe { cancut_ios_decoder_next(self.handle, buf.as_mut_ptr(), buf.len(), &mut pts, err.as_mut_ptr().cast(), err.len()) };
            match r {
                1 => {
                    self.cur_pts = Some(if pts >= 0.0 && pts.is_finite() { pts } else { self.next as f64 / self.fps });
                    self.cur = Some(Arc::new(Nv12 { id: IOS_NV_ID.fetch_add(1, Relaxed), w: self.w, h: self.h, data: buf }));
                    self.next += 1;
                }
                0 => {
                    self.ended = true;
                    if self.cur.is_none() {
                        bail!("{name} tidak berisi frame video");
                    }
                }
                _ => {
                    self.ended = true;
                    bail!("{name} tidak bisa dibaca: {}", err_str(&err));
                }
            }
        }
        self.cur.clone().ok_or_else(|| anyhow!("{name} tidak bisa dibaca"))
    }
}

impl Drop for IosDecoder {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { cancut_ios_decoder_close(self.handle) };
            self.handle = std::ptr::null_mut();
        }
    }
}

// ---------- Hardware VideoToolbox Writer ----------

struct IosWriter {
    handle: *mut c_void,
}

impl IosWriter {
    #[allow(clippy::too_many_arguments)]
    fn open(out: &Path, is_mov: bool, w: u32, h: u32, fps: u32, video_kbps: u32, audio_kbps: u32, is_hevc: bool, has_audio: bool) -> Result<Self> {
        let cp = cpath(out)?;
        let mut err = [0u8; 512];
        let handle = unsafe {
            cancut_ios_writer_open(
                cp.as_ptr(),
                is_mov as c_int,
                w,
                h,
                fps,
                video_kbps,
                audio_kbps,
                is_hevc as c_int,
                has_audio as c_int,
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        if handle.is_null() {
            bail!("{}", err_str(&err));
        }
        Ok(IosWriter { handle })
    }

    /// Non-blocking: `Ok(true)` terkirim, `Ok(false)` belum siap (backpressure), `Err` galat.
    fn try_video(&mut self, frame_idx: u64, nv12: &[u8]) -> Result<bool> {
        let mut err = [0u8; 512];
        let r = unsafe { cancut_ios_writer_video(self.handle, frame_idx, nv12.as_ptr(), nv12.len(), err.as_mut_ptr().cast(), err.len()) };
        match r {
            1 => Ok(true),
            0 => Ok(false),
            _ => bail!("{}", err_str(&err)),
        }
    }

    /// Non-blocking: `Ok(true)` terkirim, `Ok(false)` belum siap (backpressure), `Err` galat.
    fn try_audio(&mut self, sample_offset: i64, pcm_i16: &[i16]) -> Result<bool> {
        if pcm_i16.is_empty() {
            return Ok(true);
        }
        let mut err = [0u8; 512];
        let frames = (pcm_i16.len() / 2) as u32;
        let r = unsafe { cancut_ios_writer_audio(self.handle, sample_offset, pcm_i16.as_ptr(), frames, err.as_mut_ptr().cast(), err.len()) };
        match r {
            1 => Ok(true),
            0 => Ok(false),
            _ => bail!("{}", err_str(&err)),
        }
    }

    fn mark_video_done(&mut self) {
        if !self.handle.is_null() {
            unsafe { cancut_ios_writer_mark_video_done(self.handle) };
        }
    }

    fn mark_audio_done(&mut self) {
        if !self.handle.is_null() {
            unsafe { cancut_ios_writer_mark_audio_done(self.handle) };
        }
    }

    fn finish(mut self, cancel: bool) -> Result<()> {
        let h = std::mem::replace(&mut self.handle, std::ptr::null_mut());
        if h.is_null() {
            return Ok(());
        }
        let mut err = [0u8; 512];
        let ok = unsafe { cancut_ios_writer_finish(h, cancel as c_int, err.as_mut_ptr().cast(), err.len()) };
        if ok == 0 {
            bail!("{}", err_str(&err));
        }
        Ok(())
    }
}

impl Drop for IosWriter {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            let h = std::mem::replace(&mut self.handle, std::ptr::null_mut());
            let mut err = [0u8; 64];
            unsafe { cancut_ios_writer_finish(h, 1, err.as_mut_ptr().cast(), err.len()) };
        }
    }
}

/// Baca blok audio dari file f32le stereo hasil `write_mix` dan kirim sebagai s16le interleaved ke AVAssetWriter.
struct AudioFeeder {
    file: Option<BufReader<File>>,
    sent_frames: i64,
    eof: bool,
    pending: bool,
    raw: Vec<u8>,
    pcm: Vec<i16>,
}

impl AudioFeeder {
    fn open(wav_f32: &Path, has_audio: bool) -> Result<Self> {
        const CHUNK_FRAMES: usize = 2048;
        if !has_audio {
            return Ok(AudioFeeder { file: None, sent_frames: 0, eof: true, pending: false, raw: Vec::new(), pcm: Vec::new() });
        }
        Ok(AudioFeeder {
            file: Some(BufReader::with_capacity(1 << 16, File::open(wav_f32)?)),
            sent_frames: 0,
            eof: false,
            pending: false,
            raw: vec![0u8; CHUNK_FRAMES * 8],
            pcm: Vec::with_capacity(CHUNK_FRAMES * 2),
        })
    }

    /// Dorong audio secara non-blocking sampai `target_frames`. Mengembalikan `true` jika minimal 1 chunk terkirim.
    fn try_pump(&mut self, writer: &mut IosWriter, target_frames: i64) -> Result<bool> {
        let mut progressed = false;
        while self.pending || (!self.eof && self.sent_frames < target_frames) {
            if !self.pending {
                let Some(file) = self.file.as_mut() else {
                    self.eof = true;
                    break;
                };
                let want_frames = ((target_frames - self.sent_frames) as usize).min(self.raw.len() / 8);
                if want_frames == 0 {
                    break;
                }
                let want_bytes = want_frames * 8;
                let mut got = 0;
                while got < want_bytes {
                    let n = file.read(&mut self.raw[got..want_bytes])?;
                    if n == 0 {
                        self.eof = true;
                        break;
                    }
                    got += n;
                }
                let frames = got / 8;
                if frames == 0 {
                    self.eof = true;
                    break;
                }
                self.pcm.clear();
                let floats: &[f32] = bytemuck::cast_slice(&self.raw[..frames * 8]);
                for &v in floats {
                    self.pcm.push((v.clamp(-1.0, 1.0) * 32767.0).round() as i16);
                }
                self.pending = true;
            }
            if writer.try_audio(self.sent_frames, &self.pcm)? {
                self.sent_frames += (self.pcm.len() / 2) as i64;
                self.pending = false;
                progressed = true;
            } else {
                break;
            }
        }
        if !self.pending && self.eof {
            writer.mark_audio_done();
        }
        Ok(progressed)
    }

    fn flush_rest(&mut self, writer: &mut IosWriter, pr: &Progress) -> Result<()> {
        let deadline = Instant::now() + Duration::from_secs(30);
        while self.pending || !self.eof {
            pr.check()?;
            if !self.try_pump(writer, i64::MAX)? {
                if Instant::now() > deadline {
                    bail!("Encoder audio terlalu lama merespons");
                }
                std::thread::sleep(Duration::from_millis(2));
            }
        }
        writer.mark_audio_done();
        Ok(())
    }
}

/// Ekspor streaming hemat RAM untuk iOS: reuse `wgpu::Device` dari Preview + VideoToolbox hardware H.264/AAC.
#[allow(clippy::too_many_arguments)]
pub fn encode_ios(
    p: &Project,
    lib: &Arc<Library>,
    s: &Settings,
    wav: &Path,
    part: &Path,
    frames: u64,
    pr: &Progress,
    gpu: Option<(wgpu::Device, wgpu::Queue)>,
) -> Result<(u32, u32)> {
    use wgpu::{BufferUsages as B, TextureFormat as F, TextureUsages as U};

    // Bebaskan cache frame preview sebelum mengalokasikan tekstur & buffer ekspor (krusial di RAM 3 GB).
    lib.clear_frame_cache();

    let (w, h) = canvas(p, s.short);
    let is_mov = part.extension().is_some_and(|e| e.eq_ignore_ascii_case("mov"));
    let is_hevc = s.codec == Codec::Hevc;
    let has_audio = std::fs::metadata(wav).is_ok_and(|m| m.len() >= 8);
    crate::sistem::log(&format!("ekspor iOS mulai: {w}x{h} {}fps, {frames} frame, audio={has_audio}", s.fps));

    let mut r = match gpu {
        Some((dev, q)) => {
            let mut comp = Compositor::new(dev, q);
            comp.wait = true;
            Renderer::with(p, lib, w, h, comp)
        }
        None => Renderer::new(p, lib, w, h)?,
    };

    let mut writer = IosWriter::open(part, is_mov, w, h, s.fps, s.video_kbps, s.audio_kbps, is_hevc, has_audio)?;
    let mut audio = AudioFeeder::open(wav, has_audio)?;

    let stride = align(w) as usize;
    let buf_size = stride * h as usize * 3 / 2;
    let use_ = U::RENDER_ATTACHMENT | U::COPY_SRC;
    let rgba = r.comp.target(w, h);
    let (y, uv) = (new_texture(&r.comp.device, w, h, F::R8Unorm, use_), new_texture(&r.comp.device, w / 2, h / 2, F::Rg8Unorm, use_));

    // Cukup 2 staging buffer di iOS (hemat ~3-12 MB dibanding 3 buffer desktop).
    let mut free: Vec<wgpu::Buffer> = (0..2)
        .map(|_| {
            r.comp.device.create_buffer(&wgpu::BufferDescriptor {
                label: None,
                size: buf_size as u64,
                usage: B::COPY_DST | B::MAP_READ,
                mapped_at_creation: false,
            })
        })
        .collect();
    let mut busy: VecDeque<(wgpu::Buffer, Receiver<bool>, u64)> = VecDeque::new();

    let n_nv12 = (w * h * 3 / 2) as usize;
    let mut nv12 = Vec::with_capacity(n_nv12);
    let mut last_disk = Instant::now();
    let mut sent = 0u64;

    let drain_one = |r: &Renderer, busy: &mut VecDeque<(wgpu::Buffer, Receiver<bool>, u64)>, nv12: &mut Vec<u8>, writer: &mut IosWriter, audio: &mut AudioFeeder, sent: &mut u64| -> Result<wgpu::Buffer> {
        let (b, rx, frame_idx) = busy.pop_front().unwrap();
        loop {
            if let Ok(ok) = rx.try_recv() {
                if !ok {
                    bail!("GPU Metal berhenti merespons saat ekspor");
                }
                break;
            }
            r.comp.device.poll(wgpu::PollType::wait_indefinitely())?;
        }
        nv12.clear();
        {
            let m = b.get_mapped_range(..).map_err(|e| anyhow!("{e}"))?;
            if stride == w as usize {
                nv12.extend_from_slice(&m[..n_nv12]);
            } else {
                for row in m.chunks(stride) {
                    nv12.extend_from_slice(&row[..w as usize]);
                }
            }
        }
        b.unmap();

        // Interleaving ketat audio/video anti-deadlock:
        // selalu dorong audio sampai PTS frame ini sebelum & saat menunggu VideoToolbox.
        let target_audio = ((frame_idx + 2) as i128 * SAMPLE_RATE as i128 / s.fps as i128) as i64;
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            pr.check()?;
            let a_prog = audio.try_pump(writer, target_audio)?;
            if writer.try_video(frame_idx, nv12)? {
                break;
            }
            // Jika muxer menahan video karena menunggu audio, dorong audio hingga +0,5 dtk.
            let a_extra = audio.try_pump(writer, target_audio + (SAMPLE_RATE as i64 / 2))?;
            if !a_prog && !a_extra {
                if Instant::now() > deadline {
                    bail!("Encoder video terlalu lama merespons");
                }
                std::thread::sleep(Duration::from_millis(2));
            }
        }

        *sent += 1;
        pr.done.store(*sent, Relaxed);
        Ok(b)
    };

    for i in 0..frames {
        pr.check()?;
        // Jangan pernah kirim command Metal saat aplikasi di latar belakang (mencegah kill GPU iOS).
        crate::sistem::wait_foreground(&pr.cancel)?;
        if last_disk.elapsed().as_secs() >= 2 {
            last_disk = Instant::now();
            if free_bytes(&s.path).is_some_and(|f| f < 100_000_000) {
                bail!("Ruang penyimpanan iPhone hampir penuh. Ekspor dihentikan.");
            }
        }
        if free.is_empty() {
            let b = drain_one(&r, &mut busy, &mut nv12, &mut writer, &mut audio, &mut sent)?;
            free.push(b);
        }
        let at = (i as i128 * TPS as i128 / s.fps as i128) as Ticks;
        r.draw(at, &rgba)?;
        let b = free.pop().unwrap();
        r.comp.to_nv12(&rgba, &y, &uv, &b);
        let (t, rx) = std::sync::mpsc::channel();
        b.map_async(wgpu::MapMode::Read, .., move |x| {
            let _ = t.send(x.is_ok());
        });
        busy.push_back((b, rx, i));
    }

    while !busy.is_empty() {
        pr.check()?;
        crate::sistem::wait_foreground(&pr.cancel)?;
        let _ = drain_one(&r, &mut busy, &mut nv12, &mut writer, &mut audio, &mut sent)?;
    }

    pr.check()?;
    // Tandai track video selesai dulu supaya muxer tidak menahan sisa audio terakhir.
    writer.mark_video_done();
    audio.flush_rest(&mut writer, pr)?;
    // Lepas seluruh dekoder & tekstur GPU sebelum finalisasi file MP4.
    drop(r);
    drop(rgba);
    drop(y);
    drop(uv);
    drop(free);

    *pr.stage.lock().unwrap() = "Menyimpan video MP4".into();
    writer.finish(false)?;
    crate::sistem::log(&format!("ekspor iOS selesai: {w}x{h} ({frames} frame)"));
    Ok((w, h))
}
