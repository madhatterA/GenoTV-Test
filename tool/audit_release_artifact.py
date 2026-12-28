#!/usr/bin/env python3
"""Audit a CI package before it is uploaded as a GenoTV Actions artifact."""

from __future__ import annotations

import argparse
import hashlib
import http.client
import io
import json
import os
import pathlib
import posixpath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
import zlib
from collections.abc import Iterator
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen

import plistlib


PATH_MARKERS = (b"/Users/", b"/home/runner/", b"/_work/", b"C:\\Users\\")
PEM_PRIVATE_KEY_MARKER = re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----")
# Bundled Mbed TLS binaries use standalone, NUL-terminated PEM parser/writer strings.
# A header followed by any key body is still a finding, regardless of the binary name.
MBEDTLS_PEM_LITERAL_END = re.compile(rb"(?:\r?\n)?\x00")
SECRET_MARKERS = (
    PEM_PRIVATE_KEY_MARKER,
    re.compile(rb"\bgh[pousr]_[A-Za-z0-9_]{30,}\b"),
    re.compile(rb"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(rb"(?i)bearer\s+[A-Za-z0-9._~+/-]{24,}"),
)
# These exact Android APK entries contain only Mbed TLS parser/writer marker literals.
KNOWN_MBEDTLS_MARKER_LIBS = {
    "lib/arm64-v8a/libmpv.so": "161e005d78af39ac929c4f49ab08478038fc566e81de51ddf21f2951055e6b7f",
    "lib/armeabi-v7a/libmpv.so": "0f3f9ba2eab0baa4eba5d71561e329176e21e319d92a8c8236fca09b0782a86c",
    "lib/x86_64/libmpv.so": "ca66e3986ec9fc00a7e0ad6bdd028c6affcbb6fb311f0ef3e2b12f73ce571140",
}
APP_IDS = {
    "android": "com.genotv.video_player",
    "ios": "com.genotv.videoplayer",
    "macos": "com.genotv.videoplayer",
    "tvos": "com.genotv.videoplayer",
}
TEST_APP_IDS = {
    "android": "com.genotv.video_player.test",
    "ios": "org.genotv.test",
    "macos": "com.genotv.videoplayer.test",
    "tvos": "com.genotv.videoplayer.test",
}


def _app_ids_for(artifact_prefix: str) -> dict[str, str]:
    return TEST_APP_IDS if artifact_prefix == "GenoTV-Test" else APP_IDS
STALE_APP_VERSIONS = frozenset({"0.4.0+2"})
PUBSPEC_VERSION_RE = re.compile(r"^version:\s*([^\s#]+)", re.MULTILINE)
DEBUG_LOG_DEFAULT_VERSION_RE = re.compile(
    r"String\.fromEnvironment\(\s*'GENOTV_APP_VERSION'\s*,\s*defaultValue:\s*'([^']*)'",
    re.DOTALL,
)


def read_pubspec_version(path: pathlib.Path) -> str:
    if not path.is_file():
        raise RuntimeError(f"pubspec missing: {path}")
    match = PUBSPEC_VERSION_RE.search(path.read_text(encoding="utf-8"))
    if not match:
        raise RuntimeError(f"pubspec version missing in {path}")
    version = match.group(1).strip()
    if not re.fullmatch(r"\d+(?:\.\d+){1,2}\+\d+", version):
        raise RuntimeError(f"pubspec version invalid in {path}: {version}")
    return version


def read_debug_log_default_version(path: pathlib.Path) -> str:
    if not path.is_file():
        raise RuntimeError(f"debug_log.dart missing: {path}")
    match = DEBUG_LOG_DEFAULT_VERSION_RE.search(path.read_text(encoding="utf-8"))
    if not match or not match.group(1).strip():
        raise RuntimeError(f"GENOTV_APP_VERSION defaultValue missing in {path}")
    return match.group(1).strip()


def check_version_parity(
    repo_root: pathlib.Path | None = None,
    *,
    expected_app_version: str | None = None,
    require_app_version: bool = False,
    require_test_app: bool = False,
) -> str:
    """Verify app/pubspec.yaml, optional test_app/pubspec.yaml, debug_log.dart,
    and optional GENOTV_APP_VERSION all match 100% identically and never fall back
    to stale versions such as '0.4.0+2'."""
    root = repo_root or pathlib.Path.cwd()
    app_version = read_pubspec_version(root / "app" / "pubspec.yaml")
    test_app_pubspec = root / "test_app" / "pubspec.yaml"
    test_app_version: str | None = None
    if require_test_app or test_app_pubspec.is_file():
        if not test_app_pubspec.is_file():
            raise RuntimeError(
                f"test_app/pubspec.yaml missing (required by --require-test-app): {test_app_pubspec}"
            )
        test_app_version = read_pubspec_version(test_app_pubspec)
    debug_log_version = read_debug_log_default_version(
        root / "packages" / "core" / "lib" / "src" / "logging" / "debug_log.dart"
    )
    checked: list[tuple[str, str]] = [
        ("app/pubspec.yaml", app_version),
        ("packages/core/lib/src/logging/debug_log.dart", debug_log_version),
    ]
    if test_app_version is not None:
        checked.append(("test_app/pubspec.yaml", test_app_version))
    for label, value in checked:
        if value in STALE_APP_VERSIONS:
            raise RuntimeError(f"Stale version fallback {value!r} forbidden in {label}")
    if test_app_version is not None and test_app_version != app_version:
        raise RuntimeError(
            f"Version parity mismatch: test_app/pubspec.yaml ({test_app_version}) != app/pubspec.yaml ({app_version})"
        )
    if debug_log_version != app_version:
        raise RuntimeError(
            f"Version parity mismatch: debug_log.dart defaultValue ({debug_log_version}) != app/pubspec.yaml ({app_version})"
        )
    if require_app_version or expected_app_version is not None:
        provided = (expected_app_version or "").strip()
        if not provided:
            raise RuntimeError("GENOTV_APP_VERSION is missing or empty")
        if provided in STALE_APP_VERSIONS:
            raise RuntimeError(f"Stale GENOTV_APP_VERSION {provided!r} is forbidden")
        if provided != app_version:
            raise RuntimeError(
                f"Version parity mismatch: GENOTV_APP_VERSION ({provided}) != app/pubspec.yaml ({app_version})"
            )
    return app_version
RECIPE_PATHS = (
    "packages/playback/tool",
    "packages/transport/tool",
    "packages/cast/tool",
    "packages/playback/native",
    "packages/transport/src",
    "packages/cast/native",
)
ANDROID_ONLY_RECIPE_CHANGES = frozenset(
    {
        "packages/playback/tool/build_libmpv_android.sh",
        "packages/transport/tool/build_libtorrent_android.sh",
    }
)
ANDROID_DELTA_REUSABLE_PLATFORMS = frozenset({"macos", "ios", "tvos", "windows"})
IOS_TVOS_ONLY_RECIPE_CHANGES = frozenset(
    {
        "packages/playback/tool/ios_metal_mpv.patch",
    }
)
IOS_TVOS_DELTA_REUSABLE_PLATFORMS = frozenset({"android", "macos", "windows"})
# These files are inside recipe directories, but no build consumes them.
RECIPE_BUILD_GUIDES = frozenset(
    {
        "packages/cast/tool/FFMPEG_BUILD.md",
        "packages/transport/tool/LT_BUILD.md",
    }
)


def members(archive: zipfile.ZipFile, prefix: str = "", depth: int = 0) -> Iterator[tuple[str, bytes]]:
    if depth > 4:
        return
    for info in archive.infolist():
        if info.is_dir():
            continue
        name = f"{prefix}{info.filename}"
        data = archive.read(info)
        yield name, data
        if data.startswith(b"PK\x03\x04"):
            try:
                import io

                with zipfile.ZipFile(io.BytesIO(data)) as nested:
                    yield from members(nested, name + "!", depth + 1)
            except zipfile.BadZipFile:
                continue


def locate_tool(name: str) -> str:
    sdk = pathlib.Path(os.environ.get("ANDROID_HOME", "/nonexistent"))
    matches = sorted(sdk.glob(f"build-tools/*/{name}"), reverse=True)
    if not matches:
        raise RuntimeError(f"Android SDK {name} tool unavailable")
    return str(matches[0])


ANDROID_ABIS = {
    "android-phone": {"armeabi-v7a", "arm64-v8a", "x86_64"},
    "android-tv-64": {"arm64-v8a"},
    "android-tv-32": {"armeabi-v7a"},
}

ANDROID_SPLIT_VERSION_OFFSETS = {
    "android-tv-32": 1000,
    "android-tv-64": 2000,
}


def check_android(
    path: pathlib.Path,
    variant: str,
    *,
    expected_version: str | None = None,
    artifact_prefix: str = "GenoTV",
) -> None:
    aapt = locate_tool("aapt")
    badging = subprocess.check_output([aapt, "dump", "badging", str(path)], text=True, stderr=subprocess.DEVNULL)
    match = re.search(r"^package: name='([^']+)'", badging, re.MULTILINE)
    if not match or match.group(1) != _app_ids_for(artifact_prefix)["android"]:
        raise RuntimeError("Android package identifier did not match the GenoTV namespace")
    if expected_version:
        expected_name, _, expected_build = expected_version.strip().partition("+")
        name_match = re.search(r"versionName='([^']+)'", badging)
        if not name_match or name_match.group(1) not in {expected_name, f"{expected_name}-alpha"}:
            raise RuntimeError(
                f"Android versionName ({name_match.group(1) if name_match else 'missing'}) did not match {expected_name}"
            )
        if expected_build:
            allowed_codes = {expected_build}
            split_offset = ANDROID_SPLIT_VERSION_OFFSETS.get(variant)
            if split_offset is not None and expected_build.isdigit():
                allowed_codes.add(str(split_offset + int(expected_build)))
            code_match = re.search(r"versionCode='([^']+)'", badging)
            if not code_match or code_match.group(1) not in allowed_codes:
                raise RuntimeError(
                    f"Android versionCode ({code_match.group(1) if code_match else 'missing'}) did not match {sorted(allowed_codes)}"
                )
    expected_abis = ANDROID_ABIS.get(variant)
    if expected_abis is not None:
        native_code = re.search(r"^native-code:\s*(.*)$", badging, re.MULTILINE)
        actual_abis = set(re.findall(r"'([^']+)'", native_code.group(1))) if native_code else set()
        if actual_abis != expected_abis:
            raise RuntimeError(f"Android package architecture set did not match {variant}")
    apksigner = locate_tool("apksigner")
    signing = subprocess.check_output([apksigner, "verify", "--print-certs", str(path)], text=True, stderr=subprocess.DEVNULL)
    if "CN=GenoTV CI Ephemeral" not in signing:
        raise RuntimeError("Android package was not signed with the temporary neutral CI certificate")


def check_apple(
    platform: str,
    payload: list[tuple[str, bytes]],
    *,
    expected_version: str | None = None,
    artifact_prefix: str = "GenoTV",
) -> None:
    macos_plists = (
        ("GenoTVTest.app/Contents/Info.plist", "Runner.app/Contents/Info.plist")
        if artifact_prefix == "GenoTV-Test"
        else ("GenoTV.app/Contents/Info.plist", "Runner.app/Contents/Info.plist")
    )
    plist_names = macos_plists if platform == "macos" else ("Runner.app/Info.plist",)
    candidates = [(name, data) for name, data in payload if name.endswith(plist_names)]
    if not candidates:
        raise RuntimeError("Apple app Info.plist was not found in the package")
    expected = _app_ids_for(artifact_prefix)[platform]
    matches = 0
    for _, data in candidates:
        try:
            info = plistlib.loads(data)
        except (ValueError, plistlib.InvalidFileException):
            continue
        if info.get("CFBundleIdentifier") == expected:
            matches += 1
            version = str(info.get("CFBundleShortVersionString", ""))
            if not re.fullmatch(r"\d+(?:\.\d+){1,2}", version):
                raise RuntimeError("Apple bundle version is not numeric")
            if expected_version:
                expected_name, _, expected_build = expected_version.strip().partition("+")
                if version != expected_name:
                    raise RuntimeError(
                        f"Apple CFBundleShortVersionString ({version}) did not match {expected_name}"
                    )
                if expected_build:
                    bundle_build = str(info.get("CFBundleVersion", ""))
                    if bundle_build != expected_build:
                        raise RuntimeError(
                            f"Apple CFBundleVersion ({bundle_build}) did not match {expected_build}"
                        )
    if matches != 1:
        raise RuntimeError("Apple bundle identifier did not match exactly one GenoTV app bundle")


def sensitive_findings(
    name: str,
    data: bytes,
    markers: list[bytes],
    *,
    allow_android_mbedtls_marker: bool = False,
) -> int:
    return int(bool(sensitive_categories(
        name, data, markers, allow_android_mbedtls_marker=allow_android_mbedtls_marker
    )))


def sensitive_categories(
    name: str,
    data: bytes,
    markers: list[bytes],
    *,
    allow_android_mbedtls_marker: bool = False,
) -> tuple[str, ...]:
    categories = set()
    if any(marker in data or marker.decode(errors="ignore") in name for marker in markers):
        categories.add("build-path")
    known_mbedtls_marker_lib = (
        allow_android_mbedtls_marker
        and name in KNOWN_MBEDTLS_MARKER_LIBS
        and hashlib.sha256(data).hexdigest() == KNOWN_MBEDTLS_MARKER_LIBS[name]
    )
    secret_categories = ("private-key", "github-token", "aws-access-key", "bearer-token")
    for pattern, category in zip(SECRET_MARKERS, secret_categories):
        if not (pattern.search(data) or pattern.search(name.encode())):
            continue
        if pattern is PEM_PRIVATE_KEY_MARKER and not pattern.search(name.encode()):
            is_mbedtls_binary = name == "libmpv-2.dll" or name.endswith((
                "/Mbedcrypto.framework/Mbedcrypto",
                "/Mbedcrypto.framework/Versions/A/Mbedcrypto",
            )) or (allow_android_mbedtls_marker and name in KNOWN_MBEDTLS_MARKER_LIBS)
            if known_mbedtls_marker_lib or (
                is_mbedtls_binary and all(
                    MBEDTLS_PEM_LITERAL_END.match(data, marker.end()) for marker in pattern.finditer(data)
                )
            ):
                continue
        categories.add(category)
    return tuple(sorted(categories))


def safe_package_entry_name(name: str, markers: list[bytes]) -> str:
    """Return only a short relative archive path, never a matched path value."""
    if any(marker.decode(errors="ignore") in name for marker in markers):
        return "[redacted-entry]"
    parts = []
    for nested in name.replace("\\", "/").split("!"):
        if nested.startswith("/") or re.match(r"^[A-Za-z]:", nested):
            return "[unsafe-entry]"
        segments = nested.split("/")
        if any(segment in {"..", "."} for segment in segments):
            return "[unsafe-entry]"
        clean = [re.sub(r"[^A-Za-z0-9._-]", "_", segment)[:96] for segment in segments if segment]
        if not clean:
            return "[unsafe-entry]"
        parts.append("/".join(clean))
    return "!".join(parts)[:320]


def file_findings(name: str, path: pathlib.Path, markers: list[bytes]) -> int:
    carry = b""
    with path.open("rb") as stream:
        while chunk := stream.read(4 * 1024 * 1024):
            data = carry + chunk
            if sensitive_findings(name, data, markers):
                return 1
            carry = data[-1024:]
    return sensitive_findings(name, carry, markers)


def file_finding_categories(name: str, path: pathlib.Path, markers: list[bytes]) -> tuple[str, ...]:
    categories = set(sensitive_categories(name, b"", markers))
    carry = b""
    with path.open("rb") as stream:
        while chunk := stream.read(4 * 1024 * 1024):
            data = carry + chunk
            categories.update(sensitive_categories(name, data, markers))
            carry = data[-1024:]
    categories.update(sensitive_categories(name, carry, markers))
    return tuple(sorted(categories))


def file_finding_diagnostic(name: str, path: pathlib.Path, markers: list[bytes]) -> str:
    safe_name = safe_package_entry_name(name, markers)
    categories = file_finding_categories(name, path, markers)
    return f"entry={safe_name} categories={','.join(categories)}"


def sha256_file(path: pathlib.Path) -> bytes:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").digest()


def environment_markers() -> list[bytes]:
    markers = list(PATH_MARKERS)
    markers.extend(
        value.encode()
        for key in ("HOME", "GITHUB_WORKSPACE", "RUNNER_TEMP", "USERPROFILE")
        if (value := os.environ.get(key))
    )
    markers.extend(marker.decode().encode("utf-16le") for marker in tuple(markers))
    return markers


def audit_dmg(path: pathlib.Path, *, artifact_prefix: str = "GenoTV") -> tuple[int, list[tuple[str, bytes]], int]:
    markers = environment_markers()
    subprocess.run(["hdiutil", "verify", "-quiet", str(path)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory(prefix="genotv-dmg-audit-") as temporary:
        mount = pathlib.Path(temporary) / "mount"
        mount.mkdir()
        subprocess.run(
            ["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", str(mount), str(path)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            bundle_names = (
                ("GenoTVTest.app", "Runner.app")
                if artifact_prefix == "GenoTV-Test"
                else ("GenoTV.app", "Runner.app")
            )
            bundles = [mount / name for name in bundle_names if (mount / name).is_dir()]
            shortcut = mount / "Applications"
            if len(bundles) != 1 or not shortcut.is_symlink() or shortcut.readlink() != pathlib.Path("/Applications"):
                raise RuntimeError("DMG must contain one GenoTV app bundle and an Applications shortcut")
            entries = 0
            findings = 0
            plists = []
            for file in mount.rglob("*"):
                if not file.is_file():
                    continue
                name = file.relative_to(mount).as_posix()
                entries += 1
                if file_findings(name, file, markers):
                    findings += 1
                    print(file_finding_diagnostic(name, file, markers), file=sys.stderr)
                if file == bundles[0] / "Contents/Info.plist":
                    plists.append((name, file.read_bytes()))
            dmg_findings = file_findings(path.name, path, markers)
            return entries, plists, findings + dmg_findings
        finally:
            subprocess.run(["hdiutil", "detach", "-quiet", str(mount)], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def audit_installer(
    installer: pathlib.Path,
    source: pathlib.Path,
    *,
    artifact_prefix: str = "GenoTV",
) -> int:
    with installer.open("rb") as package:
        if package.read(2) != b"MZ":
            raise RuntimeError("Windows installer is not a PE executable")
    markers = environment_markers()
    if file_findings(installer.name, installer, markers):
        detail = file_finding_diagnostic(installer.name, installer, markers)
        raise RuntimeError(f"Windows installer contains a private path or credential marker ({detail})")
    # Inno Setup records the audit installation's paths in its generated uninstaller log.
    # Keep both the install and extraction directories outside the runner's user profile.
    with tempfile.TemporaryDirectory(prefix="genotv-installer-audit-", dir=source.resolve().parent) as temporary:
        installed = pathlib.Path(temporary) / "installed"
        subprocess.run(
            [str(installer.resolve()), "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART",
             "/SP-", "/NOICONS", f"/DIR={installed}"],
            check=True,
            timeout=300,
            env={**os.environ, "TEMP": temporary, "TMP": temporary},
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        exe_name = "genotv_test.exe" if artifact_prefix == "GenoTV-Test" else "video_player.exe"
        if not (installed / exe_name).is_file() or not (installed / "flutter_windows.dll").is_file():
            raise RuntimeError("Windows installer did not install the app executable and Flutter runtime")
        if not (installed / "data" / "flutter_assets").is_dir():
            raise RuntimeError("Windows installer did not install Flutter assets")
        audited = set()
        for file in installed.rglob("*"):
            if not file.is_file():
                continue
            relative = file.relative_to(installed)
            source_file = source / relative
            if (not source_file.exists() and relative.parent == pathlib.Path(".")
                    and re.fullmatch(r"unins[0-9]{3}\.(?:dat|exe)", file.name.lower())):
                generated_markers = markers
                if file.suffix.lower() == ".dat":
                    # Inno's host-specific log is written during this smoke install.
                    # It is absent from staging and does not ship in the installer.
                    log_id = b"Inno Setup Uninstall Log (b)"
                    with file.open("rb") as stream:
                        if stream.read(len(log_id)) != log_id:
                            raise RuntimeError("Unexpected Windows uninstall log format")
                    generated_markers = []
                if file_findings(relative.as_posix(), file, generated_markers):
                    detail = file_finding_diagnostic(relative.as_posix(), file, generated_markers)
                    raise RuntimeError(f"Windows uninstaller contains a private path or credential marker ({detail})")
                continue
            if not source_file.is_file() or sha256_file(file) != sha256_file(source_file):
                raise RuntimeError("Windows installer payload differs from the audited build directory")
            if file_findings(relative.as_posix(), file, markers):
                detail = file_finding_diagnostic(relative.as_posix(), file, markers)
                raise RuntimeError(f"Installed Windows payload contains a private path or credential marker ({detail})")
            audited.add(relative)
        expected = {file.relative_to(source) for file in source.rglob("*") if file.is_file()}
        if audited != expected:
            raise RuntimeError("Windows installer did not install every staged file")
    return len(audited)


def _redact_git_text(text: str) -> str:
    redacted = re.sub(r"(https?://)[^/\s:@]+:[^/\s@]+@", r"\1***@", text)
    redacted = re.sub(r"(?i)(authorization:\s*(?:basic|bearer)\s+)\S+", r"\1***", redacted)
    raw = redacted.encode("utf-8", errors="replace")
    for pattern in SECRET_MARKERS:
        raw = pattern.sub(b"***", raw)
    redacted = raw.decode("utf-8", errors="replace")
    env_paths = sorted(
        {
            (value, f"<{key}>")
            for key in ("GITHUB_WORKSPACE", "RUNNER_TEMP", "USERPROFILE", "HOME")
            if (value := os.environ.get(key))
        },
        key=lambda item: len(item[0]),
        reverse=True,
    )
    for value, label in env_paths:
        redacted = redacted.replace(value, label)
    redacted = re.sub(r"/Users/[^/\s'\"]+", "<home>", redacted)
    redacted = re.sub(r"[A-Za-z]:[/\\]Users[/\\][^/\s\\'\"`]+", "<home>", redacted)
    return redacted


def _format_git_error(error: subprocess.CalledProcessError) -> str:
    cmd = error.cmd
    cmd_text = _redact_git_text(" ".join(str(part) for part in cmd) if isinstance(cmd, (list, tuple)) else str(cmd))
    stderr = error.stderr
    stderr_text = stderr.decode("utf-8", errors="replace") if isinstance(stderr, bytes) else (stderr or "")
    stderr_line = " | ".join(line.strip() for line in stderr_text.splitlines() if line.strip())
    stderr_line = _redact_git_text(stderr_line)
    if len(stderr_line) > 400:
        stderr_line = stderr_line[:397] + "..."
    message = f"Command `{cmd_text}` failed with exit {error.returncode}"
    return f"{message}: {stderr_line}" if stderr_line else message


def _run_git(
    args: list[str],
    *,
    env: dict[str, str] | None = None,
    input_data: bytes | None = None,
) -> bytes:
    command = ["git", *args]
    result = subprocess.run(
        command,
        env=env,
        input=input_data,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise subprocess.CalledProcessError(
            result.returncode,
            command,
            output=result.stdout,
            stderr=result.stderr,
        )
    return result.stdout


def _git_output(args: list[str]) -> str:
    return _run_git(args).decode("utf-8", errors="replace")


def recipe_tree_sha256(revision: str | None = None, excluded: frozenset[str] = frozenset()) -> str:
    revision = revision or "HEAD"
    names = _git_output(["ls-tree", "-r", "--name-only", revision, "--", *RECIPE_PATHS]).splitlines()
    records = []
    for name in names:
        if name in excluded:
            continue
        data = _run_git(["show", f"{revision}:{name}"])
        records.append(f"{name}:{hashlib.sha256(data).hexdigest()}\n")
    return hashlib.sha256("".join(records).encode()).hexdigest()


def legacy_windows_recipe_tree_sha256(revision: str) -> str:
    raw_names = _run_git(["ls-tree", "-r", "-z", "--name-only", revision, "--", *RECIPE_PATHS])
    names = [name for name in raw_names.decode("utf-8", errors="replace").split("\0") if name]
    if not names:
        return hashlib.sha256(b"").hexdigest()
    raw_attrs = _run_git(["ls-tree", "-r", "-z", "--name-only", revision, "--", ".gitattributes"])
    attrs = [name for name in raw_attrs.decode("utf-8", errors="replace").split("\0") if name]
    with tempfile.TemporaryDirectory(prefix="genotv-windows-recipe-") as temporary:
        temp_dir = pathlib.Path(temporary)
        worktree = temp_dir / "worktree"
        worktree.mkdir()
        env = os.environ.copy()
        env["GIT_INDEX_FILE"] = str(temp_dir / "index")
        _run_git(["read-tree", revision], env=env)
        checkout_names = [*attrs, *names]
        _run_git(
            ["-c", "core.autocrlf=true", f"--work-tree={worktree}", "checkout-index", "-f", "-z", "--stdin"],
            env=env,
            input_data=("\0".join(checkout_names) + "\0").encode("utf-8"),
        )
        records = []
        for name in names:
            data = (worktree / name).read_bytes()
            records.append(f"{name}:{hashlib.sha256(data).hexdigest()}\n")
        return hashlib.sha256("".join(records).encode()).hexdigest()


def ensure_git_commit(revision: str) -> None:
    try:
        _run_git(["cat-file", "-e", f"{revision}^{{commit}}"])
    except subprocess.CalledProcessError:
        _run_git(["fetch", "--no-tags", "--depth=1", "origin", revision])


def verify_compatible_recipe_delta(platform: str, source_commit: str, producer_tree: str) -> None:
    excluded = RECIPE_BUILD_GUIDES
    if platform in ANDROID_DELTA_REUSABLE_PLATFORMS:
        excluded |= ANDROID_ONLY_RECIPE_CHANGES
    if platform in IOS_TVOS_DELTA_REUSABLE_PLATFORMS:
        excluded |= IOS_TVOS_ONLY_RECIPE_CHANGES
    ensure_git_commit(source_commit)
    source_tree = recipe_tree_sha256(source_commit)
    if producer_tree != source_tree and not (
        platform == "windows" and legacy_windows_recipe_tree_sha256(source_commit) == producer_tree
    ):
        raise RuntimeError("producer recipe tree does not match its source commit")
    current_commit = _git_output(["rev-parse", "HEAD"]).strip()
    if source_tree == recipe_tree_sha256(current_commit):
        return
    changed = _git_output(
        ["diff", "--name-only", "--no-renames", source_commit, current_commit, "--", *RECIPE_PATHS]
    ).splitlines()
    if not changed or not set(changed).issubset(excluded):
        raise RuntimeError("recipe changes exceed the verified path allowlist")
    if recipe_tree_sha256(source_commit, excluded) != recipe_tree_sha256(excluded=excluded):
        raise RuntimeError("target platform recipe inputs changed since the producer run")


def _resolve_native_file_member(
    members: dict[str, tarfile.TarInfo], name: str
) -> tarfile.TarInfo:
    seen = set()
    for _ in range(len(members) + 1):
        name = posixpath.normpath(name)
        if name in seen or name == ".." or name.startswith("../") or name.startswith("/"):
            raise RuntimeError("native artifact contains an invalid file link")
        seen.add(name)
        parts = name.split("/")
        followed_link = False
        for index in range(len(parts)):
            prefix = "/".join(parts[: index + 1])
            member = members.get(prefix)
            if member is None:
                continue
            if member.issym() or member.islnk():
                target = member.linkname
                if member.issym():
                    target = posixpath.join(posixpath.dirname(prefix), target)
                name = posixpath.join(target, *parts[index + 1 :])
                followed_link = True
                break
            if index + 1 < len(parts) and not member.isdir():
                raise RuntimeError("native artifact file path is invalid")
        if followed_link:
            continue
        member = members.get(name)
        if member is None or not member.isfile():
            raise RuntimeError("native artifact staged file is missing or not regular")
        return member
    raise RuntimeError("native artifact file link chain is invalid")


def _read_native_member(archive: tarfile.TarFile, member: tarfile.TarInfo) -> bytes:
    extracted = archive.extractfile(member)
    if extracted is None:
        raise RuntimeError("native artifact staged file could not be read")
    return extracted.read()


def verify_native(
    path: pathlib.Path,
    platform: str,
    label: str,
    source_commit: str,
    allow_android_recipe_delta: bool = False,
) -> None:
    try:
        _verify_native(path, platform, label, source_commit, allow_android_recipe_delta)
    except (KeyError, tarfile.TarError, json.JSONDecodeError, UnicodeDecodeError):
        raise RuntimeError("native artifact archive structure is invalid") from None


def _verify_native(
    path: pathlib.Path,
    platform: str,
    label: str,
    source_commit: str,
    allow_android_recipe_delta: bool = False,
) -> None:
    checksum = pathlib.Path(str(path) + ".sha256")
    expected_archive_hash = checksum.read_text().split()[0]
    if hashlib.sha256(path.read_bytes()).hexdigest() != expected_archive_hash:
        raise RuntimeError("native artifact archive checksum mismatch")
    with tarfile.open(path, "r:gz") as archive:
        manifest_member = archive.extractfile("MANIFEST.json")
        if manifest_member is None:
            raise RuntimeError("native artifact manifest is missing")
        manifest = json.load(manifest_member)
        if manifest.get("platform") != platform or manifest.get("label") != label:
            raise RuntimeError("native artifact provenance does not match this workflow run")
        manifest_commit = manifest.get("source_commit", "")
        if source_commit and manifest_commit != source_commit:
            raise RuntimeError("native artifact source commit does not match its producer run")
        source_commit_from_manifest = not source_commit and (platform == "windows" or allow_android_recipe_delta)
        if source_commit_from_manifest:
            if not re.fullmatch(r"[0-9a-f]{40}", manifest_commit):
                raise RuntimeError("native artifact source commit is invalid")
            source_commit = manifest_commit
        producer_tree = manifest.get("recipe_tree_sha256")
        if source_commit_from_manifest:
            ensure_git_commit(source_commit)
            source_tree = recipe_tree_sha256(source_commit)
            if producer_tree != source_tree and not (
                platform == "windows" and producer_tree == legacy_windows_recipe_tree_sha256(source_commit)
            ):
                raise RuntimeError("producer recipe tree does not match its source commit")
        if producer_tree != recipe_tree_sha256():
            if not source_commit:
                raise RuntimeError("native artifact recipe tree does not match this checkout")
            if not allow_android_recipe_delta:
                ensure_git_commit(source_commit)
                if not (
                    platform == "windows"
                    and producer_tree == legacy_windows_recipe_tree_sha256(source_commit)
                    and recipe_tree_sha256(source_commit) == recipe_tree_sha256()
                ):
                    raise RuntimeError("native artifact recipe tree does not match this checkout")
            else:
                verify_compatible_recipe_delta(platform, source_commit, producer_tree)
        files = manifest.get("files")
        if not isinstance(files, dict) or not files:
            raise RuntimeError("native artifact file manifest is empty")
        archive_members = {member.name: member for member in archive.getmembers()}
        file_checks = sorted(
            [
                (_resolve_native_file_member(archive_members, name), expected_hash)
                for name, expected_hash in files.items()
            ],
            key=lambda check: check[0].offset_data,
        )
        member_hashes = {}
        for member, expected_hash in file_checks:
            member_key = id(member)
            actual_hash = member_hashes.get(member_key)
            if actual_hash is None:
                actual_hash = hashlib.sha256(_read_native_member(archive, member)).hexdigest()
                member_hashes[member_key] = actual_hash
            if actual_hash != expected_hash:
                raise RuntimeError("native artifact staged-file checksum mismatch")


def write_hit(value: bool) -> None:
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with pathlib.Path(output).open("a", encoding="utf-8") as stream:
            stream.write(f"hit={'true' if value else 'false'}\n")


class NativeReuseFailure(RuntimeError):
    def __init__(self, stage: str, reason: str):
        self.stage = stage
        self.reason = reason
        super().__init__(f"{stage}: {reason}")


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _github_get(url: str, token: str, stage: str):
    request = Request(
        url,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    try:
        return build_opener(_NoRedirect).open(request, timeout=60)
    except HTTPError as error:
        if error.code not in {301, 302, 303, 307, 308}:
            raise NativeReuseFailure(stage, f"HTTP {error.code} ({_http_status_reason(error.code)})") from None
        location = error.headers.get("Location", "")
        error.close()
        redirect = urlsplit(location)
        host = (redirect.hostname or "").lower()
        if redirect.scheme != "https" or not (
            host.endswith(".blob.core.windows.net") or host.endswith(".githubusercontent.com")
        ):
            raise NativeReuseFailure(stage, "redirect destination rejected") from None
        try:
            return urlopen(Request(location), timeout=120)
        except HTTPError as redirect_error:
            raise NativeReuseFailure(stage, f"signed download HTTP {redirect_error.code}") from None
        except (URLError, TimeoutError, OSError):
            raise NativeReuseFailure(stage, "signed download network error") from None
    except (URLError, TimeoutError, OSError):
        raise NativeReuseFailure(stage, "network error") from None


def _http_status_reason(status: int) -> str:
    return {
        401: "token missing or invalid",
        403: "actions:read permission or rate limit",
        404: "not found or not accessible",
    }.get(status, "request rejected")


def _github_json(url: str, token: str, stage: str) -> dict:
    try:
        with _github_get(url, token, stage) as response:
            value = json.loads(response.read())
    except NativeReuseFailure:
        raise
    except (json.JSONDecodeError, UnicodeDecodeError):
        raise NativeReuseFailure(stage, "invalid API response") from None
    if not isinstance(value, dict):
        raise NativeReuseFailure(stage, "invalid API response")
    return value


def _extract_native_artifact(
    response,
    directory: pathlib.Path,
    platform: str,
    expected_digest: str = "",
) -> pathlib.Path:
    archive_name = f"GenoTV-native-{platform}.tar.gz"
    expected_names = {archive_name, archive_name + ".sha256"}
    seen = set()
    try:
        payload = response.read()
    except http.client.IncompleteRead:
        raise NativeReuseFailure("artifact download", "incomplete response") from None
    except (http.client.HTTPException, OSError):
        raise NativeReuseFailure("artifact download", "network error") from None
    try:
        if expected_digest.startswith("sha256:") and hashlib.sha256(payload).hexdigest() != expected_digest[7:]:
            raise NativeReuseFailure("artifact download", "GitHub artifact digest mismatch")
        with zipfile.ZipFile(io.BytesIO(payload)) as artifact:
            for info in artifact.infolist():
                name = info.filename
                mode = info.external_attr >> 16
                if (
                    info.is_dir()
                    or name not in expected_names
                    or name in seen
                    or stat.S_ISLNK(mode)
                    or info.file_size > 512 * 1024 * 1024
                ):
                    raise NativeReuseFailure("artifact extraction", "unexpected archive entry")
                seen.add(name)
                (directory / name).write_bytes(artifact.read(info))
    except NativeReuseFailure:
        raise
    except http.client.IncompleteRead:
        raise NativeReuseFailure("artifact download", "incomplete response") from None
    except (zipfile.BadZipFile, OSError, RuntimeError, zlib.error):
        raise NativeReuseFailure("artifact extraction", "invalid artifact archive") from None
    if seen != expected_names:
        raise NativeReuseFailure("artifact extraction", "required archive files missing")
    return directory / archive_name


def relabel_native_archive(path: pathlib.Path, label: str) -> None:
    """Relabel a verified copy without changing its native payload or provenance."""
    if not re.fullmatch(r"[A-Za-z0-9._-]+", label):
        raise RuntimeError("native artifact replacement label is invalid")
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=path.name + ".", delete=False) as handle:
        temporary = pathlib.Path(handle.name)
    try:
        manifest_seen = False
        with tarfile.open(path, "r:gz") as source, tarfile.open(temporary, "w:gz") as destination:
            for member in source:
                payload = source.extractfile(member) if member.isreg() else None
                if member.name == "MANIFEST.json":
                    if manifest_seen or payload is None:
                        raise RuntimeError("native artifact manifest is invalid")
                    manifest = json.load(payload)
                    manifest["label"] = label
                    encoded = (json.dumps(manifest, indent=2) + "\n").encode()
                    member.size = len(encoded)
                    destination.addfile(member, io.BytesIO(encoded))
                    manifest_seen = True
                else:
                    if member.isreg() and payload is None:
                        raise RuntimeError("native artifact member cannot be read")
                    destination.addfile(member, payload)
        if not manifest_seen:
            raise RuntimeError("native artifact manifest is missing")
        temporary.replace(path)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        pathlib.Path(str(path) + ".sha256").write_text(f"{digest}  {path.name}\n")
    finally:
        temporary.unlink(missing_ok=True)


def _allowed_reuse_branches(branch: str) -> set[str]:
    allowed = {branch}
    if branch == "main":
        allowed.add("codex/genotv-v0.4-alpha-build")
    return allowed


def _reuse_native_from_run(
    run_id: str,
    platform: str,
    label: str,
    branch: str,
    repository: str,
    token: str,
    temporary: pathlib.Path,
    relabel: str,
    artifact_prefix: str = "GenoTV",
) -> str | None:
    try:
        api = "https://api.github.com/repos/" + repository
        run = _github_json(f"{api}/actions/runs/{run_id}", token, "run lookup")
        run_id_value = int(run_id)
        if run.get("id") != run_id_value:
            return "run validation: id mismatch"
        run_branch = run.get("head_branch")
        if run_branch not in _allowed_reuse_branches(branch):
            return "run validation: ref mismatch"
        if run.get("event") != "workflow_dispatch":
            return "run validation: dispatch event mismatch"
        if run.get("path") != ".github/workflows/release.yml":
            return "run validation: workflow path mismatch"
        source_commit = run.get("head_sha", "")
        if not isinstance(source_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", source_commit):
            return "run validation: source commit invalid"
        job_names = {
            "macos": "macos",
            "ios": "apple-mobile (ios)",
            "tvos": "apple-mobile (tvos)",
            "android": "android",
            "windows": "windows",
        }
        jobs = _github_json(f"{api}/actions/runs/{run_id}/jobs?per_page=100", token, "job inventory")
        job = next((item for item in jobs.get("jobs", []) if item.get("name") == job_names[platform]), None)
        if (
            not job
            or job.get("conclusion") != "success"
            or job.get("run_id") != run_id_value
            or job.get("head_sha") != source_commit
        ):
            return "job validation: platform producer not successful"
        artifact_name = f"{artifact_prefix}-native-{platform}-{label}"
        inventory = _github_json(f"{api}/actions/runs/{run_id}/artifacts?per_page=100", token, "artifact inventory")
        artifact = next((item for item in inventory.get("artifacts", []) if item.get("name") == artifact_name), None)
        if not artifact:
            return "artifact inventory: matching artifact not found"
        if artifact.get("expired"):
            return "artifact inventory: matching artifact expired"
        artifact_run = artifact.get("workflow_run") or {}
        if (
            artifact_run.get("id") != run_id_value
            or artifact_run.get("head_sha") != source_commit
            or artifact_run.get("head_branch") != run_branch
        ):
            return "artifact validation: run provenance mismatch"
        artifact_id = artifact.get("id")
        if not isinstance(artifact_id, int):
            return "artifact validation: id invalid"
        digest = artifact.get("digest") or ""
        if not isinstance(digest, str):
            return "artifact validation: digest metadata invalid"
        shutil.rmtree(temporary, ignore_errors=True)
        temporary.mkdir(parents=True)
        artifact_url = f"{api}/actions/artifacts/{artifact_id}/zip"
        for attempt in range(3):
            try:
                with _github_get(artifact_url, token, "artifact download") as response:
                    archive = _extract_native_artifact(
                        response, temporary, platform, digest
                    )
                break
            except NativeReuseFailure as error:
                retryable = error.stage == "artifact download" and (
                    error.reason in {"incomplete response", "network error", "signed download network error"}
                    or error.reason.startswith("signed download HTTP 5")
                )
                if not retryable or attempt == 2:
                    raise
                shutil.rmtree(temporary, ignore_errors=True)
                temporary.mkdir(parents=True)
                time.sleep(attempt + 1)
        try:
            verify_native(
                archive,
                platform,
                label,
                "",  # The validated manifest retains the original recipe commit across reuploads.
                allow_android_recipe_delta=True,
            )
        except RuntimeError as error:
            return f"native artifact validation: {error}"
        if relabel and relabel != label:
            try:
                relabel_native_archive(archive, relabel)
                verify_native(
                    archive,
                    platform,
                    relabel,
                    "",
                    allow_android_recipe_delta=True,
                )
            except RuntimeError as error:
                return f"native artifact relabel validation: {error}"
        shutil.copy2(archive, pathlib.Path.cwd() / archive.name)
        shutil.copy2(pathlib.Path(str(archive) + ".sha256"), pathlib.Path.cwd() / f"{archive.name}.sha256")
        print(f"Reused {platform} native artifact (run={run_id}, job=success, artifact=verified).")
        return None
    except NativeReuseFailure as error:
        return str(error)
    except subprocess.CalledProcessError as error:
        return f"checkout/history validation: {_format_git_error(error)}"
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        return f"artifact verification: {type(error).__name__}: {error}"
    finally:
        shutil.rmtree(temporary, ignore_errors=True)


def reuse_native(
    run_id: str,
    platform: str,
    label: str,
    branch: str,
    repository: str,
    require_reuse: bool = False,
    relabel: str = "",
    artifact_prefix: str = "GenoTV",
) -> bool:
    def unavailable(reason: str) -> bool:
        write_hit(False)
        if require_reuse:
            print(f"Required native reuse failed ({reason}).", file=sys.stderr)
            return False
        print(f"Native reuse unavailable ({reason}); {platform} will build from source.")
        return True

    if not run_id or not run_id.strip():
        return unavailable("input: producer run id missing")
    run_ids = [part.strip() for part in run_id.split(",") if part.strip()]
    if not run_ids or any(not re.fullmatch(r"[0-9]+", candidate) for candidate in run_ids):
        return unavailable("input: producer run id invalid")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        return unavailable("input: repository invalid")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", label):
        return unavailable("input: artifact label invalid")
    if relabel and not re.fullmatch(r"[A-Za-z0-9._-]+", relabel):
        return unavailable("input: replacement artifact label invalid")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", artifact_prefix):
        return unavailable("input: artifact prefix invalid")
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        return unavailable("authentication: token missing; workflow requires actions:read")
    temporary = pathlib.Path(os.environ.get("RUNNER_TEMP", ".")) / "native-artifact-reuse"
    failures = []
    for candidate in run_ids:
        failure = _reuse_native_from_run(
            candidate,
            platform,
            label,
            branch,
            repository,
            token,
            temporary,
            relabel,
            artifact_prefix=artifact_prefix,
        )
        if failure is None:
            write_hit(True)
            return True
        failures.append(f"run {candidate}: {failure}" if len(run_ids) > 1 else failure)
    return unavailable("; ".join(failures))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--platform",
        choices=(*APP_IDS, "windows", "android-phone", "android-tv-64", "android-tv-32", "macos-dmg", "windows-installer"),
        required=False,
    )
    parser.add_argument("--check-version-parity", action="store_true")
    parser.add_argument("--repo-root", type=pathlib.Path, default=None)
    parser.add_argument("--expected-app-version", default=None)
    parser.add_argument("--require-app-version", action="store_true")
    parser.add_argument("--require-test-app", action="store_true")
    parser.add_argument("--expected-version", default=None)
    parser.add_argument("--artifact-prefix", default="GenoTV")
    parser.add_argument("--verify-native", action="store_true")
    parser.add_argument("--reuse-native", action="store_true")
    parser.add_argument("--label", default="")
    parser.add_argument("--relabel", default="")
    parser.add_argument("--source-commit", default="")
    parser.add_argument("--source-directory", type=pathlib.Path)
    parser.add_argument("--native-run-id", default="")
    parser.add_argument("--require-reuse", action="store_true")
    parser.add_argument("--allow-android-recipe-delta", action="store_true")
    parser.add_argument("artifact", type=pathlib.Path, nargs="?")
    args = parser.parse_args()
    if args.check_version_parity:
        try:
            version = check_version_parity(
                args.repo_root,
                expected_app_version=args.expected_app_version,
                require_app_version=args.require_app_version,
                require_test_app=args.require_test_app,
            )
        except (OSError, RuntimeError) as error:
            print(f"Version parity check failed: {error}", file=sys.stderr)
            return 1
        print(f"Version parity passed: version={version}")
        return 0
    if not args.platform:
        parser.error("--platform is required")
    if args.reuse_native:
        if args.require_reuse and args.platform not in {"windows", "android", "macos", "ios", "tvos"}:
            parser.error(
                "--require-reuse is only supported for the Windows, Android, macOS, iOS, and tvOS native producers"
            )
        return 0 if reuse_native(
            args.native_run_id,
            args.platform,
            args.label,
            os.environ.get("GITHUB_REF_NAME", ""),
            os.environ.get("GITHUB_REPOSITORY", ""),
            args.require_reuse,
            relabel=args.relabel,
            artifact_prefix=args.artifact_prefix,
        ) else 1
    if not args.artifact:
        parser.error("artifact path is required")
    if not args.artifact.is_file():
        parser.error("artifact path does not exist")
    try:
        app_platform = "android" if args.platform.startswith("android-") else args.platform
        if args.verify_native:
            verify_native(
                args.artifact,
                args.platform,
                args.label,
                args.source_commit,
                allow_android_recipe_delta=args.allow_android_recipe_delta,
            )
            print(f"Native artifact restore passed: platform={args.platform}, provenance=matched")
            return 0
        if args.platform == "macos-dmg":
            entries, plists, findings = audit_dmg(args.artifact, artifact_prefix=args.artifact_prefix)
            if not entries or findings:
                raise RuntimeError(f"DMG audit failed for {findings} entries")
            check_apple(
                "macos",
                plists,
                expected_version=args.expected_version,
                artifact_prefix=args.artifact_prefix,
            )
            print(f"Package audit passed: platform=macos-dmg, entries={entries}, personal_path_findings=0")
            print("Apple package status: unsigned; owner signing is required for installation/distribution")
            return 0
        if args.platform == "windows-installer":
            if not args.source_directory or not args.source_directory.is_dir():
                parser.error("--source-directory is required for windows-installer audits")
            entries = audit_installer(args.artifact, args.source_directory, artifact_prefix=args.artifact_prefix)
            print(f"Package audit passed: platform=windows-installer, installed_entries={entries}, personal_path_findings=0")
            print("Windows installer status: unsigned; no publisher certificate is attached")
            return 0
        with zipfile.ZipFile(args.artifact) as archive:
            apple_plists = []
            has_profile = False
            entries = 0
            findings = 0
            finding_entries = []
            markers = environment_markers()
            for name, data in members(archive):
                entries += 1
                categories = sensitive_categories(
                    name,
                    data,
                    markers,
                    allow_android_mbedtls_marker=app_platform == "android",
                )
                findings += bool(categories)
                if categories:
                    finding_entries.append((name, categories))
                if app_platform in {"ios", "macos", "tvos"} and (
                    name.endswith("Runner.app/Info.plist")
                    or name.endswith("Runner.app/Contents/Info.plist")
                ):
                    apple_plists.append((name, data))
                has_profile |= name.endswith("embedded.mobileprovision")
        if not entries:
            raise RuntimeError("package is empty")
        if findings:
            print("Package audit findings (redacted):", file=sys.stderr)
            for name, categories in finding_entries[:50]:
                entry = safe_package_entry_name(name, markers)
                print(f"  entry={entry} markers={','.join(categories)}", file=sys.stderr)
            if len(finding_entries) > 50:
                print(f"  additional_entries={len(finding_entries) - 50}", file=sys.stderr)
            raise RuntimeError(f"personal or absolute build path marker found in {findings} package entries")
        if app_platform == "android":
            check_android(
                args.artifact,
                args.platform,
                expected_version=args.expected_version,
                artifact_prefix=args.artifact_prefix,
            )
        elif app_platform in {"ios", "macos", "tvos"}:
            check_apple(
                app_platform,
                apple_plists,
                expected_version=args.expected_version,
                artifact_prefix=args.artifact_prefix,
            )
            if has_profile:
                raise RuntimeError("Unsigned Apple test package unexpectedly contains a provisioning profile")
    except subprocess.CalledProcessError as error:
        print(f"Package audit failed: {_format_git_error(error)}", file=sys.stderr)
        return 1
    except (OSError, zipfile.BadZipFile, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"Package audit failed: {error}", file=sys.stderr)
        return 1
    print(f"Package audit passed: platform={app_platform}, entries={entries}, personal_path_findings=0")
    if app_platform in {"ios", "macos", "tvos"}:
        print("Apple package status: unsigned; owner signing is required for installation/distribution")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
