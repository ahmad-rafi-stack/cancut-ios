"""Membuat paket CanCut iOS (.ipa unsigned/ad-hoc siap pasang di TrollStore) pada macOS.
Pemakaian: python3 ios/buat.py [--debug] [--build N]
Hasil: dist/CanCut-iOS-<versi>.ipa"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGET = "aarch64-apple-ios"
MIN_IOS = "15.0"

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

    # ---------- 2. Siapkan Payload/CanCut.app ----------
    payload = KERJA / "Payload"
    if payload.exists():
        shutil.rmtree(payload)
    app = payload / "CanCut.app"
    app.mkdir(parents=True)

    # ---------- 3. Kompilasi & tautkan Objective-C + libcancut.a ----------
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
        ROOT / "ios/main.m",
        ROOT / "ios/bridge.m",
        ROOT / "ios/media.m",
        ROOT / "ios/export.m",
        ROOT / "ios/net.m",
        lib_a,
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
