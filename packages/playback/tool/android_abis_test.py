"""Regression guard for source-built Android ABI coverage; run from repo root."""
from pathlib import Path
import unittest
import os
import struct
import subprocess
import zipfile
import hashlib
import re

class AndroidAbisTest(unittest.TestCase):
    def test_mpv_source_identity_and_features_match_all_abis(self):
        versions = set()
        with zipfile.ZipFile("app/build/app/outputs/flutter-apk/app-release.apk") as apk:
            for abi in ["arm64-v8a", "armeabi-v7a", "x86_64"]:
                with self.subTest(abi=abi):
                    directory = Path(f"packages/media_kit_libs_android_video/android/src/main/jniLibs/{abi}")
                    library = (directory / "libmpv.so").read_bytes()
                    version = re.search(rb"mpv v0\.36\.0-[^\x00]+", library)
                    self.assertIsNotNone(version)
                    versions.add(version.group())
                    for feature in [b"vo_gpu.c", b"hwdec_aimagereader.c", b"mediacodec_embed", b"ass_library_init"]:
                        self.assertIn(feature, library)
                    digest = hashlib.sha256(library).hexdigest()
                    self.assertIn(digest, (directory / "BUILD.txt").read_text())
                    entries = [entry for entry in apk.namelist() if entry == f"lib/{abi}/libmpv.so"]
                    self.assertEqual(len(entries), 1)
                    self.assertEqual(hashlib.sha256(apk.read(entries[0])).hexdigest(), digest)
        self.assertEqual(len(versions), 1, versions)

    def test_invalid_abi_fails_before_building(self):
        for script in ["packages/playback/tool/build_libmpv_android.sh", "packages/transport/tool/build_libaria2_android.sh", "packages/transport/tool/build_libtorrent_android.sh", "packages/cast/tool/build_remux_android.sh"]:
            with self.subTest(script=script):
                result = subprocess.run(["bash", script], env={**os.environ, "ANDROID_ABI": "invalid"}, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"Unsupported Android ABI", result.stderr)

    def test_native_bundle_has_correct_machine_and_size(self):
        packages = {
            "media_kit_libs_android_video": ["libmpv.so", "libmediakitandroidhelper.so"],
            "transport": ["libtorrent-rasterbar.so", "libtransport_lt_shim.so", "libtransport_aria2_shim.so"],
            "cast": ["libcast_remux.so"],
        }
        for abi, (elf_class, machine) in {"arm64-v8a": (2, 183), "armeabi-v7a": (1, 40), "x86_64": (2, 62)}.items():
            for package, libraries in packages.items():
                for library in libraries:
                    path = Path(f"packages/{package}/android/src/main/jniLibs/{abi}/{library}")
                    with self.subTest(path=path):
                        self.assertTrue(path.is_file(), f"Missing native library: {path}")
                        self.assertLess(path.stat().st_size, 100_000_000)
                        with path.open("rb") as file:
                            header = file.read(20)
                        self.assertEqual(header[:4], b"\x7fELF")
                        self.assertEqual(header[4], elf_class)
                        self.assertEqual(struct.unpack_from("<H", header, 18)[0], machine)

    def test_scripts_select_and_strip_each_abi(self):
        for script in ["packages/playback/tool/build_libmpv_android.sh", "packages/transport/tool/build_libaria2_android.sh", "packages/transport/tool/build_libtorrent_android.sh", "packages/cast/tool/build_remux_android.sh"]:
            with self.subTest(script=script):
                source = Path(script).read_text()
                self.assertIn("ANDROID_ABI", source)
                self.assertIn("armeabi-v7a", source)
                self.assertIn("x86_64", source)
                self.assertIn("--strip-debug", source)
    def test_release_apk_has_complete_abi_sets(self):
        with zipfile.ZipFile("app/build/app/outputs/flutter-apk/app-release.apk") as apk:
            bundles = {}
            for entry in apk.infolist():
                if entry.filename.startswith("lib/") and entry.filename.endswith(".so"):
                    _, abi, library = entry.filename.split("/")
                    bundles.setdefault(abi, set()).add(library)
                    self.assertLess(entry.file_size, 100_000_000)
            self.assertEqual(set(bundles), {"arm64-v8a", "armeabi-v7a", "x86_64"})
            expected = {"libmpv.so", "libmediakitandroidhelper.so", "libtransport_aria2_shim.so", "libtransport_lt_shim.so", "libtorrent-rasterbar.so", "libcast_remux.so", "libapp.so", "libflutter.so"}
            for abi, libraries in bundles.items():
                with self.subTest(abi=abi):
                    self.assertTrue(expected.issubset(libraries))
                    self.assertEqual(libraries, bundles["arm64-v8a"])

    def test_gradle_has_no_stock_jars(self):
        source = Path("packages/media_kit_libs_android_video/android/build.gradle").read_text()
        self.assertNotIn("releases/download", source)
        for abi in ["arm64-v8a", "armeabi-v7a", "x86_64"]:
            self.assertIn(abi, source)
        self.assertIn("libmediakitandroidhelper.so", source)

if __name__ == "__main__":
    unittest.main()
