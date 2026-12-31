//! Subtitle otomatis lokal dengan whisper.cpp. Suara tidak pernah keluar dari komputer.
#[cfg(not(target_os = "ios"))]
use crate::media::{Asset, Job, Library, spawn, tail, tool};
#[cfg(target_os = "ios")]
use crate::media::{Asset, Job, Library};
use crate::model::*;
#[cfg(not(target_os = "ios"))]
use anyhow::{Context, Result, anyhow, bail};
#[cfg(target_os = "ios")]
use anyhow::{Result, anyhow, bail};
#[cfg(not(target_os = "ios"))]
use std::io::{BufRead, BufReader};
use std::path::Path;
#[cfg(not(target_os = "ios"))]
use std::process::Command;
use std::sync::Arc;

pub fn available() -> bool {
    if cfg!(target_os = "ios") {
        return true;
    }
    crate::tools::program("whisper", "whisper-cli").is_some()
}

/// Bahasa yang dikenali: kode dan namanya. Yang paling sering dipakai di sini ada di atas.
pub const LANGUAGES: [(&str, &str); 100] = [
    ("id", "Indonesia"), ("en", "Inggris"), ("jv", "Jawa"), ("su", "Sunda"), ("ms", "Melayu"), ("ar", "Arab"), ("ja", "Jepang"), ("ko", "Korea"), ("zh", "Mandarin"), ("auto", "Deteksi otomatis"),
    ("af", "Afrikaans"), ("sq", "Albania"), ("am", "Amhar"), ("hy", "Armenia"), ("as", "Assam"), ("az", "Azerbaijan"), ("ba", "Bashkir"), ("eu", "Basque"), ("be", "Belarus"), ("nl", "Belanda"),
    ("bn", "Bengali"), ("bs", "Bosnia"), ("br", "Breton"), ("bg", "Bulgaria"), ("my", "Burma"), ("cs", "Ceko"), ("da", "Denmark"), ("et", "Estonia"), ("fo", "Faroe"), ("fi", "Finlandia"),
    ("gl", "Galisia"), ("ka", "Georgia"), ("gu", "Gujarat"), ("ha", "Hausa"), ("haw", "Hawaii"), ("hi", "Hindi"), ("hu", "Hungaria"), ("he", "Ibrani"), ("is", "Islandia"), ("it", "Italia"),
    ("de", "Jerman"), ("kn", "Kannada"), ("yue", "Kanton"), ("ca", "Katalan"), ("kk", "Kazakh"), ("km", "Khmer"), ("hr", "Kroasia"), ("ht", "Kreol Haiti"), ("lo", "Lao"), ("la", "Latin"),
    ("lv", "Latvia"), ("ln", "Lingala"), ("lt", "Lithuania"), ("lb", "Luksemburg"), ("mk", "Makedonia"), ("mg", "Malagasi"), ("ml", "Malayalam"), ("mt", "Malta"), ("mi", "Maori"), ("mr", "Marathi"),
    ("mn", "Mongolia"), ("ne", "Nepal"), ("no", "Norwegia"), ("nn", "Nynorsk"), ("oc", "Oksitan"), ("ps", "Pashto"), ("fa", "Persia"), ("pl", "Polandia"), ("pt", "Portugis"), ("fr", "Prancis"),
    ("pa", "Punjabi"), ("ro", "Rumania"), ("ru", "Rusia"), ("sa", "Sanskerta"), ("sr", "Serbia"), ("sn", "Shona"), ("sd", "Sindhi"), ("si", "Sinhala"), ("sk", "Slovakia"), ("sl", "Slovenia"),
    ("so", "Somalia"), ("es", "Spanyol"), ("sw", "Swahili"), ("sv", "Swedia"), ("tl", "Tagalog"), ("tg", "Tajik"), ("ta", "Tamil"), ("tt", "Tatar"), ("te", "Telugu"), ("th", "Thai"),
    ("bo", "Tibet"), ("tr", "Turki"), ("tk", "Turkmen"), ("uk", "Ukraina"), ("ur", "Urdu"), ("uz", "Uzbek"), ("vi", "Vietnam"), ("cy", "Wales"), ("yi", "Yiddi"), ("yo", "Yoruba"),
];

/// Siapkan model suara; diunduh bila pengguna baru pertama memakainya.
fn model(j: &Job, id: &str) -> Result<std::path::PathBuf> {
    if let Some(m) = crate::tools::speech_model(id)
        && crate::tools::speech_model_path(m.id).is_none()
    {
        crate::tools::download_model(m.id, &j.cancel, &|p| j.set(p * 0.3))?;
    }
    crate::tools::speech_model_path(id).ok_or_else(|| anyhow!("Model suara belum ada"))
}
/// Dengarkan sebuah WAV 16 kHz; hasilnya JSON dari whisper.cpp.
#[cfg(not(target_os = "ios"))]
fn listen(l: &Library, wav: &Path, mp: &Path, lang: &str, extra: &[&str], length: f64, j: &Job) -> Result<String> {
    let exe = crate::tools::program("whisper", "whisper-cli").ok_or_else(|| anyhow!("Mesin subtitle tidak ditemukan. Pasang ulang CanCut."))?;
    let base = l.dir.join(format!("dengar-{}", crate::store::new_id()));
    let threads = std::thread::available_parallelism().map_or(4, |n| (n.get() / 2).max(2));
    let mut c = Command::new(&exe);
    crate::media::background(&mut c).current_dir(exe.parent().unwrap());
    c.arg("-m").arg(mp).arg("-f").arg(wav).args(["-l", lang, "-t", &threads.to_string()]).args(extra).args(["-oj", "-pp", "-np", "-of"]).arg(&base);
    let mut r = spawn(c, false, true)?;
    // Kemajuan ditulis ke stderr; stdout dibuang sambil memantau pembatalan.
    let o = r.output.take().unwrap();
    let t = std::thread::spawn(move || BufReader::new(o).lines().map_while(Result::ok).count());
    let start = std::time::Instant::now();
    while r.child.try_wait()?.is_none() {
        if j.cancelled() {
            let _ = r.child.kill();
            let _ = r.child.wait();
            bail!("Dibatalkan");
        }
        let k = start.elapsed().as_secs_f64() / (length.max(1.0) * 0.4 + 5.0);
        j.set(0.3 + 0.7 * (1.0 - (-k).exp()) as f32);
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let _ = t.join();
    let (ok, msg) = r.wait()?;
    if !ok {
        bail!("Transkrip gagal: {}", tail(&msg));
    }
    let json = l.dir.join(format!("{}.json", base.file_name().unwrap().to_string_lossy()));
    let b = std::fs::read(&json).context("Hasil transkrip tidak terbaca")?;
    let _ = std::fs::remove_file(&json);
    Ok(String::from_utf8_lossy(&b).into_owned())
}
/// Suara satu media sebagai WAV 16 kHz untuk didengarkan.
#[cfg(not(target_os = "ios"))]
fn voice(l: &Library, a: &Asset, name: &str) -> Result<std::path::PathBuf> {
    let wav = l.file(&a.key, name);
    let out = tool("ffmpeg")?.args(["-v", "error", "-y", "-f", "s16le", "-ar", "48000", "-ac", "2", "-i"]).arg(l.file(&a.key, "pcm")).args(["-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le"]).arg(&wav).output()?;
    if !out.status.success() {
        bail!("{}", tail(&String::from_utf8_lossy(&out.stderr)));
    }
    Ok(wav)
}

#[cfg(target_os = "ios")]
mod ios_whisper {
    use super::*;
    use std::ffi::{CStr, CString, c_char, c_int, c_void};
    use std::sync::Mutex;

    type CancelCb = extern "C" fn(*mut c_void) -> c_int;
    type ProgressCb = extern "C" fn(*mut c_void, c_int);
    type SegmentCb = extern "C" fn(*mut c_void, i64, i64, *const c_char);

    unsafe extern "C" {
        fn cancut_ios_whisper_run(
            model_path: *const c_char,
            samples: *const f32,
            n_samples: c_int,
            lang: *const c_char,
            max_len: c_int,
            split_on_word: c_int,
            prompt: *const c_char,
            n_threads: c_int,
            cancel_cb: CancelCb,
            progress_cb: ProgressCb,
            seg_cb: SegmentCb,
            cb_ctx: *mut c_void,
            err_buf: *mut c_char,
            err_cap: usize,
        ) -> c_int;
    }

    // Pastikan maksimal hanya 1 model Whisper yang dimuat di RAM 3 GB iPhone dalam satu waktu.
    static WHISPER_LOCK: Mutex<()> = Mutex::new(());

    struct Busy;
    impl Drop for Busy {
        fn drop(&mut self) {
            crate::sistem::busy(false);
        }
    }

    fn cstr(s: &str) -> CString {
        CString::new(s.replace('\0', " ")).unwrap_or_else(|_| CString::new("").unwrap())
    }

    pub(super) fn run(
        lib: &Library,
        samples: &[f32],
        mp: &Path,
        lang: &str,
        max_len: i32,
        split_on_word: bool,
        prompt: Option<&str>,
        j: &Job,
    ) -> Result<Vec<(Ticks, Ticks, String)>> {
        if samples.is_empty() {
            bail!("Klip ini tidak memiliki suara untuk ditranskrip");
        }
        let _guard = WHISPER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        if j.cancelled() {
            bail!("Dibatalkan");
        }
        crate::sistem::busy(true);
        let _busy = Busy;
        // Bebaskan cache frame preview sebelum memuat bobot Whisper (krusial di RAM 3 GB).
        lib.clear_frame_cache();

        struct Ctx<'a> {
            j: &'a Job,
            out: Vec<(Ticks, Ticks, String)>,
        }
        extern "C" fn on_cancel(ctx: *mut c_void) -> c_int {
            let c = unsafe { &*(ctx as *const Ctx<'_>) };
            c.j.cancelled() as c_int
        }
        extern "C" fn on_progress(ctx: *mut c_void, progress: c_int) {
            let c = unsafe { &*(ctx as *const Ctx<'_>) };
            let p = (progress as f32 / 100.0).clamp(0.0, 1.0);
            c.j.set(0.3 + 0.7 * p);
        }
        extern "C" fn on_segment(ctx: *mut c_void, from_ms: i64, to_ms: i64, text: *const c_char) {
            if text.is_null() {
                return;
            }
            let c = unsafe { &mut *(ctx as *mut Ctx<'_>) };
            let raw = unsafe { CStr::from_ptr(text) }.to_string_lossy();
            if let Some(seg) = clean_segment(from_ms, to_ms, &raw) {
                c.out.push(seg);
            }
        }

        let cm = cstr(&mp.to_string_lossy());
        let cl = cstr(lang);
        let cp = prompt.map(cstr);
        let p_ptr = cp.as_ref().map_or(std::ptr::null(), |s| s.as_ptr());
        let n_samples = samples.len().min(c_int::MAX as usize) as c_int;
        let mut ctx = Ctx { j, out: Vec::new() };
        let mut err = [0u8; 512];

        // 2 thread optimal untuk 2 core performa Apple A10 tanpa mengganggu UI.
        let rc = unsafe {
            cancut_ios_whisper_run(
                cm.as_ptr(),
                samples.as_ptr(),
                n_samples,
                cl.as_ptr(),
                max_len as c_int,
                split_on_word as c_int,
                p_ptr,
                2,
                on_cancel,
                on_progress,
                on_segment,
                (&mut ctx as *mut Ctx<'_>).cast(),
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        if rc == 0 || j.cancelled() {
            bail!("Dibatalkan");
        }
        if rc < 0 {
            let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
            let msg = String::from_utf8_lossy(&err[..n]);
            bail!("{}", if msg.trim().is_empty() { "Transkrip Whisper gagal" } else { msg.as_ref() });
        }
        j.set(1.0);
        Ok(ctx.out)
    }

    /// Downsample 48 kHz stereo -> 16 kHz mono f32 (rasio tepat 3:1 dengan filter rata-rata 3-tap).
    pub(super) fn downsample_48k_to_16k(stereo: &[[f32; 2]]) -> Vec<f32> {
        stereo
            .chunks_exact(3)
            .map(|c| {
                let s0 = (c[0][0] + c[0][1]) * 0.5;
                let s1 = (c[1][0] + c[1][1]) * 0.5;
                let s2 = (c[2][0] + c[2][1]) * 0.5;
                (s0 + s1 + s2) / 3.0
            })
            .collect()
    }
}

#[cfg(target_os = "ios")]
pub fn transcribe(lib: &Arc<Library>, a: &Arc<Asset>, id: &str, lang: &str) {
    let (id, lang) = (id.to_string(), lang.to_string());
    lib.job(a, "transcript", format!("Transkrip {}", a.media.name), move |l, a, j| {
        let mp = model(j, &id)?;
        let samples = crate::media_ios::extract_pcm16k_f32(Path::new(&a.media.path), 0.0, 0.0, &j.cancel)?;
        let v = ios_whisper::run(l, &samples, &mp, &lang, 42, true, None, j)?;
        drop(samples);
        std::fs::write(l.file(&a.key, "transcript.json"), serde_json::to_vec(&v)?)?;
        *a.transcript.write().unwrap() = Some(Arc::new(v));
        l.finish(a, "transcript");
        Ok(())
    });
}
#[cfg(target_os = "ios")]
pub fn words(lib: &Arc<Library>, a: &Arc<Asset>, id: &str, lang: &str) {
    let (id, lang) = (id.to_string(), lang.to_string());
    lib.job(a, "words", format!("Mencari kata pengisi di {}", a.media.name), move |l, a, j| {
        let mp = model(j, &id)?;
        let samples = crate::media_ios::extract_pcm16k_f32(Path::new(&a.media.path), 0.0, 0.0, &j.cancel)?;
        let hint = if lang == "id" { "Eee, jadi, em, anu... hmm, ya, ehm, begitu. Um, uh, eee, terus..." } else { "Um, so, uh, like... hmm, you know, er, ah. Umm, uhh, well..." };
        let v = ios_whisper::run(l, &samples, &mp, &lang, 1, true, Some(hint), j)?;
        drop(samples);
        std::fs::write(l.file(&a.key, "words.json"), serde_json::to_vec(&v)?)?;
        *a.words.write().unwrap() = Some(Arc::new(v));
        l.finish(a, "words");
        Ok(())
    });
}
#[cfg(target_os = "ios")]
pub fn lyrics(l: &Arc<Library>, m: &Media, range: (Ticks, Ticks), id: &str, lang: &str, j: &Job) -> Result<Vec<(Ticks, Ticks, String)>> {
    let a = l.asset(m);
    let mp = model(j, id)?;
    l.wait_ready(&a, &j.cancel)?;
    let pcm = a.pcm.read().unwrap().clone().ok_or_else(|| anyhow!("Klip ini tidak punya suara"))?;
    let mut d: Vec<[f32; 2]> = (range.0 / TICKS_PER_SAMPLE..range.1 / TICKS_PER_SAMPLE).map(|i| pcm.get(i)).collect();
    let side = d.iter().step_by(7).map(|v| (v[0] - v[1]).abs()).sum::<f32>() / d.iter().step_by(7).map(|v| v[0].abs() + v[1].abs()).sum::<f32>().max(1e-6);
    if side > 0.05 {
        let v = d.clone();
        crate::sound::process(&mut d, &Sound { vocals: Vocals::Only, ..Default::default() });
        d.iter_mut().zip(v).for_each(|(x, o)| *x = [x[0] + o[0] * 0.15, x[1] + o[1] * 0.15]);
    }
    let samples = ios_whisper::downsample_48k_to_16k(&d);
    drop(d);
    let hint = if lang == "id" { "Lirik lagu:" } else { "Song lyrics:" };
    let v = ios_whisper::run(l, &samples, &mp, lang, 46, true, Some(hint), j)?;
    if v.is_empty() {
        bail!("Tidak ada kata yang terdengar jelas di lagu ini");
    }
    Ok(v)
}

#[cfg(not(target_os = "ios"))]
pub fn transcribe(lib: &Arc<Library>, a: &Arc<Asset>, id: &str, lang: &str) {
    let (id, lang) = (id.to_string(), lang.to_string());
    lib.job(a, "transcript", format!("Transkrip {}", a.media.name), move |l, a, j| {
        let mp = model(j, &id)?;
        l.wait_ready(a, &j.cancel)?;
        let wav = voice(l, a, "speech.wav")?;
        // Potongan pendek per kata supaya enak dibaca sebagai subtitle.
        let r = listen(l, &wav, &mp, &lang, &["-ml", "42", "-sow"], secs(a.media.duration), j);
        let _ = std::fs::remove_file(&wav);
        let v = parse(&r?)?;
        std::fs::write(l.file(&a.key, "transcript.json"), serde_json::to_vec(&v)?)?;
        *a.transcript.write().unwrap() = Some(Arc::new(v));
        // Boleh diulang, misalnya dengan model yang lebih besar.
        l.finish(a, "transcript");
        Ok(())
    });
}

/// Dengarkan kata demi kata, termasuk bunyi ragu seperti "eee" dan "um".
#[cfg(not(target_os = "ios"))]
pub fn words(lib: &Arc<Library>, a: &Arc<Asset>, id: &str, lang: &str) {
    let (id, lang) = (id.to_string(), lang.to_string());
    lib.job(a, "words", format!("Mencari kata pengisi di {}", a.media.name), move |l, a, j| {
        let mp = model(j, &id)?;
        l.wait_ready(a, &j.cancel)?;
        let wav = voice(l, a, "words.wav")?;
        // Contoh kalimat membuat mesin menuliskan bunyi ragu, yang biasanya dilewati.
        let hint = if lang == "id" { "Eee, jadi, em, anu... hmm, ya, ehm, begitu. Um, uh, eee, terus..." } else { "Um, so, uh, like... hmm, you know, er, ah. Umm, uhh, well..." };
        let r = listen(l, &wav, &mp, &lang, &["-ml", "1", "-sow", "--prompt", hint], secs(a.media.duration), j);
        let _ = std::fs::remove_file(&wav);
        let v = parse(&r?)?;
        std::fs::write(l.file(&a.key, "words.json"), serde_json::to_vec(&v)?)?;
        *a.words.write().unwrap() = Some(Arc::new(v));
        l.finish(a, "words");
        Ok(())
    });
}

/// Lirik sebuah lagu: vokalnya ditonjolkan dulu, lalu didengarkan. Waktu dihitung dari awal rentang.
#[cfg(not(target_os = "ios"))]
pub fn lyrics(l: &Arc<Library>, m: &Media, range: (Ticks, Ticks), id: &str, lang: &str, j: &Job) -> Result<Vec<(Ticks, Ticks, String)>> {
    let a = l.asset(m);
    let mp = model(j, id)?;
    l.wait_ready(&a, &j.cancel)?;
    let pcm = a.pcm.read().unwrap().clone().ok_or_else(|| anyhow!("Klip ini tidak punya suara"))?;
    let mut d: Vec<[f32; 2]> = (range.0 / TICKS_PER_SAMPLE..range.1 / TICKS_PER_SAMPLE).map(|i| pcm.get(i)).collect();
    // Hanya lagu stereo yang vokalnya bisa ditonjolkan; rekaman mono didengarkan apa adanya.
    let side = d.iter().step_by(7).map(|v| (v[0] - v[1]).abs()).sum::<f32>() / d.iter().step_by(7).map(|v| v[0].abs() + v[1].abs()).sum::<f32>().max(1e-6);
    if side > 0.05 {
        let v = d.clone();
        crate::sound::process(&mut d, &Sound { vocals: Vocals::Only, ..Default::default() });
        d.iter_mut().zip(v).for_each(|(x, o)| *x = [x[0] + o[0] * 0.15, x[1] + o[1] * 0.15]);
    }
    let (full, wav) = (l.file(&a.key, "lirik48.wav"), l.file(&a.key, "lirik.wav"));
    crate::derive::wav(&full, d.iter().copied(), d.len())?;
    let o = tool("ffmpeg")?.args(["-v", "error", "-y", "-i"]).arg(&full).args(["-ar", "16000", "-ac", "1"]).arg(&wav).output()?;
    let _ = std::fs::remove_file(&full);
    if !o.status.success() {
        bail!("{}", tail(&String::from_utf8_lossy(&o.stderr)));
    }
    let hint = if lang == "id" { "Lirik lagu:" } else { "Song lyrics:" };
    let r = listen(l, &wav, &mp, lang, &["-ml", "46", "-sow", "--prompt", hint], secs(range.1 - range.0), j);
    let _ = std::fs::remove_file(&wav);
    let v: Vec<_> = parse(&r?)?;
    if v.is_empty() {
        bail!("Tidak ada kata yang terdengar jelas di lagu ini");
    }
    Ok(v)
}

fn clean_segment(a: i64, b: i64, raw: &str) -> Option<(Ticks, Ticks, String)> {
    let t = raw.trim();
    // Lirik ditulis di antara not balok; hanya notnya yang dibuang.
    let t = if t.starts_with('♪') { t.trim_matches(|c: char| c == '♪' || c.is_whitespace()) } else { t };
    let noise = t.is_empty() || (t.starts_with(['[', '(', '*']) && t.ends_with([']', ')', '*']));
    (!noise && b > a).then(|| (a * TPS / 1000, b * TPS / 1000, t.to_string()))
}

/// Baca keluaran JSON whisper.cpp; buang penanda bunyi seperti [MUSIC].
pub fn parse(s: &str) -> Result<Vec<(Ticks, Ticks, String)>> {
    let j: serde_json::Value = serde_json::from_str(s)?;
    let items = j["transcription"].as_array().ok_or_else(|| anyhow!("Format transkrip tidak dikenal"))?;
    Ok(items
        .iter()
        .filter_map(|i| clean_segment(i["offsets"]["from"].as_i64()?, i["offsets"]["to"].as_i64()?, i["text"].as_str()?))
        .collect())
}
