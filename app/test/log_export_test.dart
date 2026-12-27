import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/log_export.dart';

void main() {
  late Directory dir;
  late LogStore store;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('exp');
    File('${dir.path}/a.log')
      ..writeAsStringSync('first\n')
      ..setLastModifiedSync(DateTime(2026, 1, 1));
    File('${dir.path}/b.log')
      ..writeAsStringSync('second\n')
      ..setLastModifiedSync(DateTime(2026, 1, 2));
    store = LogStore(dir);
  });
  tearDown(() => dir.delete(recursive: true));

  final when = DateTime(2026, 11, 2, 9, 5, 7);
  const info = 'os: test\nappVersion: 0.2.1+3';
  const expected = 'first\nsecond\n\n=== Device info ===\nos: test\nappVersion: 0.2.1+3\n';

  test('file name: genotv_log_<version>_<timestamp>.txt', () {
    expect(logFileName('0.2.1+3', when), 'genotv_log_0.2.1-3_20261102-090507.txt');
  });

  test('content: logs oldest first, then the device block', () async {
    expect(await logFileText(store, info), expected);
  });

  test('macOS/Linux save to the real Desktop, even from a sandbox container', () async {
    final home = await Directory.systemTemp.createTemp('home');
    addTearDown(() => home.delete(recursive: true));
    final container = '${home.path}/Library/Containers/com.x/Data';
    final path = await saveLogs(store, info, version: '0.2.1+3', now: when, os: 'macos', home: container);
    expect(path, '${home.path}/Desktop/genotv_log_0.2.1-3_20261102-090507.txt');
    expect(File(path).readAsStringSync(), expected);
  });

  test('iOS saves to the app Documents folder', () async {
    final docs = await Directory.systemTemp.createTemp('docs');
    addTearDown(() => docs.delete(recursive: true));
    final path = await saveLogs(store, info, version: '0.2.1+3', now: when, os: 'ios', documents: () async => docs);
    expect(path, '${docs.path}/genotv_log_0.2.1-3_20261102-090507.txt');
    expect(File(path).readAsStringSync(), expected);
  });

  test('Android hands name and text to the Downloads slot and returns its path', () async {
    String? gotName;
    String? gotText;
    final path = await saveLogs(
      store,
      info,
      version: '0.2.1+3',
      now: when,
      os: 'android',
      saveToDownloads: (name, text) async {
        gotName = name;
        gotText = text;
        return 'Download/$name';
      },
    );
    expect(gotName, 'genotv_log_0.2.1-3_20261102-090507.txt');
    expect(gotText, expected);
    expect(path, 'Download/$gotName');
  });

  test('realHome leaves a normal home alone', () {
    expect(realHome('/Users/a'), '/Users/a');
    expect(realHome('/Users/a/Library/Containers/x/Data'), '/Users/a');
  });

  test('logPlaceName uses the file browser words per OS', () {
    expect(logPlaceName('/var/x/a.txt', os: 'ios'), 'Files \u2192 On My iPhone \u2192 GenoTV');
    expect(logPlaceName('/storage/emulated/0/Download/a.txt', os: 'android'), 'Downloads/a.txt');
    expect(logPlaceName('/Users/me/Desktop/a.txt', os: 'macos'), '/Users/me/Desktop/a.txt');
  });

  test(
    'diagnostic export scrubs cookies, bearer tokens, API keys, signed URLs, usernames and excludes session/plist files',
    () async {
      final support = await Directory.systemTemp.createTemp('exp-support-');
      addTearDown(() => support.delete(recursive: true));

      File('${dir.path}/c.log')
        ..writeAsStringSync(
          'Cookie: sid=SUPER_SECRET_COOKIE_123; theme=dark\n'
          'Set-Cookie: auth=SECRET_SET_COOKIE_456; HttpOnly\n'
          'Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.SECRET_JWT_PAYLOAD.SIG\n'
          'tmdb_key=TMDB_USER_SECRET_KEY_789 ccloud_key=CCLOUD_SECRET_999\n'
          'https://cdn.example/video/file.mkv?sig=SIGNED_STREAM_SIG_111&token=URL_TOKEN_222&lang=en\n'
          'https://cdn.example/api/SUPERLONGOPAQUESIGNEDTOKEN1234567890\n'
          'Path: /Users/privateuser/Library/Application Support/genotv\n'
          'WinPath: C:\\Users\\winprivate\\AppData\\Local\\genotv\n',
        )
        ..setLastModifiedSync(DateTime(2026, 1, 3));

      // Mock excluded session & plist files.
      final sessionFile = File('${support.path}/.thirtynama-session.json')
        ..writeAsStringSync('{"cookie":"NEVER_EXPORT_SESSION_COOKIE"}');
      final plistFile = File('${support.path}/com.genotv.plist')
        ..writeAsStringSync('<plist>NEVER_EXPORT_PLIST_SECRET</plist>');
      expect(isExcludedDiagnosticFile(sessionFile.path), isTrue);
      expect(isExcludedDiagnosticFile(plistFile.path), isTrue);

      final routesFile = File('${support.path}/routes.json')
        ..writeAsStringSync(
          '{"targets":{"meta":{"https://meta.genotv.net":{"result":"working","ms":120}}}}',
        );
      final settingsFile = File('${support.path}/settings.json')
        ..writeAsStringSync(
          '{"app.language":"fa","ccloud_api_key":"SECRET_SETTINGS_KEY_888","playback.hdr":"auto"}',
        );

      final exported = await logFileText(
        store,
        'os: macos\nlogFolder: /Users/privateuser/logs',
        routesFile: routesFile,
        settingsFile: settingsFile,
      );

      // Excluded files passed directly are refused cleanly.
      final excludedExport = await logFileText(
        store,
        info,
        routesFile: sessionFile,
        settingsFile: plistFile,
      );
      expect(excludedExport, isNot(contains('NEVER_EXPORT_SESSION_COOKIE')));
      expect(excludedExport, isNot(contains('NEVER_EXPORT_PLIST_SECRET')));

      // Zero sensitive substrings leak.
      for (final secret in const [
        'SUPER_SECRET_COOKIE_123',
        'SECRET_SET_COOKIE_456',
        'SECRET_JWT_PAYLOAD',
        'TMDB_USER_SECRET_KEY_789',
        'CCLOUD_SECRET_999',
        'SIGNED_STREAM_SIG_111',
        'URL_TOKEN_222',
        'SUPERLONGOPAQUESIGNEDTOKEN1234567890',
        'SECRET_SETTINGS_KEY_888',
        'privateuser',
        'winprivate',
      ]) {
        expect(exported, isNot(contains(secret)), reason: 'leaked $secret');
      }

      // Non-secret summaries are preserved.
      expect(exported, contains('=== Routes ==='));
      expect(exported, contains('meta: https://meta.genotv.net=working(120ms)'));
      expect(exported, contains('=== Settings ==='));
      expect(exported, contains('app.language: fa'));
      expect(exported, contains('lang=en'));
      expect(exported, contains('[REDACTED]'));
      expect(exported, contains('/Users/[USER]/'));
      expect(exported, contains('C:\\Users\\[USER]\\'));
    },
  );
}
