//! Client HTTP native iOS berbasis `NSURLSession` (`ios/net.m`).
//! Dipakai oleh `akun.rs`, `awan.rs`, serta dirancang agar dapat dipakai ulang untuk
//! mengunduh model `whisper.cpp` di Tahap 2C — tanpa dependensi `ureq`/`aws-lc`/`ring`.
#![cfg(target_os = "ios")]

use crate::akun::escape;
use crate::update::VERSION;
use anyhow::{Result, anyhow, bail};
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::Duration;

type CancelCb = extern "C" fn(*mut c_void) -> c_int;
type ProgressCb = extern "C" fn(*mut c_void, u64);
type StatusCb = extern "C" fn(*mut c_void, c_int, *const c_char) -> c_int;
type ChunkCb = extern "C" fn(*mut c_void, *const u8, usize) -> c_int;

unsafe extern "C" {
    fn cancut_ios_net_free(ptr: *mut c_void);
    fn cancut_ios_http_request(
        method: *const c_char,
        url: *const c_char,
        headers: *const c_char,
        user_agent: *const c_char,
        body: *const u8,
        body_len: usize,
        timeout_secs: u32,
        max_bytes: usize,
        follow_redirects: c_int,
        cancel_cb: Option<CancelCb>,
        cb_ctx: *mut c_void,
        out_status: *mut c_int,
        out_headers: *mut *mut c_char,
        out_body: *mut *mut u8,
        out_body_len: *mut usize,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> c_int;
    fn cancut_ios_http_upload_slice(
        url: *const c_char,
        headers: *const c_char,
        user_agent: *const c_char,
        file_path: *const c_char,
        offset: u64,
        slice_len: u64,
        timeout_secs: u32,
        cancel_cb: Option<CancelCb>,
        progress_cb: Option<ProgressCb>,
        cb_ctx: *mut c_void,
        out_status: *mut c_int,
        out_headers: *mut *mut c_char,
        out_body: *mut *mut u8,
        out_body_len: *mut usize,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> c_int;
    fn cancut_ios_http_download(
        url: *const c_char,
        headers: *const c_char,
        user_agent: *const c_char,
        timeout_secs: u32,
        follow_redirects: c_int,
        cancel_cb: Option<CancelCb>,
        status_cb: Option<StatusCb>,
        chunk_cb: Option<ChunkCb>,
        cb_ctx: *mut c_void,
        out_status: *mut c_int,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> c_int;
    fn cancut_ios_random_bytes(buf: *mut u8, len: usize) -> c_int;
    fn cancut_ios_web_auth(
        url: *const c_char,
        scheme: *const c_char,
        cancel_cb: Option<CancelCb>,
        cb_ctx: *mut c_void,
        out_callback_url: *mut *mut c_char,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> c_int;
}

pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        let want = name.to_ascii_lowercase();
        self.headers.iter().find(|(k, _)| *k == want).map(|(_, v)| v.as_str())
    }
}

fn cstr(s: &str) -> CString {
    CString::new(s.replace('\0', " ")).unwrap_or_else(|_| CString::new("").unwrap())
}

fn cpath(p: &Path) -> Result<CString> {
    CString::new(p.as_os_str().as_bytes()).map_err(|_| anyhow!("Lokasi file tidak valid"))
}

fn ua() -> CString {
    cstr(&format!("CanCut/{VERSION}"))
}

fn join_headers(headers: &[(&str, &str)]) -> CString {
    let mut s = String::new();
    for (k, v) in headers {
        s.push_str(k);
        s.push_str(": ");
        s.push_str(v);
        s.push('\n');
    }
    cstr(&s)
}

fn parse_headers(raw: &str) -> Vec<(String, String)> {
    raw.lines()
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
        .collect()
}

fn err_text(buf: &[u8]) -> String {
    let n = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    let s = String::from_utf8_lossy(&buf[..n]).trim().to_string();
    if s.is_empty() { "Sambungan jaringan gagal".into() } else { s }
}

unsafe fn take_response(status: c_int, hdr_ptr: *mut c_char, body_ptr: *mut u8, body_len: usize) -> Response {
    let headers = if !hdr_ptr.is_null() {
        let s = unsafe { CStr::from_ptr(hdr_ptr) }.to_string_lossy().into_owned();
        unsafe { cancut_ios_net_free(hdr_ptr.cast()) };
        parse_headers(&s)
    } else {
        vec![]
    };
    let body = if !body_ptr.is_null() && body_len > 0 {
        let v = unsafe { std::slice::from_raw_parts(body_ptr, body_len) }.to_vec();
        unsafe { cancut_ios_net_free(body_ptr.cast()) };
        v
    } else {
        if !body_ptr.is_null() {
            unsafe { cancut_ios_net_free(body_ptr.cast()) };
        }
        vec![]
    };
    Response { status: status.clamp(0, u16::MAX as c_int) as u16, headers, body }
}

/// Kirim permintaan HTTP umum dengan batas respons `max_bytes`.
pub fn request(
    method: &str,
    url: &str,
    headers: &[(&str, &str)],
    body: Option<&[u8]>,
    timeout: Duration,
    max_bytes: usize,
    follow_redirects: bool,
    stop: Option<&dyn Fn() -> bool>,
) -> Result<Response> {
    fn run<S: Fn() -> bool>(
        method: &str,
        url: &str,
        headers: &[(&str, &str)],
        body: Option<&[u8]>,
        timeout: Duration,
        max_bytes: usize,
        follow_redirects: bool,
        has_stop: bool,
        mut stop: S,
    ) -> Result<Response> {
        extern "C" fn on_cancel<S: Fn() -> bool>(ctx: *mut c_void) -> c_int {
            let f = unsafe { &*(ctx as *const S) };
            f() as c_int
        }
        let (cm, cu, ch, cua) = (cstr(method), cstr(url), join_headers(headers), ua());
        let (b_ptr, b_len) = body.map_or((std::ptr::null(), 0), |b| (b.as_ptr(), b.len()));
        let (mut status, mut hdr_ptr, mut body_ptr, mut body_len) = (0, std::ptr::null_mut(), std::ptr::null_mut(), 0);
        let mut err = [0u8; 512];
        let ok = unsafe {
            cancut_ios_http_request(
                cm.as_ptr(),
                cu.as_ptr(),
                ch.as_ptr(),
                cua.as_ptr(),
                b_ptr,
                b_len,
                timeout.as_secs().clamp(1, u32::MAX as u64) as u32,
                max_bytes,
                follow_redirects as c_int,
                has_stop.then_some(on_cancel::<S> as CancelCb),
                (&mut stop as *mut S).cast(),
                &mut status,
                &mut hdr_ptr,
                &mut body_ptr,
                &mut body_len,
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        if ok == 0 {
            if !hdr_ptr.is_null() {
                unsafe { cancut_ios_net_free(hdr_ptr.cast()) };
            }
            if !body_ptr.is_null() {
                unsafe { cancut_ios_net_free(body_ptr.cast()) };
            }
            bail!("{}", err_text(&err));
        }
        Ok(unsafe { take_response(status, hdr_ptr, body_ptr, body_len) })
    }
    run(method, url, headers, body, timeout, max_bytes, follow_redirects, stop.is_some(), || stop.is_some_and(|f| f()))
}

/// Kirim `POST application/x-www-form-urlencoded` (dipakai OAuth Device Flow & refresh token).
pub fn post_form(url: &str, fields: &[(&str, &str)], timeout: Duration) -> Result<Response> {
    let body: String = fields
        .iter()
        .enumerate()
        .map(|(i, (k, v))| format!("{}{}={}", if i == 0 { "" } else { "&" }, escape(k), escape(v)))
        .collect();
    request(
        "POST",
        url,
        &[("Content-Type", "application/x-www-form-urlencoded")],
        Some(body.as_bytes()),
        timeout,
        1 << 20,
        false,
        None,
    )
}

/// Unggah potongan file `(offset, len)` secara hemat RAM via `PUT` (tanpa auto-redirect `308`).
pub fn upload_file_slice(
    url: &str,
    path: &Path,
    offset: u64,
    len: u64,
    headers: &[(&str, &str)],
    timeout: Duration,
    stop: &dyn Fn() -> bool,
    on_sent: &mut dyn FnMut(u64),
) -> Result<Response> {
    struct Ctx<S, P> {
        stop: S,
        on_sent: P,
    }
    fn run<S: Fn() -> bool, P: FnMut(u64)>(
        url: &str,
        path: &Path,
        offset: u64,
        len: u64,
        headers: &[(&str, &str)],
        timeout: Duration,
        stop: S,
        on_sent: P,
    ) -> Result<Response> {
        extern "C" fn on_cancel<S: Fn() -> bool, P>(ctx: *mut c_void) -> c_int {
            let c = unsafe { &*(ctx as *const Ctx<S, P>) };
            (c.stop)() as c_int
        }
        extern "C" fn on_progress<S, P: FnMut(u64)>(ctx: *mut c_void, sent: u64) {
            let c = unsafe { &mut *(ctx as *mut Ctx<S, P>) };
            (c.on_sent)(sent);
        }

        let mut ctx = Ctx { stop, on_sent };
        let (cu, ch, cua, cp) = (cstr(url), join_headers(headers), ua(), cpath(path)?);
        let (mut status, mut hdr_ptr, mut body_ptr, mut body_len) = (0, std::ptr::null_mut(), std::ptr::null_mut(), 0);
        let mut err = [0u8; 512];
        let ok = unsafe {
            cancut_ios_http_upload_slice(
                cu.as_ptr(),
                ch.as_ptr(),
                cua.as_ptr(),
                cp.as_ptr(),
                offset,
                len,
                timeout.as_secs().clamp(1, u32::MAX as u64) as u32,
                Some(on_cancel::<S, P>),
                Some(on_progress::<S, P>),
                (&mut ctx as *mut Ctx<S, P>).cast(),
                &mut status,
                &mut hdr_ptr,
                &mut body_ptr,
                &mut body_len,
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        if ok == 0 {
            if !hdr_ptr.is_null() {
                unsafe { cancut_ios_net_free(hdr_ptr.cast()) };
            }
            if !body_ptr.is_null() {
                unsafe { cancut_ios_net_free(body_ptr.cast()) };
            }
            bail!("{}", err_text(&err));
        }
        Ok(unsafe { take_response(status, hdr_ptr, body_ptr, body_len) })
    }
    run(url, path, offset, len, headers, timeout, stop, on_sent)
}

/// Hasil unduhan streaming.
pub enum StreamOutcome {
    /// Unduhan selesai normal sampai EOF.
    Done(u16),
    /// Dihentikan oleh callback (`on_status` / `on_chunk` mengembalikan `false` atau `stop()` aktif).
    Stopped(u16),
}

/// Unduh streaming langsung lewat callback chunk (RAM konstan, cocok untuk Drive & model `whisper.cpp`).
pub fn download_stream(
    url: &str,
    headers: &[(&str, &str)],
    timeout: Duration,
    follow_redirects: bool,
    stop: &dyn Fn() -> bool,
    on_status: &mut dyn FnMut(u16, &[(String, String)]) -> bool,
    on_chunk: &mut dyn FnMut(&[u8]) -> bool,
) -> Result<StreamOutcome> {
    struct Ctx<S, H, C> {
        stop: S,
        on_status: H,
        on_chunk: C,
    }
    fn run<S: Fn() -> bool, H: FnMut(u16, &[(String, String)]) -> bool, C: FnMut(&[u8]) -> bool>(
        url: &str,
        headers: &[(&str, &str)],
        timeout: Duration,
        follow_redirects: bool,
        stop: S,
        on_status: H,
        on_chunk: C,
    ) -> Result<StreamOutcome> {
        extern "C" fn cb_cancel<S: Fn() -> bool, H, C>(ctx: *mut c_void) -> c_int {
            let c = unsafe { &*(ctx as *const Ctx<S, H, C>) };
            (c.stop)() as c_int
        }
        extern "C" fn cb_status<S, H: FnMut(u16, &[(String, String)]) -> bool, C>(ctx: *mut c_void, status: c_int, headers: *const c_char) -> c_int {
            let c = unsafe { &mut *(ctx as *mut Ctx<S, H, C>) };
            let parsed = if headers.is_null() {
                vec![]
            } else {
                parse_headers(&unsafe { CStr::from_ptr(headers) }.to_string_lossy())
            };
            (c.on_status)(status.clamp(0, u16::MAX as c_int) as u16, &parsed) as c_int
        }
        extern "C" fn cb_chunk<S: Fn() -> bool, H, C: FnMut(&[u8]) -> bool>(ctx: *mut c_void, data: *const u8, len: usize) -> c_int {
            let c = unsafe { &mut *(ctx as *mut Ctx<S, H, C>) };
            if (c.stop)() {
                return 0;
            }
            let slice = unsafe { std::slice::from_raw_parts(data, len) };
            (c.on_chunk)(slice) as c_int
        }

        let mut ctx = Ctx { stop, on_status, on_chunk };
        let (cu, ch, cua) = (cstr(url), join_headers(headers), ua());
        let mut status: c_int = 0;
        let mut err = [0u8; 512];
        let rc = unsafe {
            cancut_ios_http_download(
                cu.as_ptr(),
                ch.as_ptr(),
                cua.as_ptr(),
                timeout.as_secs().clamp(1, u32::MAX as u64) as u32,
                follow_redirects as c_int,
                Some(cb_cancel::<S, H, C>),
                Some(cb_status::<S, H, C>),
                Some(cb_chunk::<S, H, C>),
                (&mut ctx as *mut Ctx<S, H, C>).cast(),
                &mut status,
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        let st = status.clamp(0, u16::MAX as c_int) as u16;
        match rc {
            1 => Ok(StreamOutcome::Done(st)),
            2 => Ok(StreamOutcome::Stopped(st)),
            _ => bail!("{}", err_text(&err)),
        }
    }
    run(url, headers, timeout, follow_redirects, stop, on_status, on_chunk)
}

/// Isi buffer dengan byte acak kriptografis (`SecRandomCopyBytes` bawaan iOS).
pub fn random_bytes(buf: &mut [u8]) -> Result<()> {
    if unsafe { cancut_ios_random_bytes(buf.as_mut_ptr(), buf.len()) } == 0 {
        bail!("Angka acak tidak tersedia");
    }
    Ok(())
}

/// Jalankan `ASWebAuthenticationSession` untuk OAuth PKCE native iOS dan kembalikan URL callback-nya.
pub fn web_auth(url: &str, scheme: &str, stop: &dyn Fn() -> bool) -> Result<String> {
    fn run<S: Fn() -> bool>(url: &str, scheme: &str, mut stop: S) -> Result<String> {
        extern "C" fn on_cancel<S: Fn() -> bool>(ctx: *mut c_void) -> c_int {
            let f = unsafe { &*(ctx as *const S) };
            f() as c_int
        }
        let (cu, cs) = (cstr(url), cstr(scheme));
        let mut out_ptr: *mut c_char = std::ptr::null_mut();
        let mut err = [0u8; 512];
        let ok = unsafe {
            cancut_ios_web_auth(
                cu.as_ptr(),
                cs.as_ptr(),
                Some(on_cancel::<S>),
                (&mut stop as *mut S).cast(),
                &mut out_ptr,
                err.as_mut_ptr().cast(),
                err.len(),
            )
        };
        if ok == 0 || out_ptr.is_null() {
            if !out_ptr.is_null() {
                unsafe { cancut_ios_net_free(out_ptr.cast()) };
            }
            bail!("{}", err_text(&err));
        }
        let cb = unsafe { CStr::from_ptr(out_ptr) }.to_string_lossy().into_owned();
        unsafe { cancut_ios_net_free(out_ptr.cast()) };
        Ok(cb)
    }
    run(url, scheme, stop)
}
