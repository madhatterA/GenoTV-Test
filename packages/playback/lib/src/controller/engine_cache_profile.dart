import 'dart:math' as math;

/// Implemented by the app so playback does not depend on transport.
abstract interface class EngineCacheOwner {
  int reserve({required bool transport, required int requested});
  void close();
}

/// Full per-open option set. Never inherit a larger limit from an earlier file.
final class EngineCacheProfile {
  EngineCacheProfile(this.uri, this.bytes, Map<String, String> options)
    : _options = {
        for (final entry in options.entries)
          if (_keys.contains(entry.key)) entry.key: entry.value,
      } {
    if (bytes < minimumBytes) {
      throw StateError('Insufficient memory for the playback queue');
    }
  }

  static const minimumBytes = 1024 * 1024;
  static const _keys = {
    'cache',
    'cache-on-disk',
    'cache-pause',
    'cache-pause-wait',
    'cache-secs',
    'demuxer-readahead-secs',
    'demuxer-max-bytes',
    'demuxer-max-back-bytes',
  };

  static bool managed(String name) => _keys.contains(name.split('/').last);
  static bool viaTransport(Uri uri) =>
      const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);

  final Uri uri;
  final int bytes;
  final Map<String, String> _options;

  EngineCacheProfile update(Map<String, String> options) =>
      EngineCacheProfile(uri, bytes, {..._options, ...options});

  num _limit(String key, num maximum) {
    final parsed = num.tryParse(_options[key] ?? '');
    return parsed == null || !parsed.isFinite || parsed < 0
        ? maximum
        : math.min(maximum, parsed);
  }

  late final Map<String, String> properties = _resolve();

  Map<String, String> _resolve() {
    final local = uri.isScheme('file');
    final back = bytes ~/ 5;
    final seconds = local
        ? 0
        : bytes <= 12 * minimumBytes
        ? 4
        : bytes <= 16 * minimumBytes
        ? 6
        : 10;
    final ahead = math.min(
      _limit('cache-secs', seconds),
      _limit('demuxer-readahead-secs', seconds),
    );
    return Map.unmodifiable({
      'cache-on-disk': 'no',
      'cache': local ? 'no' : 'yes',
      'cache-pause': local || viaTransport(uri) ? 'no' : 'yes',
      'cache-pause-wait': _options.containsKey('cache-pause-wait')
          ? '${_limit('cache-pause-wait', math.max(1, ahead))}'
          : '1',
      'cache-secs': '$ahead',
      'demuxer-readahead-secs': '$ahead',
      'demuxer-max-bytes':
          '${_limit('demuxer-max-bytes', bytes - back).floor()}',
      'demuxer-max-back-bytes':
          '${_limit('demuxer-max-back-bytes', back).floor()}',
    });
  }

  String? mismatch(Map<String, String> actual) {
    for (final entry in properties.entries) {
      final value = actual[entry.key];
      if (value == entry.value) continue;
      if (value == null ||
          num.tryParse(value) == null ||
          num.tryParse(value) != num.tryParse(entry.value)) {
        return entry.key;
      }
    }
    return null;
  }
}
