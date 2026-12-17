import 'dart:io';

import 'package:core/core.dart' show defaultGenotvAppVersion, genotvAppVersion;
import 'package:flutter_test/flutter_test.dart';

Directory _repoRoot() {
  var dir = Directory.current;
  for (var i = 0; i < 4; i++) {
    if (File('${dir.path}/app/pubspec.yaml').existsSync() &&
        File('${dir.path}/test_app/pubspec.yaml').existsSync()) {
      return dir;
    }
    dir = dir.parent;
  }
  throw StateError('Could not locate repository root from ${Directory.current.path}');
}

String _readPubspecVersion(File file) {
  final text = file.readAsStringSync();
  final match = RegExp(r'^version:\s*([^\s#]+)', multiLine: true).firstMatch(text);
  expect(match, isNotNull, reason: 'missing version: in ${file.path}');
  return match!.group(1)!.trim();
}

String _readDebugLogDefaultVersion(File file) {
  final text = file.readAsStringSync();
  final match = RegExp(
    r"String\.fromEnvironment\(\s*'GENOTV_APP_VERSION'\s*,\s*defaultValue:\s*'([^']*)'",
    dotAll: true,
  ).firstMatch(text);
  expect(match, isNotNull, reason: 'missing GENOTV_APP_VERSION defaultValue in ${file.path}');
  return match!.group(1)!.trim();
}

void main() {
  test('app/pubspec.yaml, test_app/pubspec.yaml, and debug_log.dart versions match 100% identically', () {
    final root = _repoRoot();
    final appVersion = _readPubspecVersion(File('${root.path}/app/pubspec.yaml'));
    final testAppVersion = _readPubspecVersion(File('${root.path}/test_app/pubspec.yaml'));
    final debugLogDefault = _readDebugLogDefaultVersion(
      File('${root.path}/packages/core/lib/src/logging/debug_log.dart'),
    );

    expect(appVersion, matches(RegExp(r'^\d+(?:\.\d+){1,2}\+\d+$')));
    expect(appVersion, isNot('0.4.0+2'));
    expect(
      testAppVersion,
      appVersion,
      reason: 'test_app/pubspec.yaml must match app/pubspec.yaml (single source of truth)',
    );
    expect(
      debugLogDefault,
      appVersion,
      reason: 'debug_log.dart GENOTV_APP_VERSION defaultValue must match app/pubspec.yaml',
    );
    expect(defaultGenotvAppVersion, appVersion);
    expect(genotvAppVersion, appVersion);
  });
}
