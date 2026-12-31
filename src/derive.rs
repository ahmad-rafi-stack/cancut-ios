//! Klip olahan yang disimpan sebagai file baru: dibalik, gerak lambat halus, tanpa kedip, dan gambar diam.
//! File asli hanya dibaca. Hasilnya ada di folder data CanCut karena proyek bergantung padanya.
#[cfg(not(target_os = "ios"))]
use crate::media::{Library, probe, run_stream, tool, video_filter};
#[cfg(target_os = "ios")]
use crate::media::{Library, probe};
use crate::model::*;
use anyhow::{Result, anyhow, bail};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::Arc;
#[cfg(not(target_os = "ios"))]
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::*};
#[cfg(target_os = "ios")]
use std::sync::atomic::{AtomicBool, Ordering::*};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    Reverse,
    /// Gambar antara dibuat sampai laju frame ini.
    Smooth(u32),
    Deflicker,
    /// Ucapan dinyanyikan dengan iringan bergaya ini.
    Song(crate::musik::Mood),
}
impl Kind {
    pub fn label(self) -> &'static str {
        match self {
            Kind::Reverse => "dibalik",
            Kind::Smooth(_) => "gerak halus",
            Kind::Deflicker => "tanpa kedip",
            Kind::Song(_) => "jadi lagu",
        }
    }
}

fn name(m: &Media, what: &str, range: (Ticks, Ticks), ext: &str) -> String {
    let h = Sha256::digest(format!("v2|{}|{}|{}|{what}|{range:?}", m.path, m.size, m.mtime));
    format!("{}.{ext}", h[..8].iter().map(|b| format!("{b:02x}")).collect::<String>())
}
fn titled(p: &Path, title: String) -> Result<Media> {
    Ok(Media { name: title, ..probe(p)? })
}
fn stem(m: &Media) -> &str {
    m.name.rsplit_once('.').map_or(&m.name, |x| x.0)
}

/// Olah rentang sumber satu klip. `progress` menerima 0..1.
#[cfg(target_os = "ios")]
pub fn make(lib: &Arc<Library>, dir: &Path, m: &Media, kind: Kind, range: (Ticks, Ticks), cancel: &AtomicBool, progress: &(dyn Fn(f32) + Sync)) -> Result<Media> {
    if matches!(kind, Kind::Smooth(_) | Kind::Deflicker) {
        bail!("Fitur \"{}\" belum didukung di iOS", kind.label());
    }
    if !Path::new(&m.path).exists() {
        bail!("File media hilang: {}", m.path);
    }
    std::fs::create_dir_all(dir)?;
    let title = format!("{} ({})", stem(m), kind.label());
    let video = m.kind == MediaKind::Video && !matches!(kind, Kind::Song(_));
    let out = dir.join(name(m, &format!("{kind:?}"), range, if video { "mov" } else { "wav" }));
    if out.exists() {
        return titled(&out, title);
    }
    let tmp = dir.join(format!("kerja-{}", crate::store::new_id()));
    std::fs::create_dir_all(&tmp)?;
    struct Busy;
    impl Drop for Busy {
        fn drop(&mut self) {
            crate::sistem::busy(false);
        }
    }
    crate::sistem::busy(true);
    let _busy = Busy;
    let r = build_ios(lib, &tmp, &out, m, kind, range, cancel, progress);
    let _ = std::fs::remove_dir_all(&tmp);
    r?;
    titled(&out, title)
}

/// Implementasi Reverse (segmen mundur <=48 MB hemat RAM 3 GB) & Song di iOS tanpa FFmpeg.
#[cfg(target_os = "ios")]
#[allow(clippy::too_many_arguments)]
fn build_ios(lib: &Arc<Library>, tmp: &Path, out: &Path, m: &Media, kind: Kind, (a, b): (Ticks, Ticks), cancel: &AtomicBool, progress: &(dyn Fn(f32) + Sync)) -> Result<()> {
    use std::io::Write;
    lib.clear_frame_cache();

    let mut raw_audio: Option<PathBuf> = None;
    if m.has_audio {
        let asset = lib.asset(m);
        lib.wait_ready(&asset, cancel)?;
        let pcm = asset.pcm.read().unwrap().clone().ok_or_else(|| anyhow!("Audio {} belum siap", m.name))?;
        let (s, e) = (a / TICKS_PER_SAMPLE, b / TICKS_PER_SAMPLE);
        if let Kind::Song(mood) = kind {
            let d: Vec<[f32; 2]> = (s..e).map(|i| pcm.get(i)).collect();
            if d.len() > SAMPLE_RATE as usize * 300 {
                bail!("Paling lama 5 menit untuk dijadikan lagu. Potong dulu klipnya.");
            }
            progress(0.2);
            let v = crate::sound::song(&d, mood);
            progress(0.9);
            let f = tmp.join("suara.wav");
            wav(&f, v.iter().copied(), v.len())?;
            std::fs::rename(f, out)?;
            progress(1.0);
            return Ok(());
        }
        if m.kind != MediaKind::Video {
            let f = tmp.join("suara.wav");
            let it = (0..e.saturating_sub(s)).map(|i| pcm.get(e - 1 - i));
            wav(&f, it, e.saturating_sub(s) as usize)?;
            std::fs::rename(f, out)?;
            progress(1.0);
            return Ok(());
        }
        // Format masukan `IosWriter` adalah raw f32le 48 kHz stereo (tanpa header WAV).
        let f = tmp.join("suara.f32");
        let mut wr = std::io::BufWriter::with_capacity(1 << 18, std::fs::File::create(&f)?);
        for i in 0..e.saturating_sub(s) {
            if i % 8192 == 0 && cancel.load(Relaxed) {
                bail!("Dibatalkan");
            }
            let v = pcm.get(e - 1 - i);
            wr.write_all(&v[0].to_le_bytes())?;
            wr.write_all(&v[1].to_le_bytes())?;
        }
        wr.flush()?;
        raw_audio = Some(f);
    }
    if m.kind != MediaKind::Video {
        bail!("Klip ini tidak punya suara");
    }

    let even = |v: u32| (v & !1).max(2);
    let (w, h) = (even(m.width), even(m.height));
    let out_fps = m.fps.clamp(1.0, 60.0).round().clamp(1.0, 60.0) as u32;
    let dur_secs = secs(b - a).max(1.0 / out_fps as f64);
    let total_frames = (dur_secs * out_fps as f64).round().max(1.0) as u64;
    let frame_bytes = (w as usize) * (h as usize) * 3 / 2;
    // Batasi penyangga segmen <= ~48 MB (mis. 15 frame @ 1080p, 34 frame @ 720p) agar aman di RAM 3 GB.
    let seg_frames = (48_000_000 / frame_bytes.max(1)).clamp(8, 60) as u64;
    let num_segs = total_frames.div_ceil(seg_frames);
    let video_kbps = ((w as u64 * h as u64 * out_fps as u64 / 3500).clamp(4000, 18000)) as u32;

    let part = tmp.join(out.file_name().unwrap());
    let audio_path = raw_audio.as_deref().unwrap_or(Path::new(""));
    let mut writer = crate::export_ios::IosWriter::open(&part, audio_path, true, w, h, out_fps, video_kbps, 192, false)?;

    let mut pool: Vec<Vec<u8>> = (0..seg_frames as usize).map(|_| vec![0u8; frame_bytes]).collect();
    let mut out_idx = 0u64;

    for seg in (0..num_segs).rev() {
        if cancel.load(Relaxed) {
            let _ = writer.finish(true);
            bail!("Dibatalkan");
        }
        let k0 = seg * seg_frames;
        let k1 = ((seg + 1) * seg_frames).min(total_frames);
        let want = (k1 - k0) as usize;
        let seg_start = secs(a) + (k0 as f64) / (out_fps as f64);
        let seg_dur = (want as f64) / (out_fps as f64) + (0.5 / out_fps as f64);

        let mut dec = crate::export_ios::IosDecoder::open_range(Path::new(&m.path), seg_start, seg_dur, w, h, out_fps as f64)?;
        let mut got = 0usize;
        while got < want {
            if cancel.load(Relaxed) {
                drop(dec);
                let _ = writer.finish(true);
                bail!("Dibatalkan");
            }
            match dec.next_raw(&mut pool[got])? {
                Some(_) => got += 1,
                None => break,
            }
        }
        // Tutup decoder segmen segera untuk membebaskan permukaan VideoToolbox sebelum menulis.
        drop(dec);

        for j in (0..got).rev() {
            if cancel.load(Relaxed) {
                let _ = writer.finish(true);
                bail!("Dibatalkan");
            }
            writer.video(out_idx, &pool[j], cancel)?;
            out_idx += 1;
            progress((out_idx as f32 / total_frames as f32).min(1.0) * 0.95);
        }
    }
    if out_idx == 0 {
        let _ = writer.finish(true);
        bail!("Tidak ada frame video yang bisa dibalik");
    }
    writer.finish(false)?;
    std::fs::rename(&part, out)?;
    progress(1.0);
    Ok(())
}

/// Olah rentang sumber satu klip. `progress` menerima 0..1.
#[cfg(not(target_os = "ios"))]
pub fn make(lib: &Arc<Library>, dir: &Path, m: &Media, kind: Kind, range: (Ticks, Ticks), cancel: &AtomicBool, progress: &(dyn Fn(f32) + Sync)) -> Result<Media> {
    if !Path::new(&m.path).exists() {
        bail!("File media hilang: {}", m.path);
    }
    std::fs::create_dir_all(dir)?;
    let title = format!("{} ({})", stem(m), kind.label());
    let video = m.kind == MediaKind::Video && !matches!(kind, Kind::Song(_));
    let out = dir.join(name(m, &format!("{kind:?}"), range, if video { "mov" } else { "wav" }));
    if out.exists() {
        return titled(&out, title);
    }
    let tmp = dir.join(format!("kerja-{}", crate::store::new_id()));
    std::fs::create_dir_all(&tmp)?;
    let r = build(lib, &tmp, &out, m, kind, range, cancel, progress);
    let _ = std::fs::remove_dir_all(&tmp);
    r?;
    titled(&out, title)
}

#[cfg(not(target_os = "ios"))]
#[allow(clippy::too_many_arguments)]
fn build(lib: &Arc<Library>, tmp: &Path, out: &Path, m: &Media, kind: Kind, (a, b): (Ticks, Ticks), cancel: &AtomicBool, progress: &(dyn Fn(f32) + Sync)) -> Result<()> {
    // Suara: diambil dari PCM yang sudah dibaca supaya rentangnya tepat per sampel.
    let mut sound = None;
    if m.has_audio {
        let asset = lib.asset(m);
        lib.wait_ready(&asset, cancel)?;
        let pcm = asset.pcm.read().unwrap().clone().ok_or_else(|| anyhow!("Audio {} belum siap", m.name))?;
        let (s, e) = (a / TICKS_PER_SAMPLE, b / TICKS_PER_SAMPLE);
        let f = tmp.join("suara.wav");
        if let Kind::Song(mood) = kind {
            let d: Vec<[f32; 2]> = (s..e).map(|i| pcm.get(i)).collect();
            if d.len() > SAMPLE_RATE as usize * 300 {
                bail!("Paling lama 5 menit untuk dijadikan lagu. Potong dulu klipnya.");
            }
            progress(0.2);
            let v = crate::sound::song(&d, mood);
            progress(0.9);
            wav(&f, v.iter().copied(), v.len())?;
            std::fs::rename(f, out)?;
            return Ok(());
        }
        let it = (0..e - s).map(|i| pcm.get(if kind == Kind::Reverse { e - 1 - i } else { s + i }));
        wav(&f, it, (e - s) as usize)?;
        sound = Some(f);
    }
    let part = tmp.join(out.file_name().unwrap());
    if m.kind != MediaKind::Video {
        std::fs::rename(sound.ok_or_else(|| anyhow!("Klip ini tidak punya suara"))?, out)?;
        return Ok(());
    }
    let src_fps = m.fps.clamp(1.0, 120.0);
    let fps = if let Kind::Smooth(f) = kind { f as f64 } else { src_fps };
    let e = |v: u32| (v & !1).max(2);
    let (w, h) = (e(m.width), e(m.height));
    // Pembalikan menahan semua frame di memori, jadi potongannya dibuat pendek.
    let frames = secs(b - a) * src_fps;
    let hold = (900e6 / (w as f64 * h as f64 * 1.5)).clamp(12.0, 240.0);
    let (len, workers) = match kind {
        Kind::Reverse => (hold, 2),
        Kind::Smooth(_) => (24.0, std::thread::available_parallelism().map_or(4, |n| n.get() / 2).clamp(2, 6)),
        Kind::Deflicker | Kind::Song(_) => (f64::MAX, 1),
    };
    let n = (frames / len).ceil().max(1.0) as usize;
    let edge = |i: usize| ((frames * i as f64 / n as f64).round() / src_fps, i);
    let (next, done) = (AtomicUsize::new(0), AtomicUsize::new(0));
    let work = || -> Result<()> {
        loop {
            let i = next.fetch_add(1, Relaxed);
            if i >= n {
                return Ok(());
            }
            let (s, t) = (secs(a) + edge(i).0, secs(a) + edge(i + 1).0);
            let mut c = tool("ffmpeg")?;
            crate::media::background(&mut c).args(["-v", "error", "-y"]);
            if s > 0.0 {
                c.args(["-ss", &format!("{:.6}", (s - 0.25 / src_fps).max(0.0))]);
            }
            // Gambar antara butuh sedikit frame setelah batas potongan.
            let extra = if matches!(kind, Kind::Smooth(_)) { 4.0 / src_fps } else { 0.0 };
            c.args(["-t", &format!("{:.6}", t - s + extra)]).arg("-i").arg(&m.path).args(["-map", "0:v:0", "-an", "-sn", "-vf"]);
            let base = video_filter(m, src_fps, w, h, "bt709", "tv") + ",format=yuv420p";
            let count = ((t - s) * fps).round().max(1.0);
            let f = match kind {
                Kind::Reverse => format!("{base},trim=end_frame={count},reverse,setpts=N/({fps:.6}*TB)"),
                Kind::Smooth(_) => format!("{base},minterpolate=fps={fps:.6}:mi_mode=mci:mc_mode=aobmc:me_mode=bidir:vsbmc=1:scd=fdiff,tpad=stop_mode=clone:stop_duration=1,trim=end_frame={count},setpts=N/({fps:.6}*TB)"),
                Kind::Deflicker | Kind::Song(_) => format!("{base},deflicker=size=9:mode=am"),
            };
            c.arg(f).args(["-r", &format!("{fps:.6}"), "-c:v", "libx264", "-preset", "veryfast", "-crf", "12", "-pix_fmt", "yuv420p", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-video_track_timescale", "240000"]);
            c.arg(tmp.join(format!("{i:05}.mp4")));
            run_stream(c, cancel, |_| Ok(()))?;
            progress(done.fetch_add(1, Relaxed) as f32 / n as f32 * 0.95);
        }
    };
    std::thread::scope(|s| (0..workers.min(n)).map(|_| s.spawn(work)).collect::<Vec<_>>().into_iter().try_for_each(|h| h.join().unwrap_or_else(|_| Err(anyhow!("Terjadi galat di dalam program")))))?;
    let order: Vec<usize> = if kind == Kind::Reverse { (0..n).rev().collect() } else { (0..n).collect() };
    let list: String = order.iter().map(|i| format!("file '{i:05}.mp4'\n")).collect();
    std::fs::write(tmp.join("daftar.txt"), list)?;
    let mut c = tool("ffmpeg")?;
    c.args(["-v", "error", "-y", "-f", "concat", "-safe", "0", "-i"]).arg(tmp.join("daftar.txt"));
    if let Some(s) = &sound {
        c.arg("-i").arg(s).args(["-map", "0:v", "-map", "1:a", "-c:a", "copy"]);
    }
    c.args(["-c:v", "copy", "-video_track_timescale", "240000"]).arg(&part);
    run_stream(c, cancel, |_| Ok(()))?;
    std::fs::rename(&part, out)?;
    progress(1.0);
    Ok(())
}

/// Tulis WAV 48 kHz stereo 16-bit.
pub fn wav(p: &Path, it: impl Iterator<Item = [f32; 2]>, n: usize) -> Result<()> {
    use std::io::Write;
    let mut f = std::io::BufWriter::new(std::fs::File::create(p)?);
    let d = (n * 4) as u32;
    f.write_all(b"RIFF")?;
    f.write_all(&(36 + d).to_le_bytes())?;
    f.write_all(b"WAVEfmt \x10\0\0\0\x01\0\x02\0")?;
    f.write_all(&(SAMPLE_RATE as u32).to_le_bytes())?;
    f.write_all(&(SAMPLE_RATE as u32 * 4).to_le_bytes())?;
    f.write_all(b"\x04\0\x10\0data")?;
    f.write_all(&d.to_le_bytes())?;
    for v in it {
        for x in v {
            f.write_all(&((x.clamp(-1.0, 1.0) * 32767.0).round() as i16).to_le_bytes())?;
        }
    }
    f.flush()?;
    Ok(())
}

/// Musik atau efek suara buatan CanCut, dibuat saat pertama dipakai.
pub fn sound(dir: &Path, id: &str, title: &str, make: impl FnOnce() -> Vec<[f32; 2]>) -> Result<Media> {
    let dir = dir.join("suara");
    std::fs::create_dir_all(&dir)?;
    let out = dir.join(format!("{id}.wav"));
    if !out.exists() {
        let v = make();
        let tmp = dir.join(format!("{id}-{}.part", crate::store::new_id()));
        wav(&tmp, v.iter().copied(), v.len())?;
        std::fs::rename(&tmp, &out)?;
    }
    titled(&out, title.into())
}

/// Simpan satu frame asli sebagai gambar untuk "gambar diam".
#[cfg(target_os = "ios")]
pub fn freeze(dir: &Path, m: &Media, at: Ticks) -> Result<Media> {
    std::fs::create_dir_all(dir)?;
    let title = format!("{} (gambar diam)", stem(m));
    let out: PathBuf = dir.join(name(m, "diam", (at, at), "png"));
    if !out.exists() {
        let fps = m.fps.clamp(1.0, 240.0);
        let i = ((secs(at) * fps + 1e-3).floor()).min((secs(m.duration) * fps - 1.0).max(0.0));
        let at_secs = (i / fps).max(0.0);
        crate::media_ios::freeze_frame(Path::new(&m.path), at_secs, &out)?;
    }
    titled(&out, title)
}

/// Simpan satu frame asli sebagai gambar untuk "gambar diam".
#[cfg(not(target_os = "ios"))]
pub fn freeze(dir: &Path, m: &Media, at: Ticks) -> Result<Media> {
    std::fs::create_dir_all(dir)?;
    let title = format!("{} (gambar diam)", stem(m));
    let out: PathBuf = dir.join(name(m, "diam", (at, at), "png"));
    if !out.exists() {
        let fps = m.fps.clamp(1.0, 240.0);
        let i = ((secs(at) * fps + 1e-3).floor()).min((secs(m.duration) * fps - 1.0).max(0.0));
        let mut c = tool("ffmpeg")?;
        c.args(["-v", "error", "-y", "-ss", &format!("{:.6}", (i / fps - 0.0005).max(0.0)), "-i"]).arg(&m.path).args(["-map", "0:v:0", "-frames:v", "1", "-vf"]);
        c.arg(video_filter(m, fps, m.width.max(2), m.height.max(2), "bt709", "tv") + ",format=yuv444p,scale=in_color_matrix=bt709:in_range=tv,format=rgb24").arg(&out);
        run_stream(c, &AtomicBool::new(false), |_| Ok(()))?;
    }
    titled(&out, title)
}
