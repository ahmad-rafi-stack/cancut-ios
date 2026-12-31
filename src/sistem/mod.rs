//! Semua yang berbeda antara Windows, Android, dan iOS berada di folder ini.
#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use self::windows::*;
#[cfg(target_os = "android")]
mod android;
#[cfg(target_os = "android")]
pub use self::android::*;
#[cfg(target_os = "ios")]
mod ios;
#[cfg(target_os = "ios")]
pub use self::ios::*;

/// Benar di HP: file dipilih dan disimpan lewat aplikasi, bukan lewat jendela folder.
pub const PONSEL: bool = cfg!(any(target_os = "android", target_os = "ios"));

#[derive(Clone, Debug, PartialEq)]
pub struct VoiceInfo {
    pub id: String,
    pub name: String,
    /// Mis. "id-ID".
    pub language: String,
}
/// Kabar dari sistem yang tiba di luar giliran, misalnya hasil pilih file.
pub enum News {
    /// File yang dipilih; kosong bila dibatalkan.
    Picked(Vec<std::path::PathBuf>),
    /// Jumlah file yang sedang disalin/diunduh dari galeri (0 = selesai).
    PickBusy(usize),
    /// Izin mikrofon baru saja diberikan (atau ditolak).
    Microphone(bool),
    /// Pesan kesalahan.
    Failed(String),
    /// Aplikasi pindah ke latar belakang (`true`) atau kembali ke latar depan (`false`).
    Background(bool),
    /// Sesi audio terputus (telepon/Siri/headset dicabut).
    AudioPause,
    /// Sesi audio pulih setelah interupsi.
    AudioResume,
    /// Peringatan memori rendah dari sistem.
    MemoryWarning,
}
