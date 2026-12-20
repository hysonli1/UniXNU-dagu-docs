#!/usr/bin/env python3
"""Build, sign and test DaguDiag v3 — the native SwiftUI dagu diagnostics app.

Products (all written under this directory's build/, nothing else is touched):

    build/tests/CoreTests                 host unit tests (run with --test)
    build/macos/DaguDiag.app              macOS 14+ app (host arch, ad-hoc signed)
    build/macos/manifest.json             macOS CDHash / file hashes
    build/ios/DaguDiag.app                iOS/iPadOS 17+ app (arm64), 4 KiB code pages
    build/ios/DaguDiag.ipa                Payload/DaguDiag.app zipped for install
    build/ios/manifest.json               bundle CDHash, page size, hashes (trust-cache input)

Usage:

    python3 build.py --test                # compile + sign + run Tests/CoreTests.swift
    python3 build.py --target macos        # swiftc (macOS SDK) -> ad-hoc-signed .app
    python3 build.py --target ios          # swiftc -target arm64-apple-ios17.0 -> 4K-signed .app + .ipa
    python3 build.py --target all          # both apps
    python3 build.py --test --target all   # everything

The iOS signature is ad-hoc with 4 KiB pages (the kernel's AMFI / trust-cache requirement on
dagu) and carries exactly two pinned entitlements: com.apple.private.security.no-container (run
outside an app data container) and com.apple.QuartzCore.displayable-context (in-process CAContext
OSD fallback). dagu-install.py injects extra entitlements on install.
After signing, the script reads the CDHash
back out of the Mach-O CodeDirectory, cross-checks it with `codesign --display --verbose=4`,
requires `Page size=4096`, and writes the bundle CDHash to build/ios/manifest.json.

This script never runs git/fastboot/device commands and never writes outside dagu-diag-app/.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
import zipfile
from pathlib import Path

APP_ROOT = Path(__file__).resolve().parent
CORE_DIR = APP_ROOT / "Sources" / "Core"
ENGINES_DIR = APP_ROOT / "Sources" / "Engines"
APP_SRC_DIR = APP_ROOT / "Sources" / "App"
TESTS_DIR = APP_ROOT / "Tests"
RES_DIR = APP_ROOT / "Resources"
VIDEOS_DIR = RES_DIR / "Videos"
BUILD = APP_ROOT / "build"
ENTITLEMENTS = RES_DIR / "DaguDiag.entitlements"

BUNDLE_NAME = "DaguDiag"
BUNDLE_ID = "org.unixnu.dagudiag"
IOS_TARGET = "arm64-apple-ios17.0"
IOS_MIN = "17.0"
MACOS_DEPLOYMENT = "14.0"
PAGE_SIZE = 4096

ENTITLEMENT_KEYS = ("com.apple.private.security.no-container", "com.apple.QuartzCore.displayable-context")

MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 0x2
CPU_TYPE_ARM64 = 0x0100000C
CPU_TYPE_X86_64 = 0x01000007
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CS_SLOT_CODE_DIRECTORY = 0
CS_HASH_SHA256 = 2


class BuildError(SystemExit):
    pass


def die(message: str) -> None:
    raise BuildError("dagu-diag-app: " + message)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def run(command, capture: bool = True) -> subprocess.CompletedProcess:
    command = [str(part) for part in command]
    result = subprocess.run(command, capture_output=capture, text=True)
    if result.returncode != 0:
        output = (result.stdout or "") + (result.stderr or "")
        die("command failed (%d): %s\n%s" % (result.returncode, " ".join(command), output))
    return result


def sdk_path(name: str) -> Path:
    result = subprocess.run(["xcrun", "--sdk", name, "--show-sdk-path"],
                            capture_output=True, text=True)
    path = Path(result.stdout.strip())
    if result.returncode != 0 or not path.is_dir():
        die("no %s SDK (xcrun --sdk %s --show-sdk-path failed): %s"
            % (name, name, result.stderr.strip()))
    return path


def swiftc_path() -> str:
    path = shutil.which("swiftc")
    if not path:
        die("swiftc not found in PATH (install Xcode command line tools)")
    return path


def swiftc_version() -> str:
    result = subprocess.run([swiftc_path(), "--version"], capture_output=True, text=True)
    return (result.stdout + result.stderr).strip().splitlines()[0]


def host_arch() -> str:
    machine = platform.machine()
    if machine not in ("x86_64", "arm64"):
        die("unsupported host architecture: %s" % machine)
    return machine


def macos_target() -> str:
    return "%s-apple-macos%s" % (host_arch(), MACOS_DEPLOYMENT)


def swift_sources(include_app: bool) -> list[Path]:
    """Recursively collect Core sources, plus Engines and App when building the app."""
    core = sorted(CORE_DIR.rglob("*.swift"))
    if not core:
        die("missing Core sources under %s" % CORE_DIR)
    sources = list(core)
    if include_app:
        engines = sorted(ENGINES_DIR.rglob("*.swift"))
        if not engines:
            die("missing Engine sources under %s" % ENGINES_DIR)
        app = sorted(APP_SRC_DIR.rglob("*.swift"))
        if not app:
            die("missing App sources under %s" % APP_SRC_DIR)
        sources.extend(engines)
        sources.extend(app)
    return sources


def compile_swift(target: str, sdk: Path, binary: Path, sources: list[Path],
                  optimize: bool, frameworks: list[str]) -> None:
    binary.parent.mkdir(parents=True, exist_ok=True)
    command = [swiftc_path(), "-swift-version", "5", "-parse-as-library",
               "-O" if optimize else "-Onone", "-target", target, "-sdk", str(sdk),
               "-o", str(binary)]
    command.extend(str(source) for source in sources)
    for framework in frameworks:
        command.extend(["-framework", framework])
    run(command)


def copy_videos(destination: Path) -> list[Path]:
    """Copy the bundled test clips into the app bundle under a `Videos/` subdirectory."""
    if not VIDEOS_DIR.is_dir():
        die("missing video resources under %s" % VIDEOS_DIR)
    sources = sorted(path for path in VIDEOS_DIR.glob("*.mp4") if path.is_file())
    if not sources:
        die("no .mp4 video resources under %s" % VIDEOS_DIR)
    destination.mkdir(parents=True, exist_ok=True)
    copied: list[Path] = []
    for source in sources:
        target = destination / source.name
        shutil.copy2(source, target)
        copied.append(target)
    return copied


def clean_dir(path: Path) -> None:
    resolved = path.resolve()
    build_root = BUILD.resolve()
    if build_root != resolved and build_root not in resolved.parents:
        die("refusing to delete outside build/: %s" % resolved)
    shutil.rmtree(resolved, ignore_errors=True)


def write_plist(path: Path, payload: dict, binary: bool = True) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=True))
    if binary:
        run(["/usr/bin/plutil", "-convert", "binary1", str(path)])
    run(["/usr/bin/plutil", "-lint", str(path)])


def chmod_files(app: Path, executable: Path) -> None:
    for path in sorted(app.rglob("*")):
        if path.is_file():
            os.chmod(path, 0o644)
    os.chmod(executable, 0o755)


def read_entitlements() -> dict:
    try:
        payload = plistlib.loads(ENTITLEMENTS.read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        die("cannot read %s: %s" % (ENTITLEMENTS, error))
    if set(payload) != set(ENTITLEMENT_KEYS):
        die("%s must contain exactly %s" % (ENTITLEMENTS, sorted(ENTITLEMENT_KEYS)))
    if any(payload[key] is not True for key in ENTITLEMENT_KEYS):
        die("every pinned entitlement must be <true/>")
    return payload


# --------------------------------------------------------------------------------------------------
# Info.plist payloads
# --------------------------------------------------------------------------------------------------
def ios_info_plist() -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": BUNDLE_NAME,
        "CFBundleExecutable": BUNDLE_NAME,
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": BUNDLE_NAME,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1",
        "CFBundleVersion": "1",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": IOS_MIN,
        "UIDeviceFamily": [1, 2],
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": True},
        "UIApplicationSupportsIndirectInputEvents": True,
        "UISupportedInterfaceOrientations": [
            "UIInterfaceOrientationPortrait",
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "UISupportedInterfaceOrientations~ipad": [
            "UIInterfaceOrientationPortrait",
            "UIInterfaceOrientationPortraitUpsideDown",
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "NSAppTransportSecurity": {
            "NSAllowsArbitraryLoads": True,
            "NSAllowsLocalNetworking": True,
        },
        "NSLocalNetworkUsageDescription": "DaguDiag reads dagu HWMonitor data from the local diagd on 127.0.0.1:8766.",
        "NSMicrophoneUsageDescription": "DaguDiag 使用麦克风进行 5 秒录音与实时电平（Peak / 底噪）测试。",
        "NSMotionUsageDescription": "DaguDiag 使用 CoreMotion 读取加速度计、陀螺仪、磁力计与设备姿态，用于传感器测试。",
        "NSBluetoothAlwaysUsageDescription": "DaguDiag 使用蓝牙扫描附近的 BLE 外设以测试蓝牙功能。",
    }


def macos_info_plist() -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": BUNDLE_NAME,
        "CFBundleExecutable": BUNDLE_NAME,
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": BUNDLE_NAME,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1",
        "CFBundleVersion": "1",
        "CFBundleSupportedPlatforms": ["MacOSX"],
        "LSMinimumSystemVersion": MACOS_DEPLOYMENT,
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
        "LSApplicationCategoryType": "public.app-category.developer-tools",
        "NSAppTransportSecurity": {
            "NSAllowsArbitraryLoads": True,
            "NSAllowsLocalNetworking": True,
        },
        "NSLocalNetworkUsageDescription": "DaguDiag reads dagu HWMonitor data from the local or LAN diagd.",
        "NSMicrophoneUsageDescription": "DaguDiag 使用麦克风进行 5 秒录音与实时电平（Peak / 底噪）测试。",
        "NSBluetoothAlwaysUsageDescription": "DaguDiag 使用蓝牙扫描附近的 BLE 外设以测试蓝牙功能。",
    }


# --------------------------------------------------------------------------------------------------
# Mach-O CodeDirectory reader (the CDHash comes out of the signed file, not out of a tool)
# --------------------------------------------------------------------------------------------------
def macho_header(data: bytes) -> dict:
    if len(data) < 32 or struct.unpack_from("<I", data, 0)[0] != MH_MAGIC_64:
        die("not a thin 64-bit Mach-O image")
    cputype, subtype, filetype = struct.unpack_from("<III", data, 4)
    return {
        "magic": MH_MAGIC_64,
        "cputype": cputype,
        "subtype": subtype,
        "filetype": filetype,
        "ncmds": struct.unpack_from("<I", data, 16)[0],
    }


def signature_superblob(data: bytes):
    image = macho_header(data)
    offset, link = 32, None
    for _ in range(image["ncmds"]):
        command, size = struct.unpack_from("<II", data, offset)
        if command == LC_CODE_SIGNATURE:
            link = struct.unpack_from("<II", data, offset + 8)
        if size == 0:
            die("malformed Mach-O load command table")
        offset += size
    if link is None:
        die("no LC_CODE_SIGNATURE in the executable")
    data_offset, data_size = link
    if data_offset + data_size > len(data) or data_size < 12:
        die("LC_CODE_SIGNATURE runs past the file")
    magic, length, count = struct.unpack_from(">III", data, data_offset)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE or not 12 <= length <= data_size:
        die("malformed code signature superblob")
    superblob = data[data_offset:data_offset + length]
    blobs = {}
    for index in range(count):
        kind, blob_offset = struct.unpack_from(">II", superblob, 12 + 8 * index)
        blob_size = struct.unpack_from(">I", superblob, blob_offset + 4)[0]
        blobs[kind] = superblob[blob_offset:blob_offset + blob_size]
    return superblob, blobs


def code_directory_info(data: bytes) -> dict:
    _superblob, blobs = signature_superblob(data)
    if CS_SLOT_CODE_DIRECTORY not in blobs:
        die("no CodeDirectory in the signature")
    code_directory = blobs[CS_SLOT_CODE_DIRECTORY]
    if struct.unpack_from(">I", code_directory, 0)[0] != CSMAGIC_CODEDIRECTORY:
        die("unexpected CodeDirectory magic")
    identifier_offset = struct.unpack_from(">I", code_directory, 20)[0]
    limit = struct.unpack_from(">I", code_directory, 32)[0]
    hash_size, hash_type, page_shift = code_directory[36], code_directory[37], code_directory[39]
    identifier = code_directory[identifier_offset:code_directory.index(b"\0", identifier_offset)].decode()
    if hash_type != CS_HASH_SHA256:
        die("CodeDirectory hash type %d is not SHA-256" % hash_type)
    return {
        "version": struct.unpack_from(">I", code_directory, 8)[0],
        "identifier": identifier,
        "page_size": 1 << page_shift,
        "hash_size": hash_size,
        "executable_limit": limit,
        "cdhash": hashlib.sha256(code_directory).digest()[:20].hex(),
        "cdhash_full": hashlib.sha256(code_directory).hexdigest(),
    }


def codesign_display(target: Path) -> str:
    result = subprocess.run(["codesign", "--display", "--verbose=4", str(target)],
                            capture_output=True, text=True)
    if result.returncode != 0:
        die("codesign --display failed for %s:\n%s" % (target, result.stderr))
    return result.stderr


def parse_codesign(display: str) -> dict:
    parsed = {}
    for line in display.strip().splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            parsed.setdefault(key.strip(), value.strip())
    return {
        "cdhash": parsed.get("CDHash"),
        "page_size": int(parsed["Page size"]) if parsed.get("Page size", "").isdigit() else None,
        "identifier": parsed.get("Identifier"),
        "format": parsed.get("Format"),
        "signature": parsed.get("Signature"),
        "raw": display.strip().splitlines(),
    }


def signed_entitlements(target: Path) -> dict:
    result = subprocess.run(["codesign", "--display", "--entitlements", ":-", str(target)],
                            capture_output=True)
    if result.returncode != 0:
        die("codesign --display --entitlements failed for %s" % target)
    if not result.stdout.strip():
        return {}
    try:
        return plistlib.loads(result.stdout)
    except plistlib.InvalidFileException as error:
        die("cannot parse signed entitlements for %s: %s" % (target, error))


def file_inventory(app: Path) -> list[dict]:
    entries = []
    for path in sorted(app.rglob("*")):
        if path.is_file():
            payload = path.read_bytes()
            entries.append({
                "path": path.relative_to(app).as_posix(),
                "bytes": len(payload),
                "sha256": sha256(payload),
            })
    return entries


def write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def print_inventory(app: Path, entries: list[dict]) -> None:
    width = max(len(entry["path"]) for entry in entries) if entries else 1
    for entry in entries:
        print("        %-*s  %8d B  %s" % (width, entry["path"], entry["bytes"], entry["sha256"][:16]))


# --------------------------------------------------------------------------------------------------
# Tests
# --------------------------------------------------------------------------------------------------
def run_tests() -> None:
    print("[test] compiling host tests (macOS SDK, %s)" % macos_target())
    sdk = sdk_path("macosx")
    tests = sorted(TESTS_DIR.glob("*.swift"))
    if not tests:
        die("missing Tests/CoreTests.swift")
    clean_dir(BUILD / "tests")
    test_dir = BUILD / "tests"
    test_dir.mkdir(parents=True, exist_ok=True)
    binary = test_dir / "CoreTests"
    compile_swift(macos_target(), sdk, binary, swift_sources(False) + tests,
                  optimize=False, frameworks=["Foundation", "Combine"])
    # Newly compiled host executables must be ad-hoc signed before they will execute here.
    run(["codesign", "--force", "--sign", "-", str(binary)])
    run(["codesign", "--verify", "--strict", str(binary)])
    print("[test] running %s" % binary.relative_to(APP_ROOT))
    result = subprocess.run([str(binary)], cwd=str(APP_ROOT), text=True)
    if result.returncode != 0:
        die("CoreTests failed with exit code %d" % result.returncode)
    print("[test] PASS (CoreTests)")


# --------------------------------------------------------------------------------------------------
# macOS
# --------------------------------------------------------------------------------------------------
def build_macos() -> dict:
    sdk = sdk_path("macosx")
    target = macos_target()
    work = BUILD / "macos"
    clean_dir(work)
    app = work / "DaguDiag.app"
    resources = app / "Contents" / "Resources"
    executable = app / "Contents" / "MacOS" / BUNDLE_NAME
    work.mkdir(parents=True, exist_ok=True)

    print("[macos] compiling %s (%s)" % (target, swiftc_version()))
    compile_swift(target, sdk, executable,
                  swift_sources(include_app=True), optimize=True,
                  frameworks=["SwiftUI", "AppKit", "Foundation", "Combine", "AVFAudio",
                              "Metal", "MetalKit", "VideoToolbox", "CoreMedia", "CoreVideo",
                              "AVFoundation", "QuartzCore", "UniformTypeIdentifiers",
                              "Network", "CoreBluetooth", "UserNotifications"])
    resources.mkdir(parents=True, exist_ok=True)
    videos = copy_videos(resources / "Videos")
    print("[macos] videos: %d files under Contents/Resources/Videos" % len(videos))
    write_plist(app / "Contents" / "Info.plist", macos_info_plist(), binary=True)
    os.chmod(executable, 0o755)
    run(["codesign", "--force", "--sign", "-", "--identifier", BUNDLE_ID, str(app)])
    run(["codesign", "--verify", "--strict", str(app)])

    data = executable.read_bytes()
    header = macho_header(data)
    expected_cpu = CPU_TYPE_ARM64 if host_arch() == "arm64" else CPU_TYPE_X86_64
    if header["cputype"] != expected_cpu:
        die("macOS executable CPU type 0x%x != expected 0x%x" % (header["cputype"], expected_cpu))
    if header["filetype"] != MH_EXECUTE:
        die("macOS executable is not MH_EXECUTE")
    display = parse_codesign(codesign_display(app))
    if not display["cdhash"] or len(display["cdhash"]) != 40:
        die("codesign printed no usable CDHash for macOS app")
    directory = code_directory_info(data)
    if directory["cdhash"] != display["cdhash"]:
        die("macOS CodeDirectory CDHash %s != codesign CDHash %s"
            % (directory["cdhash"], display["cdhash"]))
    if display["identifier"] != BUNDLE_ID:
        die("macOS identifier %r != %r" % (display["identifier"], BUNDLE_ID))

    files = file_inventory(app)
    manifest = {
        "schema": 1,
        "product": str(app.relative_to(APP_ROOT)),
        "bundle": {"identifier": BUNDLE_ID, "name": BUNDLE_NAME},
        "target": {"triple": target, "sdk": str(sdk), "swiftc": swiftc_version(),
                   "page_size": directory["page_size"]},
        "executable": {
            "path": str(executable.relative_to(APP_ROOT)),
            "bytes": len(data),
            "sha256": sha256(data),
            "cdhash": directory["cdhash"],
            "cdhash_full": directory["cdhash_full"],
            "identifier": directory["identifier"],
            "page_size": directory["page_size"],
            "macho": {"magic": hex(header["magic"]), "cputype": hex(header["cputype"]),
                      "filetype": hex(header["filetype"])},
        },
        "codesign": display,
        "files": files,
    }
    write_json(work / "manifest.json", manifest)
    print("[macos] app:  %s (%d files)" % (app.relative_to(APP_ROOT), len(files)))
    print_inventory(app, files)
    print("[macos] exec: %s, CDHash %s, page size %d"
          % (target, directory["cdhash"], directory["page_size"]))
    print("[macos] manifest: %s" % (work / "manifest.json").relative_to(APP_ROOT))
    return manifest


# --------------------------------------------------------------------------------------------------
# iOS / iPadOS (4 KiB-signed)
# --------------------------------------------------------------------------------------------------
def make_ipa(app: Path, ipa_path: Path) -> None:
    # Already-compressed video containers are stored verbatim: deflating 659 MB of H.264/HEVC
    # costs minutes for ~0 % gain. Everything else keeps the verified DEFLATED path.
    stored_suffixes = {".mp4", ".mov", ".webm", ".mkv"}
    with zipfile.ZipFile(ipa_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for path in sorted(app.rglob("*")):
            if not path.is_file():
                continue
            arcname = "Payload/" + app.name + "/" + path.relative_to(app).as_posix()
            info = zipfile.ZipInfo(arcname, date_time=time.localtime(path.stat().st_mtime)[:6])
            if path.suffix.lower() in stored_suffixes:
                info.compress_type = zipfile.ZIP_STORED
            else:
                info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = (stat.S_IFREG | (path.stat().st_mode & 0o777)) << 16
            archive.writestr(info, path.read_bytes())
    # Verify the IPA actually carries the signed executable and files.
    with zipfile.ZipFile(ipa_path, "r") as archive:
        names = archive.namelist()
        executable_name = "Payload/%s/%s" % (app.name, BUNDLE_NAME)
        if executable_name not in names:
            die("IPA is missing %s" % executable_name)
        if archive.read(executable_name) != (app / BUNDLE_NAME).read_bytes():
            die("IPA executable bytes differ from the signed bundle")
        info = archive.getinfo(executable_name)
        if (info.external_attr >> 16) & 0o111 == 0:
            die("IPA executable is not marked executable")


def build_ios(bundle_videos: bool = False) -> dict:
    sdk = sdk_path("iphoneos")
    work = BUILD / "ios"
    clean_dir(work)
    app = work / "DaguDiag.app"
    executable = app / BUNDLE_NAME
    work.mkdir(parents=True, exist_ok=True)
    app.mkdir(parents=True, exist_ok=True)
    entitlements = read_entitlements()

    print("[ios] compiling %s (%s)" % (IOS_TARGET, swiftc_version()))
    compile_swift(IOS_TARGET, sdk, executable,
                  swift_sources(include_app=True), optimize=True,
                  frameworks=["SwiftUI", "UIKit", "Foundation", "Combine", "AVFAudio",
                              "Metal", "MetalKit", "VideoToolbox", "CoreMedia", "CoreVideo",
                              "AVFoundation", "QuartzCore", "CoreGraphics", "CoreText",
                              "UniformTypeIdentifiers", "Network", "CoreBluetooth", "CoreMotion",
                              "UserNotifications"])
    write_plist(app / "Info.plist", ios_info_plist(), binary=True)
    videos = copy_videos(app / "Videos") if bundle_videos else []
    print("[ios] videos: %d files under Videos/" % len(videos) + ("" if bundle_videos else " (decoupled; sync over Wi-Fi)"))
    chmod_files(app, executable)

    run(["codesign", "--force", "--sign", "-", "--pagesize", str(PAGE_SIZE),
         "--identifier", BUNDLE_ID, "--entitlements", str(ENTITLEMENTS), str(app)])
    run(["codesign", "--verify", "--strict", str(app)])

    data = executable.read_bytes()
    header = macho_header(data)
    if header["cputype"] != CPU_TYPE_ARM64:
        die("iOS executable CPU type 0x%x is not arm64" % header["cputype"])
    if header["filetype"] != MH_EXECUTE:
        die("iOS executable is not MH_EXECUTE")
    directory = code_directory_info(data)
    if directory["identifier"] != BUNDLE_ID:
        die("CodeDirectory identifier %r != %r" % (directory["identifier"], BUNDLE_ID))
    if directory["page_size"] != PAGE_SIZE:
        die("CodeDirectory page size %d != %d" % (directory["page_size"], PAGE_SIZE))

    display = parse_codesign(codesign_display(app))
    if display["cdhash"] != directory["cdhash"]:
        die("codesign CDHash %s != CodeDirectory CDHash %s"
            % (display["cdhash"], directory["cdhash"]))
    if display["page_size"] != PAGE_SIZE:
        die("codesign Page size is %r, not %d (strong 4K check failed)"
            % (display["page_size"], PAGE_SIZE))
    if display["identifier"] != BUNDLE_ID:
        die("codesign Identifier %r != %r" % (display["identifier"], BUNDLE_ID))
    if "arm64" not in (display["format"] or ""):
        die("codesign Format %r is not an arm64 bundle" % display["format"])
    if display["signature"] not in ("adhoc", "adhoc,"):
        die("codesign Signature %r is not adhoc" % display["signature"])

    signed = signed_entitlements(app)
    if signed != entitlements:
        die("signed entitlements %r != %r" % (signed, entitlements))

    # Modes must survive signing.
    if (executable.stat().st_mode & 0o777) != 0o755:
        die("executable mode is not 0755 after signing")
    for name in ("Info.plist",):
        mode = (app / name).stat().st_mode & 0o777
        if mode != 0o644:
            die("%s mode is 0%o, expected 0644" % (name, mode))

    ipa_path = work / "DaguDiag.ipa"
    make_ipa(app, ipa_path)

    files = file_inventory(app)
    manifest = {
        "schema": 1,
        "product": str(app.relative_to(APP_ROOT)),
        "ipa": str(ipa_path.relative_to(APP_ROOT)),
        "bundle": {
            "identifier": BUNDLE_ID,
            "name": BUNDLE_NAME,
            "executable": BUNDLE_NAME,
            "minimum_os": IOS_MIN,
            "device_family": [1, 2],
            "info_plist": {
                "sha256": sha256((app / "Info.plist").read_bytes()),
                "format": "binary1",
            },
        },
        "target": {"triple": IOS_TARGET, "sdk": str(sdk), "swiftc": swiftc_version(),
                   "page_size": PAGE_SIZE},
        "executable": {
            "path": str(executable.relative_to(APP_ROOT)),
            "bytes": len(data),
            "sha256": sha256(data),
            "cdhash": directory["cdhash"],
            "cdhash_full": directory["cdhash_full"],
            "identifier": directory["identifier"],
            "page_size": directory["page_size"],
            "executable_limit": directory["executable_limit"],
            "macho": {"magic": hex(header["magic"]), "cputype": hex(header["cputype"]),
                      "filetype": hex(header["filetype"])},
        },
        "cdhash": directory["cdhash"],
        "entitlements": sorted(signed),
        "codesign": {
            "cdhash": display["cdhash"],
            "page_size": display["page_size"],
            "identifier": display["identifier"],
            "format": display["format"],
            "signature": display["signature"],
            "raw": display["raw"],
        },
        "page_size_check": "Page size=%d verified (codesign --display --verbose=4)" % PAGE_SIZE,
        "ipa_info": {"bytes": ipa_path.stat().st_size, "sha256": sha256(ipa_path.read_bytes())},
        "files": files,
        "next": "trust cache / install consumes cdhash=%s" % directory["cdhash"],
    }
    write_json(work / "manifest.json", manifest)

    print("[ios] app:  %s (%d files)" % (app.relative_to(APP_ROOT), len(files)))
    print_inventory(app, files)
    print("[ios] exec: %s, %s, pages %d, sha256 %s"
          % (IOS_TARGET, directory["identifier"], directory["page_size"], sha256(data)[:16]))
    print("[ios] %s" % manifest["page_size_check"])
    print("[ios] bundle CDHash: %s" % directory["cdhash"])
    print("[ios] ipa:  %s (%d B, sha256 %s)"
          % (ipa_path.relative_to(APP_ROOT), ipa_path.stat().st_size,
             manifest["ipa_info"]["sha256"][:16]))
    print("[ios] manifest: %s" % (work / "manifest.json").relative_to(APP_ROOT))
    return manifest


# --------------------------------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="Build, sign and test DaguDiag (macOS / iOS universal SwiftUI diagnostics app).",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__)
    parser.add_argument("--target", choices=["macos", "ios", "all"],
                        help="build the macOS app, the iOS app, or both")
    parser.add_argument("--bundle-videos", action="store_true", help="Embed 660 MiB videos in iOS IPA.")
    parser.add_argument("--test", action="store_true",
                        help="compile, ad-hoc sign and run Tests/CoreTests.swift")
    args = parser.parse_args()
    if not args.target and not args.test:
        parser.print_help()
        raise SystemExit(2)

    for required in (ENTITLEMENTS,):
        if not required.is_file():
            die("missing resource %s" % required)

    if args.test:
        run_tests()
    if args.target in ("macos", "all"):
        build_macos()
    if args.target in ("ios", "all"):
        build_ios(bundle_videos=args.bundle_videos)


if __name__ == "__main__":
    main()
