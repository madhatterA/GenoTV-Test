import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

class _FakeInstaller implements PlatformUpdateInstaller {
  _FakeInstaller({
    required this.target,
    this.canInstall = true,
    this.installResult = const UpdateInstallResult(
      UpdateInstallResultKind.launched,
    ),
  });

  final UpdatePlatformTarget target;
  bool canInstall;
  UpdateInstallResult installResult;
  int installCalls = 0;
  int openSettingsCalls = 0;
  String? lastInstalledPath;

  @override
  Future<UpdatePlatformTarget> detectTarget() async => target;

  @override
  Future<bool> canRequestPackageInstalls() async => canInstall;

  @override
  Future<void> openUnknownSourcesSettings() async {
    openSettingsCalls++;
    canInstall = true;
  }

  @override
  Future<UpdateInstallResult> install({
    required String filePath,
    required String updatesDir,
  }) async {
    installCalls++;
    lastInstalledPath = filePath;
    return installResult;
  }
}

void main() {
  group('Sha256Digest', () {
    test('matches standard SHA-256 vectors', () {
      expect(
        sha256BytesHex(utf8.encode('')),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256BytesHex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256BytesHex(
          utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('streams file across multiple chunks accurately', () async {
      final dir = await Directory.systemTemp.createTemp('genotv_sha_test_');
      addTearDown(() => dir.delete(recursive: true));
      final payload = List<int>.generate(200 * 1024, (i) => i % 251);
      final file = File('${dir.path}/sample.bin')..writeAsBytesSync(payload);

      expect(await sha256FileHex(file), sha256BytesHex(payload));
    });
  });

  group('Version comparison', () {
    test('parses semver, prerelease, build, and release title', () {
      final v1 = parseAppVersion('0.4.5+22')!;
      expect(v1.major, 0);
      expect(v1.minor, 4);
      expect(v1.patch, 5);
      expect(v1.prerelease, isNull);
      expect(v1.buildNumber, 22);

      final v2 = resolveRemoteVersion(
        tagName: 'v0.4.5-alpha',
        releaseName: 'GenoTV v0.4.5-alpha (0.4.5+25)',
      )!;
      expect(v2.isPrerelease, isTrue);
      expect(v2.buildNumber, 25);
    });

    test('compares versions strictly according to rules', () {
      // Newer core version
      expect(
        isRemoteVersionNewer(localVersion: '0.4.5+22', remoteTag: 'v0.4.6'),
        isTrue,
      );
      expect(
        isRemoteVersionNewer(localVersion: '0.4.5+22', remoteTag: 'v1.0.0'),
        isTrue,
      );
      // Local prerelease -> remote stable on same core
      expect(
        isRemoteVersionNewer(
          localVersion: '0.4.5-alpha+22',
          remoteTag: 'v0.4.5',
        ),
        isTrue,
      );
      // Same core & prerelease status, higher build number
      expect(
        isRemoteVersionNewer(
          localVersion: '0.4.5+22',
          remoteTag: 'v0.4.5',
          remoteName: 'GenoTV v0.4.5 (0.4.5+23)',
        ),
        isTrue,
      );
      // Equal versions never prompt
      expect(
        isRemoteVersionNewer(localVersion: '0.4.5+22', remoteTag: 'v0.4.5+22'),
        isFalse,
      );
      expect(
        isRemoteVersionNewer(localVersion: '0.4.5+22', remoteTag: 'v0.4.5'),
        isFalse,
      );
      // Downgrades never prompt
      expect(
        isRemoteVersionNewer(localVersion: '0.4.5+22', remoteTag: 'v0.4.4'),
        isFalse,
      );
      expect(
        isRemoteVersionNewer(
          localVersion: '0.4.5+22',
          remoteTag: 'v0.4.5-alpha',
        ),
        isFalse,
      );
      expect(
        isRemoteVersionNewer(
          localVersion: '0.4.5+22',
          remoteTag: 'v0.4.5+21',
        ),
        isFalse,
      );
    });
  });

  group('Asset selection & SHA256SUMS parsing', () {
    final assets = <Map<String, Object?>>[
      {'name': 'GenoTV-Test-v0.5.0-macos.dmg', 'browser_download_url': 'https://example/test.dmg'},
      {'name': 'GenoTV-v0.5.0-macos.dmg', 'browser_download_url': 'https://example/mac.dmg'},
      {'name': 'GenoTV-v0.5.0-windows-setup.exe', 'browser_download_url': 'https://example/win.exe'},
      {'name': 'GenoTV-v0.5.0-android-phone.apk', 'browser_download_url': 'https://example/phone.apk'},
      {'name': 'GenoTV-v0.5.0-android-tv-64.apk', 'browser_download_url': 'https://example/tv64.apk'},
      {'name': 'GenoTV-v0.5.0-android-tv-32.apk', 'browser_download_url': 'https://example/tv32.apk'},
      {'name': 'GenoTV-v0.5.0-ios-unsigned.ipa', 'browser_download_url': 'https://example/ios.ipa'},
    ];

    test('selects exact production asset for all 6 targets', () {
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.macos, tagName: 'v0.5.0')?['name'],
        'GenoTV-v0.5.0-macos.dmg',
      );
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.windows, tagName: 'v0.5.0')?['name'],
        'GenoTV-v0.5.0-windows-setup.exe',
      );
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.androidPhone, tagName: 'v0.5.0')?['name'],
        'GenoTV-v0.5.0-android-phone.apk',
      );
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.androidTv64, tagName: 'v0.5.0')?['name'],
        'GenoTV-v0.5.0-android-tv-64.apk',
      );
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.androidTv32, tagName: 'v0.5.0')?['name'],
        'GenoTV-v0.5.0-android-tv-32.apk',
      );
      expect(
        selectAssetForTarget(assets, UpdatePlatformTarget.unsupported, tagName: 'v0.5.0'),
        isNull,
      );
    });

    test('parses SHA256SUMS.txt and asset digest fallback', () {
      const h1 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
      const h2 = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      final parsed = parseSha256Sums('''
# comment
$h1  GenoTV-v0.5.0-macos.dmg
$h2 *dist/GenoTV-v0.5.0-windows-setup.exe
''');
      expect(parsed['GenoTV-v0.5.0-macos.dmg'], h1);
      expect(parsed['GenoTV-v0.5.0-windows-setup.exe'], h2);
      expect(normalizeSha256Digest('sha256:${h1.toUpperCase()}'), h1);
      expect(normalizeSha256Digest('not-a-hash'), isNull);
    });
  });

  group('GitHubReleaseChecker & UpdateDownloader', () {
    late HttpServer server;
    late Directory tempDir;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      tempDir = await Directory.systemTemp.createTemp('genotv_update_test_');
    });

    tearDown(() async {
      await server.close(force: true);
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    Uri url(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

    test('parses release with SHA256SUMS.txt and falls back to asset digest', () async {
      final fileBytes = utf8.encode('fake-installer-binary-data' * 100);
      final validHash = sha256BytesHex(fileBytes);
      var includeSums = true;

      server.listen((req) async {
        if (req.uri.path == '/latest') {
          final json = {
            'tag_name': 'v0.5.0',
            'name': 'GenoTV v0.5.0 (0.5.0+30)',
            'body': 'Bug fixes and improvements',
            'html_url': 'https://github.com/madhatterA/GenoTV/releases/tag/v0.5.0',
            'draft': false,
            'prerelease': false,
            'assets': [
              {
                'name': 'GenoTV-v0.5.0-macos.dmg',
                'browser_download_url': url('/asset.dmg').toString(),
                'size': fileBytes.length,
                'digest': 'sha256:$validHash',
              },
              if (includeSums)
                {
                  'name': 'SHA256SUMS.txt',
                  'browser_download_url': url('/SHA256SUMS.txt').toString(),
                  'size': 128,
                },
            ],
          };
          req.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(json));
        } else if (req.uri.path == '/SHA256SUMS.txt') {
          req.response.write('$validHash  GenoTV-v0.5.0-macos.dmg\n');
        } else if (req.uri.path == '/asset.dmg') {
          req.response
            ..headers.contentLength = fileBytes.length
            ..add(fileBytes);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final checker = GitHubReleaseChecker(endpoint: url('/latest'));
      final res1 = await checker.check(
        currentVersion: '0.4.5+22',
        target: UpdatePlatformTarget.macos,
      );
      expect(res1, isA<UpdateCheckAvailable>());
      final release1 = (res1 as UpdateCheckAvailable).release;
      expect(release1.expectedSha256, validHash);
      expect(release1.buildNumber, 30);

      // Verify digest fallback when SHA256SUMS.txt is absent.
      includeSums = false;
      final res2 = await checker.check(
        currentVersion: '0.4.5+22',
        target: UpdatePlatformTarget.macos,
      );
      expect((res2 as UpdateCheckAvailable).release.expectedSha256, validHash);

      // Download and verify SHA-256 match.
      final downloader = UpdateDownloader(progressInterval: Duration.zero);
      final progresses = <double>[];
      var verifyingCalled = false;
      final path = await downloader.download(
        release: release1,
        updatesDir: tempDir,
        currentVersion: '0.4.5+22',
        token: UpdateDownloadToken(),
        onProgress: (_, _, p) {
          if (p != null) progresses.add(p);
        },
        onVerifying: () => verifyingCalled = true,
      );
      expect(File(path).existsSync(), isTrue);
      expect(File('$path.part').existsSync(), isFalse);
      expect(verifyingCalled, isTrue);
      expect(progresses.first, 0.0);
      expect(progresses.last, 1.0);

      // Mismatch must delete .part and throw.
      final badRelease = UpdateRelease(
        tagName: release1.tagName,
        version: release1.version,
        releaseName: release1.releaseName,
        releaseNotes: release1.releaseNotes,
        htmlUrl: release1.htmlUrl,
        assetName: 'bad-release.dmg',
        downloadUrl: release1.downloadUrl,
        assetSizeBytes: release1.assetSizeBytes,
        expectedSha256: '0' * 64,
      );
      await expectLater(
        () => downloader.download(
          release: badRelease,
          updatesDir: tempDir,
          currentVersion: '0.4.5+22',
          token: UpdateDownloadToken(),
        ),
        throwsA(isA<UpdateFailure>()),
      );
      expect(File('${tempDir.path}/bad-release.dmg').existsSync(), isFalse);
      expect(File('${tempDir.path}/bad-release.dmg.part').existsSync(), isFalse);
    });

    test('ignores draft and prerelease entries', () async {
      var mode = 'draft';
      server.listen((req) async {
        req.response
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'tag_name': 'v9.9.9',
              'draft': mode == 'draft',
              'prerelease': mode == 'pre',
              'assets': [],
            }),
          );
        await req.response.close();
      });
      final checker = GitHubReleaseChecker(endpoint: url('/latest'));
      expect(
        await checker.check(
          currentVersion: '0.4.5+22',
          target: UpdatePlatformTarget.macos,
        ),
        isA<UpdateCheckUpToDate>(),
      );
      mode = 'pre';
      expect(
        await checker.check(
          currentVersion: '0.4.5+22',
          target: UpdatePlatformTarget.macos,
        ),
        isA<UpdateCheckUpToDate>(),
      );
    });
  });

  group('Installer helper scripts', () {
    test('resolves macOS .app bundle and generates rollback-safe script', () {
      expect(
        resolveMacOsAppBundlePath('/Applications/GenoTV.app/Contents/MacOS/GenoTV'),
        '/Applications/GenoTV.app',
      );
      expect(resolveMacOsAppBundlePath('/usr/local/bin/dart'), isNull);
      final script = buildMacOsInstallScript(
        appPid: 1234,
        dmgPath: '/tmp/GenoTV-v0.5.0-macos.dmg',
        appBundlePath: '/Applications/GenoTV.app',
        mountPoint: '/tmp/mount',
        logPath: '/tmp/install.log',
        scriptPath: '/tmp/apply_update.sh',
      );
      expect(script, contains('hdiutil attach'));
      expect(script, contains('ditto'));
      expect(script, contains('com.apple.quarantine'));
      expect(script, contains('rolling back'));
    });

    test('generates Windows Inno Setup script with relaunch', () {
      final script = buildWindowsInstallScript(
        appPid: 4321,
        installerPath: r'C:\cache\GenoTV-v0.5.0-windows-setup.exe',
        executablePath: r'C:\Users\me\AppData\Local\Programs\GenoTV\video_player.exe',
        logPath: r'C:\cache\install.log',
      );
      expect(script, contains('/SILENT /CLOSEAPPLICATIONS /RESTARTAPPLICATIONS /NORESTART'));
      expect(script, contains('start "" "%APP_EXE%"'));
    });
  });

  group('DefaultAppUpdateController state machine', () {
    late HttpServer server;
    late Directory tempDir;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      tempDir = await Directory.systemTemp.createTemp('genotv_ctrl_test_');
    });

    tearDown(() async {
      await server.close(force: true);
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    test('runs full check -> available -> download -> verifying -> ready -> install flow', () async {
      final payload = utf8.encode('installer-bytes' * 64);
      final hash = sha256BytesHex(payload);
      server.listen((req) async {
        if (req.uri.path == '/latest') {
          req.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'tag_name': 'v0.6.0',
                'name': 'GenoTV v0.6.0',
                'body': 'Release notes',
                'html_url': 'https://example/release',
                'draft': false,
                'prerelease': false,
                'assets': [
                  {
                    'name': 'GenoTV-v0.6.0-android-phone.apk',
                    'browser_download_url': 'http://127.0.0.1:${server.port}/app.apk',
                    'size': payload.length,
                    'digest': 'sha256:$hash',
                  },
                ],
              }),
            );
        } else {
          req.response
            ..headers.contentLength = payload.length
            ..add(payload);
        }
        await req.response.close();
      });

      final installer = _FakeInstaller(
        target: UpdatePlatformTarget.androidPhone,
        canInstall: false,
        installResult: const UpdateInstallResult(
          UpdateInstallResultKind.permissionRequired,
          message: 'Permission required',
        ),
      );
      String? savedSkip;
      bool? savedAutoCheck;
      final ctrl = DefaultAppUpdateController(
        currentVersion: '0.4.5+22',
        installer: installer,
        checker: GitHubReleaseChecker(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/latest'),
        ),
        downloader: UpdateDownloader(progressInterval: Duration.zero),
        updatesDirectory: tempDir,
        initialAutoCheckEnabled: true,
        onSaveAutoCheck: (v) async => savedAutoCheck = v,
        onSaveSkippedVersion: (v) async => savedSkip = v,
      );
      final states = <UpdateStatus>[];
      final sub = ctrl.stateStream.listen((s) => states.add(s.status));

      await ctrl.initialize();
      expect(ctrl.state.isSupported, isTrue);

      await ctrl.checkForUpdates(manual: true);
      expect(ctrl.state.status, UpdateStatus.available);

      await ctrl.startDownload();
      expect(ctrl.state.status, UpdateStatus.readyToInstall);
      expect(states, contains(UpdateStatus.verifying));

      // First install reports permissionRequired on Android.
      await ctrl.installAndReopen();
      expect(ctrl.state.status, UpdateStatus.readyToInstall);
      expect(ctrl.state.permissionRequired, isTrue);

      await ctrl.openInstallPermissionSettings();
      expect(installer.openSettingsCalls, 1);
      expect(ctrl.state.permissionRequired, isFalse);

      installer.installResult = const UpdateInstallResult(
        UpdateInstallResultKind.launched,
      );
      await ctrl.installAndReopen();
      expect(installer.installCalls, 2);

      await ctrl.setAutoCheckEnabled(false);
      expect(savedAutoCheck, isFalse);
      await ctrl.skipCurrentVersion();
      expect(savedSkip, 'v0.6.0');
      expect(ctrl.state.status, UpdateStatus.idle);

      // Auto-check respects skipped version.
      await ctrl.checkForUpdates(manual: false);
      expect(ctrl.state.status, UpdateStatus.idle);

      // Manual check still surfaces skipped version.
      await ctrl.checkForUpdates(manual: true);
      expect(ctrl.state.status, UpdateStatus.readyToInstall);

      await sub.cancel();
      await ctrl.dispose();
      // Idempotent dispose.
      await ctrl.dispose();
    });

    test('disables completely on unsupported platforms (iOS/tvOS)', () async {
      final ctrl = DefaultAppUpdateController(
        currentVersion: '0.4.5+22',
        installer: _FakeInstaller(target: UpdatePlatformTarget.unsupported),
        checker: GitHubReleaseChecker(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/latest'),
        ),
        downloader: UpdateDownloader(),
        updatesDirectory: tempDir,
        initialAutoCheckEnabled: true,
      );
      await ctrl.initialize();
      expect(ctrl.state.isSupported, isFalse);
      await ctrl.checkForUpdates(manual: true);
      expect(ctrl.state.isSupported, isFalse);
      expect(ctrl.state.status, UpdateStatus.idle);
      await ctrl.dispose();
    });

    test('cleans up stale installers and .part files', () async {
      final oldFile = File('${tempDir.path}/GenoTV-v0.4.4-macos.dmg')
        ..writeAsStringSync('old');
      final partFile = File('${tempDir.path}/GenoTV-v0.5.0-macos.dmg.part')
        ..writeAsStringSync('part');
      final newerFile = File('${tempDir.path}/GenoTV-v0.6.0-macos.dmg')
        ..writeAsStringSync('new');

      final ctrl = DefaultAppUpdateController(
        currentVersion: '0.4.5+22',
        installer: _FakeInstaller(target: UpdatePlatformTarget.macos),
        checker: GitHubReleaseChecker(),
        downloader: UpdateDownloader(),
        updatesDirectory: tempDir,
        initialAutoCheckEnabled: true,
      );
      await ctrl.initialize();
      await ctrl.cleanupStaleUpdates();
      expect(oldFile.existsSync(), isFalse);
      expect(partFile.existsSync(), isFalse);
      expect(newerFile.existsSync(), isTrue);
      await ctrl.dispose();
    });
  });
}
