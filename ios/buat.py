"""Membuat paket CanCut iOS (.ipa unsigned/ad-hoc siap pasang di TrollStore) pada macOS.
Pemakaian: python3 ios/buat.py [--debug] [--build N]
Hasil: dist/CanCut-iOS-<versi>.ipa"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGET = "aarch64-apple-ios"
MIN_IOS = "15.0"
WHISPER_TAG = "v1.7.6"
WHISPER_URL = f"https://github.com/ggml-org/whisper.cpp/archive/refs/tags/{WHISPER_TAG}.tar.gz"

DEBUG = "--debug" in sys.argv
BUILD = "1"
if "--build" in sys.argv:
    BUILD = sys.argv[sys.argv.index("--build") + 1]

VERSI = re.search(r'^version = "(.+?)"', (ROOT / "Cargo.toml").read_text(encoding="utf8"), re.M)[1]
KERJA = ROOT / "target/ios" / ("debug" if DEBUG else "release")
KERJA.mkdir(parents=True, exist_ok=True)


def run(*cmd, env=None, capture=False):
    print("+", " ".join(str(x) for x in cmd), flush=True)
    r = subprocess.run([str(x) for x in cmd], cwd=ROOT, env=env, text=True, capture_output=capture)
    if r.returncode != 0:
        if capture:
            sys.stderr.write(r.stdout + "\n" + r.stderr + "\n")
        sys.exit(f"Gagal ({r.returncode}): {cmd[0]}")
    return r


def sdk_path() -> str:
    return run("xcrun", "--sdk", "iphoneos", "--show-sdk-path", capture=True).stdout.strip()


def fetch_fonts(dest: Path):
    """Unduh font Roboto (OFL) ringan agar cosmic-text & egui aman di sandbox iOS 15."""
    dest.mkdir(parents=True, exist_ok=True)
    cache = ROOT / "target/ios/fonts"
    cache.mkdir(parents=True, exist_ok=True)
    sources = {
        "Roboto-Regular.ttf": [
            "https://raw.githubusercontent.com/google/fonts/main/ofl/roboto/static/Roboto-Regular.ttf",
            "https://raw.githubusercontent.com/googlefonts/roboto-2/main/src/hinted/Roboto-Regular.ttf",
        ],
        "Roboto-Bold.ttf": [
            "https://raw.githubusercontent.com/google/fonts/main/ofl/roboto/static/Roboto-Bold.ttf",
            "https://raw.githubusercontent.com/googlefonts/roboto-2/main/src/hinted/Roboto-Bold.ttf",
        ],
    }
    for name, urls in sources.items():
        cached = cache / name
        if not cached.exists() or cached.stat().st_size < 10_000:
            ok = False
            for url in urls:
                try:
                    print(f"Mengunduh {name} dari {url} ...", flush=True)
                    data = urllib.request.urlopen(url, timeout=60).read()
                    if len(data) >= 10_000:
                        cached.write_bytes(data)
                        ok = True
                        break
                except Exception as e:
                    print(f"  lewati ({e})", flush=True)
            if not ok:
                print(f"Peringatan: gagal mengunduh {name}, mencoba variable font fallback...", flush=True)
                var_url = "https://raw.githubusercontent.com/google/fonts/main/ofl/roboto/Roboto%5Bwdth%2Cwght%5D.ttf"
                data = urllib.request.urlopen(var_url, timeout=60).read()
                cached.write_bytes(data)
        shutil.copy2(cached, dest / name)


def make_icons(app_dir: Path):
    src = ROOT / "assets/logo.png"
    if not src.exists():
        return
    for size, name in [
        (120, "AppIcon60x60@2x.png"),
        (180, "AppIcon60x60@3x.png"),
        (152, "AppIcon76x76@2x~ipad.png"),
    ]:
        out = app_dir / name
        run("sips", "-z", str(size), str(size), src, "--out", out)


def build_whisper(sdk: str) -> tuple[Path, list[Path]]:
    """Bangun pustaka statis whisper.cpp (CPU + ARM64 NEON + Apple Accelerate, target Apple A10) dengan cache."""
    cache_dir = ROOT / f"target/ios/whisper-{WHISPER_TAG}"
    inc_dir = cache_dir / "include"
    lib_dir = cache_dir / "lib"

    def collect_libs() -> list[Path]:
        if not lib_dir.exists():
            return []
        libs = list(lib_dir.glob("*.a"))
        # Urutkan agar libwhisper.a selalu di depan libggml*.a, dan libggml-base.a paling akhir.
        def rank(p: Path) -> tuple[int, str]:
            n = p.name
            if n == "libwhisper.a":
                return (0, n)
            if n == "libggml.a":
                return (1, n)
            if n == "libggml-base.a":
                return (3, n)
            return (2, n)
        return sorted(libs, key=rank)

    existing = collect_libs()
    if (inc_dir / "whisper.h").exists() and any(p.name == "libwhisper.a" for p in existing):
        print(f"Memakai cache whisper.cpp {WHISPER_TAG}: {[p.name for p in existing]}", flush=True)
        return inc_dir, existing

    work = ROOT / f"target/ios/whisper-work-{WHISPER_TAG}"
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    tgz = work / f"whisper-{WHISPER_TAG}.tar.gz"
    print(f"Mengunduh whisper.cpp {WHISPER_TAG} dari {WHISPER_URL} ...", flush=True)
    tgz.write_bytes(urllib.request.urlopen(WHISPER_URL, timeout=120).read())
    with tarfile.open(tgz, "r:gz") as tf:
        tf.extractall(work)

    src_dirs = [p for p in work.iterdir() if p.is_dir() and (p / "CMakeLists.txt").exists()]
    if not src_dirs:
        sys.exit("Sumber whisper.cpp tidak ditemukan setelah ekstrak")
    src_dir = src_dirs[0]
    # iOS 15.8.8 tidak memiliki simbol `$NEWLAPACK` / `$ILP64` (baru ada di iOS 16.4+).
    # Gunakan API klasik Accelerate (vDSP + cblas_sgemm) yang kompatibel penuh sejak iOS 15.0.
    for cm_rel in ["ggml/src/ggml-cpu/CMakeLists.txt", "ggml/src/ggml-blas/CMakeLists.txt"]:
        cm_path = src_dir / cm_rel
        if cm_path.exists():
            txt = cm_path.read_text(encoding="utf8")
            txt = re.sub(r".*ACCELERATE_NEW_LAPACK.*\n?", "", txt)
            txt = re.sub(r".*ACCELERATE_LAPACK_ILP64.*\n?", "", txt)
            cm_path.write_text(txt, encoding="utf8")

    build_dir = work / "build"

    cmake_bin = shutil.which("cmake") or "/opt/homebrew/bin/cmake"
    # Kunci ke ARMv8.0-A (-mcpu=apple-a10) tanpa Metal/CoreML agar 100% bebas SIGILL & shader error di iPhone 7 Plus.
    a10_flags = f"-arch arm64 -mcpu=apple-a10 -miphoneos-version-min={MIN_IOS} -Wno-deprecated-declarations"
    run(
        cmake_bin,
        "-S", src_dir,
        "-B", build_dir,
        "-DCMAKE_SYSTEM_NAME=iOS",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_DEPLOYMENT_TARGET={MIN_IOS}",
        f"-DCMAKE_OSX_SYSROOT={sdk}",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DBUILD_SHARED_LIBS=OFF",
        "-DWHISPER_BUILD_TESTS=OFF",
        "-DWHISPER_BUILD_EXAMPLES=OFF",
        "-DWHISPER_BUILD_SERVER=OFF",
        "-DGGML_METAL=OFF",
        "-DGGML_COREML=OFF",
        "-DGGML_OPENMP=OFF",
        "-DGGML_NATIVE=OFF",
        "-DGGML_CPU_ALL_VARIANTS=OFF",
        "-DGGML_CPU_ARM_ARCH=armv8-a",
        "-DGGML_ACCELERATE=ON",
        "-DGGML_BLAS=ON",
        "-DGGML_BLAS_VENDOR=Apple",
        f"-DCMAKE_C_FLAGS={a10_flags}",
        f"-DCMAKE_CXX_FLAGS={a10_flags}",
        "-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO",
    )
    jobs = str(os.cpu_count() or 4)
    run(cmake_bin, "--build", build_dir, "--config", "Release", "--target", "whisper", "-j", jobs)

    if cache_dir.exists():
        shutil.rmtree(cache_dir)
    inc_dir.mkdir(parents=True)
    lib_dir.mkdir(parents=True)

    for hdr in [
        src_dir / "include/whisper.h",
        src_dir / "ggml/include/ggml.h",
        src_dir / "ggml/include/ggml-alloc.h",
        src_dir / "ggml/include/ggml-backend.h",
        src_dir / "ggml/include/ggml-cpu.h",
        src_dir / "ggml/include/ggml-opt.h",
    ]:
        if hdr.exists():
            shutil.copy2(hdr, inc_dir / hdr.name)
    if not (inc_dir / "whisper.h").exists():
        sys.exit("Header whisper.h tidak ditemukan")

    found_a = [
        p for p in build_dir.rglob("*.a")
        if p.name == "libwhisper.a" or p.name.startswith("libggml")
    ]
    for a in found_a:
        shutil.copy2(a, lib_dir / a.name)

    shutil.rmtree(work, ignore_errors=True)
    libs = collect_libs()
    if not any(p.name == "libwhisper.a" for p in libs):
        sys.exit("libwhisper.a tidak terbentuk setelah kompilasi CMake")
    print(f"whisper.cpp {WHISPER_TAG} siap: {[(p.name, f'{p.stat().st_size / 1e6:.2f} MB') for p in libs]}", flush=True)
    return inc_dir, libs


def main():
    sdk = sdk_path()
    print(f"iPhoneOS SDK: {sdk}", flush=True)

    # ---------- 1. Kompilasi pustaka statis Rust ----------
    # Catatan: jangan set SDKROOT global agar proc-macro & build.rs host macOS tetap memakai MacOSX SDK.
    env = os.environ.copy()
    env["IPHONEOS_DEPLOYMENT_TARGET"] = MIN_IOS
    env["CFLAGS_aarch64_apple_ios"] = f"-isysroot {sdk} -miphoneos-version-min={MIN_IOS}"
    cargo_cmd = [
        "cargo", "rustc", "--lib", "--crate-type", "staticlib",
        "--target", TARGET,
        "--target-dir", str(ROOT / "target/ios-cargo"),
    ]
    if not DEBUG:
        cargo_cmd.append("--release")
    run(*cargo_cmd, env=env)

    profile = "debug" if DEBUG else "release"
    lib_a = ROOT / "target/ios-cargo" / TARGET / profile / "libcancut.a"
    if not lib_a.exists():
        sys.exit(f"Pustaka statis tidak ditemukan: {lib_a}")

    # ---------- 2. Bangun / muat cache whisper.cpp statis (A10 CPU+Accelerate) ----------
    whisper_inc, whisper_libs = build_whisper(sdk)

    # ---------- 3. Siapkan Payload/CanCut.app ----------
    payload = KERJA / "Payload"
    if payload.exists():
        shutil.rmtree(payload)
    app = payload / "CanCut.app"
    app.mkdir(parents=True)

    # ---------- 4. Kompilasi & tautkan Objective-C + libcancut.a + whisper.cpp ----------
    exe = app / "CanCut"
    frameworks = [
        "Foundation",
        "UIKit",
        "CoreFoundation",
        "CoreGraphics",
        "CoreText",
        "QuartzCore",
        "Metal",
        "IOSurface",
        "CoreImage",
        "CoreAudio",
        "AudioToolbox",
        "AVFoundation",
        "CoreMedia",
        "CoreVideo",
        "VideoToolbox",
        "ImageIO",
        "Photos",
        "PhotosUI",
        "Security",
        "Accelerate",
        "UniformTypeIdentifiers",
        "AuthenticationServices",
    ]
    clang_cmd = [
        "xcrun", "--sdk", "iphoneos", "clang",
        "-arch", "arm64",
        "-isysroot", sdk,
        f"-miphoneos-version-min={MIN_IOS}",
        "-fobjc-arc",
        "-ObjC",
        "-Wall",
        "-O2" if not DEBUG else "-O0",
        "-Wl,-dead_strip",
        "-I", whisper_inc,
        ROOT / "ios/main.m",
        ROOT / "ios/bridge.m",
        ROOT / "ios/media.m",
        ROOT / "ios/export.m",
        ROOT / "ios/net.m",
        ROOT / "ios/whisper_bridge.m",
        lib_a,
        *whisper_libs,
        "-lc++",
        "-lz",
        "-liconv",
        "-o", exe,
    ]
    for fw in frameworks:
        clang_cmd.extend(["-framework", fw])
    run(*clang_cmd, env=env)
    exe.chmod(0o755)

    # ---------- 4. Info.plist, ikon, dan font ----------
    plist_text = (ROOT / "ios/Info.plist").read_text(encoding="utf8")
    plist_text = plist_text.replace("__VERSION__", VERSI).replace("__BUILD__", BUILD)
    plist_out = app / "Info.plist"
    plist_out.write_text(plist_text, encoding="utf8")
    run("plutil", "-lint", plist_out)
    run("plutil", "-convert", "binary1", plist_out)

    make_icons(app)
    fetch_fonts(app / "fonts")

    # ---------- 5. Ad-hoc sign (siap TrollStore) & verifikasi ----------
    run("codesign", "--force", "--sign", "-", "--timestamp=none", app)
    run("codesign", "--verify", "--verbose", app)
    print(run("file", exe, capture=True).stdout.strip(), flush=True)
    # Pastikan tidak ada simbol NEWLAPACK (iOS 16.4+) yang bocor ke binary iOS 15.0+.
    undef = run("nm", "-u", exe, capture=True).stdout
    bad_syms = [l.strip() for l in undef.splitlines() if "NEWLAPACK" in l]
    if bad_syms:
        sys.exit(f"Simbol iOS 16.4+ terdeteksi di binary (tidak kompatibel dengan iOS 15.8.8): {bad_syms[:5]}")
    otool = run("otool", "-l", exe, capture=True).stdout
    for line in otool.splitlines():
        if "minos" in line or "platform" in line:
            print("  " + line.strip(), flush=True)

    # ---------- 6. Kemas .ipa ----------
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    ipa = dist / f"CanCut-iOS-{VERSI}.ipa"
    if ipa.exists():
        ipa.unlink()
    with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for p in sorted(payload.rglob("*")):
            if p.is_file():
                arc = p.relative_to(KERJA).as_posix()
                info = zipfile.ZipInfo.from_file(p, arc)
                info.compress_type = zipfile.ZIP_DEFLATED
                # Pertahankan bit executable untuk binary utama CanCut.
                if p == exe:
                    info.external_attr = (0o100755 << 16)
                z.writestr(info, p.read_bytes())

    sha = hashlib.sha256(ipa.read_bytes()).hexdigest()
    print(f"\nSelesai: {ipa} ({ipa.stat().st_size / 1e6:.1f} MB), sha256={sha}", flush=True)


if __name__ == "__main__":
    main()
