import contextlib
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tool.audit_release_artifact import (
    _reuse_native_from_run,
    audit_installer,
    check_android,
    check_apple,
    check_version_parity,
    file_finding_diagnostic,
    main,
    read_debug_log_default_version,
    read_pubspec_version,
    safe_package_entry_name,
    sensitive_categories,
    sensitive_findings,
    relabel_native_archive,
    verify_native,
)


class NativeProvenanceTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.payload = b"staged native payload"
        self.commit = "a" * 40
        self.recipe = "b" * 64

    def archive(self, source_commit, recipe_tree=None, platform="android"):
        archive_path = self.root / "native.tar.gz"
        manifest = {
            "platform": platform,
            "label": "v0.4-alpha",
            "source_commit": source_commit,
            "recipe_tree_sha256": recipe_tree or self.recipe,
            "files": {"native/libexample.so": hashlib.sha256(self.payload).hexdigest()},
        }
        with tarfile.open(archive_path, "w:gz") as archive:
            for name, data in (
                ("MANIFEST.json", json.dumps(manifest).encode()),
                ("native/libexample.so", self.payload),
            ):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
        Path(f"{archive_path}.sha256").write_text(
            f"{hashlib.sha256(archive_path.read_bytes()).hexdigest()}  {archive_path.name}\n"
        )
        return archive_path

    def test_hashes_files_by_resolved_archive_offset_and_reads_aliases_once(self):
        archive_path = self.root / "ordered.tar.gz"
        earlier = b"earlier payload"
        later = b"later payload"
        files = {
            "native/later.bin": hashlib.sha256(later).hexdigest(),
            "native/alias.bin": hashlib.sha256(earlier).hexdigest(),
            "native/hardlink.bin": hashlib.sha256(earlier).hexdigest(),
            "native/earlier.bin": hashlib.sha256(earlier).hexdigest(),
        }
        manifest = {
            "platform": "android",
            "label": "v0.4-alpha",
            "source_commit": self.commit,
            "recipe_tree_sha256": self.recipe,
            "files": files,
        }
        with tarfile.open(archive_path, "w:gz") as archive:
            for name, data in (
                ("MANIFEST.json", json.dumps(manifest).encode()),
                ("native/earlier.bin", earlier),
                ("native/later.bin", later),
            ):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
            symlink = tarfile.TarInfo("native/alias.bin")
            symlink.type = tarfile.SYMTYPE
            symlink.linkname = "earlier.bin"
            archive.addfile(symlink)
            hardlink = tarfile.TarInfo("native/hardlink.bin")
            hardlink.type = tarfile.LNKTYPE
            hardlink.linkname = "native/earlier.bin"
            archive.addfile(hardlink)
        Path(f"{archive_path}.sha256").write_text(
            f"{hashlib.sha256(archive_path.read_bytes()).hexdigest()}  {archive_path.name}\n"
        )

        offsets = []
        original_extractfile = tarfile.TarFile.extractfile

        def record_file_offsets(archive, member, *args, **kwargs):
            if isinstance(member, tarfile.TarInfo) and member.name.startswith("native/"):
                offsets.append(member.offset_data)
            return original_extractfile(archive, member, *args, **kwargs)

        with (
            patch.object(tarfile.TarFile, "extractfile", record_file_offsets),
            patch("tool.audit_release_artifact.recipe_tree_sha256", return_value=self.recipe),
        ):
            verify_native(archive_path, "android", "v0.4-alpha", self.commit)

        self.assertEqual(len(offsets), 2)
        self.assertEqual(offsets, sorted(offsets))

    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_transitive_reupload_uses_manifest_source_recipe(self, recipe_tree, ensure_commit):
        archive = self.archive(self.commit)
        recipe_tree.return_value = self.recipe

        verify_native(archive, "android", "v0.4-alpha", "", allow_android_recipe_delta=True)

        ensure_commit.assert_called_once_with(self.commit)
        recipe_tree.assert_any_call(self.commit)

    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_rejects_transitive_manifest_with_unmatched_recipe(self, recipe_tree, ensure_commit):
        archive = self.archive(self.commit, "c" * 64)
        recipe_tree.return_value = self.recipe

        with self.assertRaisesRegex(RuntimeError, "producer recipe tree does not match its source commit"):
            verify_native(archive, "android", "v0.4-alpha", "", allow_android_recipe_delta=True)

        ensure_commit.assert_called_once_with(self.commit)

    @patch("tool.audit_release_artifact._git_output")
    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_legacy_recipe_reuse_after_only_build_guide_edits(self, recipe_tree, ensure_commit, git_output):
        changed_docs = "packages/cast/tool/FFMPEG_BUILD.md\npackages/transport/tool/LT_BUILD.md"
        git_output.side_effect = ["e" * 40, changed_docs]
        recipe_tree.side_effect = [self.recipe, "c" * 64, self.recipe, "c" * 64, self.recipe, self.recipe]

        verify_native(self.archive(self.commit), "android", "v0.4-alpha", "", allow_android_recipe_delta=True)

    @patch("tool.audit_release_artifact._git_output")
    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_android_reuse_still_rejects_native_recipe_edits(self, recipe_tree, ensure_commit, git_output):
        changed_files = "packages/cast/tool/FFMPEG_BUILD.md\npackages/playback/tool/build_libmpv_android.sh"
        git_output.side_effect = ["e" * 40, changed_files]
        recipe_tree.side_effect = [self.recipe, "c" * 64, self.recipe, "c" * 64]

        with self.assertRaisesRegex(RuntimeError, "recipe changes exceed"):
            verify_native(self.archive(self.commit), "android", "v0.4-alpha", "", allow_android_recipe_delta=True)

    @patch("tool.audit_release_artifact._git_output")
    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_windows_reuse_allows_ios_metal_mpv_patch_delta(self, recipe_tree, ensure_commit, git_output):
        git_output.side_effect = ["e" * 40, "packages/playback/tool/ios_metal_mpv.patch"]
        recipe_tree.side_effect = [self.recipe, "c" * 64, self.recipe, "c" * 64, self.recipe, self.recipe]

        verify_native(
            self.archive(self.commit, platform="windows"),
            "windows",
            "v0.4-alpha",
            "",
            allow_android_recipe_delta=True,
        )

    @patch("tool.audit_release_artifact._git_output")
    @patch("tool.audit_release_artifact.ensure_git_commit")
    @patch("tool.audit_release_artifact.recipe_tree_sha256")
    def test_ios_reuse_rejects_ios_metal_mpv_patch_delta(self, recipe_tree, ensure_commit, git_output):
        git_output.side_effect = ["e" * 40, "packages/playback/tool/ios_metal_mpv.patch"]
        recipe_tree.side_effect = [self.recipe, "c" * 64, self.recipe, "c" * 64]

        with self.assertRaisesRegex(RuntimeError, "recipe changes exceed"):
            verify_native(
                self.archive(self.commit, platform="ios"),
                "ios",
                "v0.4-alpha",
                "",
                allow_android_recipe_delta=True,
            )

    def test_relabel_preserves_payload_and_original_provenance(self):
        archive = self.archive(self.commit)

        relabel_native_archive(archive, "v0.4.1-alpha")

        with tarfile.open(archive, "r:gz") as packaged:
            manifest = json.load(packaged.extractfile("MANIFEST.json"))
            self.assertEqual(manifest["label"], "v0.4.1-alpha")
            self.assertEqual(manifest["source_commit"], self.commit)
            self.assertEqual(manifest["recipe_tree_sha256"], self.recipe)
            self.assertEqual(packaged.extractfile("native/libexample.so").read(), self.payload)
        checksum = Path(f"{archive}.sha256").read_text().split()[0]
        self.assertEqual(checksum, hashlib.sha256(archive.read_bytes()).hexdigest())
        with (
            patch("tool.audit_release_artifact.ensure_git_commit"),
            patch("tool.audit_release_artifact.recipe_tree_sha256", return_value=self.recipe),
        ):
            verify_native(archive, "android", "v0.4.1-alpha", "", allow_android_recipe_delta=True)

    def test_rejects_manifest_source_that_differs_from_producer_run(self):
        archive = self.archive(self.commit)

        with self.assertRaisesRegex(RuntimeError, "source commit does not match its producer run"):
            verify_native(archive, "android", "v0.4-alpha", "d" * 40)

    def test_rejects_forged_manifest_source_commit(self):
        archive = self.archive("not-a-commit")

        with self.assertRaisesRegex(RuntimeError, "native artifact source commit is invalid"):
            verify_native(archive, "android", "v0.4-alpha", "", allow_android_recipe_delta=True)


class WindowsInstallerAuditTest(unittest.TestCase):
    def test_isolates_install_paths_and_requires_complete_payload(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            installer = root / "setup.exe"
            installer.write_bytes(b"MZ")
            source = root / "release"
            (source / "data/flutter_assets").mkdir(parents=True)
            files = ("video_player.exe", "flutter_windows.dll", "data/flutter_assets/asset")
            for name in files:
                (source / name).write_bytes(name.encode())

            def simulate_install(command, **kwargs):
                installed = Path(next(arg[5:] for arg in command if arg.startswith("/DIR=")))
                self.assertEqual(installed.parent.parent, source.parent.resolve())
                self.assertEqual(Path(kwargs["env"]["TEMP"]), installed.parent)
                self.assertEqual(kwargs["env"]["TEMP"], kwargs["env"]["TMP"])
                self.assertIn("/NOICONS", command)
                (installed / "data/flutter_assets").mkdir(parents=True)
                for name in files[:2]:
                    (installed / name).write_bytes((source / name).read_bytes())
                (installed / "unins000.dat").write_bytes(
                    b"Inno Setup Uninstall Log (b)\x00C:\\Users\\fixture"
                )

            with patch("tool.audit_release_artifact.subprocess.run", side_effect=simulate_install):
                with self.assertRaisesRegex(RuntimeError, "every staged file"):
                    audit_installer(installer, source)


class AndroidArchitectureTest(unittest.TestCase):
    def test_rejects_phone_payload_in_tv_arm64_variant(self):
        badging = (
            "package: name='com.genotv.video_player'\n"
            "native-code: 'armeabi-v7a' 'arm64-v8a' 'x86_64'\n"
        )
        with patch("tool.audit_release_artifact.locate_tool", side_effect=lambda name: name), patch(
            "tool.audit_release_artifact.subprocess.check_output",
            side_effect=(badging, "CN=GenoTV CI Ephemeral", badging),
        ):
            check_android(Path("phone.apk"), "android-phone")
            with self.assertRaisesRegex(RuntimeError, "architecture set"):
                check_android(Path("tv.apk"), "android-tv-64")


class PackageSecretAuditTest(unittest.TestCase):
    def test_native_mbedtls_strings_are_distinct_from_pem_material(self):
        header = b"-----BEGIN PRIVATE KEY-----"
        for name in (
            "libmpv-2.dll",
            "Payload/Runner.app/Frameworks/Mbedcrypto.framework/Mbedcrypto",
            "GenoTV.app/Contents/Frameworks/Mbedcrypto.framework/Versions/A/Mbedcrypto",
        ):
            with self.subTest(name=name):
                self.assertEqual(sensitive_categories(name, header + b"\n\x00", []), ())
                self.assertEqual(
                    sensitive_categories(name, header + b"\nQUJDREVGR0g=\n\x00", []), ("private-key",)
                )
        self.assertEqual(sensitive_categories("unrelated.dll", header + b"\x00", []), ("private-key",))

    def test_android_libmpv_parser_literals_do_not_hide_pem_or_key_bodies(self):
        header = b"-----BEGIN PRIVATE KEY-----"
        for name in (
            "lib/arm64-v8a/libmpv.so",
            "lib/armeabi-v7a/libmpv.so",
            "lib/x86_64/libmpv.so",
        ):
            with self.subTest(name=name):
                self.assertEqual(
                    sensitive_categories(name, header + b"\n\x00", [], allow_android_mbedtls_marker=True), ()
                )
                self.assertEqual(
                    sensitive_categories(
                        name, header + b"\nQUJDREVGR0g=\n\x00", [], allow_android_mbedtls_marker=True
                    ),
                    ("private-key",),
                )


    def test_classifies_findings_without_returning_match_values(self):
        categories = sensitive_categories(
            "Payload/Runner.app/Frameworks/example.dylib",
            b"binary /Users/private-builder/work/GenoTV",
            [b"/Users/private-builder/work/GenoTV"],
        )

        self.assertEqual(categories, ("build-path",))
        self.assertNotIn("private-builder", repr(categories))

    def test_file_diagnostic_reports_redacted_category_and_safe_relative_name(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "video_player.exe"
            path.write_bytes(b"prefix /Users/private-builder/work/GenoTV suffix")

            detail = file_finding_diagnostic(
                "data/flutter_assets/AssetManifest.bin",
                path,
                [b"/Users/private-builder/work/GenoTV"],
            )

        self.assertEqual(
            detail,
            "entry=data/flutter_assets/AssetManifest.bin categories=build-path",
        )
        self.assertNotIn("private-builder", detail)
        self.assertNotIn("/Users/", detail)

    def test_safe_entry_names_keep_nested_relative_paths_and_reject_untrusted_paths(self):
        markers = [b"/Users/private-builder"]

        self.assertEqual(
            safe_package_entry_name("Payload/Runner.app!Frameworks/libsample.dylib", markers),
            "Payload/Runner.app!Frameworks/libsample.dylib",
        )
        self.assertEqual(
            safe_package_entry_name("Payload/Runner.app!/Users/private-builder/lib.dylib", markers),
            "[redacted-entry]",
        )
        self.assertEqual(safe_package_entry_name("Payload/../private.txt", markers), "[unsafe-entry]")
        self.assertEqual(safe_package_entry_name("/Users/private-builder/private.txt", markers), "[redacted-entry]")

    def test_allows_only_exact_hash_bound_mbedtls_parser_marker(self):
        name = "lib/arm64-v8a/libmpv.so"
        data = b"\x7fELF\x00-----BEGIN RSA PRIVATE KEY-----\x00"
        allowlist = {name: hashlib.sha256(data).hexdigest()}

        with patch("tool.audit_release_artifact.KNOWN_MBEDTLS_MARKER_LIBS", allowlist):
            self.assertEqual(
                sensitive_findings(name, data, [], allow_android_mbedtls_marker=True),
                0,
            )
            self.assertEqual(sensitive_findings(name, data, []), 1)
            self.assertEqual(
                sensitive_findings(
                    "lib/arm64-v8a/other.so",
                    data,
                    [],
                    allow_android_mbedtls_marker=True,
                ),
                1,
            )

    def test_rejects_pem_body_at_known_marker_path(self):
        name = "lib/arm64-v8a/libmpv.so"
        audited_bytes = b"\x7fELF\x00-----BEGIN RSA PRIVATE KEY-----\x00"
        changed_bytes = b"\x7fELF\x00-----BEGIN RSA PRIVATE KEY-----\nQUJDREVGR0g=\n"
        allowlist = {name: hashlib.sha256(audited_bytes).hexdigest()}

        with patch("tool.audit_release_artifact.KNOWN_MBEDTLS_MARKER_LIBS", allowlist):
            self.assertEqual(
                sensitive_findings(name, changed_bytes, [], allow_android_mbedtls_marker=True),
                1,
            )

    def test_rejects_software_generated_private_key_even_at_known_path(self):
        name = "lib/arm64-v8a/libmpv.so"
        audited_bytes = b"\x7fELF\x00-----BEGIN RSA PRIVATE KEY-----\x00"
        allowlist = {name: hashlib.sha256(audited_bytes).hexdigest()}
        pem = subprocess.check_output(
            ["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
            stderr=subprocess.DEVNULL,
        )

        with patch("tool.audit_release_artifact.KNOWN_MBEDTLS_MARKER_LIBS", allowlist):
            self.assertEqual(
                sensitive_findings(name, pem, [], allow_android_mbedtls_marker=True),
                1,
            )

    def test_keeps_other_secret_markers_active(self):
        self.assertEqual(sensitive_findings("assets/config.bin", b"Bearer abcdefghijklmnopqrstuvwxyz0123456789", []), 1)


class CliRequireReuseTest(unittest.TestCase):
    def test_android_require_reuse_forwards_flag_and_maps_status(self):
        argv = [
            "audit_release_artifact.py",
            "--platform",
            "android",
            "--reuse-native",
            "--require-reuse",
            "--native-run-id",
            "123",
        ]
        env = {"GITHUB_REF_NAME": "main", "GITHUB_REPOSITORY": "owner/repo"}
        with patch.object(sys, "argv", argv), patch.dict(os.environ, env, clear=False):
            with patch("tool.audit_release_artifact.reuse_native", return_value=True) as reuse_mock:
                self.assertEqual(main(), 0)
            reuse_mock.assert_called_once_with(
                "123", "android", "", "main", "owner/repo", True, relabel="", artifact_prefix="GenoTV"
            )

            with patch("tool.audit_release_artifact.reuse_native", return_value=False) as reuse_mock:
                self.assertEqual(main(), 1)
            reuse_mock.assert_called_once_with(
                "123", "android", "", "main", "owner/repo", True, relabel="", artifact_prefix="GenoTV"
            )

    def test_windows_require_reuse_forwards_flag(self):
        argv = [
            "audit_release_artifact.py",
            "--platform",
            "windows",
            "--reuse-native",
            "--require-reuse",
            "--native-run-id",
            "123",
        ]
        env = {"GITHUB_REF_NAME": "main", "GITHUB_REPOSITORY": "owner/repo"}
        with patch.object(sys, "argv", argv), patch.dict(os.environ, env, clear=False):
            with patch("tool.audit_release_artifact.reuse_native", return_value=True) as reuse_mock:
                self.assertEqual(main(), 0)
            reuse_mock.assert_called_once_with(
                "123", "windows", "", "main", "owner/repo", True, relabel="", artifact_prefix="GenoTV"
            )

    def test_macos_require_reuse_forwards_flag(self):
        argv = [
            "audit_release_artifact.py",
            "--platform",
            "macos",
            "--reuse-native",
            "--require-reuse",
            "--native-run-id",
            "123",
        ]
        env = {"GITHUB_REF_NAME": "main", "GITHUB_REPOSITORY": "owner/repo"}
        with patch.object(sys, "argv", argv), patch.dict(os.environ, env, clear=False):
            with patch("tool.audit_release_artifact.reuse_native", return_value=True) as reuse_mock:
                self.assertEqual(main(), 0)
            reuse_mock.assert_called_once_with(
                "123", "macos", "", "main", "owner/repo", True, relabel="", artifact_prefix="GenoTV"
            )

    def test_ios_and_tvos_require_reuse_and_artifact_prefix_forward(self):
        env = {"GITHUB_REF_NAME": "main", "GITHUB_REPOSITORY": "owner/repo"}
        for platform in ("ios", "tvos"):
            with self.subTest(platform=platform):
                argv = [
                    "audit_release_artifact.py",
                    "--platform",
                    platform,
                    "--reuse-native",
                    "--require-reuse",
                    "--artifact-prefix",
                    "GenoTV-Test",
                    "--native-run-id",
                    "123",
                ]
                with patch.object(sys, "argv", argv), patch.dict(os.environ, env, clear=False):
                    with patch("tool.audit_release_artifact.reuse_native", return_value=True) as reuse_mock:
                        self.assertEqual(main(), 0)
                    reuse_mock.assert_called_once_with(
                        "123",
                        platform,
                        "",
                        "main",
                        "owner/repo",
                        True,
                        relabel="",
                        artifact_prefix="GenoTV-Test",
                    )

    def test_non_native_platform_require_reuse_exits_with_parser_error(self):
        argv = [
            "audit_release_artifact.py",
            "--platform",
            "macos-dmg",
            "--reuse-native",
            "--require-reuse",
            "--native-run-id",
            "123",
        ]
        with patch.object(sys, "argv", argv), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as raised:
                main()
        self.assertEqual(raised.exception.code, 2)

    def test_reuse_native_lookup_uses_custom_artifact_prefix(self):
        commit = "a" * 40
        run_payload = {
            "id": 123,
            "head_branch": "main",
            "event": "workflow_dispatch",
            "path": ".github/workflows/release.yml",
            "head_sha": commit,
        }
        jobs_payload = {
            "jobs": [
                {
                    "name": "apple-mobile (tvos)",
                    "conclusion": "success",
                    "run_id": 123,
                    "head_sha": commit,
                }
            ]
        }
        artifacts_payload = {
            "artifacts": [
                {
                    "name": "GenoTV-Test-native-tvos-v0.4.3-alpha",
                    "expired": True,
                    "workflow_run": {"id": 123, "head_sha": commit, "head_branch": "main"},
                }
            ]
        }
        with tempfile.TemporaryDirectory() as temporary:
            with patch(
                "tool.audit_release_artifact._github_json",
                side_effect=(run_payload, jobs_payload, artifacts_payload),
            ):
                reason = _reuse_native_from_run(
                    "123",
                    "tvos",
                    "v0.4.3-alpha",
                    "main",
                    "owner/repo",
                    "tok",
                    Path(temporary) / "work",
                    "",
                    artifact_prefix="GenoTV-Test",
                )
            self.assertEqual(reason, "artifact inventory: matching artifact expired")

            with patch(
                "tool.audit_release_artifact._github_json",
                side_effect=(run_payload, jobs_payload, artifacts_payload),
            ):
                default_reason = _reuse_native_from_run(
                    "123",
                    "tvos",
                    "v0.4.3-alpha",
                    "main",
                    "owner/repo",
                    "tok",
                    Path(temporary) / "work",
                    "",
                )
            self.assertEqual(default_reason, "artifact inventory: matching artifact not found")

    def test_main_allows_reuse_from_merged_codex_release_branch(self):
        commit = "b" * 40
        run_payload = {
            "id": 456,
            "head_branch": "codex/genotv-v0.4-alpha-build",
            "event": "workflow_dispatch",
            "path": ".github/workflows/release.yml",
            "head_sha": commit,
        }
        jobs_payload = {
            "jobs": [
                {
                    "name": "apple-mobile (ios)",
                    "conclusion": "success",
                    "run_id": 456,
                    "head_sha": commit,
                }
            ]
        }
        artifacts_payload = {
            "artifacts": [
                {
                    "id": 999,
                    "name": "GenoTV-native-ios-v0.5.0-alpha",
                    "expired": True,
                    "workflow_run": {
                        "id": 456,
                        "head_sha": commit,
                        "head_branch": "codex/genotv-v0.4-alpha-build",
                    },
                }
            ]
        }
        with tempfile.TemporaryDirectory() as temporary:
            with patch(
                "tool.audit_release_artifact._github_json",
                side_effect=(run_payload, jobs_payload, artifacts_payload),
            ):
                reason = _reuse_native_from_run(
                    "456",
                    "ios",
                    "v0.5.0-alpha",
                    "main",
                    "owner/repo",
                    "tok",
                    Path(temporary) / "work",
                    "",
                )
            # Passed run-branch validation and reached artifact-expiry check.
            self.assertEqual(reason, "artifact inventory: matching artifact expired")

            other_branch = {**run_payload, "head_branch": "feature/unrelated"}
            with patch(
                "tool.audit_release_artifact._github_json",
                side_effect=(other_branch,),
            ):
                rejected = _reuse_native_from_run(
                    "456",
                    "ios",
                    "v0.5.0-alpha",
                    "main",
                    "owner/repo",
                    "tok",
                    Path(temporary) / "work",
                    "",
                )
            self.assertEqual(rejected, "run validation: ref mismatch")


class VersionParityAuditTest(unittest.TestCase):
    def _write_repo(
        self,
        root: Path,
        *,
        app_version: str = "0.4.1+16",
        test_app_version: str = "0.4.1+16",
        debug_log_version: str = "0.4.1+16",
    ) -> None:
        (root / "app").mkdir(parents=True, exist_ok=True)
        (root / "test_app").mkdir(parents=True, exist_ok=True)
        (root / "packages/core/lib/src/logging").mkdir(parents=True, exist_ok=True)
        (root / "app/pubspec.yaml").write_text(f"name: video_player\nversion: {app_version}\n", encoding="utf-8")
        (root / "test_app/pubspec.yaml").write_text(
            f"name: genotv_test\nversion: {test_app_version}\n", encoding="utf-8"
        )
        (root / "packages/core/lib/src/logging/debug_log.dart").write_text(
            "const _raw = String.fromEnvironment(\n"
            "  'GENOTV_APP_VERSION',\n"
            f"  defaultValue: '{debug_log_version}',\n"
            ");\n",
            encoding="utf-8",
        )

    def test_current_repository_passes_version_parity(self):
        repo_root = Path(__file__).resolve().parent.parent
        test_pubspec = repo_root / "test_app/pubspec.yaml"
        version = check_version_parity(repo_root, require_test_app=test_pubspec.exists())
        self.assertEqual(version, read_pubspec_version(repo_root / "app/pubspec.yaml"))
        if test_pubspec.exists():
            self.assertEqual(version, read_pubspec_version(test_pubspec))
        self.assertEqual(
            version,
            read_debug_log_default_version(repo_root / "packages/core/lib/src/logging/debug_log.dart"),
        )
        self.assertNotEqual(version, "0.4.0+2")

    def test_rejects_mismatched_test_app_version(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self._write_repo(root, app_version="0.4.3+1", test_app_version="0.4.0+20", debug_log_version="0.4.3+1")
            with self.assertRaisesRegex(RuntimeError, r"test_app/pubspec\.yaml"):
                check_version_parity(root)

    def test_rejects_mismatched_debug_log_fallback_and_stale_version(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self._write_repo(root, app_version="0.4.3+1", test_app_version="0.4.3+1", debug_log_version="0.4.0+2")
            with self.assertRaisesRegex(RuntimeError, r"Stale version fallback '0\.4\.0\+2'"):
                check_version_parity(root)

            self._write_repo(root, app_version="0.4.3+1", test_app_version="0.4.3+1", debug_log_version="0.4.2+1")
            with self.assertRaisesRegex(RuntimeError, r"debug_log\.dart defaultValue"):
                check_version_parity(root)

    def test_rejects_missing_or_mismatched_genotv_app_version(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self._write_repo(root, app_version="0.4.3+2", test_app_version="0.4.3+2", debug_log_version="0.4.3+2")
            self.assertEqual(
                check_version_parity(root, expected_app_version="0.4.3+2", require_app_version=True),
                "0.4.3+2",
            )
            with self.assertRaisesRegex(RuntimeError, r"GENOTV_APP_VERSION is missing or empty"):
                check_version_parity(root, expected_app_version="", require_app_version=True)
            with self.assertRaisesRegex(RuntimeError, r"GENOTV_APP_VERSION"):
                check_version_parity(root, expected_app_version="0.4.1+16", require_app_version=True)

    def test_cli_check_version_parity_maps_exit_status(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self._write_repo(root, app_version="0.4.3+5", test_app_version="0.4.3+5", debug_log_version="0.4.3+5")
            ok_argv = [
                "audit_release_artifact.py",
                "--check-version-parity",
                "--repo-root",
                str(root),
                "--expected-app-version",
                "0.4.3+5",
                "--require-app-version",
            ]
            with patch.object(sys, "argv", ok_argv), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(main(), 0)

            missing_argv = [
                "audit_release_artifact.py",
                "--check-version-parity",
                "--repo-root",
                str(root),
                "--require-app-version",
            ]
            with patch.object(sys, "argv", missing_argv), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(main(), 1)

    def test_version_parity_without_test_app_respects_require_test_app_flag(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "packages/core/lib/src/logging").mkdir(parents=True, exist_ok=True)
            (root / "app/pubspec.yaml").write_text("name: video_player\nversion: 0.4.3+6\n", encoding="utf-8")
            (root / "packages/core/lib/src/logging/debug_log.dart").write_text(
                "const _raw = String.fromEnvironment(\n"
                "  'GENOTV_APP_VERSION',\n"
                "  defaultValue: '0.4.3+6',\n"
                ");\n",
                encoding="utf-8",
            )
            self.assertEqual(
                check_version_parity(root, expected_app_version="0.4.3+6", require_test_app=False),
                "0.4.3+6",
            )
            with self.assertRaisesRegex(RuntimeError, r"test_app/pubspec\.yaml missing"):
                check_version_parity(root, expected_app_version="0.4.3+6", require_test_app=True)

            ok_argv = [
                "audit_release_artifact.py",
                "--check-version-parity",
                "--repo-root",
                str(root),
                "--expected-app-version",
                "0.4.3+6",
                "--require-app-version",
            ]
            with patch.object(sys, "argv", ok_argv), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(main(), 0)

            strict_argv = [*ok_argv, "--require-test-app"]
            with patch.object(sys, "argv", strict_argv), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(main(), 1)

    def test_check_apple_and_android_enforce_expected_version(self):
        import plistlib

        plist = plistlib.dumps(
            {
                "CFBundleIdentifier": "com.genotv.videoplayer",
                "CFBundleShortVersionString": "0.4.1",
                "CFBundleVersion": "16",
            }
        )
        check_apple("tvos", [("Payload/Runner.app/Info.plist", plist)], expected_version="0.4.1+16")
        with self.assertRaisesRegex(RuntimeError, "CFBundleShortVersionString"):
            check_apple("tvos", [("Payload/Runner.app/Info.plist", plist)], expected_version="0.4.3+16")
        with self.assertRaisesRegex(RuntimeError, "CFBundleVersion"):
            check_apple("tvos", [("Payload/Runner.app/Info.plist", plist)], expected_version="0.4.1+99")

        badging = (
            "package: name='com.genotv.video_player' versionCode='16' versionName='0.4.1'\n"
            "native-code: 'arm64-v8a'\n"
        )
        split64_badging = (
            "package: name='com.genotv.video_player' versionCode='2021' versionName='0.4.4'\n"
            "native-code: 'arm64-v8a'\n"
        )
        split32_badging = (
            "package: name='com.genotv.video_player' versionCode='1021' versionName='0.4.4'\n"
            "native-code: 'armeabi-v7a'\n"
        )
        phone_badging = (
            "package: name='com.genotv.video_player' versionCode='21' versionName='0.4.4'\n"
            "native-code: 'armeabi-v7a' 'arm64-v8a' 'x86_64'\n"
        )
        def fake_output(cmd, **_kwargs):
            tool = Path(cmd[0]).name
            if tool == "apksigner":
                return "CN=GenoTV CI Ephemeral"
            apk = Path(cmd[-1]).name
            return {
                "tv.apk": badging,
                "tv64.apk": split64_badging,
                "tv32.apk": split32_badging,
                "phone.apk": phone_badging,
            }[apk]

        with patch("tool.audit_release_artifact.locate_tool", side_effect=lambda name: name), patch(
            "tool.audit_release_artifact.subprocess.check_output",
            side_effect=fake_output,
        ):
            check_android(Path("tv.apk"), "android-tv-64", expected_version="0.4.1+16")
            with self.assertRaisesRegex(RuntimeError, "versionName"):
                check_android(Path("tv.apk"), "android-tv-64", expected_version="0.4.3+16")
            check_android(Path("phone.apk"), "android-phone", expected_version="0.4.4+21")
            check_android(Path("tv64.apk"), "android-tv-64", expected_version="0.4.4+21")
            check_android(Path("tv32.apk"), "android-tv-32", expected_version="0.4.4+21")
            with self.assertRaisesRegex(RuntimeError, "versionCode"):
                check_android(Path("tv64.apk"), "android-tv-64", expected_version="0.4.4+16")
            with self.assertRaisesRegex(RuntimeError, "versionCode"):
                check_android(Path("tv32.apk"), "android-tv-64", expected_version="0.4.4+21")
            with self.assertRaisesRegex(RuntimeError, "versionCode"):
                check_android(Path("tv64.apk"), "android-tv-32", expected_version="0.4.4+21")


if __name__ == "__main__":
    unittest.main()
