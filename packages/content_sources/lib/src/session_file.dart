import 'dart:convert';
import 'dart:io';

import 'content_source_failure.dart';

/// Where provider session files live: the app-support folder, set once at start-up on every platform
/// (HOME is unset on Android and read-only on tvOS). Until set (command-line tools, tests) it falls back to
/// HOME, else the system temp folder, so a path is never null.
Directory? sessionDirectory;

File defaultSessionFile(String name) => File(
  '${sessionDirectory?.path ?? Platform.environment['HOME'] ?? Directory.systemTemp.path}/.$name-session.json',
);

/// One-time move of sessions older builds wrote to the desktop home folder, so users stay signed in.
Future<void> migrateHomeSessions(Directory target, {String? home}) async {
  home ??= Platform.environment['HOME'];
  if (home == null || home == target.path) return;
  await target.create(recursive: true);
  for (final name in [
    'moviejavan',
    'film2media',
    'valamovie',
    'zarfilm',
    'dlrooz',
    '30nama',
    'digimoviez',
    'tmdb',
    'opensubtitles',
    'subdl',
    'subsource',
    'ccloud',
  ]) {
    final old = File('$home/.$name-session.json');
    final dest = File('${target.path}/.$name-session.json');
    if (await old.exists() && !await dest.exists()) await old.copy(dest.path);
  }
}

Future<String> readSessionToken(File file, String key) async {
  try {
    final json = jsonDecode(await file.readAsString());
    final token = json is Map ? json[key] : null;
    if (token is String && token.trim().isNotEmpty) return token.trim();
  } catch (_) {
    // Missing, unreadable and malformed sessions have the same user action.
  }
  throw const ContentSourceFailure.authRequired();
}

/// Fast synchronous check for whether [file] contains a non-empty [key] token.
/// Never performs network requests.
bool hasSessionTokenSync(File file, String key) {
  try {
    if (!file.existsSync()) return false;
    final json = jsonDecode(file.readAsStringSync());
    final token = json is Map ? json[key] : null;
    return token is String && token.trim().isNotEmpty;
  } catch (_) {
    return false;
  }
}

Future<void> writeSession(File file, Map<String, String> session) async {
  await file.parent.create(recursive: true);
  await file.writeAsString(jsonEncode(session), flush: true);
}

Future<void> deleteSession(File file) async {
  if (await file.exists()) await file.delete();
}
