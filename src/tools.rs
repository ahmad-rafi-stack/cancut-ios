//! Mencari berkas pendamping (model, whisper) dan mengunduh model suara atas izin pengguna.
use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
#[cfg(not(target_os = "ios"))]
use std::io::Read;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering::Relaxed;

/// Folder vendor saat program dijalankan dari hasil `cargo build`.
pub fn dev_vendor() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    exe.ancestors().find(|d| d.join("Cargo.toml").exists() && d.join("vendor").exists()).map(|d| d.join("vendor"))
}

/// Cari di folder program, lalu folder data, lalu folder pengembangan.
pub fn find(dir: &str, file: &str) -> Option<PathBuf> {
    [crate::sistem::home(), Some(crate::store::data_dir()), dev_vendor()].into_iter().flatten().map(|d| d.join(dir).join(file)).find(|p| p.exists())
}

/// Program pendamping: di foldernya sendiri, atau di samping pustaka aplikasi (Android).
pub fn program(dir: &str, name: &str) -> Option<PathBuf> {
    let file = crate::sistem::program_file(name);
    find(dir, &file).or_else(|| crate::sistem::home().map(|h| h.join(file)).filter(|p| p.exists()))
}

pub struct SpeechModel {
    pub id: &'static str,
    pub label: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}
pub const SPEECH_MODELS: [SpeechModel; 4] = [
    SpeechModel { id: "tiny", label: "Kecil (78 MB, paling cepat)", bytes: 77_691_713, sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21" },
    SpeechModel { id: "base", label: "Dasar (148 MB)", bytes: 147_951_465, sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe" },
    SpeechModel { id: "small", label: "Bagus (488 MB, disarankan untuk Bahasa Indonesia)", bytes: 487_601_967, sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b" },
    SpeechModel { id: "large-v3-turbo-q5_0", label: "Terbaik (574 MB, lebih lambat)", bytes: 574_041_195, sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2" },
];
/// Pilihan model suara aman untuk RAM 3 GB iOS (iPhone 7 Plus / A10).
pub const IOS_SPEECH_MODELS: [SpeechModel; 4] = [
    SpeechModel { id: "tiny", label: "Kecil (78 MB, paling cepat)", bytes: 77_691_713, sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21" },
    SpeechModel { id: "base-q5_1", label: "Dasar Hemat RAM (60 MB, disarankan)", bytes: 59_707_625, sha256: "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898" },
    SpeechModel { id: "base", label: "Dasar (148 MB)", bytes: 147_951_465, sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe" },
    SpeechModel { id: "small-q5_1", label: "Bagus ID (190 MB — butuh RAM besar, tutup app lain)", bytes: 190_085_487, sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb" },
];
const MODEL_URL: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1";

pub fn usable_speech_models() -> &'static [SpeechModel] {
    #[cfg(target_os = "ios")]
    return &IOS_SPEECH_MODELS;
    #[cfg(not(target_os = "ios"))]
    return &SPEECH_MODELS;
}

pub fn speech_model(id: &str) -> Option<&'static SpeechModel> {
    SPEECH_MODELS.iter().chain(IOS_SPEECH_MODELS.iter()).find(|m| m.id == id)
}
pub fn speech_model_path(id: &str) -> Option<PathBuf> {
    find("models", &format!("ggml-{id}.bin"))
}

/// Unduh model dan cek sidik SHA-256 sebelum dipakai (streaming hemat RAM 3 GB via `NSURLSession`).
#[cfg(target_os = "ios")]
pub fn download_model(id: &str, cancel: &AtomicBool, progress: &dyn Fn(f32)) -> Result<PathBuf> {
    let Some(m) = speech_model(id) else { bail!("Model tidak dikenal") };
    let dir = crate::store::data_dir().join("models");
    std::fs::create_dir_all(&dir)?;
    if let Some(free) = crate::sistem::free_bytes(&dir)
        && free < m.bytes + (100 << 20)
    {
        bail!("Ruang iPhone kurang untuk mengunduh model ({})", crate::export::human(m.bytes));
    }
    let (out, tmp) = (dir.join(format!("ggml-{id}.bin")), dir.join(format!("ggml-{id}.part")));
    let url = format!("{MODEL_URL}/ggml-{id}.bin");

    struct Busy;
    impl Drop for Busy {
        fn drop(&mut self) {
            crate::sistem::busy(false);
        }
    }
    crate::sistem::busy(true);
    let _busy = Busy;

    let run = || -> Result<()> {
        let mut f = std::io::BufWriter::with_capacity(1 << 18, std::fs::File::create(&tmp)?);
        let mut h = Sha256::new();
        let mut n = 0u64;
        let mut write_err: Option<std::io::Error> = None;
        let stop = || cancel.load(Relaxed);

        let res = crate::http_ios::download_stream(
            &url,
            &[],
            std::time::Duration::from_secs(3600),
            true,
            &stop,
            &mut |st, _| st == 200,
            &mut |chunk| {
                if let Err(e) = f.write_all(chunk) {
                    write_err = Some(e);
                    return false;
                }
                h.update(chunk);
                n += chunk.len() as u64;
                progress((n as f32 / m.bytes as f32).min(1.0));
                true
            },
        )
        .context("Model tidak bisa diunduh. Periksa internet.")?;

        if cancel.load(Relaxed) {
            bail!("Dibatalkan");
        }
        if let Some(e) = write_err {
            return Err(e).context("Gagal menulis file model");
        }
        let st = match res {
            crate::http_ios::StreamOutcome::Done(s) | crate::http_ios::StreamOutcome::Stopped(s) => s,
        };
        if st != 200 {
            bail!("Server model menolak permintaan (HTTP {st}). Coba lagi nanti.");
        }
        let inner = f.into_inner()?;
        inner.sync_all()?;
        drop(inner);

        let got: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
        if got != m.sha256 {
            bail!("Unduhan rusak (sidik file tidak cocok). Coba lagi.");
        }
        std::fs::rename(&tmp, &out)?;
        Ok(())
    };
    if let Err(e) = run() {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    Ok(out)
}

/// Unduh model dan cek sidik SHA-256 sebelum dipakai.
#[cfg(not(target_os = "ios"))]
pub fn download_model(id: &str, cancel: &AtomicBool, progress: &dyn Fn(f32)) -> Result<PathBuf> {
    let Some(m) = speech_model(id) else { bail!("Model tidak dikenal") };
    let dir = crate::store::data_dir().join("models");
    std::fs::create_dir_all(&dir)?;
    let (out, tmp) = (dir.join(format!("ggml-{id}.bin")), dir.join(format!("ggml-{id}.part")));
    let r = ureq::get(format!("{MODEL_URL}/ggml-{id}.bin")).call().context("Model tidak bisa diunduh. Periksa internet.")?;
    let mut body = r.into_body().into_reader();
    let mut f = std::fs::File::create(&tmp)?;
    let mut h = Sha256::new();
    let (mut buf, mut n) = (vec![0u8; 1 << 18], 0u64);
    loop {
        if cancel.load(Relaxed) {
            drop(f);
            let _ = std::fs::remove_file(&tmp);
            bail!("Dibatalkan");
        }
        let k = body.read(&mut buf).context("Unduhan terputus")?;
        if k == 0 {
            break;
        }
        h.update(&buf[..k]);
        f.write_all(&buf[..k])?;
        n += k as u64;
        progress(n as f32 / m.bytes as f32);
    }
    f.sync_all()?;
    drop(f);
    let got: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if got != m.sha256 {
        let _ = std::fs::remove_file(&tmp);
        bail!("Unduhan rusak (sidik file tidak cocok). Coba lagi.");
    }
    std::fs::rename(&tmp, &out)?;
    Ok(out)
}
