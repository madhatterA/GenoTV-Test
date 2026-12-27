import 'dart:convert';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const _channel = MethodChannel('com.genotv.video_player/log');

/// Returns true for private session/preference files that must NEVER be read
/// into diagnostic exports (`.*-session.json`, `*-session.json`, `*.plist`).
bool isExcludedDiagnosticFile(String path) {
  final lower = path.split(RegExp(r'[/\\]')).last.toLowerCase();
  return lower.endsWith('-session.json') || lower.endsWith('.plist');
}

const _sensitiveQueryKeys = <String>{
  'token',
  'access_token',
  'refresh_token',
  'sig',
  'signature',
  'auth',
  'authorization',
  'key',
  'api_key',
  'apikey',
  'hash',
  'hdnts',
  'pass',
  'password',
  'passwd',
  'session',
  'session_id',
  'cookie',
  'jwt',
  'x-amz-signature',
  'x-amz-credential',
  'x-amz-security-token',
};

const _sensitiveSettingsFragments = <String>[
  'token',
  'cookie',
  'secret',
  'password',
  'passwd',
  'apikey',
  'api_key',
  'key',
  'session',
  'auth',
  'credential',
];

final RegExp _headerCookiePattern = RegExp(
  r'\b(set-cookie|cookie)\s*:\s*[^\r\n]+',
  caseSensitive: false,
);
final RegExp _headerAuthPattern = RegExp(
  r'\b(authorization|proxy-authorization|x-api-key|x-auth-token)\s*:\s*[^\r\n]+',
  caseSensitive: false,
);
final RegExp _bearerInlinePattern = RegExp(
  r'\bBearer\s+[A-Za-z0-9._~+/=-]{8,}',
  caseSensitive: false,
);
final RegExp _jsonSecretPattern = RegExp(
  r'"((?:[a-z0-9_.-]*(?:cookie|token|api[_-]?key|password|passwd|secret|session(?:_id)?|auth(?:orization)?|tmdb[_-]?key|ccloud[_-]?key)[a-z0-9_.-]*))"\s*:\s*"[^"]*"',
  caseSensitive: false,
);
final RegExp _kvSecretPattern = RegExp(
  r'\b(api[_-]?key|tmdb[_-]?key|ccloud[_-]?key|access_token|refresh_token|session_id|password|passwd|secret)\s*[:=]\s*([^\s,;&"\x27\r\n]+)',
  caseSensitive: false,
);
final RegExp _urlPattern = RegExp(r'https?://[^\s"\x27<>\]\)]+');
final RegExp _unixHomePattern = RegExp(r'(/(?:Users|home)/)([^/\s:,\x27"]+)');
final RegExp _windowsHomePattern = RegExp(
  r'([A-Za-z]:\\Users\\)([^\\\s:,\x27"]+)',
);

String _scrubUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl);
  if (uri == null) return rawUrl;
  var changed = false;
  final scrubbedQuery = <String>[];
  if (uri.hasQuery) {
    for (final part in uri.query.split('&')) {
      final eq = part.indexOf('=');
      if (eq <= 0) {
        scrubbedQuery.add(part);
        continue;
      }
      final name = part.substring(0, eq);
      if (_sensitiveQueryKeys.contains(name.toLowerCase())) {
        scrubbedQuery.add('$name=[REDACTED]');
        changed = true;
      } else {
        scrubbedQuery.add(part);
      }
    }
  }
  final segments = uri.pathSegments;
  var newPath = uri.path;
  if (segments.isNotEmpty) {
    final last = segments.last;
    // Redact long opaque token-like trailing segments (e.g. signed CCloud/CDN tokens).
    if (last.length >= 24 &&
        !last.contains('.') &&
        RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(last)) {
      final replaced = [...segments.sublist(0, segments.length - 1), '[REDACTED]'];
      newPath = '/${replaced.join('/')}';
      changed = true;
    }
  }
  if (!changed) return rawUrl;
  final rebuilt = StringBuffer()
    ..write(uri.scheme)
    ..write('://')
    ..write(uri.authority)
    ..write(newPath);
  if (uri.hasQuery) {
    rebuilt
      ..write('?')
      ..write(scrubbedQuery.join('&'));
  }
  if (uri.hasFragment) {
    rebuilt
      ..write('#')
      ..write(uri.fragment);
  }
  return rebuilt.toString();
}

/// Scrubs cookies, bearer/auth tokens, API keys, signed URL query tokens, and
/// home-directory usernames from diagnostic export text.
String scrubDiagnosticText(String input) {
  var out = input;
  out = out.replaceAllMapped(
    _headerCookiePattern,
    (m) => '${m.group(1)}: [REDACTED]',
  );
  out = out.replaceAllMapped(
    _headerAuthPattern,
    (m) => '${m.group(1)}: [REDACTED]',
  );
  out = out.replaceAll(_bearerInlinePattern, 'Bearer [REDACTED]');
  out = out.replaceAllMapped(
    _jsonSecretPattern,
    (m) => '"${m.group(1)}":"[REDACTED]"',
  );
  out = out.replaceAllMapped(
    _kvSecretPattern,
    (m) => '${m.group(1)}=[REDACTED]',
  );
  out = out.replaceAllMapped(_urlPattern, (m) => _scrubUrl(m.group(0)!));
  out = out.replaceAllMapped(
    _unixHomePattern,
    (m) => '${m.group(1)}[USER]',
  );
  out = out.replaceAllMapped(
    _windowsHomePattern,
    (m) => '${m.group(1)}[USER]',
  );
  return out;
}

Future<String?> _readSafeRoutesSummary(File? routesFile) async {
  if (routesFile == null || isExcludedDiagnosticFile(routesFile.path)) {
    return null;
  }
  if (!await routesFile.exists()) return null;
  try {
    final decoded = jsonDecode(await routesFile.readAsString());
    if (decoded is! Map) return null;
    final targets = decoded['targets'];
    if (targets is! Map || targets.isEmpty) return null;
    final lines = <String>[];
    for (final entry in targets.entries) {
      final routes = entry.value;
      if (routes is! Map) continue;
      final states = <String>[
        for (final r in routes.entries)
          if (r.value is Map)
            '${r.key}=${(r.value as Map)['result']}'
                '${(r.value as Map)['ms'] != null ? '(${(r.value as Map)['ms']}ms)' : ''}',
      ];
      if (states.isNotEmpty) lines.add('${entry.key}: ${states.join(', ')}');
    }
    return lines.isEmpty ? null : lines.join('\n');
  } on Object {
    return null;
  }
}

Future<String?> _readSafeSettingsFlags(File? settingsFile) async {
  if (settingsFile == null || isExcludedDiagnosticFile(settingsFile.path)) {
    return null;
  }
  if (!await settingsFile.exists()) return null;
  try {
    final decoded = jsonDecode(await settingsFile.readAsString());
    if (decoded is! Map) return null;
    final lines = <String>[];
    for (final entry in decoded.entries) {
      final key = entry.key.toString();
      final lower = key.toLowerCase();
      if (_sensitiveSettingsFragments.any(lower.contains)) continue;
      if (lower.startsWith('title.snapshot.')) continue;
      lines.add('$key: ${entry.value}');
    }
    lines.sort();
    return lines.isEmpty ? null : lines.join('\n');
  } on Object {
    return null;
  }
}

/// `genotv_log_<version>_<yyyyMMdd-HHmmss>.txt`
String logFileName(String version, DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
  return 'genotv_log_${version.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '-')}_$stamp.txt';
}

/// Where the owner finds a saved log, in the words of that OS's file browser; desktop shows the path.
String logPlaceName(String path, {String? os}) => switch (os ?? Platform.operatingSystem) {
  'ios' => 'Files \u2192 On My iPhone \u2192 GenoTV',
  'android' => 'Downloads/${path.split(RegExp(r'[/\\]')).last}',
  _ => path,
};

/// All log files oldest first, then optional route/settings/provider summaries
/// and the device info block. All output is passed through
/// [scrubDiagnosticText]; session/plist files are never read.
Future<String> logFileText(
  LogStore store,
  String deviceInfo, {
  File? routesFile,
  File? settingsFile,
  String? providerHealthSummary,
}) async {
  final text = StringBuffer();
  for (final file in store.files()) {
    if (isExcludedDiagnosticFile(file.path)) continue;
    text.write(await file.readAsString());
  }
  final routes = await _readSafeRoutesSummary(routesFile);
  if (routes != null) {
    text.write('\n=== Routes ===\n$routes\n');
  }
  final flags = await _readSafeSettingsFlags(settingsFile);
  if (flags != null) {
    text.write('\n=== Settings ===\n$flags\n');
  }
  if (providerHealthSummary != null && providerHealthSummary.trim().isNotEmpty) {
    text.write('\n=== Providers ===\n${providerHealthSummary.trim()}\n');
  }
  text.write('\n=== Device info ===\n$deviceInfo\n');
  return scrubDiagnosticText(text.toString());
}

/// The real home folder: inside a macOS sandbox HOME is the app container, which hides the Desktop.
String realHome(String home) {
  final i = home.indexOf('/Library/Containers/');
  return i == -1 ? home : home.substring(0, i);
}

/// Saves the scrubbed diagnostic bundle (logs, optional routes/settings/provider
/// summaries, and device info) to a fixed place and returns where (a path or a
/// label the viewer can find): the public Downloads folder on Android, the
/// app's Documents (shown in Files) on iOS and tvOS, the Desktop on macOS,
/// Windows and Linux. The platform parts are the injectable arguments; each OS
/// has exactly one branch here.
Future<String> saveLogs(
  LogStore store,
  String deviceInfo, {
  required String version,
  DateTime? now,
  String? os,
  File? routesFile,
  File? settingsFile,
  String? providerHealthSummary,
  Future<String> Function(String name, String text)? saveToDownloads,
  Future<Directory> Function()? documents,
  String? home,
}) async {
  final name = logFileName(version, now ?? DateTime.now());
  await store.trim();
  final text = await logFileText(
    store,
    deviceInfo,
    routesFile: routesFile,
    settingsFile: settingsFile,
    providerHealthSummary: providerHealthSummary,
  );
  final system = os ?? Platform.operatingSystem;
  switch (system) {
    case 'android':
      return (saveToDownloads ?? _saveToAndroidDownloads)(name, text);
    case 'ios' || 'tvos':
      final dir = await (documents ?? getApplicationDocumentsDirectory)();
      return _write(dir.path, name, text);
    case 'windows':
      final profile = home ?? Platform.environment['USERPROFILE'] ?? '';
      return _write('$profile\\Desktop', name, text);
    default: // macos, linux
      final base = realHome(home ?? Platform.environment['HOME'] ?? '');
      return _write('$base/Desktop', name, text);
  }
}

Future<String> _write(String folder, String name, String text) async {
  final dir = Directory(folder);
  await dir.create(recursive: true);
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  await file.writeAsString(text, flush: true);
  return file.path;
}

/// MediaStore Downloads (API 29+, no storage permission); older Android gets the app's own Download folder.
Future<String> _saveToAndroidDownloads(String name, String text) async {
  final path = await _channel.invokeMethod<String>('saveDownload', {
    'name': name,
    'text': text,
  });
  if (path == null) throw StateError('Android did not report where the log was saved');
  return path;
}
