//! Bagian khusus iOS. Urusan UIKit/Photos/AVFoundation ditangani `ios/bridge.m` lewat C FFI tipis.
use super::{News, VoiceInfo};
use anyhow::{Result, bail};
use eframe::egui;
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::fs::File;
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::Duration;

pub const NAMA: &str = "iOS";
pub const PERANGKAT: &str = "iPhone";
pub const IZIN_MIK: &str = "Periksa izin mikrofon CanCut di Pengaturan iPhone.";

// ---------- Jembatan C FFI ke ios/bridge.m ----------

unsafe extern "C" {
    fn cancut_ios_dirs(buf: *mut c_char, cap: usize) -> usize;
    fn cancut_ios_pick(kind: *const c_char, many: c_int);
    fn cancut_ios_share(path: *const c_char);
    fn cancut_ios_browse(url: *const c_char) -> c_int;
    fn cancut_ios_keyboard(show: c_int);
    fn cancut_ios_copy(text: *const c_char);
    fn cancut_ios_paste() -> *mut c_char;
    fn cancut_ios_busy(on: c_int);
    fn cancut_ios_light_bars(light: c_int);
    fn cancut_ios_fullscreen(on: c_int, wide: c_int);
    fn cancut_ios_log(text: *const c_char);
    fn cancut_ios_alert(text: *const c_char);
    fn cancut_ios_save_to_photos(path: *const c_char, is_video: c_int, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_free(ptr: *mut c_void);
    fn cancut_ios_secret_save(name: *const c_char, value: *const c_char, err_buf: *mut c_char, err_cap: usize) -> c_int;
    fn cancut_ios_secret_load(name: *const c_char, out_val: *mut *mut c_char) -> c_int;
    fn cancut_ios_secret_delete(name: *const c_char, err_buf: *mut c_char, err_cap: usize) -> c_int;
}

static KABAR: Mutex<Vec<(String, String)>> = Mutex::new(vec![]);
static LAYAR: Mutex<Option<egui::Context>> = Mutex::new(None);
static ON_MEM_WARN: Mutex<Option<Box<dyn Fn() + Send + Sync>>> = Mutex::new(None);

/// Dipanggil dari Objective-C (`ios/bridge.m`) untuk mengirim kabar ke Rust.
#[unsafe(no_mangle)]
pub extern "C" fn cancut_ios_kabar(jenis: *const c_char, isi: *const c_char) {
    if jenis.is_null() {
        return;
    }
    let j = unsafe { CStr::from_ptr(jenis) }.to_string_lossy().into_owned();
    let s = if isi.is_null() { String::new() } else { unsafe { CStr::from_ptr(isi) }.to_string_lossy().into_owned() };
    KABAR.lock().unwrap_or_else(|e| e.into_inner()).push((j, s));
    if let Some(c) = &*LAYAR.lock().unwrap_or_else(|e| e.into_inner()) {
        c.request_repaint();
    }
}

/// Dipanggil dari Objective-C saat iOS mengirim `UIApplicationDidReceiveMemoryWarningNotification`.
#[unsafe(no_mangle)]
pub extern "C" fn cancut_ios_memory_warning() {
    log("peringatan memori iOS: membersihkan cache frame");
    if let Some(f) = &*ON_MEM_WARN.lock().unwrap_or_else(|e| e.into_inner()) {
        f();
    }
}

fn bg_state() -> &'static (Mutex<bool>, Condvar) {
    static BG: OnceLock<(Mutex<bool>, Condvar)> = OnceLock::new();
    BG.get_or_init(|| (Mutex::new(false), Condvar::new()))
}

/// Dipanggil sinkron dari `UIApplicationWillResignActive` / `DidEnterBackground` / `WillEnterForeground`.
#[unsafe(no_mangle)]
pub extern "C" fn cancut_ios_set_background(in_bg: c_int) {
    let (m, cv) = bg_state();
    let mut g = m.lock().unwrap_or_else(|e| e.into_inner());
    let now = in_bg != 0;
    if *g != now {
        *g = now;
        cv.notify_all();
    }
}

/// Tahan thread ekspor Metal saat aplikasi berada di latar belakang agar tidak kena kill GPU iOS.
pub fn wait_foreground(cancel: &AtomicBool) -> Result<()> {
    let (m, cv) = bg_state();
    let mut g = m.lock().unwrap_or_else(|e| e.into_inner());
    if !*g {
        return Ok(());
    }
    log("ekspor dijeda sementara karena aplikasi pindah ke latar belakang");
    while *g {
        if cancel.load(Relaxed) {
            bail!("Ekspor dibatalkan");
        }
        let (next, _) = cv.wait_timeout(g, Duration::from_millis(100)).unwrap_or_else(|e| e.into_inner());
        g = next;
    }
    log("ekspor dilanjutkan kembali di latar depan");
    Ok(())
}

pub fn on_memory_warning(f: impl Fn() + Send + Sync + 'static) {
    *ON_MEM_WARN.lock().unwrap() = Some(Box::new(f));
}

pub fn attach(ctx: &egui::Context) {
    *LAYAR.lock().unwrap() = Some(ctx.clone());
}

fn cstr(s: &str) -> CString {
    CString::new(s.replace('\0', " ")).unwrap_or_else(|_| CString::new("").unwrap())
}

/// [documents, caches, tmp, bundle_resources]
fn dirs() -> &'static [PathBuf; 4] {
    static D: OnceLock<[PathBuf; 4]> = OnceLock::new();
    D.get_or_init(|| {
        let mut buf = vec![0u8; 4096];
        let n = unsafe { cancut_ios_dirs(buf.as_mut_ptr().cast(), buf.len()) }.min(buf.len());
        let s = String::from_utf8_lossy(&buf[..n]);
        let mut it = s.lines().map(PathBuf::from);
        let docs = it.next().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| PathBuf::from("."));
        let caches = it.next().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| docs.join("cache"));
        let tmp = it.next().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| caches.join("tmp"));
        let res = it.next().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| docs.clone());
        [docs, caches, tmp, res]
    })
}

pub fn bundle_dir() -> &'static Path {
    &dirs()[3]
}

// ---------- Proses dan file ----------

pub fn read_at(f: &File, b: &mut [u8], at: u64) -> std::io::Result<usize> {
    std::os::unix::fs::FileExt::read_at(f, b, at)
}
pub fn quiet(_: &mut Command) {}
pub fn background(_: &mut Command) {}
pub fn program_file(name: &str) -> String {
    name.to_string()
}
pub fn home() -> Option<PathBuf> {
    None
}
pub fn adopt(_: &Child) {}
pub fn pipe() -> Result<(File, File)> {
    let (r, w) = std::io::pipe()?;
    Ok((File::from(OwnedFd::from(r)), File::from(OwnedFd::from(w))))
}
pub fn free_bytes(dir: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt;
    let p = CString::new(dir.as_os_str().as_bytes()).ok()?;
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    (unsafe { libc::statvfs(p.as_ptr(), &mut s) } == 0).then(|| s.f_bavail as u64 * s.f_frsize as u64)
}

// ---------- Folder ----------

/// Langsung di Documents/ agar `log/crash.log` dan proyek bisa diakses dari aplikasi Files.
pub fn data_dir() -> PathBuf {
    dirs()[0].clone()
}
pub fn cache_dir() -> PathBuf {
    dirs()[1].join("CanCut")
}
/// File keluaran sementara sebelum dipindah ke Photos (Tahap 1C) atau Documents/keluaran.
pub fn video_dir() -> PathBuf {
    dirs()[2].join("keluaran")
}

// ---------- Huruf ----------

pub fn ui_fonts() -> [Option<(Vec<u8>, f32)>; 2] {
    let f = bundle_dir().join("fonts");
    let reg = std::fs::read(f.join("Roboto-Regular.ttf")).ok();
    let bold = std::fs::read(f.join("Roboto-Bold.ttf")).ok();
    [reg.clone().map(|b| (b, 0.0)), bold.or(reg).map(|b| (b, 0.0))]
}

pub fn load_fonts(db: &mut cosmic_text::fontdb::Database) {
    let dir = bundle_dir().join("fonts");
    if dir.is_dir() {
        db.load_fonts_dir(&dir);
    }
    if db.faces().next().is_some() {
        db.set_sans_serif_family("Roboto");
        db.set_serif_family("Roboto");
        db.set_monospace_family("Roboto");
    }
}

pub fn font(name: &str) -> &str {
    match name {
        "Segoe UI" | "Arial" | "Arial Black" | "Impact" | "Calibri" | "Verdana" | "Tahoma" | "Bahnschrift" | "Georgia" | "Times New Roman" | "Cambria" | "Consolas" | "Courier New" => "Roboto",
        n => n,
    }
}

// ---------- File pilihan pengguna ----------

/// `None`: hasilnya menyusul sebagai `News::Picked`.
pub fn pick(_: &str, _: &str, ext: &[&str], many: bool) -> Option<Vec<PathBuf>> {
    let kind = if ext.contains(&"mp4") {
        "media"
    } else if ext.contains(&"png") {
        "foto"
    } else if ext.contains(&"plist") || ext.contains(&"json") {
        "json"
    } else {
        "file"
    };
    let k = cstr(kind);
    unsafe { cancut_ios_pick(k.as_ptr(), many as c_int) };
    None
}
pub fn save_as(name: &str, _: &str, _: &str, _: Option<&Path>) -> Option<PathBuf> {
    let d = video_dir();
    std::fs::create_dir_all(&d).ok()?;
    Some(d.join(name))
}
/// Simpan video/gambar ke Apple Photos (`PHAccessLevelAddOnly`), lalu simpan salinan terakhir di cache
/// agar tombol "Buka / Bagikan" tetap bekerja. File non-media (SRT/TXT/proyek) ditaruh di Documents/keluaran.
pub fn publish(p: &Path) -> Result<String> {
    let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let is_video = matches!(ext.as_str(), "mp4" | "mov" | "m4v");
    let is_image = matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "heic" | "webp");
    if is_video || is_image {
        let cp = cstr(&p.to_string_lossy());
        let mut err = [0u8; 512];
        let ok = unsafe { cancut_ios_save_to_photos(cp.as_ptr(), is_video as c_int, err.as_mut_ptr().cast(), err.len()) };
        if ok == 0 {
            let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
            let msg = String::from_utf8_lossy(&err[..n]);
            bail!("{}", if msg.trim().is_empty() { "Gagal menyimpan ke Apple Photos" } else { msg.as_ref() });
        }
        // Simpan satu hasil terakhir di Caches/CanCut/hasil untuk tombol Bagikan/Buka.
        let dir = cache_dir().join("hasil");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir)?;
        let dst = dir.join(p.file_name().unwrap_or_default());
        if p != dst {
            if std::fs::rename(p, &dst).is_err() {
                std::fs::copy(p, &dst)?;
                let _ = std::fs::remove_file(p);
            }
        }
        return Ok(dst.to_string_lossy().into_owned());
    }
    let dir = data_dir().join("keluaran");
    std::fs::create_dir_all(&dir)?;
    let name = p.file_name().unwrap_or_default();
    let dst = dir.join(name);
    if p != dst {
        if std::fs::rename(p, &dst).is_err() {
            std::fs::copy(p, &dst)?;
            let _ = std::fs::remove_file(p);
        }
    }
    Ok(dst.to_string_lossy().into_owned())
}
pub fn reveal(p: &str) {
    share(p, "");
}
pub fn share(p: &str, _app: &str) {
    let s = cstr(p);
    unsafe { cancut_ios_share(s.as_ptr()) };
}
pub fn browse(url: &str) -> Result<()> {
    let u = cstr(url);
    if unsafe { cancut_ios_browse(u.as_ptr()) } != 0 {
        Ok(())
    } else {
        bail!("Browser tidak bisa dibuka")
    }
}
/// Salin teks langsung ke `UIPasteboard` (dipakai sebelum `browse` agar kode login pasti sudah tersalin).
pub fn copy_text(text: &str) {
    let s = cstr(text);
    unsafe { cancut_ios_copy(s.as_ptr()) };
}
/// Ambil teks dari `UIPasteboard` untuk tombol Tempel cepat di iOS.
pub fn paste_text() -> Option<String> {
    let ptr = unsafe { cancut_ios_paste() };
    if ptr.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { cancut_ios_free(ptr.cast()) };
    (!s.is_empty()).then_some(s)
}
pub fn news() -> Vec<News> {
    let mut k = KABAR.lock().unwrap_or_else(|e| e.into_inner());
    let mut out = vec![];
    k.retain(|(j, s)| {
        out.push(match j.as_str() {
            "terpilih" => News::Picked(s.lines().filter(|l| !l.is_empty()).map(PathBuf::from).collect()),
            "impor-mulai" => News::PickBusy(s.parse().unwrap_or(1).max(1)),
            "impor-selesai" => News::PickBusy(0),
            "mikrofon" => News::Microphone(s == "1"),
            "gagal" => News::Failed(s.clone()),
            "latar" => News::Background(s == "1"),
            "jeda-audio" => News::AudioPause,
            "audio-pulih" => News::AudioResume,
            "memori" => News::MemoryWarning,
            _ => return true,
        });
        false
    });
    out
}
pub fn microphone() -> bool {
    KABAR.lock().unwrap().push(("gagal".into(), "Rekam suara belum diaktifkan di iOS Tahap 1.".into()));
    false
}
pub fn busy(on: bool) {
    static N: Mutex<i32> = Mutex::new(0);
    let mut n = N.lock().unwrap();
    *n = (*n + if on { 1 } else { -1 }).max(0);
    if *n == on as i32 {
        unsafe { cancut_ios_busy(on as c_int) };
    }
}
pub fn light_bars(on: bool) {
    unsafe { cancut_ios_light_bars(on as c_int) };
}
pub fn fullscreen(on: bool, wide: bool) {
    unsafe { cancut_ios_fullscreen(on as c_int, (on && wide) as c_int) };
}

// ---------- Papan ketik dan tepi layar ----------

#[derive(Default)]
pub struct Keyboard {
    shown: bool,
    dismissed: Option<egui::Id>,
    edges: Option<[f32; 4]>,
}
impl Keyboard {
    /// Masukkan ketikan dan ukuran tepi layar/papan ketik dari UIKit ke masukan egui.
    pub fn feed(&mut self, ctx: &egui::Context, raw: &mut egui::RawInput) {
        let events: Vec<(String, String)> = {
            let mut k = KABAR.lock().unwrap();
            let (a, b) = std::mem::take(&mut *k).into_iter().partition(|x| matches!(x.0.as_str(), "ketik" | "hapus" | "masuk" | "tepi" | "tutup-papan"));
            *k = b;
            a
        };
        let key = |k: egui::Key| [true, false].map(|pressed| egui::Event::Key { key: k, physical_key: None, pressed, repeat: false, modifiers: Default::default() });
        for (j, s) in events {
            match j.as_str() {
                "ketik" => raw.events.push(egui::Event::Text(s)),
                "hapus" => (0..s.parse().unwrap_or(1)).for_each(|_| raw.events.extend(key(egui::Key::Backspace))),
                "masuk" => raw.events.extend(key(egui::Key::Enter)),
                "tutup-papan" => {
                    self.shown = false;
                    let focused = ctx.memory(|m| m.focused());
                    self.dismissed = focused;
                    if let Some(id) = focused {
                        ctx.memory_mut(|m| m.surrender_focus(id));
                    }
                }
                _ => {
                    let v: Vec<f32> = s.split(',').filter_map(|v| v.parse().ok()).collect();
                    if let Ok(v) = <[f32; 4]>::try_from(v) {
                        self.edges = Some(v);
                    }
                }
            }
        }
        // Nilai `edges` dari UIKit sudah dalam satuan points (UIEdgeInsets / CGRect).
        if let Some([l, t, r, b]) = self.edges {
            let base = raw.safe_area_insets.map(|s| s.0).unwrap_or(egui::epaint::MarginF32::ZERO);
            raw.safe_area_insets = Some(egui::SafeAreaInsets(egui::epaint::MarginF32 {
                left: base.left.max(l),
                right: base.right.max(r),
                top: base.top.max(t),
                bottom: base.bottom.max(b),
            }));
        }
    }
    /// Tampilkan papan ketik iOS selama ada kolom teks egui yang aktif, dan tutup segera saat fokus hilang.
    pub fn follow(&mut self, ctx: &egui::Context) {
        let want = ctx.egui_wants_keyboard_input();
        let focused = ctx.memory(|m| m.focused());
        if !want {
            self.dismissed = None;
            if self.shown {
                unsafe { cancut_ios_keyboard(0) };
                self.shown = false;
            }
        } else {
            let tapped_in_focus = ctx.input(|i| i.pointer.any_released())
                && focused
                    .and_then(|id| ctx.read_response(id))
                    .is_some_and(|r| ctx.input(|i| i.pointer.latest_pos()).is_some_and(|p| r.rect.contains(p)));
            if tapped_in_focus {
                self.dismissed = None;
            }
            if (!self.shown && self.dismissed != focused) || (tapped_in_focus && !self.shown) {
                unsafe { cancut_ios_keyboard(1) };
                self.shown = true;
            }
        }
        for c in ctx.output(|o| o.commands.clone()) {
            if let egui::OutputCommand::CopyText(t) = c {
                let s = cstr(&t);
                unsafe { cancut_ios_copy(s.as_ptr()) };
            }
        }
    }
}

// ---------- Rahasia (Keychain + Fallback Brankas Privat), Suara, Pembaruan ----------

pub fn secret_save(name: &str, value: &str) -> Result<()> {
    static LOGGED_FALLBACK: AtomicBool = AtomicBool::new(false);
    let (cn, cv) = (cstr(name), cstr(value));
    let mut err = [0u8; 512];
    let rc = unsafe { cancut_ios_secret_save(cn.as_ptr(), cv.as_ptr(), err.as_mut_ptr().cast(), err.len()) };
    if rc == 0 {
        let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
        let msg = String::from_utf8_lossy(&err[..n]);
        bail!("{}", if msg.trim().is_empty() { "Gagal menyimpan ke brankas iOS" } else { msg.as_ref() });
    }
    if rc == 2 && !LOGGED_FALLBACK.swap(true, Relaxed) {
        let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
        let code = String::from_utf8_lossy(&err[..n]);
        log(&format!("Keychain iOS tidak tersedia (OSStatus {code}); memakai brankas privat terenkripsi."));
    }
    Ok(())
}
pub fn secret_load(name: &str) -> Option<String> {
    let cn = cstr(name);
    let mut ptr: *mut c_char = std::ptr::null_mut();
    let ok = unsafe { cancut_ios_secret_load(cn.as_ptr(), &mut ptr) };
    if ok == 0 || ptr.is_null() {
        return None;
    }
    let val = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { cancut_ios_free(ptr.cast()) };
    Some(val)
}
pub fn secret_delete(name: &str) -> Result<()> {
    let cn = cstr(name);
    let mut err = [0u8; 512];
    let ok = unsafe { cancut_ios_secret_delete(cn.as_ptr(), err.as_mut_ptr().cast(), err.len()) };
    if ok == 0 {
        let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
        let msg = String::from_utf8_lossy(&err[..n]);
        bail!("{}", if msg.trim().is_empty() { "Gagal menghapus dari brankas iOS" } else { msg.as_ref() });
    }
    Ok(())
}

pub fn voices() -> Vec<VoiceInfo> {
    vec![]
}
pub fn speak(_: &Path, _: &str, _: &str, _: f32) -> Result<()> {
    bail!("Teks ke suara belum tersedia di iOS Tahap 1")
}

pub fn install(_: &Path) -> Result<bool> {
    bail!("Pembaruan otomatis dinonaktifkan di iOS. Pasang versi baru lewat TrollStore.")
}
pub fn install_on_exit(_: &Path) -> Result<()> {
    Ok(())
}

// ---------- Logging & Pintu masuk ----------

pub fn log(s: &str) {
    crate::catatan::catat(s);
    let c = cstr(s);
    unsafe { cancut_ios_log(c.as_ptr()) };
}

/// Dipanggil dari `ios/main.m`. Menjalankan `eframe::run_native` yang memanggil `UIApplicationMain` via `winit`.
#[unsafe(no_mangle)]
pub extern "C" fn cancut_ios_main() {
    unsafe { libc::signal(libc::SIGPIPE, libc::SIG_IGN) };
    let data = crate::store::data_dir();
    let _ = std::fs::create_dir_all(&data);
    crate::catatan::pasang(&data);
    log("CanCut iOS mulai");

    let r = (|| -> Result<()> {
        let mut native = eframe::NativeOptions::default();
        crate::compositor::fit_window(&mut native);
        let o = crate::ui::Options::default();
        eframe::run_native("CanCut", native, Box::new(|cc| Ok(Box::new(crate::ui::App::new(cc, o)?)))).map_err(|e| anyhow::anyhow!("{e}"))
    })();
    if let Err(e) = r {
        let msg = format!("CanCut tidak bisa dibuka.\n{e:#}");
        log(&msg);
        let c = cstr(&msg);
        unsafe { cancut_ios_alert(c.as_ptr()) };
    }
}
